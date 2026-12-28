#!/usr/bin/env bash
# commands/vm.sh — clean VM provisioning, in-place reset, proxy, and verify.

cmd_vm_usage() {
  cat <<'EOF'
Usage: claude-share vm <subcommand> [options]

Subcommands:
  bootstrap    Prepare a brand-new clean VM (fresh user, optional proxy, code-only migrate).
  reset        In-place clean reset of an existing VM for safe account rotation.
  verify       Check machine-id, leftover account markers, login state, repos, and proxy.
  proxy        Set up, inspect, or stop the loopback residential proxy.

Run 'claude-share vm <subcommand> --help' for flags.
EOF
}

cmd_vm() {
  local subcmd="${1:-}"
  [[ $# -gt 0 ]] && shift

  case "$subcmd" in
    bootstrap)
      # shellcheck source=../commands/vm_bootstrap.sh
      source "$CMD_DIR/vm_bootstrap.sh"
      cmd_vm_bootstrap "$@"
      ;;
    reset)
      # shellcheck source=../commands/vm_reset.sh
      source "$CMD_DIR/vm_reset.sh"
      cmd_vm_reset "$@"
      ;;
    verify)
      # shellcheck source=../commands/vm_verify.sh
      source "$CMD_DIR/vm_verify.sh"
      cmd_vm_verify "$@"
      ;;
    proxy)
      # shellcheck source=../commands/vm_proxy.sh
      source "$CMD_DIR/vm_proxy.sh"
      cmd_vm_proxy "$@"
      ;;
    help|--help|-h|"")
      cmd_vm_usage
      ;;
    *)
      die "unknown vm subcommand: $subcmd"
      ;;
  esac
}
