#!/usr/bin/env bash
# nix run .#stop [-- <name>]
#
# Built through the flake's assembler: the `#include` lines below are resolved
# against scripts/libs/ at build time, so this checkout copy is not runnable on
# its own -- use `nix run .#stop`.
set -euo pipefail

#include stack-paths
#include session
#include share
#include session-bookkeeping

print_help() {
  cat <<'EOF'
Usage: stop.sh [--help] [<name>]

Stops an existing nono session (`nono stop <name>`, run as the `pi` user
against the single shared nono XDG_STATE_HOME). On success, releases
every live-shared path recorded for this run (its workdir and every
--add/--clone extra -- ownership of anything `pi` left behind is
normalized back to you, via an interactive `sudo` prompt, and the ACL
entries removed, unless another still-live run also shares that same
path), then -- only if no other session is live anywhere -- wipes the
shared nono state directory's contents, preserving its nono/audit
subtree. The approval helper's own lifecycle is NOT managed by this
script -- see the header comment in this file for who owns it.

Run this after a crashed/interrupted start-agent.sh launch too -- it's
the way to finish restoring ownership/ACLs on whatever was live-shared
if the launcher's own teardown (its EXIT trap, or the detached wrapper)
never got to run.

Refuses outright (stopping/releasing/deleting nothing) if a
"<name>-shell" session (`nix run .#shell -- <name>`) is still open for
this run -- exit that shell first, then re-run stop.sh.

Positional arguments:
  <name>   The run/session name (as passed to start-agent.sh --name, or
           "pi" if that run used the default). Optional: if omitted,
           this looks at both (a) live MAIN sessions and (b) leftover
           /tmp/pi-sessions/<name> bookkeeping directories with no live
           session at all (e.g. a crashed launch) -- if exactly one
           candidate exists across both, it's used automatically;
           otherwise this errors, listing every candidate found.

Flags:
  --help, -h   Show this help and exit.

Environment variables:
  PERSONAL_MONOREPO_LOCATION   Path to the monorepo checkout (required).
  PI_STACK_INSTANCE            The stack instance this app was built from
                                (its own source tree), set automatically by
                                flake.nix's app wrapper; only needed by hand
                                when running a script directly.
  PI_STACK_NONO_BIN            Absolute store path for nono, set
                                automatically by flake.nix's apps.stop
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

NAME="${1:-}"
if [ -n "${2:-}" ]; then
  echo "error: unexpected extra argument: $2 (name already given: $NAME)" >&2
  exit 1
fi

NONO_BIN="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
STATE_DIR="$(nono_state_dir)"

if [ -z "$NAME" ]; then
  CANDIDATES=()
  while IFS= read -r live_name; do
    [ -n "$live_name" ] || continue
    CANDIDATES+=("$live_name")
  done < <(nono_list_live_main_sessions "$NONO_BIN" "$STATE_DIR")

  shopt -s nullglob
  for leftover_dir in "$SESSIONS_ROOT"/*/; do
    [ -d "$leftover_dir" ] || continue
    leftover_name="$(basename "$leftover_dir")"
    already_counted=0
    for c in "${CANDIDATES[@]:-}"; do
      [ "$c" = "$leftover_name" ] && already_counted=1 && break
    done
    [ "$already_counted" = "1" ] && continue
    if ! nono_session_running "$NONO_BIN" "$STATE_DIR" "$leftover_name" &&
      ! nono_session_running "$NONO_BIN" "$STATE_DIR" "${leftover_name}-shell"; then
      CANDIDATES+=("$leftover_name")
    fi
  done
  shopt -u nullglob

  case "${#CANDIDATES[@]}" in
  0)
    echo "error: no name given and no live session or leftover $SESSIONS_ROOT/<name> directory found -- pass a name explicitly" >&2
    exit 1
    ;;
  1)
    NAME="${CANDIDATES[0]}"
    echo "==> No name given -- auto-selected '$NAME' (the only candidate)." >&2
    ;;
  *)
    echo "error: no name given and multiple candidates found (${CANDIDATES[*]}) -- pass a name explicitly" >&2
    exit 1
    ;;
  esac
else
  validate_run_name "$NAME"
fi

RUN_DIR="$SESSIONS_ROOT/$NAME"
if [ ! -d "$RUN_DIR" ]; then
  echo "==> note: no $RUN_DIR bookkeeping directory found -- nothing recorded to release for live-shared paths." >&2
  RUN_DIR=""
fi

# Refuse if this run's shell session is still open: it shares the same
# XDG_STATE_HOME, so deleting state here would pull it out from under it.
SHELL_SESSION_NAME="${NAME}-shell"
if nono_session_running "$NONO_BIN" "$STATE_DIR" "$SHELL_SESSION_NAME"; then
  echo "error: a shell session ($SHELL_SESSION_NAME) is still open for run $NAME; exit it first" >&2
  exit 1
fi

echo "==> Stopping nono session '$NAME'..." >&2
if ! sudo -u pi env XDG_STATE_HOME="$STATE_DIR" "$NONO_BIN" stop "$NAME"; then
  echo "error: 'nono stop $NAME' failed -- leaving $STATE_DIR untouched (not deleting anything)." >&2
  exit 1
fi

if [ -n "$RUN_DIR" ]; then
  while IFS= read -r shared_path; do
    [ -n "$shared_path" ] || continue
    share_release "$shared_path" --self-run "$NAME" || echo "warning: failed to release live share of $shared_path -- restoring ownership/ACLs for it may need to be finished by hand." >&2
  done < <(share_read_paths "$RUN_DIR")
fi

if nono_any_session_running "$NONO_BIN" "$STATE_DIR"; then
  echo "==> Other session(s) still live against $STATE_DIR -- not wiping it." >&2
else
  echo "==> No other live sessions -- removing $STATE_DIR contents (preserving nono/audit)..." >&2
  nono_state_wipe_preserving_audit "$STATE_DIR"
  echo "    kept: $STATE_DIR/nono/audit (if present)" >&2
fi

echo "==> Stopped '$NAME'." >&2
