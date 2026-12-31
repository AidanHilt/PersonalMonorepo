#!/usr/bin/env bash
# nix run .#shell [-- <name>]
#
# Built through the flake's assembler: the `#include` lines below are resolved
# against scripts/libs/ at build time, so this checkout copy is not runnable on
# its own -- use `nix run .#shell`.
set -euo pipefail

#include stack-paths
#include personas
#include agent-dirs
#include session
#include share
#include session-bookkeeping
#include git-env
#include helm-repos
#include pi-writes

print_help() {
  cat <<'EOF'
Usage: shell.sh [--help] [--dry-run] [<name>]

Opens a separate, interactive bash shell inside a nono sandbox for the
run (nono session "<name>-shell", sharing the single, shared nono
XDG_STATE_HOME with every other session -- see IMPLEMENTERS.md's "Single
nono state dir" section). Uses a per-invocation COPY of that run's own
profile.json ($SESSIONS_ROOT/<name>/shell-profile.json, regenerated on
every call -- only its webhook approval URL is rewritten; the run's own
profile.json is never modified). That profile extends the shared nono base
(personas/shared/common.base.json) BY NAME, so this shell installs a copy beside it
as pi-sandbox-common.json when the run has none: nono resolves an `extends`
entry relative to the extending profile's own directory. Starts its own
approval helper (as you,
the invoking user, --ui auto), independent of whether the run's own pi
session/helper is still alive.

The shell FOLLOWS the persona the run was launched with (recorded in
$SESSIONS_ROOT/<name>/profile-flag): it points PI_CODING_AGENT_DIR at
that persona's own agent dir (/var/lib/pi/.pi/agent-<persona> --
/var/lib/pi/.pi/agent-work for work, agent-dm for dm), and makes the same
preparations start-agent.sh makes from that persona's own runtime settings
(personas/<persona>/runtime.json, minimal defaults when absent): the Go
cache/module directories, the mediated-nix scratch HOME, whether a missing
git author identity warns or aborts, and shared vs local auth. A run with
no recorded flag is treated as a work run.

Re-shares (not re-copies) the run's own recorded workdir and every
--add/--clone extra with `pi` for the lifetime of this shell session
(idempotent alongside the run's own main session), and releases them
again on exit -- except a path still shared by the run's own MAIN
session, which is left alone (closing this shell never pulls access out
from under a still-running agent session). See IMPLEMENTERS.md's "Live
file sharing" section for the full model.

Only one shell session per run is allowed at a time: if "<name>-shell" is
already running, this refuses to start a second one. `nix run .#stop --
<name>` also refuses to stop the run (or delete its state) while a shell
session is open -- exit the shell first.

Positional arguments:
  <name>   The run/session name (as passed to start-agent.sh --name, or
           "pi" if that run used the default). The run must already
           exist with a profile.json -- start it with `nix run
           .#start-agent` first. Optional: if omitted and exactly one
           MAIN session is currently live, that one is used
           automatically. NOT available under --dry-run (auto-select
           needs a `sudo -u pi nono ps` call, which --dry-run must never
           make) -- pass <name> explicitly for a --dry-run.

Flags:
  --dry-run    Print the resolved command and exit. No directories are
               created, no approval helper is started, no sudo/nono
               commands run -- this also means the "already running"
               check and the profile.json existence check below are both
               SKIPPED in --dry-run mode (both require a sudo call), and
               <name> must be given explicitly (see above).
  --help, -h   Show this help and exit.

Approvals over SSH / headless hosts:
  Same `--ui auto` requirements as start-agent.sh: on Linux, a
  desktop dialog is only used when DISPLAY/WAYLAND_DISPLAY is set AND you
  are not in an SSH session; otherwise the helper only uses tmux, and
  only if $TMUX is already set. If neither is available, the helper
  refuses to start at all -- start tmux first (e.g. `tmux new -s pi`),
  then run this command from inside that tmux session.

The approval helper's diagnostics (its stderr) go to a per-invocation log
file (mode 0600, invoking-user-owned; the path is printed at startup and
named in every startup-failure message). Its STDOUT carries the startup
JSON, bearer token included, so it is discarded outright and never logged.

Environment variables:
  PERSONAL_MONOREPO_LOCATION   Path to the monorepo checkout (required).
  PI_STACK_INSTANCE            The stack instance this app was built from
                                (its own source tree), set automatically by
                                flake.nix's app wrapper; only needed by hand
                                when running a script directly.
  PI_STACK_NONO_BIN, PI_STACK_JQ_BIN, PI_STACK_APPROVAL_HELPER_BIN,
  PI_STACK_BASH_BIN
                                Absolute store paths, set automatically by
                                flake.nix's apps.shell wrapper. Only
                                needed manually if running this script
                                directly instead of via 'nix run .#shell'.
                                PI_STACK_BASH_BIN may be silently
                                overridden at runtime -- see "bash path
                                fallback" below.
  PI_STACK_CA_BUNDLE            Explicit override for the host CA bundle
                                granted (read-only, parent directory) into
                                the shell session and exported as
                                SSL_CERT_FILE/NIX_SSL_CERT_FILE/
                                NODE_EXTRA_CA_CERTS -- see
                                the session library's resolve_ca_bundle for
                                the full resolution order.
  PI_STACK_EXTRA_PATH            bin/ PATH for flake.nix's ad-hoc
                                `extraPackages` list (currently just
                                coreutils), set automatically by
                                flake.nix's apps.shell wrapper. Prepended
                                onto the sandboxed shell's PATH -- no
                                read-grant change here (this shell reuses
                                the run's own existing profile.json
                                unmodified). Tolerated unset.

bash path fallback:
  flake.nix's apps.shell resolves PI_STACK_BASH_BIN from this flake's own
  nixpkgs (via pkgs.bashInteractive), which may NOT be covered by the
  run's own profile.json filesystem.read grants (those were computed by
  gen-profile.sh against a DIFFERENT nixpkgs closure -- the one
  start-agent.sh resolved pi/nono from). If the resolved bash path isn't
  a prefix match of any entry in the run's profile.json
  filesystem.read list, this script falls back to
  /run/current-system/sw/bin/bash (covered by every profile's implicit
  system-closure grant -- see gen-profile.sh) and prints a note to
  stderr.
EOF
}

