#!/usr/bin/env bash
# clean_env.sh — machine identity, Claude state isolation, and code-only migration.
#
# Paths can be overridden in tests:
#   CS_ETC_MACHINE_ID, CS_DBUS_MACHINE_ID, CS_CLEAN_STATE_DIR, CS_CLEAN_BACKUP_ROOT

CS_ETC_MACHINE_ID="${CS_ETC_MACHINE_ID:-/etc/machine-id}"
CS_DBUS_MACHINE_ID="${CS_DBUS_MACHINE_ID:-/var/lib/dbus/machine-id}"
CS_CLEAN_STATE_DIR="${CS_CLEAN_STATE_DIR:-/var/lib/claude-share}"
CS_CLEAN_BACKUP_ROOT="${CS_CLEAN_BACKUP_ROOT:-/var/backups/claude-share}"
CS_CLEAN_STATE_FILE="${CS_CLEAN_STATE_FILE:-$CS_CLEAN_STATE_DIR/clean-env.env}"

# Relative names that must never be copied into a fresh account home.
CLEAN_FORBIDDEN_NAMES=(
  ".claude"
  ".claude.json"
  ".claude.json.backup"
  "history.jsonl"
  "buddies.json"
  "cc-plugin-buddy"
)

clean_valid_unix_name() {
  [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}\$?$ ]]
}

clean_valid_machine_id() {
  [[ "$1" =~ ^[0-9a-f]{32}$ ]]
}

clean_normalize_machine_id() {
  local raw="$1"
  raw="$(printf '%s' "$raw" | tr -d '[:space:]' | tr 'A-F' 'a-f')"
  printf '%s\n' "$raw"
}

clean_read_machine_id() {
  local file="${1:-$CS_ETC_MACHINE_ID}"
  [[ -f "$file" ]] || return 1
  clean_normalize_machine_id "$(cat "$file")"
}

clean_generate_machine_id() {
  local id=""
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    id="$(tr -d '-' < /proc/sys/kernel/random/uuid | tr 'A-F' 'a-f')"
  elif command -v python3 >/dev/null 2>&1; then
    id="$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
  else
    die "cannot generate a machine-id (need /proc uuid or python3)"
  fi
  id="$(clean_normalize_machine_id "$id")"
  clean_valid_machine_id "$id" || die "generated machine-id is invalid"
  printf '%s\n' "$id"
}

clean_timestamp() {
  date +%Y%m%d-%H%M%S
}

clean_ensure_dir() {
  local mode="$1" path="$2"
  install -d -m "$mode" "$path"
}

# Write a machine-id file as 32 hex chars plus a trailing newline.
clean_write_machine_id_file() {
  local file="$1" id="$2"
  local dir
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  printf '%s\n' "$id" > "$file"
  chmod 444 "$file" 2>/dev/null || true
}

clean_backup_file_if_present() {
  local src="$1" dest="$2"
  [[ -e "$src" || -L "$src" ]] || return 0
  mkdir -p "$(dirname "$dest")"
  cp -a "$src" "$dest"
}

