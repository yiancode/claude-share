#!/usr/bin/env bash
# commands/vm_reset.sh — in-place clean reset for account rotation.

cmd_vm_reset_usage() {
  cat <<'EOF'
Usage: claude-share vm reset --from-user <old> --new-user <new> [options]

Required:
  --from-user <name>         Existing user whose code should be migrated
  --new-user <name>          Brand-new Linux user to create

Options:
  --reset-machine-id         Reset /etc/machine-id (default: on)
  --keep-machine-id          Do not change machine-id
  --code-root <path>         Directory to scan for git repos (default: old home)
  --repo <path>              Extra git repo to migrate (repeatable)
  --upstream-file <path>     Optional 0600 file with residential proxy URL
  --listen <host:port>       Loopback proxy listen address
  --skip-clear-old           Back up old Claude state but leave it in place
  --dry-run                  Print the plan without making changes
  --yes                      Skip confirmation
  --skip-verify              Do not run vm verify at the end
  -h, --help                 Show this help

This command:
  1. Backs up and clears the old user's Claude credentials/state
  2. Resets machine-id (with backup)
  3. Creates a new Linux user with a clean home
  4. Copies SSH authorized_keys and git name/email only
  5. Migrates git repositories only (no ~/.claude, plugins, history, hooks state)
  6. Optionally starts a loopback proxy
  7. Verifies the result
EOF
}

_cmd_vm_join_csv() {
  local first=1 item
  for item in "$@"; do
    [[ -n "$item" ]] || continue
    if [[ $first -eq 1 ]]; then
      printf '%s' "$item"
      first=0
    else
      printf ',%s' "$item"
    fi
  done
}

