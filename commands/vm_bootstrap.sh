#!/usr/bin/env bash
# commands/vm_bootstrap.sh — prepare a brand-new clean VM.

cmd_vm_bootstrap_usage() {
  cat <<'EOF'
Usage: claude-share vm bootstrap --user <name> [options]

Required:
  --user <name>              Dedicated Linux user for the clean environment

Options:
  --from-user <name>         Existing user to copy SSH/git identity from
  --migrate-from <path>      Directory to scan for git repos to copy
  --repo <path>              Extra git repo to migrate (repeatable)
  --reset-machine-id         Also rotate /etc/machine-id on this VM
  --upstream-file <path>     Optional 0600 file with residential proxy URL
  --listen <host:port>       Loopback proxy listen address
  --dry-run                  Print the plan without making changes
  --yes                      Skip confirmation
  --skip-verify              Do not run vm verify at the end
  -h, --help                 Show this help

Recommended path after creating a brand-new cloud VM:
  1. Create the VM from a fresh image (new OS identity).
  2. Run this command to create a dedicated user, optionally wire a
     residential proxy, and copy code only.
  3. Log in as the new user and run `claude /login`.
EOF
}

cmd_vm_bootstrap() {
  local user="" from_user="" migrate_from=""
  local reset_machine_id=0
  local upstream_file="" listen="$CS_PROXY_DEFAULT_LISTEN"
  local dry_run=0 assume_yes=0 skip_verify=0
  local -a extra_repos=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) user="$2"; shift 2 ;;
      --from-user) from_user="$2"; shift 2 ;;
      --migrate-from) migrate_from="$2"; shift 2 ;;
      --repo) extra_repos+=("$2"); shift 2 ;;
      --reset-machine-id) reset_machine_id=1; shift ;;
      --upstream-file) upstream_file="$2"; shift 2 ;;
      --listen) listen="$2"; shift 2 ;;
      --dry-run) dry_run=1; shift ;;
      --yes|-y) assume_yes=1; shift ;;
      --skip-verify) skip_verify=1; shift ;;
      -h|--help) cmd_vm_bootstrap_usage; return 0 ;;
      *) die "unknown flag: $1 (see --help)" ;;
    esac
  done

  require_root

  [[ -n "$user" ]] || { cmd_vm_bootstrap_usage; die "--user is required"; }
  clean_valid_unix_name "$user" || die "invalid --user: $user"
  if [[ -n "$from_user" ]]; then
    clean_valid_unix_name "$from_user" || die "invalid --from-user: $from_user"
    user_exists "$from_user" || die "no such user: $from_user"
  fi
  if [[ -n "$migrate_from" ]]; then
    [[ "$migrate_from" == /* ]] || die "--migrate-from must be absolute"
    [[ -d "$migrate_from" ]] || die "--migrate-from does not exist: $migrate_from"
  fi
  if [[ -n "$upstream_file" ]]; then
    proxy_require_secret_file "$upstream_file"
    proxy_validate_upstream_url "$(proxy_read_upstream_url "$upstream_file")" \
      || die "invalid upstream URL"
  fi

  local home="/home/$user"
  if user_exists "$user"; then
    home="$(user_home "$user")"
    if [[ -e "$home/.claude/.credentials.json" || -e "$home/.claude.json" ]]; then
      die "$user already has Claude state; use 'claude-share vm reset' or pick a fresh user"
    fi
    log "User $user already exists and has a clean Claude home; continuing"
  fi

  local -a repos=()
  local repo
  if [[ -n "$migrate_from" ]]; then
    while IFS= read -r repo; do
      [[ -n "$repo" ]] && repos+=("$repo")
    done < <(clean_discover_git_repos "$migrate_from")
  fi
  for repo in "${extra_repos[@]}"; do
    [[ "$repo" == /* ]] || die "--repo must be an absolute path: $repo"
    repos+=("$repo")
  done

  local old_machine_id
  old_machine_id="$(clean_read_machine_id || true)"

  log "Clean VM bootstrap plan"
  log "  user             : $user"
  log "  from user        : ${from_user:-<none>}"
  log "  migrate from     : ${migrate_from:-<none>}"
  log "  reset machine-id : $reset_machine_id"
  log "  git repos        : ${#repos[@]}"
  if [[ -n "$upstream_file" ]]; then
    log "  proxy upstream   : $(proxy_redact_url "$(proxy_read_upstream_url "$upstream_file")")"
  else
    log "  proxy upstream   : <none>"
  fi

  if [[ $assume_yes -eq 0 && $dry_run -eq 0 ]]; then
    prompt_yes_no "Proceed with clean VM bootstrap?" n || die "aborted"
  fi

  local ts backup_dir new_machine_id="$old_machine_id"
  ts="$(clean_timestamp)"
  backup_dir="$CS_CLEAN_BACKUP_ROOT/bootstrap-$ts"

  if [[ $reset_machine_id -eq 1 ]]; then
    if [[ $dry_run -eq 0 ]]; then
      clean_ensure_dir 700 "$backup_dir"
    fi
    new_machine_id="$(clean_reset_machine_id "$backup_dir" "$dry_run")"
    if [[ $dry_run -eq 0 ]]; then
      ok "Reset machine-id (backup in $backup_dir)"
    fi
  else
    log "Leaving machine-id unchanged (fresh VM images already have a unique id)"
  fi

  if [[ $dry_run -eq 1 ]]; then
    log "dry-run: would ensure user $user exists with a clean home"
  else
    if ! user_exists "$user"; then
      ensure_user "$user"
      passwd -l "$user" >/dev/null 2>&1 || true
      ok "Created locked-password user $user"
    fi
    home="$(user_home "$user")"
  fi

  if [[ -n "$from_user" ]]; then
    local from_home
    from_home="$(user_home "$from_user")"
    clean_copy_ssh_access "$from_home" "$home" "$user" "$dry_run"
    clean_copy_git_identity "$from_user" "$user" "$dry_run"
  fi
  clean_prepare_fresh_claude_home "$user" "$home" "$dry_run"

  # Reuse reset's migrator. Source home is migrate_from when provided.
  # shellcheck source=../commands/vm_reset.sh
  source "$CMD_DIR/vm_reset.sh"
  MIGRATED_REPO_PATHS=()
  if [[ ${#repos[@]} -gt 0 ]]; then
    local src_home="${migrate_from:-/home/$user}"
    _cmd_vm_migrate_repos "$src_home" "$home" "$user" "$dry_run" "${repos[@]}"
  fi

  if [[ -n "$upstream_file" ]]; then
    proxy_store_upstream "$user" "$upstream_file" "$listen" "$dry_run"
    proxy_start "$user" "$dry_run"
    proxy_write_user_env "$user" "$home" "$listen" "$dry_run"
  fi

  if [[ $dry_run -eq 1 ]]; then
    ok "dry-run complete; no changes were made"
    return 0
  fi

  local repo_joined=""
  if [[ ${#MIGRATED_REPO_PATHS[@]} -gt 0 ]]; then
    repo_joined="$(IFS=:; printf '%s' "${MIGRATED_REPO_PATHS[*]}")"
  fi
  clean_save_state <<EOF
LAST_ACTION=bootstrap
LAST_RESET_AT=$(date -Iseconds)
FROM_USER=${from_user}
NEW_USER=$user
OLD_MACHINE_ID=$old_machine_id
NEW_MACHINE_ID=$new_machine_id
BACKUP_DIR=$backup_dir
OLD_ACCOUNT_UUIDS=
MIGRATED_REPOS=$repo_joined
PROXY_LISTEN=$listen
EOF
  ok "Wrote state: $CS_CLEAN_STATE_FILE"
  log "Next: ssh in as $user, install Claude Code if needed, then run: claude /login"

  if [[ $skip_verify -eq 0 ]]; then
    # shellcheck source=../commands/vm_verify.sh
    source "$CMD_DIR/vm_verify.sh"
    # shellcheck source=../commands/vm_proxy.sh
    source "$CMD_DIR/vm_proxy.sh"
    local -a verify_args=(--user "$user")
    if [[ $reset_machine_id -eq 1 && -n "$old_machine_id" ]]; then
      verify_args+=(--old-machine-id "$old_machine_id")
    fi
    for repo in "${MIGRATED_REPO_PATHS[@]}"; do
      verify_args+=(--repo "$repo")
    done
    if [[ -z "$upstream_file" ]]; then
      verify_args+=(--skip-proxy)
    fi
    cmd_vm_verify "${verify_args[@]}"
  fi
}
