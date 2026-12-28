# Clean environment and account rotation

English | this document. Simplified Chinese: [clean-environment.zh-CN.md](clean-environment.zh-CN.md).

When a Claude Code account on a VM is retired, deleting
`~/.claude/.credentials.json` is not enough. Leftover identity usually remains
in three places:

1. **OS identity.** `/etc/machine-id` (and `/var/lib/dbus/machine-id` when it
   is a real file) stays the same and can show up in later session records.
2. **Account state.** Old `accountUuid` values remain in `~/.claude.json`,
   plugin files such as `~/.claude/cc-plugin-buddy/buddies.json`, plus
   `history.jsonl`, `projects/`, `plugins/`, and hooks.
3. **Network identity.** Browser OAuth on a residential IP plus Claude Code
   traffic from a datacenter IP (`hosting: true`) is an immediate dual-IP
   mismatch.

`claude-share vm ...` implements two workflows for this.

## Recommended: brand-new clean VM

Create a fresh cloud VM from a clean image, then bootstrap it:

```bash
sudo claude-share vm bootstrap --user claude --yes
```

Optional extras:

```bash
# Copy SSH authorized_keys + git name/email from an existing user,
# migrate git repos from a directory, and start a loopback proxy.
umask 077
printf '%s\n' 'socks5://USER:PASS@resi.example:1080' > /root/proxy.url
chmod 600 /root/proxy.url

sudo claude-share vm bootstrap \
  --user claude \
  --from-user ubuntu \
  --migrate-from /mnt/old-home \
  --upstream-file /root/proxy.url \
  --yes
```

A fresh image already has a unique machine-id. Pass `--reset-machine-id`
only if you reused a disk image that still carries an old id.

Then SSH in as the new user and run `claude /login`. Complete OAuth in a
browser that exits through the **same** residential IP the VM will use.

## In-place clean reset

If you must reuse the existing VM:

```bash
sudo claude-share vm reset \
  --from-user ubuntu \
  --new-user claude2 \
  --yes
```

This will:

1. Back up the old user's `~/.claude` and `~/.claude.json` under
   `/var/backups/claude-share/reset-<timestamp>/`, then clear them from the
   live home.
2. Back up and reset `/etc/machine-id` (and dbus machine-id when it is not a
   symlink).
3. Create a new Linux user with a locked password, copied
   `authorized_keys`, git name/email only, and an empty `~/.claude`.
4. Copy **git repositories only**. The copy excludes `.claude/`,
   `.claude.json`, `history.jsonl`, `cc-plugin-buddy/`, `buddies.json`, and
   `.claude-share/`.
5. Optionally start a loopback proxy (`--upstream-file`).
6. Run `claude-share vm verify`.

Useful flags: `--dry-run`, `--keep-machine-id`, `--code-root`, `--repo`,
`--skip-clear-old`, `--skip-verify`.

A reboot after machine-id reset is recommended so dbus/journal pick up the
new value.

## Loopback residential proxy

Upstream credentials must live in a `0600` file, never on the command line:

```bash
umask 077
printf '%s\n' 'http://USER:PASS@resi.example:8080' > /root/proxy.url
chmod 600 /root/proxy.url

sudo claude-share vm proxy setup --user claude2 --upstream-file /root/proxy.url --yes
sudo claude-share vm proxy status --user claude2
sudo claude-share vm proxy check --user claude2
```

The helper listens on `127.0.0.1:17890` by default and writes only loopback
URLs into the user's shell rc files:

```bash
export HTTP_PROXY=http://127.0.0.1:17890
export HTTPS_PROXY=http://127.0.0.1:17890
export ALL_PROXY=http://127.0.0.1:17890
export NO_PROXY=localhost,127.0.0.1,::1
```

Passwords are not stored in shell env, bash history, or command output.
`vm proxy status` prints a redacted upstream URL.

## Verify

```bash
sudo claude-share vm verify --user claude2
```

Checks:

- current `/etc/machine-id` is present and, when known, different from the old id
- old machine-id and recorded account UUIDs do not appear under the new home
- new home has no leftover credentials file
- `claude auth status` looks logged out (if `claude` is installed)
- migrated repos still contain `.git`
- if the proxy is running, egress IP is reachable through the loopback listener

## Safety notes

- Destructive steps require `--yes` or an interactive confirmation.
- `--dry-run` prints the plan and makes no changes.
- Backups are root-owned and mode `0700`.
- The new user's password is locked; login is via the copied SSH key.
- This tooling isolates **your** VM identity and Claude state. It does not
  copy tokens, plugin caches, or old session transcripts into the new home.