_cmd_vm_migrate_repos() {
  local from_home="$1" new_home="$2" new_user="$3" dry_run="$4"
  shift 4
  local -a src_repos=("$@")
  local src dest rel
  MIGRATED_REPO_PATHS=()

  for src in "${src_repos[@]}"; do
    [[ -n "$src" ]] || continue
    [[ -e "$src/.git" ]] || die "not a git repo: $src"
    if [[ "$src" == "$from_home" ]]; then
      dest="$new_home/$(basename "$src")"
    elif [[ "$src" == "$from_home"/* ]]; then
      rel="${src#"$from_home"/}"
      dest="$new_home/$rel"
    else
      dest="$new_home/$(basename "$src")"
    fi

    if [[ "$dry_run" == "1" ]]; then
      log "dry-run: would migrate $src -> $dest (code only)"
      MIGRATED_REPO_PATHS+=("$dest")
      continue
    fi

    mkdir -p "$(dirname "$dest")"
    clean_copy_repo "$src" "$dest"
    clean_assert_repo_clean "$dest"
    clean_chown_under_home "$new_home" "$new_user" "$dest"
    ok "Migrated repo $src -> $dest"
    MIGRATED_REPO_PATHS+=("$dest")
  done
}

cmd_vm_reset() {
  local from_user="" new_user=""
  local reset_machine_id=1
  local code_root=""
  local upstream_file="" listen="$CS_PROXY_DEFAULT_LISTEN"
  local dry_run=0 assume_yes=0 skip_verify=0 skip_clear_old=0
  local -a extra_repos=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from-user) from_user="$2"; shift 2 ;;
      --new-user) new_user="$2"; shift 2 ;;
      --reset-machine-id) reset_machine_id=1; shift ;;
      --keep-machine-id) reset_machine_id=0; shift ;;
      --code-root) code_root="$2"; shift 2 ;;
      --repo) extra_repos+=("$2"); shift 2 ;;
      --upstream-file) upstream_file="$2"; shift 2 ;;
      --listen) listen="$2"; shift 2 ;;
      --skip-clear-old) skip_clear_old=1; shift ;;
      --dry-run) dry_run=1; shift ;;
      --yes|-y) assume_yes=1; shift ;;
      --skip-verify) skip_verify=1; shift ;;
      -h|--help) cmd_vm_reset_usage; return 0 ;;
      *) die "unknown flag: $1 (see --help)" ;;
    esac
  done

  require_root

  [[ -n "$from_user" && -n "$new_user" ]] || { cmd_vm_reset_usage; die "--from-user and --new-user are required"; }
  clean_valid_unix_name "$from_user" || die "invalid --from-user: $from_user"
  clean_valid_unix_name "$new_user" || die "invalid --new-user: $new_user"
  [[ "$from_user" != "$new_user" ]] || die "--from-user and --new-user must differ"
  user_exists "$from_user" || die "no such user: $from_user"
  if user_exists "$new_user"; then
    die "new user already exists: $new_user (pick a fresh username)"
  fi

  local from_home new_home
  from_home="$(user_home "$from_user")"
  [[ -d "$from_home" ]] || die "home directory missing for $from_user"
  [[ -n "$code_root" ]] || code_root="$from_home"
  [[ "$code_root" == /* ]] || die "--code-root must be absolute"
  [[ -d "$code_root" ]] || die "--code-root does not exist: $code_root"

  if [[ -n "$upstream_file" ]]; then
    proxy_require_secret_file "$upstream_file"
    proxy_validate_upstream_url "$(proxy_read_upstream_url "$upstream_file")" \
      || die "invalid upstream URL"
  fi

  local -a repos=()
  local repo
  while IFS= read -r repo; do
    [[ -n "$repo" ]] && repos+=("$repo")
  done < <(clean_discover_git_repos "$code_root")
  for repo in "${extra_repos[@]}"; do
    [[ "$repo" == /* ]] || die "--repo must be an absolute path: $repo"
    repos+=("$repo")
  done

  local -a markers=()
  local marker
  while IFS= read -r marker; do
    [[ -n "$marker" ]] && markers+=("$marker")
  done < <(clean_collect_account_markers "$from_home")

  local old_machine_id
  old_machine_id="$(clean_read_machine_id || true)"

  log "In-place clean reset plan"
  log "  from user        : $from_user ($from_home)"
  log "  new user         : $new_user"
  log "  reset machine-id : $reset_machine_id"
  log "  old machine-id   : ${old_machine_id:-<missing>}"
  log "  git repos        : ${#repos[@]}"
  log "  old markers      : ${#markers[@]}"
  if [[ -n "$upstream_file" ]]; then
    log "  proxy upstream   : $(proxy_redact_url "$(proxy_read_upstream_url "$upstream_file")")"
  else
    log "  proxy upstream   : <none>"
  fi
  for repo in "${repos[@]}"; do
    log "    repo: $repo"
  done

  if [[ $assume_yes -eq 0 && $dry_run -eq 0 ]]; then
    prompt_yes_no "Proceed with backup, machine-id reset, new user, and code-only migrate?" n \
      || die "aborted"
  fi

  local ts backup_dir
  ts="$(clean_timestamp)"
  backup_dir="$CS_CLEAN_BACKUP_ROOT/reset-$ts"
  if [[ $dry_run -eq 0 ]]; then
    clean_ensure_dir 700 "$backup_dir"
    printf '%s\n' "${markers[@]}" > "$backup_dir/old-markers.txt"
    chmod 600 "$backup_dir/old-markers.txt"
  else
    log "dry-run: backup dir would be $backup_dir"
  fi

  if [[ $skip_clear_old -eq 1 ]]; then
    if [[ $dry_run -eq 1 ]]; then
      log "dry-run: would back up old Claude state without clearing it"
    else
      mkdir -p "$backup_dir/users/$from_user"
      [[ -e "$from_home/.claude" ]] && cp -a "$from_home/.claude" "$backup_dir/users/$from_user/"
      [[ -e "$from_home/.claude.json" ]] && cp -a "$from_home/.claude.json" "$backup_dir/users/$from_user/"
      ok "Backed up old Claude state (left in place because --skip-clear-old)"
    fi
  else
    clean_backup_and_clear_user_state "$from_user" "$from_home" "$backup_dir" "$dry_run"
  fi

  local new_machine_id="$old_machine_id"
  if [[ $reset_machine_id -eq 1 ]]; then
    new_machine_id="$(clean_reset_machine_id "$backup_dir" "$dry_run")"
    if [[ $dry_run -eq 0 ]]; then
      ok "Reset machine-id (backup in $backup_dir)"
      warn "A reboot is recommended so dbus/journal pick up the new machine-id."
    fi
  fi

  new_home="/home/$new_user"
  if [[ $dry_run -eq 1 ]]; then
    log "dry-run: would create user $new_user with a clean home"
  else
    ensure_user "$new_user"
    passwd -l "$new_user" >/dev/null 2>&1 || true
    new_home="$(user_home "$new_user")"
    ok "Created locked-password user $new_user (SSH key login)"
  fi

  clean_copy_ssh_access "$from_home" "$new_home" "$new_user" "$dry_run"
  if [[ $dry_run -eq 0 ]]; then
    clean_copy_git_identity "$from_user" "$new_user" 0
  else
    clean_copy_git_identity "$from_user" "$new_user" 1
  fi
  clean_prepare_fresh_claude_home "$new_user" "$new_home" "$dry_run"

  MIGRATED_REPO_PATHS=()
  if [[ ${#repos[@]} -gt 0 ]]; then
    _cmd_vm_migrate_repos "$from_home" "$new_home" "$new_user" "$dry_run" "${repos[@]}"
  else
    warn "no git repositories discovered under $code_root"
  fi

  if [[ -n "$upstream_file" ]]; then
    proxy_store_upstream "$new_user" "$upstream_file" "$listen" "$dry_run"
    proxy_start "$new_user" "$dry_run"
    proxy_write_user_env "$new_user" "$new_home" "$listen" "$dry_run"
  fi

  if [[ $dry_run -eq 1 ]]; then
    ok "dry-run complete; no changes were made"
    return 0
  fi

  local uuid_csv="" repo_joined=""
  uuid_csv="$(_cmd_vm_join_csv "${markers[@]}")"
  if [[ ${#MIGRATED_REPO_PATHS[@]} -gt 0 ]]; then
    repo_joined="$(IFS=:; printf '%s' "${MIGRATED_REPO_PATHS[*]}")"
  fi

  clean_save_state <<EOF
LAST_ACTION=reset
LAST_RESET_AT=$(date -Iseconds)
FROM_USER=$from_user
NEW_USER=$new_user
OLD_MACHINE_ID=$old_machine_id
NEW_MACHINE_ID=$new_machine_id
BACKUP_DIR=$backup_dir
OLD_ACCOUNT_UUIDS=$uuid_csv
MIGRATED_REPOS=$repo_joined
PROXY_LISTEN=$listen
EOF
  ok "Wrote state: $CS_CLEAN_STATE_FILE"
  log "Backup directory: $backup_dir"
  log "Next: ssh in as $new_user, then run: claude /login"

  if [[ $skip_verify -eq 0 ]]; then
    # shellcheck source=../commands/vm_verify.sh
    source "$CMD_DIR/vm_verify.sh"
    # shellcheck source=../commands/vm_proxy.sh
    source "$CMD_DIR/vm_proxy.sh"
    local -a verify_args=(--user "$new_user" --old-machine-id "$old_machine_id")
    for marker in "${markers[@]}"; do
      verify_args+=(--old-uuid "$marker")
    done
    for repo in "${MIGRATED_REPO_PATHS[@]}"; do
      verify_args+=(--repo "$repo")
    done
    if [[ -z "$upstream_file" ]]; then
      verify_args+=(--skip-proxy)
    fi
    cmd_vm_verify "${verify_args[@]}"
  fi
}
