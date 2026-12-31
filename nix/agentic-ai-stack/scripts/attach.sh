#!/usr/bin/env bash
# nix run .#attach [-- <name>]
#
# Built through the flake's assembler: the `#include` lines below are resolved
# against scripts/libs/ at build time, so this checkout copy is not runnable on
# its own -- use `nix run .#attach`.
set -euo pipefail

#include stack-paths
#include session

print_help() {
  cat <<'EOF'
Usage: attach.sh [--help] [<name>]

Attaches to an existing nono session (`nono attach <name>`, run as the
`pi` user against the single shared nono XDG_STATE_HOME).

Positional arguments:
  <name>   The run/session name (as passed to start-agent.sh --name, or
           "pi" if that run used the default). Optional: if omitted and
           exactly one MAIN session is currently live, that one is used
           automatically; otherwise this errors, listing the live
           sessions (or lack thereof).

Flags:
  --help, -h   Show this help and exit.

Environment variables:
  PERSONAL_MONOREPO_LOCATION   Path to the monorepo checkout (required).
  PI_STACK_INSTANCE            The stack instance this app was built from
                                (its own source tree), set automatically by
                                flake.nix's app wrapper; only needed by hand
                                when running a script directly.
  PI_STACK_NONO_BIN            Absolute store path for nono, set
                                automatically by flake.nix's apps.attach
                                wrapper. Falls back to 'command -v nono'
                                (with a warning) if run directly.
  PI_STACK_NONO_STATE_ROOT     Overrides the shared nono state root (see
                                the session library's nono_state_dir).
EOF
}

NAME=""
while [ $# -gt 0 ]; do
  case "$1" in
  --help | -h)
    print_help
    exit 0
    ;;
  -*)
    echo "error: unrecognized argument: $1" >&2
    exit 1
    ;;
  *)
    if [ -n "$NAME" ]; then
      echo "error: unexpected extra argument: $1 (name already given: $NAME)" >&2
      exit 1
    fi
    NAME="$1"
    shift
    ;;
  esac
done

NONO_BIN="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
STATE_DIR="$(nono_state_dir)"

NAME="$(resolve_name_or_auto "$NAME" "$NONO_BIN" "$STATE_DIR")"

exec sudo -u pi env XDG_STATE_HOME="$STATE_DIR" "$NONO_BIN" attach "$NAME"
