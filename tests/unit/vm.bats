#!/usr/bin/env bats

load helper

setup() { setup_sandbox; }
teardown() { teardown_sandbox; }

@test "claude-share vm --help lists bootstrap, reset, verify, proxy" {
  run "$REPO_ROOT/bin/claude-share" vm --help
  [ "$status" -eq 0 ]
  echo "$output" | grep -q bootstrap
  echo "$output" | grep -q reset
  echo "$output" | grep -q verify
  echo "$output" | grep -q proxy
}

@test "claude-share vm reset --help documents code-only migrate" {
  run "$REPO_ROOT/bin/claude-share" vm reset --help
  [ "$status" -eq 0 ]
  echo "$output" | grep -q -- '--from-user'
  echo "$output" | grep -q -- '--new-user'
  echo "$output" | grep -q 'Migrates git repositories only'
}

@test "claude-share vm bootstrap --help documents fresh VM path" {
  run "$REPO_ROOT/bin/claude-share" vm bootstrap --help
  [ "$status" -eq 0 ]
  echo "$output" | grep -q -- '--user'
  echo "$output" | grep -q 'fresh VM\|brand-new clean VM\|fresh image'
}

@test "claude-share version is 0.2.0" {
  run "$REPO_ROOT/bin/claude-share" version
  [ "$status" -eq 0 ]
  [ "$output" = "claude-share 0.2.0" ]
}

@test "top-level help mentions vm" {
  run "$REPO_ROOT/bin/claude-share" help
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'vm'
}
