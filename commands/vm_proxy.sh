#!/usr/bin/env bash
# commands/vm_proxy.sh — loopback proxy setup for a Linux user.

cmd_vm_proxy_usage() {
  cat <<'EOF'
Usage: claude-share vm proxy <setup|status|stop|check> [options]

setup options:
  --user <name>              Target Linux user (required)
  --upstream-file <path>     File containing one upstream URL (mode 0600).
                             Preferred: credentials never touch argv.
  --listen <host:port>       Loopback listen address (default: 127.0.0.1:17890)
  --dry-run                  Print actions without changing the system
  --yes                      Skip confirmation
  --skip-egress-check        Do not curl the public IP after start

status options:
  --user <name>              Target Linux user (required)

stop options:
  --user <name>              Target Linux user (required)

check options:
  --user <name>              Target Linux user (required)
  --listen <host:port>       Override listen address

The upstream URL may be http://, https://, or socks5:// and may include
credentials. Credentials are stored in a 0600 file and are never written to
shell rc files or printed in logs.
EOF
}

_cmd_vm_proxy_require_user() {
  local user="$1"
  [[ -n "$user" ]] || die "--user is required"
  clean_valid_unix_name "$user" || die "invalid --user: $user"
  user_exists "$user" || die "no such user: $user"
}

cmd_vm_proxy_setup() {
  local user="" upstream_file="" listen="$CS_PROXY_DEFAULT_LISTEN"
  local dry_run=0 assume_yes=0 skip_egress=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) user="$2"; shift 2 ;;
      --upstream-file) upstream_file="$2"; shift 2 ;;
      --listen) listen="$2"; shift 2 ;;
      --dry-run) dry_run=1; shift ;;
      --yes|-y) assume_yes=1; shift ;;
      --skip-egress-check) skip_egress=1; shift ;;
      -h|--help) cmd_vm_proxy_usage; return 0 ;;
      *) die "unknown flag: $1 (see --help)" ;;
    esac
  done

  require_root

  _cmd_vm_proxy_require_user "$user"
  [[ -n "$upstream_file" ]] || die "--upstream-file is required"
  proxy_require_secret_file "$upstream_file"

  local url redacted home
  url="$(proxy_read_upstream_url "$upstream_file")"
  proxy_validate_upstream_url "$url" || die "invalid upstream URL in $upstream_file"
  redacted="$(proxy_redact_url "$url")"
  home="$(user_home "$user")"
  [[ -d "$home" ]] || die "home directory missing for $user"

  log "Proxy setup for $user"
  log "  upstream : $redacted"
  log "  listen   : $listen"
  if [[ $assume_yes -eq 0 && $dry_run -eq 0 ]]; then
    prompt_yes_no "Start the loopback proxy and write user env?" n || die "aborted"
  fi

  proxy_store_upstream "$user" "$upstream_file" "$listen" "$dry_run"
  proxy_start "$user" "$dry_run"
  proxy_write_user_env "$user" "$home" "$listen" "$dry_run"

  if [[ $dry_run -eq 0 && $skip_egress -eq 0 ]]; then
    cmd_vm_proxy_check --user "$user" --listen "$listen" || true
  fi
}

cmd_vm_proxy_status() {
  local user=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) user="$2"; shift 2 ;;
      -h|--help) cmd_vm_proxy_usage; return 0 ;;
      *) die "unknown flag: $1" ;;
    esac
  done
  _cmd_vm_proxy_require_user "$user"

  local listen="-" running="no" redacted="<not configured>"
  [[ -f "$(proxy_listen_file "$user")" ]] && listen="$(cat "$(proxy_listen_file "$user")")"
  if proxy_is_running "$user"; then
    running="yes"
  fi
  if [[ -f "$(proxy_upstream_file "$user")" ]]; then
    redacted="$(proxy_redact_url "$(proxy_read_upstream_url "$(proxy_upstream_file "$user")")")"
  fi

  printf '%s Proxy status\n' "$CS_TAG"
  printf '  user      : %s\n' "$user"
  printf '  running   : %s\n' "$running"
  printf '  listen    : %s\n' "$listen"
  printf '  upstream  : %s\n' "$redacted"
}

cmd_vm_proxy_stop() {
  local user=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) user="$2"; shift 2 ;;
      -h|--help) cmd_vm_proxy_usage; return 0 ;;
      *) die "unknown flag: $1" ;;
    esac
  done
  require_root
  _cmd_vm_proxy_require_user "$user"
  proxy_stop "$user"
  ok "Stopped loopback proxy for $user"
}

cmd_vm_proxy_check() {
  local user="" listen=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) user="$2"; shift 2 ;;
      --listen) listen="$2"; shift 2 ;;
      -h|--help) cmd_vm_proxy_usage; return 0 ;;
      *) die "unknown flag: $1" ;;
    esac
  done
  _cmd_vm_proxy_require_user "$user"
  if [[ -z "$listen" ]]; then
    listen="$(cat "$(proxy_listen_file "$user")" 2>/dev/null || printf '%s' "$CS_PROXY_DEFAULT_LISTEN")"
  fi

  command -v curl >/dev/null 2>&1 || die "curl is required for egress checks"

  local direct egress info hosting
  direct="$(proxy_direct_ip)"
  egress="$(proxy_egress_ip "$listen")"
  printf '%s Proxy egress\n' "$CS_TAG"
  printf '  listen     : %s\n' "$listen"
  printf '  direct IP  : %s\n' "${direct:-<unavailable>}"
  printf '  proxy IP   : %s\n' "${egress:-<unavailable>}"

  if [[ -z "$egress" ]]; then
    err "could not verify proxy egress IP"
    return 1
  fi
  if [[ -n "$direct" && "$direct" == "$egress" ]]; then
    warn "proxy egress IP matches the direct IP; traffic may not be leaving through the proxy"
  else
    ok "proxy egress IP differs from the direct IP"
  fi

  info="$(proxy_ipinfo_json "$listen")"
  if [[ -n "$info" ]]; then
    hosting="$(printf '%s' "$info" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("")
    raise SystemExit
print("true" if d.get("hosting") is True else "false" if "hosting" in d else "")
' 2>/dev/null || true)"
    if [[ "$hosting" == "true" ]]; then
      warn "proxy egress still looks like a hosting/datacenter IP"
    elif [[ "$hosting" == "false" ]]; then
      ok "proxy egress is not flagged as hosting"
    fi
  fi
}

cmd_vm_proxy() {
  local subcmd="${1:-}"
  [[ $# -gt 0 ]] && shift
  case "$subcmd" in
    setup)  cmd_vm_proxy_setup "$@" ;;
    status) cmd_vm_proxy_status "$@" ;;
    stop)   cmd_vm_proxy_stop "$@" ;;
    check)  cmd_vm_proxy_check "$@" ;;
    help|--help|-h|"") cmd_vm_proxy_usage ;;
    *) die "unknown vm proxy subcommand: $subcmd" ;;
  esac
}
