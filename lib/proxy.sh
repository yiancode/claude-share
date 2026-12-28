#!/usr/bin/env bash
# proxy.sh — loopback residential/proxy wiring without leaking upstream secrets.
#
# Upstream credentials live only in a 0600 file. Shell env and bashrc receive
# loopback URLs such as http://127.0.0.1:17890.

CS_PROXY_ROOT="${CS_PROXY_ROOT:-/etc/claude-share/proxy}"
CS_PROXY_DEFAULT_LISTEN="${CS_PROXY_DEFAULT_LISTEN:-127.0.0.1:17890}"
CS_PROXY_SCRIPT="${CS_PROXY_SCRIPT:-}"

proxy_script_path() {
  if [[ -n "$CS_PROXY_SCRIPT" ]]; then
    printf '%s\n' "$CS_PROXY_SCRIPT"
    return 0
  fi
  local here
  here="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
  printf '%s\n' "$here/loopback_proxy.py"
}

proxy_user_dir() {
  printf '%s/%s\n' "$CS_PROXY_ROOT" "$1"
}

proxy_upstream_file() {
  printf '%s/upstream\n' "$(proxy_user_dir "$1")"
}

proxy_pid_file() {
  printf '%s/proxy.pid\n' "$(proxy_user_dir "$1")"
}

proxy_listen_file() {
  printf '%s/listen\n' "$(proxy_user_dir "$1")"
}

proxy_log_file() {
  printf '%s/proxy.log\n' "$(proxy_user_dir "$1")"
}

# Redact userinfo in a proxy URL. Safe to print.
proxy_redact_url() {
  local url="$1"
  python3 - "$url" <<'PY'
import sys
from urllib.parse import urlparse, urlunparse
u = urlparse(sys.argv[1].strip())
netloc = u.hostname or ""
if u.port:
    netloc = f"{netloc}:{u.port}"
if u.username:
    user = u.username
    netloc = f"{user}:***@{netloc}"
print(urlunparse((u.scheme, netloc, u.path, u.params, u.query, u.fragment)))
PY
}

proxy_url_has_credentials() {
  local url="$1"
  [[ "$url" == *"://"*"@"* ]]
}

proxy_read_upstream_url() {
  local file="$1" line
  [[ -f "$file" ]] || die "upstream file not found: $file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "${line// }" ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    if [[ "$line" == UPSTREAM=* ]]; then
      line="${line#UPSTREAM=}"
      line="${line%\"}"
      line="${line#\"}"
      line="${line%\'}"
      line="${line#\'}"
    fi
    printf '%s\n' "$line"
    return 0
  done < "$file"
  die "no upstream URL found in $file"
}

proxy_validate_upstream_url() {
  local url="$1"
  python3 - "$url" <<'PY'
import sys
from urllib.parse import urlparse
u = urlparse(sys.argv[1].strip())
scheme = (u.scheme or "").lower()
if scheme in ("socks", "socks5h"):
    scheme = "socks5"
if scheme not in ("http", "https", "socks5"):
    sys.stderr.write("unsupported upstream scheme\n")
    sys.exit(1)
if not u.hostname:
    sys.stderr.write("upstream URL missing host\n")
    sys.exit(1)
PY
}

proxy_require_secret_file() {
  local file="$1"
  [[ -f "$file" ]] || die "not a file: $file"
  local mode
  mode="$(stat -c '%a' "$file")" || die "cannot stat $file"
  # Accept 600 or 400. Anything group/world readable is rejected.
  case "$mode" in
    600|400|0600|0400) ;;
    *) die "$file must be mode 0600 or 0400 (got $mode)" ;;
  esac
}

proxy_listen_host_port() {
  local listen="$1"
  printf '%s\n' "${listen%:*}"
  printf '%s\n' "${listen##*:}"
}

proxy_local_url() {
  local listen="${1:-$CS_PROXY_DEFAULT_LISTEN}"
  printf 'http://%s\n' "$listen"
}