DRY_RUN=0
NAME=""
while [ $# -gt 0 ]; do
  case "$1" in
  --help | -h)
    print_help
    exit 0
    ;;
  --dry-run)
    DRY_RUN=1
    shift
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

if [ -z "$NAME" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "error: --dry-run requires an explicit <name> -- auto-select needs a 'sudo -u pi nono ps' call, which --dry-run must never make (run shell.sh --help for details)" >&2
    exit 1
  fi
  NAME="$(resolve_name_or_auto "" "$NONO_BIN" "$STATE_DIR")"
else
  validate_run_name "$NAME"
fi

RUN_DIR="$(require_run_dir "$NAME")"
SESSION_NAME="${NAME}-shell"
RUN_PROFILE="$RUN_DIR/profile.json"
SHELL_PROFILE="$RUN_DIR/shell-profile.json"
# The shared nono base both persona profiles extend BY NAME (same constant as
# start-agent.sh, from the personas library -- `profile-inheritance` check):
# nono resolves an `extends` entry relative to the extending profile's own
# directory, so the run profile's copy has to sit beside this shell's own copy
# too.
COMMON_PROFILE_DST="$RUN_DIR/$COMMON_PROFILE_NAME.json"
WORKDIR=""
SHARED_PATHS=()

JQ_BIN="$(resolve_stack_bin PI_STACK_JQ_BIN jq)"
# Exported for the session library's start_approval_helper, which this shell's
# helper launch goes through.
APPROVAL_HELPER_BIN="$(resolve_stack_bin PI_STACK_APPROVAL_HELPER_BIN approval-helper)"
export APPROVAL_HELPER_BIN
BASH_BIN="$(resolve_stack_bin PI_STACK_BASH_BIN bash)"

EXTRA_PATH="${PI_STACK_EXTRA_PATH:-}"

CA_MODE=""
[ "$DRY_RUN" = "1" ] && CA_MODE="dry-run"
CA_BUNDLE="$(resolve_ca_bundle "$CA_MODE")"
CA_BUNDLE_DIR="$(dirname "$CA_BUNDLE")"

if [ "$DRY_RUN" = "1" ]; then
  echo "==> --dry-run: no directories created, no helper started, no sudo/nono/setfacl/chmod commands run (including the 'already running' and profile.json existence checks below, and the workdir/shared-paths lookups, which also require sudo -u pi)." >&2
  echo "Resolved (illustrative -- the real webhook URL is only known once this actually runs, and the bash path fallback below is not evaluated in --dry-run):" >&2
  echo "  nono:          $NONO_BIN" >&2
  echo "  bash:          $BASH_BIN" >&2
  echo "  run dir:       $RUN_DIR" >&2
  echo "  profile:       <recorded in $RUN_DIR/profile-flag -- 'work' if absent>" >&2
  echo "  agent dir:     <resolved from $RUN_DIR/profile-flag: /var/lib/pi/.pi/agent-<persona>, i.e. agent-work for work>" >&2
  echo "  runtime settings: <that persona's personas/<persona>/runtime.json -- gitIdentity/go/mediatedNix/auth; minimal defaults when absent>" >&2
  echo "  state dir:     $STATE_DIR" >&2
  echo "  nono process HOME:  $HOME (inherited untouched -- nono's own environment is never rewritten)" >&2
  echo "  payload HOME:   $PI_USER_HOME (the 'pi' user's own home; assigned to the bash command nono launches, never to nono itself. The invoking user's HOME=$HOME stays host-side only.)" >&2
  echo "  session name:  $SESSION_NAME" >&2
  echo "  run profile:   $RUN_PROFILE (must already exist -- start the run with 'nix run .#start-agent' first)" >&2
  echo "  shell profile: $SHELL_PROFILE (a copy of the run profile with only its webhook URL rewritten)" >&2
  echo "  shared base:   $COMMON_PROFILE (installed as $COMMON_PROFILE_DST if the run has none -- the run profile extends it by name)" >&2
  echo "  workdir:       <recorded in $RUN_DIR/workdir-path by start-agent.sh -- re-shared (not re-copied) with 'pi' on start, released on exit>" >&2
  echo "  shared paths:  <recorded in $RUN_DIR/shared-paths -- all re-shared with 'pi' on start, released on exit>" >&2
  echo "  CA bundle:     $CA_BUNDLE (parent dir $CA_BUNDLE_DIR read-granted; see PI_STACK_CA_BUNDLE below)" >&2
  echo "  helper log:    ${TMPDIR:-/tmp}/pi-sandbox-helper-$SESSION_NAME.XXXXXX (created by mktemp, mode 0600 -- this shell's approval helper diagnostics; its stdout, which carries the bearer token, is discarded and never logged)" >&2
  echo "  helm (HELM_*): $HELM_CONFIG_HOME / $HELM_CACHE_HOME / $HELM_DATA_HOME (from the run profile's environment.set_vars), plus $HELM_REPOSITORY_CONFIG seeded from $HELM_CHARTS_DIR's Chart.lock files if absent" >&2
  echo "  extra PATH prefix: ${EXTRA_PATH:-<none>}" >&2
  echo >&2
  echo "Resolved command (would run as the 'pi' user):" >&2
  echo "  sudo -u pi --preserve-env=PI_CODING_AGENT_DIR,XDG_STATE_HOME,SSL_CERT_FILE,NIX_SSL_CERT_FILE,NODE_EXTRA_CA_CERTS,<git config vars> -- \\" >&2
  echo "    (<git config vars> = safe.directory for every shared path, plus the run's repository author identity user.name/user.email -- both resolved from the recorded workdir once it is read, i.e. not in --dry-run)" >&2
  echo "    sh -c \"cd \\\"\$1\\\"; shift; export PATH=\\\"${EXTRA_PATH:+$EXTRA_PATH:}\$PATH\\\"; exec \\\"\$@\\\"\" sh <recorded workdir> \\" >&2
  echo "    $NONO_BIN run --profile $SHELL_PROFILE --allow-cwd --name $SESSION_NAME -- \\" >&2
  echo "      sh -c \"export HOME=\\\"$PI_USER_HOME\\\"; exec \\\"\$@\\\"\" sh $BASH_BIN -i" >&2
  exit 0
fi

# Follow the run's own recorded profile. Read after the --dry-run exit,
# since profile_flag_read is a `sudo -u pi cat`. The persona is gated exactly
# as a launch gates it (discovery plus usable runtime settings), and the
# settings decide what this shell prepares -- never a nono permission.
PROFILE_FLAG="$(profile_flag_read "$RUN_DIR")"
persona_require_launchable "$PROFILE_FLAG"
AGENT_DIR="$(agent_dir_for "$PROFILE_FLAG")"
GIT_IDENTITY_MODE=""
persona_git_identity_required "$PROFILE_FLAG" || GIT_IDENTITY_MODE="--optional"

if persona_mediated_nix_enabled "$PROFILE_FLAG"; then
  sudo -u pi mkdir -p "$NIX_COMMAND_HOME"
fi

# helm's config/cache/data dirs and the seeded repositories.yaml, repeated
# here so a /tmp sweep can't leave this shell's helm without a config. No
# per-persona skip: every persona's profile carries the HELM_* set_vars (they
# live in the shared base).
helm_seed_repositories "$HELM_CHARTS_DIR"

if ! sudo -u pi test -f "$RUN_PROFILE"; then
  echo "error: run '$NAME' has no profile.json -- start it with start-agent first" >&2
  exit 1
fi

if nono_session_running "$NONO_BIN" "$STATE_DIR" "$SESSION_NAME"; then
  echo "error: a shell session ('$SESSION_NAME') is already running for run '$NAME' -- only one shell per run is allowed. Exit it before starting another (there is no 'nono attach' target for a plain shell session)." >&2
  exit 1
fi

# Re-share this run's recorded workdir/--add/--clone paths for the shell's
# lifetime; share_grant is idempotent alongside the run's own main session.
WORKDIR="$(share_read_workdir_path "$RUN_DIR")"
if [ -z "$WORKDIR" ]; then
  echo "error: run '$NAME' has no recorded workdir (missing $RUN_DIR/workdir-path) -- start it with start-agent first" >&2
  exit 1
fi
while IFS= read -r shared_path; do
  [ -n "$shared_path" ] || continue
  SHARED_PATHS+=("$shared_path")
done < <(share_read_paths "$RUN_DIR")
if [ "${#SHARED_PATHS[@]}" -eq 0 ]; then
  SHARED_PATHS=("$WORKDIR")
fi

for shared_path in "${SHARED_PATHS[@]}"; do
  share_path_check "$shared_path" >/dev/null
done
git_safe_dir_env "${SHARED_PATHS[@]}"
# shellcheck disable=SC2086 # intentionally unquoted: empty means "no flag"
git_author_identity_env "$WORKDIR" $GIT_IDENTITY_MODE
PRESERVE_LIST="PI_CODING_AGENT_DIR,XDG_STATE_HOME,SSL_CERT_FILE,NIX_SSL_CERT_FILE,NODE_EXTRA_CA_CERTS"
for git_safe_dir_var in "${GIT_SAFE_DIR_ENV_VARS[@]:-}"; do
  [ -n "$git_safe_dir_var" ] || continue
  PRESERVE_LIST="$PRESERVE_LIST,$git_safe_dir_var"
done
GRANTED_PATHS=()
for shared_path in "${SHARED_PATHS[@]}"; do
  if ! share_grant "$shared_path"; then
    echo "error: failed to live-share $shared_path with 'pi' -- rolling back ${#GRANTED_PATHS[@]} already-granted path(s)." >&2
    for granted_path in "${GRANTED_PATHS[@]:-}"; do
      [ -n "$granted_path" ] || continue
      share_release "$granted_path" --self-run "$NAME" --treat-self-main-live || true
    done
    exit 1
  fi
  GRANTED_PATHS+=("$shared_path")
done

# This shell gets its own approval helper, started like start-agent.sh's
# foreground mode, so --ui auto's tmux fallback can reach your terminal. Its
# diagnostics go to a per-launch log file rather than the terminal the sandboxed
# bash owns, and its stdout (the startup JSON, bearer token included) is
# discarded outright -- see the session library's start_approval_helper.
INFO_FILE="$(mktemp -u)"
HELPER_LOG="$(helper_log_path "$SESSION_NAME")"
HELPER_PID=""
# shellcheck disable=SC2329
stop_helper() {
  if [ -n "$HELPER_PID" ] && kill -0 "$HELPER_PID" 2>/dev/null; then
    kill "$HELPER_PID" 2>/dev/null || true
  fi
  rm -f "$INFO_FILE"
  local shared_path
  for shared_path in "${SHARED_PATHS[@]:-}"; do
    [ -n "$shared_path" ] || continue
    share_release "$shared_path" --self-run "$NAME" --treat-self-main-live || echo "warning: failed to release live share of $shared_path -- run 'nix run .#stop -- $NAME' to finish restoring ownership/ACLs." >&2
  done
}
trap stop_helper EXIT

echo "==> Approval helper diagnostics: $HELPER_LOG (mode 0600; its stdout -- the startup JSON, bearer token included -- is discarded, never logged)." >&2
start_approval_helper "$INFO_FILE" "$HELPER_LOG"
for _ in $(seq 1 50); do
  [ -s "$INFO_FILE" ] && break
  # The helper exits non-zero when `--ui auto` finds no usable prompter,
  # most commonly over SSH with no tmux. Detect that exit instead of
  # waiting out the poll loop.
  if ! kill -0 "$HELPER_PID" 2>/dev/null; then
    echo "error: approval helper (pid $HELPER_PID) exited before writing its startup info file -- see $HELPER_LOG for its diagnostics. Over SSH/headless, it requires tmux: start tmux first (e.g. 'tmux new -s pi'), then run this command from inside that tmux session (so \$TMUX is set)." >&2
    exit 1
  fi
  sleep 0.1
done
if [ ! -s "$INFO_FILE" ]; then
  echo "error: approval helper never wrote its startup info file -- check $HELPER_LOG." >&2
  exit 1
fi
WEBHOOK_URL="$("$JQ_BIN" -r .url "$INFO_FILE")"

# write_as_pi (the pi-writes library) pipes $2's contents into a pi-owned
# file at $1.

# The run profile's shared base has to sit beside it (and beside this shell's
# copy). Written only when absent: a run that carries one was launched against
# that exact copy, so re-writing it from whatever checkout this shell runs from
# is a fallback for a cleaned-up /tmp directory, not a refresh.
if ! sudo -u pi test -f "$COMMON_PROFILE_DST"; then
  echo "==> Installing the shared nono base at $COMMON_PROFILE_DST (this run has none; its profile extends it by name)..." >&2
  write_as_pi "$COMMON_PROFILE_DST" "$COMMON_PROFILE"
fi

RUN_PROFILE_JSON="$(mktemp)"
# The redirect runs as the invoking user, who owns this mktemp file; only
# `cat`'s read of the pi-owned $RUN_PROFILE runs as `pi`.
# shellcheck disable=SC2024
sudo -u pi cat "$RUN_PROFILE" >"$RUN_PROFILE_JSON"

# bash path fallback (see --help): a bash outside the run's own
# filesystem.read grants would hit a sandbox exec denial.
BASH_COVERED=0
while IFS= read -r read_root; do
  [ -n "$read_root" ] || continue
  case "$BASH_BIN" in
  "$read_root"*)
    BASH_COVERED=1
    break
    ;;
  esac
