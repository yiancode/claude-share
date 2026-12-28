#!/usr/bin/env bats

load helper

setup() { setup_sandbox; }
teardown() {
  if [[ -n "${PROXY_PID:-}" ]]; then
    kill "$PROXY_PID" 2>/dev/null || true
  fi
  if [[ -n "${UPSTREAM_PID:-}" ]]; then
    kill "$UPSTREAM_PID" 2>/dev/null || true
  fi
  teardown_sandbox
}

@test "proxy_redact_url hides the password" {
  run proxy_redact_url "socks5://alice:s3cret@resi.example:1080"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'alice:\*\*\*@resi.example:1080'
  ! echo "$output" | grep -q 's3cret'
}

@test "proxy_validate_upstream_url accepts socks5 and http" {
  proxy_validate_upstream_url "socks5://user:pw@127.0.0.1:1080"
  proxy_validate_upstream_url "http://user:pw@127.0.0.1:8080"
}

@test "proxy_validate_upstream_url rejects unknown schemes" {
  run proxy_validate_upstream_url "ftp://127.0.0.1:21"
  [ "$status" -ne 0 ]
}

@test "proxy_require_secret_file rejects world-readable files" {
  local f="$CS_TEST_ROOT/upstream"
  echo 'socks5://user:pw@127.0.0.1:1080' > "$f"
  chmod 644 "$f"
  run proxy_require_secret_file "$f"
  [ "$status" -ne 0 ]
}

@test "proxy_read_upstream_url skips comments" {
  local f="$CS_TEST_ROOT/upstream"
  cat > "$f" <<'EOF'
# residential upstream
UPSTREAM=http://user:pw@127.0.0.1:8080
EOF
  run proxy_read_upstream_url "$f"
  [ "$status" -eq 0 ]
  [ "$output" = "http://user:pw@127.0.0.1:8080" ]
}

@test "loopback proxy injects upstream auth and never prints the password" {
  local up_log="$CS_TEST_ROOT/upstream.log"
  local up_port_file="$CS_TEST_ROOT/upstream.port"
  python3 - "$up_log" "$up_port_file" <<'PY' &
import socket, sys, threading
log_path, port_path = sys.argv[1], sys.argv[2]
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(5)
open(port_path, "w").write(str(srv.getsockname()[1]))
while True:
    c, _ = srv.accept()
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = c.recv(4096)
        if not chunk:
            break
        data += chunk
    open(log_path, "ab").write(data)
    body = b"proxied-ok"
    c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
    c.close()
PY
  UPSTREAM_PID=$!
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [[ -s "$up_port_file" ]] && break
    sleep 0.1
  done
  local up_port
  up_port="$(cat "$up_port_file")"

  local upstream="$CS_TEST_ROOT/upstream"
  printf 'http://alice:s3cret@127.0.0.1:%s\n' "$up_port" > "$upstream"
  chmod 600 "$upstream"

  local listen_port=18080
  python3 "$REPO_ROOT/lib/loopback_proxy.py" \
    --listen "127.0.0.1:${listen_port}" \
    --upstream-file "$upstream" \
    --pid-file "$CS_TEST_ROOT/proxy.pid" \
    >"$CS_TEST_ROOT/proxy.log" 2>&1 &
  PROXY_PID=$!
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if curl -fsS --max-time 1 -x "http://127.0.0.1:${listen_port}" "http://example.test/hello" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done

  run curl -fsS --max-time 5 -x "http://127.0.0.1:${listen_port}" "http://example.test/hello"
  [ "$status" -eq 0 ]
  [ "$output" = "proxied-ok" ]
  grep -q 'Proxy-Authorization: Basic' "$up_log"
  ! grep -q 's3cret' "$CS_TEST_ROOT/proxy.log"
  ! grep -q 's3cret' "$up_log"
}

@test "proxy_write_user_env writes loopback URLs without credentials" {
  local home="$HOME"
  proxy_write_user_env tester "$home" "127.0.0.1:17890" 0
  grep -q 'HTTP_PROXY=http://127.0.0.1:17890' "$home/.bashrc"
  grep -q 'HTTPS_PROXY=http://127.0.0.1:17890' "$home/.profile"
  ! grep -q 's3cret' "$home/.bashrc"
  ! grep -qi 'password' "$home/.bashrc"
}