# Reset /etc/machine-id (and dbus machine-id when it is a real file).
# Prints the new id. Old values are stored under $backup_dir.
clean_reset_machine_id() {
  local backup_dir="$1"
  local dry_run="${2:-0}"
  local old_id new_id dbus_is_link=0

  old_id="$(clean_read_machine_id "$CS_ETC_MACHINE_ID" || true)"
  if [[ -n "$old_id" ]] && ! clean_valid_machine_id "$old_id"; then
    warn "existing machine-id is not 32 hex chars; it will still be backed up"
  fi

  new_id="$(clean_generate_machine_id)"
  local guard=0
  while [[ -n "$old_id" && "$new_id" == "$old_id" && $guard -lt 5 ]]; do
    new_id="$(clean_generate_machine_id)"
    guard=$((guard + 1))
  done
  [[ "$new_id" != "$old_id" ]] || die "failed to generate a machine-id different from the current one"

  if [[ -L "$CS_DBUS_MACHINE_ID" ]]; then
    dbus_is_link=1
  fi

  if [[ "$dry_run" == "1" ]]; then
    printf '%s dry-run: would back up machine-id to %s\n' "$CS_TAG" "$backup_dir" >&2
    printf '%s dry-run: would write a new /etc/machine-id\n' "$CS_TAG" >&2
    if [[ $dbus_is_link -eq 1 ]]; then
      printf '%s dry-run: %s is a symlink; leaving it in place\n' "$CS_TAG" "$CS_DBUS_MACHINE_ID" >&2
    elif [[ -e "$CS_DBUS_MACHINE_ID" ]]; then
      printf '%s dry-run: would update %s\n' "$CS_TAG" "$CS_DBUS_MACHINE_ID" >&2
    fi
    printf '%s\n' "$new_id"
    return 0
  fi

  clean_ensure_dir 700 "$backup_dir"
  clean_backup_file_if_present "$CS_ETC_MACHINE_ID" "$backup_dir/machine-id"
  if [[ $dbus_is_link -eq 0 ]]; then
    clean_backup_file_if_present "$CS_DBUS_MACHINE_ID" "$backup_dir/dbus-machine-id"
  fi

  clean_write_machine_id_file "$CS_ETC_MACHINE_ID" "$new_id"
  if [[ $dbus_is_link -eq 1 ]]; then
    :
  elif [[ -e "$CS_DBUS_MACHINE_ID" || -d "$(dirname "$CS_DBUS_MACHINE_ID")" ]]; then
    clean_write_machine_id_file "$CS_DBUS_MACHINE_ID" "$new_id"
  fi

  local written
  written="$(clean_read_machine_id "$CS_ETC_MACHINE_ID")"
  [[ "$written" == "$new_id" ]] || die "machine-id write verification failed"
  printf '%s\n' "$new_id"
}

# Collect account UUIDs and other identity strings from a user's Claude state.
# Prints one token per line. Never prints credential secrets.
clean_collect_account_markers() {
  local home="$1"
  python3 - "$home" <<'PY'
import json, os, re, sys

home = sys.argv[1]
uuid_re = re.compile(
    r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
)
keys = {
    "accountUuid", "accountUUID", "account_uuid", "userID", "userId",
    "organizationUuid", "orgUuid",
}
found = set()

def walk_json(obj):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k in keys and isinstance(v, str) and v:
                found.add(v)
            walk_json(v)
    elif isinstance(obj, list):
        for item in obj:
            walk_json(item)
    elif isinstance(obj, str):
        for m in uuid_re.findall(obj):
            found.add(m)

def consider_file(path):
    try:
        if os.path.getsize(path) > 8 * 1024 * 1024:
            return
    except OSError:
        return
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as fh:
            text = fh.read()
    except OSError:
        return
    if path.endswith(".json"):
        try:
            walk_json(json.loads(text))
        except Exception:
            pass
    for m in uuid_re.findall(text):
        found.add(m)

candidates = [
    os.path.join(home, ".claude.json"),
    os.path.join(home, ".claude.json.backup"),
]
claude_dir = os.path.join(home, ".claude")
if os.path.isdir(claude_dir):
    for root, dirs, files in os.walk(claude_dir):
        dirs[:] = [d for d in dirs if d not in (".git", "node_modules")]
        for name in files:
            if name.endswith((".json", ".jsonl", ".txt", ".log")) or name in (
                "buddies.json", "history.jsonl"
            ):
                candidates.append(os.path.join(root, name))

for path in candidates:
    if os.path.isfile(path):
        consider_file(path)

for item in sorted(found):
    print(item)
PY
}

clean_home_contains_marker() {
  local home="$1" marker="$2"
  [[ -n "$marker" && -d "$home" ]] || return 1
  grep -R -F -l --exclude-dir=.git --exclude-dir=node_modules -- "$marker" "$home" >/dev/null 2>&1
}