done < <("$JQ_BIN" -r '.filesystem.read // [] | .[]' "$RUN_PROFILE_JSON")
if [ "$BASH_COVERED" != "1" ]; then
  echo "==> note: $BASH_BIN is not covered by run '$NAME''s profile.json filesystem.read grants -- falling back to /run/current-system/sw/bin/bash (see shell.sh --help's 'bash path fallback' note)." >&2
  BASH_BIN="/run/current-system/sw/bin/bash"
fi

echo "==> Generating a per-invocation shell profile (copy of $RUN_PROFILE with only its webhook URL rewritten)..." >&2
TMP_PROFILE="$(mktemp)"
# shellcheck disable=SC2016 # $url here is jq's own --arg binding, not a
# shell expansion -- the single quotes are intentional (same idiom
# gen-profile.sh already uses for the same substitution).
"$JQ_BIN" --arg url "$WEBHOOK_URL" \
  '.network.approval_backends.dialog.url = $url' \
  "$RUN_PROFILE_JSON" >"$TMP_PROFILE"
rm -f "$RUN_PROFILE_JSON"
write_as_pi "$SHELL_PROFILE" "$TMP_PROFILE"
rm -f "$TMP_PROFILE"

export PI_CODING_AGENT_DIR="$AGENT_DIR"
export XDG_STATE_HOME="$STATE_DIR"
export SSL_CERT_FILE="$CA_BUNDLE"
export NIX_SSL_CERT_FILE="$CA_BUNDLE"
export NODE_EXTRA_CA_CERTS="$CA_BUNDLE"

echo "==> Starting a bash shell inside nono as 'pi' (session: $SESSION_NAME, nono HOME: $HOME, payload HOME: $PI_USER_HOME)..." >&2
# A shell session never carries voice: the voice launch helper is tied to the
# launcher process that started it, so `/voice` reports the relaunch warning.
NONO_ARGS=(run --profile "$SHELL_PROFILE" --allow-cwd)
NONO_ARGS+=(--name "$SESSION_NAME" --)
sudo -u pi --preserve-env="$PRESERVE_LIST" -- \
  sh -c "cd \"\$1\"; shift; export PATH=\"${EXTRA_PATH:+$EXTRA_PATH:}\$PATH\"; exec \"\$@\"" sh "$WORKDIR" \
  "$NONO_BIN" "${NONO_ARGS[@]}" \
  sh -c "export HOME=\"$PI_USER_HOME\"; exec \"\$@\"" sh "$BASH_BIN" -i
