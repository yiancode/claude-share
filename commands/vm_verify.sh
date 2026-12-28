#!/usr/bin/env bash
# commands/vm_verify.sh — post-reset / post-bootstrap cleanliness checks.

cmd_vm_verify_usage() {
  cat <<'EOF'
Usage: claude-share vm verify [options]

Options:
  --user <name>              New/clean Linux user to inspect (required)
  --old-machine-id <id>      Previous machine-id that must no longer appear
  --old-uuid <uuid>          Old account UUID that must not appear (repeatable)
  --repo <path>              Migrated repo that must exist (repeatable)
  --require-proxy            Fail if the loopback proxy is not running / egress fails
  --skip-proxy               Do not inspect proxy state
  -h, --help                 Show this help

If omitted, old machine-id, UUIDs, and migrated repos are loaded from the last
clean-env state file when present.
EOF
}

cmd_vm_verify() {
  # shellcheck source=../commands/vm_proxy.sh
  source "$CMD_DIR/vm_proxy.sh"

  local user="" require_proxy=0 skip_proxy=0
  local old_machine_id=""
  local -a old_uuids=()
  local -a repos=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) user="$2"; shift 2 ;;
      --old-machine-id) old_machine_id="$2"; shift 2 ;;
      --old-uuid) old_uuids+=("$2"); shift 2 ;;
      --repo) repos+=("$2"); shift 2 ;;
      --require-proxy) require_proxy=1; shift ;;
      --skip-proxy) skip_proxy=1; shift ;;
      -h|--help) cmd_vm_verify_usage; return 0 ;;
      *) die "unknown flag: $1 (see --help)" ;;
    esac
  done

  [[ -n "$user" ]] || { cmd_vm_verify_usage; die "--user is required"; }
  clean_valid_unix_name "$user" || die "invalid --user: $user"
  user_exists "$user" || die "no such user: $user"

  local home
  home="$(user_home "$user")"
  [[ -d "$home" ]] || die "home directory missing for $user"

  # Load last-run metadata when flags were not supplied.
  if clean_load_state; then
    [[ -n "$old_machine_id" ]] || old_machine_id="${OLD_MACHINE_ID:-}"
    if [[ ${#old_uuids[@]} -eq 0 && -n "${OLD_ACCOUNT_UUIDS:-}" ]]; then
      IFS=',' read -r -a old_uuids <<< "$OLD_ACCOUNT_UUIDS"
    fi
    if [[ ${#repos[@]} -eq 0 && -n "${MIGRATED_REPOS:-}" ]]; then
      IFS=':' read -r -a repos <<< "$MIGRATED_REPOS"
    fi
  fi

  local failures=0
  printf '%s Clean environment verify\n' "$CS_TAG"

  local current_id
  current_id="$(clean_read_machine_id || true)"
  printf '  machine-id          : %s\n' "${current_id:-<missing>}"
  if [[ -z "$current_id" ]] || ! clean_valid_machine_id "$current_id"; then
    err "current machine-id is missing or invalid"
    failures=$((failures + 1))
  elif [[ -n "$old_machine_id" && "$current_id" == "$old_machine_id" ]]; then
    err "machine-id is unchanged from the previous value"
    failures=$((failures + 1))
  else
    ok "machine-id looks fresh"
  fi

  if [[ -n "$old_machine_id" ]]; then
    if clean_home_contains_marker "$home" "$old_machine_id"; then
      err "old machine-id still appears under $home"
      failures=$((failures + 1))
    else
      ok "old machine-id not found under $home"
    fi
  fi

  local uuid uuid_hits=0
  if [[ ${#old_uuids[@]} -eq 0 ]]; then
    warn "no old account UUIDs recorded; skipping UUID leftover scan"
  else
    for uuid in "${old_uuids[@]}"; do
      [[ -n "$uuid" ]] || continue
      if clean_home_contains_marker "$home" "$uuid"; then
        err "old account marker still present under $home"
        failures=$((failures + 1))
        uuid_hits=$((uuid_hits + 1))
      fi
    done
    if [[ $uuid_hits -eq 0 ]]; then
      ok "no recorded old account UUIDs under $home"
    fi
  fi

  if [[ -e "$home/.claude/.credentials.json" ]]; then
    err "$home/.claude/.credentials.json still exists; account is not clean"
    failures=$((failures + 1))
  else
    ok "no credentials file in the new home"
  fi

  if [[ -e "$home/.claude.json" ]]; then
    # A brand-new Claude run may create this later; immediately after reset it
    # should be absent. Warn rather than fail if the operator already launched
    # Claude, unless old markers were found above.
    warn "$home/.claude.json exists; confirm it belongs to the new login"
  else
    ok "fresh home has no ~/.claude.json yet"
  fi

  if command -v claude >/dev/null 2>&1; then
    if clean_claude_logged_out "$user"; then
      ok "claude auth status reports logged out"
    else
      err "claude auth status does not look logged out for $user"
      failures=$((failures + 1))
    fi
  else
    warn "claude is not installed; skipped auth status check"
  fi

  local repo
  if [[ ${#repos[@]} -eq 0 ]]; then
    warn "no migrated repos recorded"
  else
    for repo in "${repos[@]}"; do
      [[ -n "$repo" ]] || continue
      if [[ -e "$repo/.git" ]]; then
        ok "migrated repo intact: $repo"
      else
        err "migrated repo missing .git: $repo"
        failures=$((failures + 1))
      fi
    done
  fi

  if [[ $skip_proxy -eq 0 ]]; then
    if proxy_is_running "$user"; then
      ok "loopback proxy is running"
      if ! cmd_vm_proxy_check --user "$user"; then
        if [[ $require_proxy -eq 1 ]]; then
          failures=$((failures + 1))
        else
          warn "proxy egress check did not fully succeed"
        fi
      fi
    elif [[ $require_proxy -eq 1 ]]; then
      err "loopback proxy is not running for $user"
      failures=$((failures + 1))
    else
      log "loopback proxy is not running (optional)"
    fi
  fi

  if [[ $failures -gt 0 ]]; then
    err "verify found $failures problem(s)"
    return 1
  fi
  ok "clean environment verify passed"
}
