#!/usr/bin/env bats

load helper

setup() {
  setup_sandbox
  printf '%s\n' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' > "$CS_ETC_MACHINE_ID"
  printf '%s\n' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' > "$CS_DBUS_MACHINE_ID"
}
teardown() { teardown_sandbox; }

@test "clean_valid_machine_id accepts 32 hex chars" {
  clean_valid_machine_id "0123456789abcdef0123456789abcdef"
}

@test "clean_generate_machine_id returns a fresh 32-hex id" {
  local id
  id="$(clean_generate_machine_id)"
  clean_valid_machine_id "$id"
  [ "$id" != "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]
}

@test "clean_reset_machine_id backs up and writes a new id" {
  local backup="$CS_TEST_ROOT/backup" new_id
  new_id="$(clean_reset_machine_id "$backup" 0)"
  [ -f "$backup/machine-id" ]
  grep -q 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$backup/machine-id"
  [ "$(clean_read_machine_id "$CS_ETC_MACHINE_ID")" = "$new_id" ]
  [ "$(clean_read_machine_id "$CS_DBUS_MACHINE_ID")" = "$new_id" ]
  [ "$new_id" != "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]
}

@test "clean_reset_machine_id dry-run leaves files unchanged" {
  local backup="$CS_TEST_ROOT/backup"
  run clean_reset_machine_id "$backup" 1
  [ "$status" -eq 0 ]
  [ "$(clean_read_machine_id "$CS_ETC_MACHINE_ID")" = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]
  [ ! -f "$backup/machine-id" ]
}

@test "clean_collect_account_markers finds accountUuid in claude state" {
  local home="$CS_TEST_ROOT/home/old"
  mkdir -p "$home/.claude/cc-plugin-buddy"
  cat > "$home/.claude.json" <<'EOF'
{"oauthAccount":{"accountUuid":"11111111-2222-3333-4444-555555555555"},"lowerAutoWindowAskedOf":"11111111-2222-3333-4444-555555555555"}
EOF
  echo '{"id":"11111111-2222-3333-4444-555555555555"}' > "$home/.claude/cc-plugin-buddy/buddies.json"
  run clean_collect_account_markers "$home"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q '11111111-2222-3333-4444-555555555555'
}

@test "clean_discover_git_repos finds top-level repos and skips .claude" {
  local root="$CS_TEST_ROOT/code"
  mkdir -p "$root/app/.git" "$root/app/.claude" "$root/.claude/hidden/.git"
  echo ref > "$root/app/.git/HEAD"
  run clean_discover_git_repos "$root"
  [ "$status" -eq 0 ]
  echo "$output" | grep -qx "$root/app"
  ! echo "$output" | grep -q '.claude'
}

@test "clean_copy_repo excludes Claude state and plugin data" {
  local src="$CS_TEST_ROOT/src-repo" dest="$CS_TEST_ROOT/dst-repo"
  mkdir -p "$src/.git" "$src/.claude" "$src/cc-plugin-buddy"
  echo 'hello' > "$src/README.md"
  echo 'secret-state' > "$src/.claude.json"
  echo 'hist' > "$src/history.jsonl"
  echo 'buddy' > "$src/cc-plugin-buddy/buddies.json"
  echo 'cfg' > "$src/.claude/settings.json"
  clean_copy_repo "$src" "$dest"
  [ -f "$dest/README.md" ]
  [ -d "$dest/.git" ]
  [ ! -e "$dest/.claude" ]
  [ ! -e "$dest/.claude.json" ]
  [ ! -e "$dest/history.jsonl" ]
  [ ! -e "$dest/cc-plugin-buddy" ]
  clean_assert_repo_clean "$dest"
}

@test "clean_backup_and_clear_user_state moves credentials out of home" {
  local home="$CS_TEST_ROOT/home/old" backup="$CS_TEST_ROOT/backup"
  mkdir -p "$home/.claude"
  echo '{"token":"x"}' > "$home/.claude/.credentials.json"
  echo '{"accountUuid":"abc"}' > "$home/.claude.json"
  clean_backup_and_clear_user_state old "$home" "$backup" 0
  [ ! -e "$home/.claude" ]
  [ ! -e "$home/.claude.json" ]
  [ -f "$backup/users/old/.claude/.credentials.json" ]
  [ -f "$backup/users/old/.claude.json" ]
}

@test "clean_home_contains_marker detects leftover uuid" {
  local home="$CS_TEST_ROOT/home/new"
  mkdir -p "$home"
  echo 'keep 11111111-2222-3333-4444-555555555555' > "$home/note.txt"
  clean_home_contains_marker "$home" "11111111-2222-3333-4444-555555555555"
  run clean_home_contains_marker "$home" "99999999-9999-9999-9999-999999999999"
  [ "$status" -ne 0 ]
}