proxy_write_user_env() {
  local user="$1" home="$2" listen="$3" dry_run="${4:-0}"
  local url rc profile marker
  url="$(proxy_local_url "$listen")"
  marker="claude-share: loopback proxy"
  rc="$home/.bashrc"
  profile="$home/.profile"

  if [[ "$dry_run" == "1" ]]; then
    log "dry-run: would write loopback proxy env for $user ($url)"
    return 0
  fi

  local block
  block="$(cat <<EOF
export HTTP_PROXY=$url
export HTTPS_PROXY=$url
export ALL_PROXY=$url
export NO_PROXY=localhost,127.0.0.1,::1
export http_proxy="\$HTTP_PROXY"
export https_proxy="\$HTTPS_PROXY"
export all_proxy="\$ALL_PROXY"
export no_proxy="\$NO_PROXY"
EOF
)"
  ensure_line_in_file "$rc" "$block" "$marker"
  ensure_line_in_file "$profile" "$block" "$marker"
  priv_chown "$user:$user" "$rc"
  priv_chown "$user:$user" "$profile"
  ok "Wrote loopback proxy environment for $user (credentials are not in shell env)"
}

proxy_store_upstream() {
  local user="$1" src_file="$2" listen="$3" dry_run="${4:-0}"
  local dir dest
  dir="$(proxy_user_dir "$user")"
  dest="$(proxy_upstream_file "$user")"
  if [[ "$dry_run" == "1" ]]; then
    log "dry-run: would store upstream credentials for $user under $dir (mode 0600)"
    return 0
  fi
  install -d -m 700 "$dir"
  # Copy without echoing contents.
  umask 077
  cp "$src_file" "$dest"
  chmod 600 "$dest"
  printf '%s\n' "$listen" > "$(proxy_listen_file "$user")"
  chmod 600 "$(proxy_listen_file "$user")"
}

proxy_is_running() {
  local user="$1"
  local pid_file pid
  pid_file="$(proxy_pid_file "$user")"
  [[ -f "$pid_file" ]] || return 1
  pid="$(cat "$pid_file" 2>/dev/null || true)"
  [[ -n "$pid" ]] || return 1
  kill -0 "$pid" 2>/dev/null
}

proxy_stop() {
  local user="$1"
  local pid_file pid
  pid_file="$(proxy_pid_file "$user")"
  if [[ -f "$pid_file" ]]; then
    pid="$(cat "$pid_file" 2>/dev/null || true)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      sleep 0.2
      kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$pid_file"
  fi
}

proxy_start() {
  local user="$1" dry_run="${2:-0}"
  local script upstream listen pid_file log_file
  script="$(proxy_script_path)"
  upstream="$(proxy_upstream_file "$user")"
  listen="$(cat "$(proxy_listen_file "$user")" 2>/dev/null || printf '%s' "$CS_PROXY_DEFAULT_LISTEN")"
  pid_file="$(proxy_pid_file "$user")"
  log_file="$(proxy_log_file "$user")"

  [[ -f "$script" ]] || die "loopback proxy script missing: $script"
  command -v python3 >/dev/null 2>&1 || die "python3 is required for the loopback proxy"

  if [[ "$dry_run" == "1" ]]; then
    log "dry-run: would start loopback proxy for $user on $listen"
    return 0
  fi

  [[ -f "$upstream" ]] || die "upstream credentials file missing for $user"
  proxy_stop "$user"
  install -d -m 700 "$(proxy_user_dir "$user")"
  # Start detached. Credentials stay in the 0600 upstream file.
  nohup python3 "$script" \
    --listen "$listen" \
    --upstream-file "$upstream" \
    --pid-file "$pid_file" \
    >>"$log_file" 2>&1 &
  local attempt=0
  while (( attempt < 10 )); do
    attempt=$((attempt + 1))
    if proxy_is_running "$user"; then
      ok "Loopback proxy running for $user on $listen"
      return 0
    fi
    sleep 0.1
  done
  die "loopback proxy failed to start; see $log_file"
}

proxy_direct_ip() {
  curl -fsS --max-time 15 https://api.ipify.org 2>/dev/null || true
}

proxy_egress_ip() {
  local listen="$1"
  curl -fsS --max-time 20 -x "http://$listen" https://api.ipify.org 2>/dev/null || true
}

proxy_ipinfo_json() {
  local listen="$1"
  if [[ -n "$listen" ]]; then
    curl -fsS --max-time 20 -x "http://$listen" https://ipinfo.io/json 2>/dev/null || true
  else
    curl -fsS --max-time 15 https://ipinfo.io/json 2>/dev/null || true
  fi
}