# True if a path is Claude account/runtime state rather than source code.
clean_is_forbidden_relpath() {
  local rel="$1"
  local base name
  base="$(basename "$rel")"
  for name in "${CLEAN_FORBIDDEN_NAMES[@]}"; do
    [[ "$base" == "$name" ]] && return 0
  done
  case "/$rel/" in
    */.claude/*|*/cc-plugin-buddy/*|*/.claude-share/*) return 0 ;;
  esac
  return 1
}

# Discover git repositories under $root. Prints absolute repo roots, one per line.
# Nested repos are skipped so a parent copy does not duplicate children twice
# when the parent itself is a repo; nested repos whose parent is not a repo
# are still listed.
clean_discover_git_repos() {
  local root="$1"
  [[ -d "$root" ]] || return 0
  local gitdir repo parent
  local -a repos=()
  while IFS= read -r gitdir; do
    [[ -n "$gitdir" ]] || continue
    repo="$(dirname "$gitdir")"
    repos+=("$repo")
  done < <(
    find "$root" \
      \( -name node_modules -o -name .cache -o -name .npm -o -name .claude -o -name .claude-share \) -prune \
      -o -name .git \( -type d -o -type f \) -print 2>/dev/null | sort
  )

  local r skip
  for r in "${repos[@]}"; do
    skip=0
    parent="$(dirname "$r")"
    while [[ "$parent" == "$root"/* || "$parent" == "$root" ]]; do
      if [[ -e "$parent/.git" ]]; then
        skip=1
        break
      fi
      [[ "$parent" == "$root" ]] && break
      parent="$(dirname "$parent")"
    done
    [[ $skip -eq 1 ]] && continue
    printf '%s\n' "$r"
  done
}

clean_rsync_excludes() {
  printf '%s\n' \
    --exclude '.claude/' \
    --exclude '.claude.json' \
    --exclude '.claude.json.backup' \
    --exclude 'history.jsonl' \
    --exclude 'buddies.json' \
    --exclude 'cc-plugin-buddy/' \
    --exclude '.claude-share/'
}

# Copy a git repo, excluding Claude account/plugin state.
clean_copy_repo() {
  local src="$1" dest="$2"
  [[ -d "$src" ]] || die "repo source missing: $src"
  mkdir -p "$dest"
  if command -v rsync >/dev/null 2>&1; then
    # shellcheck disable=SC2046
    rsync -a $(clean_rsync_excludes) "$src"/ "$dest"/
  else
    tar -C "$src" \
      --exclude '.claude' \
      --exclude '.claude.json' \
      --exclude '.claude.json.backup' \
      --exclude 'history.jsonl' \
      --exclude 'buddies.json' \
      --exclude 'cc-plugin-buddy' \
      --exclude '.claude-share' \
      -cf - . | tar -C "$dest" -xf -
  fi
}

# After a copy, fail if forbidden Claude state leaked into dest.
clean_assert_repo_clean() {
  local dest="$1"
  local hit
  hit="$(
    find "$dest" \
      \( -name .git -o -name node_modules \) -prune -o \
      \( -name '.claude' -o -name '.claude.json' -o -name 'history.jsonl' \
         -o -name 'buddies.json' -o -name 'cc-plugin-buddy' \) -print 2>/dev/null \
      | head -n 1
  )"
  if [[ -n "$hit" ]]; then
    die "migrated tree still contains Claude state: $hit"
  fi
}

# Move a user's Claude credentials/state into backup_dir/users/<user>/.
# Missing paths are ignored. The live home is left without those files.
clean_backup_and_clear_user_state() {
  local user="$1" home="$2" backup_dir="$3" dry_run="${4:-0}"
  local dest="$backup_dir/users/$user"
  local rel
  local -a items=(
    ".claude"
    ".claude.json"
    ".claude.json.backup"
  )

  if [[ "$dry_run" == "1" ]]; then
    for rel in "${items[@]}"; do
      if [[ -e "$home/$rel" || -L "$home/$rel" ]]; then
        log "dry-run: would backup and clear $home/$rel"
      fi
    done
    return 0
  fi

  mkdir -p "$dest"
  chmod 700 "$backup_dir" "$dest" 2>/dev/null || true
  for rel in "${items[@]}"; do
    if [[ -e "$home/$rel" || -L "$home/$rel" ]]; then
      mkdir -p "$(dirname "$dest/$rel")"
      mv "$home/$rel" "$dest/$rel"
      ok "Backed up and cleared $home/$rel"
    fi
  done
}

clean_copy_ssh_access() {
  local from_home="$1" to_home="$2" to_user="$3" dry_run="${4:-0}"
  local src="$from_home/.ssh/authorized_keys"
  if [[ ! -f "$src" ]]; then
    warn "no authorized_keys on source home; SSH access for the new user is unchanged"
    return 0
  fi
  if [[ "$dry_run" == "1" ]]; then
    log "dry-run: would copy authorized_keys to $to_home/.ssh/"
    return 0
  fi
  priv_install_dir 700 "$to_user" "$to_user" "$to_home/.ssh"
  cp -a "$src" "$to_home/.ssh/authorized_keys"
  priv_chown "$to_user:$to_user" "$to_home/.ssh/authorized_keys"
  chmod 600 "$to_home/.ssh/authorized_keys"
  ok "Copied SSH authorized_keys to $to_user"
}

clean_git_config_get() {
  local user="$1" key="$2"
  if [[ $EUID -eq 0 ]] && getent passwd "$user" >/dev/null 2>&1; then
    su - "$user" -c "git config --global --get $(printf '%q' "$key")" 2>/dev/null || true
  else
    git config --global --get "$key" 2>/dev/null || true
  fi
}

clean_git_config_set() {
  local user="$1" key="$2" value="$3"
  if [[ $EUID -eq 0 ]] && getent passwd "$user" >/dev/null 2>&1; then
    su - "$user" -c "git config --global $(printf '%q' "$key") $(printf '%q' "$value")"
  else
    git config --global "$key" "$value"
  fi
}

clean_copy_git_identity() {
  local from_user="$1" to_user="$2" dry_run="${3:-0}"
  local name email
  name="$(clean_git_config_get "$from_user" user.name)"
  email="$(clean_git_config_get "$from_user" user.email)"
  if [[ "$dry_run" == "1" ]]; then
    log "dry-run: would copy git identity (name/email only) to $to_user"
    return 0
  fi
  if [[ -n "$name" ]]; then
    clean_git_config_set "$to_user" user.name "$name" || true
  fi
  if [[ -n "$email" ]]; then
    clean_git_config_set "$to_user" user.email "$email" || true
  fi
  if [[ -n "$name" || -n "$email" ]]; then
    ok "Copied git identity (name/email only) to $to_user"
  else
    warn "no git user.name/user.email found to copy"
  fi
}

# chown a migrated path and any intermediate directories under the new home.
clean_chown_under_home() {
  local home="$1" user="$2" path="$3"
  chown -R "$user:$user" "$path" 2>/dev/null || true
  local parent
  parent="$(dirname "$path")"
  while [[ "$parent" == "$home"/* ]]; do
    chown "$user:$user" "$parent" 2>/dev/null || true
    parent="$(dirname "$parent")"
  done
}

clean_prepare_fresh_claude_home() {
  local user="$1" home="$2" dry_run="${3:-0}"
  if [[ "$dry_run" == "1" ]]; then
    log "dry-run: would create empty $home/.claude for $user"
    return 0
  fi
  priv_install_dir 700 "$user" "$user" "$home/.claude"
  # Leave credentials absent so `claude auth status` reports logged out.
  rm -f "$home/.claude/.credentials.json" "$home/.claude.json"
  ok "Prepared fresh ~/.claude for $user"
}

clean_save_state() {
  local dir
  dir="$(dirname "$CS_CLEAN_STATE_FILE")"
  mkdir -p "$dir"
  chmod 755 "$dir" 2>/dev/null || true
  cat > "$CS_CLEAN_STATE_FILE"
  chmod 644 "$CS_CLEAN_STATE_FILE"
}

clean_load_state() {
  [[ -f "$CS_CLEAN_STATE_FILE" ]] || return 1
  # shellcheck disable=SC1090
  source "$CS_CLEAN_STATE_FILE"
}

clean_claude_logged_out() {
  local user="$1"
  if ! command -v claude >/dev/null 2>&1; then
    return 0
  fi
  local out=""
  if [[ $EUID -eq 0 ]] && getent passwd "$user" >/dev/null 2>&1; then
    out="$(su - "$user" -c 'claude auth status' 2>&1 || true)"
  else
    out="$(claude auth status 2>&1 || true)"
  fi
  printf '%s\n' "$out" | grep -qiE 'not logged|logged out|unauthenticated|no credentials|please.*login|/login'
}
