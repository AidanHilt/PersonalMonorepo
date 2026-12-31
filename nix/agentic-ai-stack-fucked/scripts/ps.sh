#!/usr/bin/env bash
# nix run .#ps
#
# Built through the flake's assembler: the `#include` lines below are resolved
# against scripts/libs/ at build time, so this checkout copy is not runnable on
# its own -- use `nix run .#ps`.
set -euo pipefail

#include stack-paths
#include session

print_help() {
  cat <<'EOF'
Usage: ps.sh [--help]

Lists every live nono session (run as the `pi` user against the single
shared nono XDG_STATE_HOME -- see IMPLEMENTERS.md's "Single nono state
dir" section).

Flags:
  --help, -h   Show this help and exit.

Environment variables:
  PERSONAL_MONOREPO_LOCATION   Path to the monorepo checkout (required).
  PI_STACK_INSTANCE            The stack instance this app was built from
                                (its own source tree), set automatically by
                                flake.nix's app wrapper; only needed by hand
                                when running a script directly.
  PI_STACK_NONO_BIN            Absolute store path for nono, set
                                automatically by flake.nix's apps.ps
                                wrapper. Falls back to 'command -v nono'
                                (with a warning) if run directly.
  PI_STACK_NONO_STATE_ROOT     Overrides the shared nono state root (see
                                the session library's nono_state_dir).
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  print_help
  exit 0
fi

NONO_BIN="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
STATE_DIR="$(nono_state_dir)"

if [ ! -d "$STATE_DIR" ]; then
  echo "No active nono sessions found (state dir $STATE_DIR does not exist yet)." >&2
  exit 0
fi

exec sudo -u pi env XDG_STATE_HOME="$STATE_DIR" "$NONO_BIN" ps
