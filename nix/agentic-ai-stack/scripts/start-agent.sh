#!/usr/bin/env bash
# nix run .#start-agent
#
# One launch: flags, per-persona resolution, this session's scratch state and
# live-share grants, then either the foreground or the --detached path. The
# cohesive blocks it is built from live under scripts/libs/ and are resolved by
# the flake's assembler (scripts.lib.assembleScript, customLibraryDir set to
# scripts/libs); lib-common.sh sources the same libraries for the standalone
# harnesses. Run this through `nix run .#start-agent`: the `#include` directives
# below are resolved at build time, so the checkout copy is not runnable alone.
set -euo pipefail

#include stack-paths
#include personas
#include persona-launch
#include agent-dirs
#include session
#include share
#include session-bookkeeping
#include git-env
#include helm-repos
#include picrophone-socket
#include pi-writes
#include launcher-help
#include launcher-args
#include launcher-prepare
#include launcher-voice
#include launcher-detached

GEN_PROFILE_SH="$STACK_DIR/scripts/gen-profile.sh"
# BASE_PROFILE/CONFIG_AGENT_DIR/AGENT_DIR are per-persona and resolved together
# from PROFILE_FLAG by the personas library before argument parsing -- there is
# no per-persona case list here. The shared nono base every persona profile extends
# BY NAME, the web-search config every persona gets, and the name that base is
# installed as all come from that library too: nono resolves an `extends` entry
# that is not a built-in profile relative to the extending profile's own
# directory, so the launch profile needs a copy of the shared base beside it
# under exactly COMMON_PROFILE_NAME.
GO_CACHE_DIR="/var/lib/pi/Library/Caches"
GO_PATH_DIR="$FIXED_PI_HOME/go"

# The caller's own --profile decides which persona's launch settings
# (personas/<name>/launch.json, see the persona-launch library) supply the
# argument list the launcher starts from, so it is read before parse_args. Value
# flags are skipped whole, so a value is never mistaken for a flag; --profile
# keeps parse_args's last-one-wins semantics. --help is answered here because it
# has to work without a launchable persona.
# shellcheck disable=SC2329 # invoked by the launcher body below
scan_profile_flag() {
  while [ $# -gt 0 ]; do
    case "$1" in
    --help | -h)
      print_help
      exit 0
      ;;
    --profile)
      PROFILE_FLAG="${2:?--profile requires an argument}"
      shift 2
      ;;
    --profile=*)
      PROFILE_FLAG="${1#--profile=}"
      shift
      ;;
    --name | --add | --clone | --workdir | --secret)
      if [ $# -ge 2 ]; then
        shift 2
      else
        shift
      fi
      ;;
    *)
      shift
      ;;
    esac
  done
}

PROFILE_FLAG="$DEFAULT_PERSONA"
AUDIT_FLAG=0
DETACHED_FLAG=0
# The voice opt-in: macOS only, foreground only, DEFAULT OFF. It starts the
# host-side voice-launch-helper and grants the generated profile connect access
# to one per-session socket (see print_help's --voice note).
VOICE_FLAG=0
NAME_FLAG=""
RESUME_FLAG=0
DRY_RUN=0
WORKDIR_FLAG=""
ADD_PATHS=()
CLONE_PATHS=()
SECRET_ARGS=() # "NAME=VALUE" pairs from --secret, applied after the namespace scan

scan_profile_flag "$@"

# The persona is resolved by discovery, never by a case list: every valid
# persona launches (an unknown name fails naming what WAS discovered, and a
# broken hierarchy entry fails every launch). AGENT_DIR is derived uniformly as
# agent-<persona>.
persona_require_launchable "$PROFILE_FLAG"
BASE_PROFILE="$(persona_profile_for "$PROFILE_FLAG")"
CONFIG_AGENT_DIR="$(persona_config_dir_for "$PROFILE_FLAG")"
AGENT_DIR="$(agent_dir_for "$PROFILE_FLAG")"
# The persona's runtime settings (personas/<persona>/runtime.json, or the
# documented minimal defaults when that file is absent) are the ONLY per-persona
# behaviour switches in this launcher. They decide what is prepared for the
# payload -- never a nono permission, which only the persona's profile.base.json
# can change.
GIT_IDENTITY_MODE=""
persona_git_identity_required "$PROFILE_FLAG" || GIT_IDENTITY_MODE="--optional"
GO_ENABLED=0
if persona_go_enabled "$PROFILE_FLAG"; then GO_ENABLED=1; fi
MEDIATED_NIX_ENABLED=0
if persona_mediated_nix_enabled "$PROFILE_FLAG"; then MEDIATED_NIX_ENABLED=1; fi
AUTH_MODE="$(persona_auth_mode "$PROFILE_FLAG")"

# jq and the two executables a persona's launch settings may run are resolved
# here rather than with the other tool paths further down: those settings are
# read, and their secrets retrieved, before the rest of the launch. `cat` is
# resolved as an applet, keeping the store path's symlink: coreutils ships one
# binary and a `cat` symlink to it, and the applet is chosen from argv[0].
JQ_BIN="$(resolve_stack_bin PI_STACK_JQ_BIN jq)"
CAT_BIN="$(resolve_stack_bin_applet PI_STACK_CAT_BIN cat)"
KEEPASS_RETRIEVE_BIN="$(resolve_stack_bin PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN keepass-retrieve-secret)"
launch_settings_argv "$PROFILE_FLAG" || exit 1

# The caller's arguments are parsed AFTER the persona's own default ones, so a
# caller flag always wins (parse_args keeps the last value it sees).
parse_args "${LAUNCH_SETTINGS_ARGS[@]}" "$@"

# Voice is a macOS mechanism and its helper must share this launcher's
# lifetime, so the combination is refused rather than silently narrowed.
if [ "$VOICE_FLAG" = "1" ] && [ "$(uname -s)" != "Darwin" ]; then
  echo "error: --voice is macOS-only ($(uname -s) is not Darwin) -- picrophone has no implementation here, so this launcher refuses it rather than starting a session with an unclear grant. Drop the flag for this run." >&2
  exit 1
fi
if [ "$VOICE_FLAG" = "1" ] && [ "$DETACHED_FLAG" = "1" ]; then
  echo "error: --voice cannot be combined with --detached -- the voice launch helper is tied to this launcher process and is torn down with it, so a detached session would lose voice as soon as this process exits. Run the voice session in the foreground." >&2
  exit 1
fi
if [ "$RESUME_FLAG" = "1" ] && [ -n "$NAME_FLAG" ]; then
  echo "error: --resume and --name are mutually exclusive." >&2
  exit 1
fi

# The rest of the persona's launch settings: its configured default workdir
# (only when the caller gave none) and its configured secret retrievals, which
# are exported as PI_SANDBOX__SECRET__<NAME> for the namespace scan below.
launch_workdir_default || exit 1
launch_secrets_retrieve || exit 1

SESSION_NAME_ROOT="${NAME_FLAG:-pi}"
DATE="$(date +%s)"
SESSION_NAME="${SESSION_NAME_ROOT}-${DATE}"
validate_run_name "$SESSION_NAME"
echo "==> Session name: $SESSION_NAME" >&2

WORKDIR="$(share_path_check "${WORKDIR_FLAG:-$(pwd)}")"
CHECKED_ADD_PATHS=()
for add_path in "${ADD_PATHS[@]:-}"; do
  [ -n "$add_path" ] || continue
  CHECKED_ADD_PATHS+=("$(share_path_check "$add_path")")
done
ADD_PATHS=("${CHECKED_ADD_PATHS[@]:-}")
CHECKED_CLONE_PATHS=()
for clone_path in "${CLONE_PATHS[@]:-}"; do
  [ -n "$clone_path" ] || continue
  CHECKED_CLONE_PATHS+=("$(share_path_check "$clone_path")")
done
CLONE_PATHS=("${CHECKED_CLONE_PATHS[@]:-}")
SHARE_PATHS=("$WORKDIR")
for add_path in "${ADD_PATHS[@]:-}"; do
  [ -n "$add_path" ] || continue
  SHARE_PATHS+=("$add_path")
done
for clone_path in "${CLONE_PATHS[@]:-}"; do
  [ -n "$clone_path" ] || continue
  SHARE_PATHS+=("$clone_path")
done

git_safe_dir_env "${SHARE_PATHS[@]}"
# shellcheck disable=SC2086 # intentionally unquoted: empty means "no flag"
git_author_identity_env "$WORKDIR" $GIT_IDENTITY_MODE

# --- Secrets: namespace scan first, then --secret flags (flags win) -------
# Collected as exported env vars on THIS process, then threaded through
# `sudo --preserve-env=<names>` -- never argv, which `ps` would expose.
SECRET_NAMES=()
# `${!PREFIX@}` instead of `compgen -v`: writeShellApplication's bash is
# bashNonInteractive (no readline), which has no compgen builtin.
for var_name in "${!PI_SANDBOX__SECRET__@}"; do
  [ -n "$var_name" ] || continue
  secret_name="${var_name#PI_SANDBOX__SECRET__}"
  export "$secret_name=${!var_name}"
  SECRET_NAMES+=("$secret_name")
done

for secret_arg in "${SECRET_ARGS[@]:-}"; do
  [ -n "$secret_arg" ] || continue
  secret_name="${secret_arg%%=*}"
  secret_value="${secret_arg#*=}"
  export "$secret_name=$secret_value"
  SECRET_NAMES+=("$secret_name")
done

ALLOW_VAR_NAMES=()
ALLOW_VAR_ARGS=()
while IFS= read -r secret_name; do
  ALLOW_VAR_NAMES+=("$secret_name")
  ALLOW_VAR_ARGS+=(--allow-var "$secret_name")
done < <(printf '%s\n' "${SECRET_NAMES[@]:-}" | awk 'NF && !seen[$0]++')

PRESERVE_LIST="PI_CODING_AGENT_DIR,XDG_STATE_HOME"
for secret_name in "${SECRET_NAMES[@]:-}"; do
  [ -n "$secret_name" ] || continue
  PRESERVE_LIST="$PRESERVE_LIST,$secret_name"
done
for git_safe_dir_var in "${GIT_SAFE_DIR_ENV_VARS[@]:-}"; do
  [ -n "$git_safe_dir_var" ] || continue
  PRESERVE_LIST="$PRESERVE_LIST,$git_safe_dir_var"
done

NONO_BIN="$(resolve_stack_bin PI_STACK_NONO_BIN nono)"
PI_BIN="$(resolve_stack_bin PI_STACK_PI_BIN pi)"
APPROVAL_HELPER_BIN="$(resolve_stack_bin PI_STACK_APPROVAL_HELPER_BIN approval-helper)"

READ_ROOTS=("$PI_BIN")
for optional_tool in agent-validate agent-plan-create; do
  if tool_path="$(command -v "$optional_tool" 2>/dev/null)"; then
    READ_ROOTS+=("$(readlink -f "$tool_path")")
  fi
done

EXTRA_PKGS="${PI_STACK_EXTRA_PKGS:-}"
for extra_pkg in $EXTRA_PKGS; do
  [ -n "$extra_pkg" ] || continue
  READ_ROOTS+=("$extra_pkg")
done
EXTRA_PATH="${PI_STACK_EXTRA_PATH:-}"

# CA bundle: the sandbox has no default CA trust store. Its PARENT directory
# (not the bundle file) is granted via --read.
CA_MODE=""
[ "$DRY_RUN" = "1" ] && CA_MODE="dry-run"
CA_BUNDLE="$(resolve_ca_bundle "$CA_MODE")"
CA_BUNDLE_DIR="$(dirname "$CA_BUNDLE")"
READ_ROOTS+=("$CA_BUNDLE_DIR")

READ_ROOT_ARGS=()
for root in "${READ_ROOTS[@]}"; do
  READ_ROOT_ARGS+=(--read "$root")
done

EXEC_DIRS=()
if GIT_BIN="$(command -v git 2>/dev/null)"; then
  GIT_BIN="$(readlink -f "$GIT_BIN")"
  GIT_PKG_DIR="$(dirname "$(dirname "$GIT_BIN")")"
  if [ -d "$GIT_PKG_DIR/libexec/git-core" ]; then
    EXEC_DIRS+=("$GIT_PKG_DIR/libexec/git-core")
  fi
fi

EXEC_DIR_ARGS=()
for exec_dir in "${EXEC_DIRS[@]:-}"; do
  [ -n "$exec_dir" ] || continue
  EXEC_DIR_ARGS+=(--exec-dir "$exec_dir")
done

PRESERVE_LIST="$PRESERVE_LIST,SSL_CERT_FILE,NIX_SSL_CERT_FILE,NODE_EXTRA_CA_CERTS"
# GOCACHE/GOPATH are exported and preserved only where this persona's runtime
# settings enable the Go toolchain: a persona without it gets neither the
# directories, the --add grant below, nor these env entries.
if [ "$GO_ENABLED" = "1" ]; then
  PRESERVE_LIST="$PRESERVE_LIST,GOCACHE,GOPATH"
fi

if [ "$DRY_RUN" = "1" ]; then
  print_dry_run
  exit 0
fi

RUN_DIR="$SESSIONS_ROOT/$SESSION_NAME"
STATE_DIR="$RUN_DIR/state"
COMMON_PROFILE_DST="$RUN_DIR/$COMMON_PROFILE_NAME.json"
NONO_STATE_DIR="$(nono_state_dir)"
# This launch's host-side helper diagnostics (approval helper, plus the voice
# launch helper under --voice), shared by the foreground and --detached paths.
HELPER_LOG="$(helper_log_path "$SESSION_NAME")"

if [ -d "$NONO_STATE_DIR" ]; then
  if nono_any_session_running "$NONO_BIN" "$NONO_STATE_DIR"; then
    echo "==> Other session(s) already live against $NONO_STATE_DIR -- not wiping it before this launch." >&2
  else
    echo "==> No live sessions -- wiping shared nono state dir $NONO_STATE_DIR before launch (preserving nono/audit)..." >&2
    nono_state_wipe_preserving_audit "$NONO_STATE_DIR"
  fi
fi

echo "==> Seeding $PROFILE_FLAG's agent dir $AGENT_DIR and this session's own transient state under $RUN_DIR (idempotent -- existing pi/session state is kept)..." >&2
SEED_DIRS=("$AGENT_DIR/extensions" "$AGENT_DIR/skills" "$STATE_DIR/sessions" "$NONO_STATE_DIR")
if [ "$GO_ENABLED" = "1" ]; then
  SEED_DIRS+=("$GO_CACHE_DIR" "$GO_PATH_DIR")
fi
if [ "$MEDIATED_NIX_ENABLED" = "1" ]; then
  SEED_DIRS+=("$NIX_COMMAND_HOME")
fi
sudo -u pi mkdir -p "${SEED_DIRS[@]}"
# Both personas get the same bundle, so whichever one runs, picrophone needs
# its socket directory in place before nono starts -- macOS only, where
# picrophone exists at all and where the profiles grant the bind. This launch's
# own --voice state decides whether the invoking user's ACL
# entries are granted too; a voice launch that cannot get them refuses to
# start rather than open a `/voice` that could never connect.
if [ "$(uname -s)" = "Darwin" ]; then
  if ! prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR" "$VOICE_FLAG"; then
    exit 1
  fi
fi

helm_seed_repositories "$HELM_CHARTS_DIR"

# --- Live file sharing: grant, then record what was granted ---------------
# Every path in $SHARE_PATHS passed share_path_check before any per-run state
# existed. Grants happen in order (workdir first); a partial failure releases
# everything this launch granted before exiting non-zero.
echo "==> Live-sharing ${#SHARE_PATHS[@]} path(s) with 'pi': ${SHARE_PATHS[*]}" >&2
GRANTED_PATHS=()
for share_path in "${SHARE_PATHS[@]}"; do
  if ! share_grant "$share_path"; then
    echo "error: failed to live-share $share_path with 'pi' -- rolling back ${#GRANTED_PATHS[@]} already-granted path(s)." >&2
    for granted_path in "${GRANTED_PATHS[@]:-}"; do
      [ -n "$granted_path" ] || continue
      share_release "$granted_path" || true
    done
    exit 1
  fi
  GRANTED_PATHS+=("$share_path")
done
# Recorded only after every grant succeeds (merged and deduped with what the
# run name already recorded, e.g. across a --resume relaunch), so the file never
# lists a path that was not actually granted.
share_record_paths "$RUN_DIR" "${SHARE_PATHS[@]}"
share_write_workdir_path "$RUN_DIR" "$WORKDIR"
# The persona flag is recorded alongside the paths so shell.sh resolves the
# SAME persona's agent dir instead of assuming work.
profile_flag_write "$RUN_DIR" "$PROFILE_FLAG"

echo "    building pi-extra-extensions/pi-extra-skills..." >&2
# Both bundles come from the selected instance through build_stack_bundle, which
# also refuses an output that is not the bundle it asked for.
EXTRA_EXT_PATH="$(build_stack_bundle pi-extra-extensions)"
EXTRA_SKILLS_PATH="$(build_stack_bundle pi-extra-skills)"
# Nix store paths are world-readable, so `pi` can read them directly --
# only the destination write needs to run as `pi`.
seed_bundle_as_pi "$EXTRA_EXT_PATH" "$AGENT_DIR/extensions"
seed_bundle_as_pi "$EXTRA_SKILLS_PATH" "$AGENT_DIR/skills"

echo "    layering $PROFILE_FLAG's config tree ($CONFIG_AGENT_DIR)..." >&2
tar_copy_to_pi "$CONFIG_AGENT_DIR" "$AGENT_DIR"
if [ -f "$CONFIG_WEB_SEARCH" ]; then
  sudo -u pi mkdir -p "$(dirname "$FIXED_WEB_SEARCH_FILE")"
  write_as_pi "$FIXED_WEB_SEARCH_FILE" "$CONFIG_WEB_SEARCH"
fi
# A shared-auth persona points this agent dir's auth.json at the one shared
# OAuth store, and only when it has none; a local-auth persona keeps its own
# credentials untouched. Either way an existing auth.json is never overwritten,
# merged, deleted or logged.
if [ "$AUTH_MODE" = "shared" ]; then
  seed_shared_auth_link "$AGENT_DIR"
fi

# --common-profile is what lets gen-profile.sh repeat the shared base's deny-only
# command policy into a launch profile whose persona file declares none of its
# own, so the --exec-dir entries are never silently dropped.
EXTRA_GEN_ARGS=(--common-profile "$COMMON_PROFILE" --add "$FIXED_PI_HOME" --add "/tmp")
if [ "$GO_ENABLED" = "1" ]; then
  EXTRA_GEN_ARGS+=(--add "$GO_CACHE_DIR")
fi
while IFS= read -r shell_env_path; do
  [ -n "$shell_env_path" ] || continue
  EXTRA_GEN_ARGS+=(--add "$shell_env_path")
done < <(resolve_shell_env_grants | awk '!seen[$0]++')
for add_path in "${ADD_PATHS[@]:-}"; do
  [ -n "$add_path" ] || continue
  EXTRA_GEN_ARGS+=(--add "$add_path")
done
for clone_path in "${CLONE_PATHS[@]:-}"; do
  [ -n "$clone_path" ] || continue
  EXTRA_GEN_ARGS+=(--add "$clone_path")
done
# Secret NAMES (never values), guarded on a non-empty array so an empty launch
# never slips a stray empty argument into gen-profile.sh's argv.
if [ "${#ALLOW_VAR_ARGS[@]}" -gt 0 ]; then
  EXTRA_GEN_ARGS+=("${ALLOW_VAR_ARGS[@]}")
fi

VOICE_GEN_ARGS=()
if [ "$DETACHED_FLAG" != "1" ]; then
  # --- Foreground mode: approval helper and nono share this process's
  # lifetime.
  INFO_FILE="$(mktemp -u)"
  HELPER_PID=""
  VOICE_HELPER_PID=""
  VOICE_INFO_FILE=""
  # shellcheck disable=SC2329 # invoked indirectly via `trap ... EXIT` below
  stop_helper() {
    if [ -n "$HELPER_PID" ] && kill -0 "$HELPER_PID" 2>/dev/null; then
      kill "$HELPER_PID" 2>/dev/null || true
    fi
    if [ -n "$VOICE_HELPER_PID" ] && kill -0 "$VOICE_HELPER_PID" 2>/dev/null; then
      kill "$VOICE_HELPER_PID" 2>/dev/null || true
    fi
    rm -f "$INFO_FILE"
    if [ -n "$VOICE_INFO_FILE" ]; then
      rm -f "$VOICE_INFO_FILE"
    fi
    local shared_path
    while IFS= read -r shared_path; do
      [ -n "$shared_path" ] || continue
      share_release "$shared_path" --self-run "$SESSION_NAME" || echo "warning: failed to release live share of $shared_path -- run 'nix run .#stop -- $SESSION_NAME' to finish restoring ownership/ACLs." >&2
    done < <(share_read_paths "$RUN_DIR")
  }
  trap stop_helper EXIT

  if [ "$VOICE_FLAG" = "1" ]; then
    # --- Voice: the host-side launch helper (macOS, --voice only) ---------
    # The sandbox cannot start Picrophone.app, so the helper runs as the invoking
    # user on a private per-session socket and the generated profile gets connect
    # access to exactly that socket. Its token reaches `pi` through the environment
    # only -- never argv, never a log.
    start_voice_helper
  fi

  echo "==> Approval helper diagnostics: $HELPER_LOG (mode 0600; its stdout -- the startup JSON, bearer token included -- is discarded, never logged)." >&2
  start_approval_helper "$INFO_FILE" "$HELPER_LOG"
  for _ in $(seq 1 50); do
    [ -s "$INFO_FILE" ] && break
    # The helper exits non-zero when `--ui auto` finds no usable prompter,
    # most commonly over SSH with no tmux. Detect that exit instead of waiting
    # out the poll loop.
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

  echo "==> Generating the nono profile..." >&2
  TMP_PROFILE="$(mktemp)"
  # $FIXED_PI_HOME, /tmp and every shell-environment grant are already in
  # EXTRA_GEN_ARGS, shared with the --detached branch below.
  "$GEN_PROFILE_SH" --base "$BASE_PROFILE" --out "$TMP_PROFILE" \
    --webhook-url "$WEBHOOK_URL" --workdir "$WORKDIR" --state-dir "$STATE_DIR" \
    "${EXTRA_GEN_ARGS[@]}" "${READ_ROOT_ARGS[@]}" "${EXEC_DIR_ARGS[@]}" "${VOICE_GEN_ARGS[@]}"
  write_as_pi "$RUN_DIR/profile.json" "$TMP_PROFILE"
  rm -f "$TMP_PROFILE"
  # nono resolves the launch profile's shared base relative to the launch
  # profile's own directory, so it has to sit beside it.
  write_as_pi "$COMMON_PROFILE_DST" "$COMMON_PROFILE"

  export PI_CODING_AGENT_DIR="$AGENT_DIR"
  export XDG_STATE_HOME="$NONO_STATE_DIR"
  export SSL_CERT_FILE="$CA_BUNDLE"
  export NIX_SSL_CERT_FILE="$CA_BUNDLE"
  export NODE_EXTRA_CA_CERTS="$CA_BUNDLE"
  # Only where the runtime settings enable Go -- see the PRESERVE_LIST comment
  # above.
  if [ "$GO_ENABLED" = "1" ]; then
    export GOCACHE="$GO_CACHE_DIR"
    export GOPATH="$GO_PATH_DIR"
  fi

  NONO_ARGS=(run --profile "$RUN_DIR/profile.json" --allow-cwd)
  [ "$AUDIT_FLAG" = "1" ] && NONO_ARGS+=(--audit-integrity)
  NONO_ARGS+=(--name "$SESSION_NAME" --)
  PAYLOAD_ARGS=(sh -c "export HOME=\"$PI_USER_HOME\"; exec \"\$@\"" sh "$PI_BIN")
  [ "$RESUME_FLAG" = "1" ] && PAYLOAD_ARGS+=(--resume)

  echo "==> Starting nono as 'pi' (session: $SESSION_NAME, nono HOME: $HOME, payload HOME: $PI_USER_HOME)..." >&2
  # The outer wrapper deliberately does NOT touch HOME: `sudo -u pi` does not
  # reset it, so nono inherits the invoking user's, which host-side code needs
  # and which keeps nono's own protected roots where they already are. Only the
  # payload's HOME is rewritten, in PAYLOAD_ARGS above.
  sudo -u pi --preserve-env="$PRESERVE_LIST" -- \
    sh -c "cd \"\$1\"; shift; export PATH=\"${EXTRA_PATH:+$EXTRA_PATH:}\$PATH\"; exec \"\$@\"" sh "$WORKDIR" \
    "$NONO_BIN" "${NONO_ARGS[@]}" "${PAYLOAD_ARGS[@]}"
  exit $?
fi

sudo -v

# --- 1. supervisor.sh (pi-owned, runs as `pi`) -------------------------
SUPERVISOR_SCRIPT="$RUN_DIR/supervisor.sh"
TMP_SUPERVISOR="$(mktemp)"
GEN_ARGS_QUOTED="$(printf '%q ' "${EXTRA_GEN_ARGS[@]}" "${READ_ROOT_ARGS[@]}" "${EXEC_DIR_ARGS[@]}")"
# Precomputed as plain strings so the generated supervisor heredoc never needs
# a conditional line-continuation.
NONO_RUN_EXTRA_FLAGS=""
[ "$AUDIT_FLAG" = "1" ] && NONO_RUN_EXTRA_FLAGS=" --audit-integrity"
PI_RESUME_SUFFIX=""
[ "$RESUME_FLAG" = "1" ] && PI_RESUME_SUFFIX=" --resume"
# GO_ENV_EXPORTS: Go toolchain env lines for the generated supervisor, empty
# when this persona's runtime settings do not enable Go, same condition as the
# foreground path.
GO_ENV_EXPORTS=""
if [ "$GO_ENABLED" = "1" ]; then
  GO_ENV_EXPORTS="export GOCACHE=\"$GO_CACHE_DIR\"
export GOPATH=\"$GO_PATH_DIR\""
fi
write_supervisor_script "$TMP_SUPERVISOR"
write_as_pi "$SUPERVISOR_SCRIPT" "$TMP_SUPERVISOR"
sudo -u pi chmod +x "$SUPERVISOR_SCRIPT"
rm -f "$TMP_SUPERVISOR"

# --- 2. wrapper.sh (invoking-user-owned, runs as the invoking user) ----
# HELPER_STATE_DIR: a fresh, invoking-user-owned scratch dir for the helper's
# --info-file (which holds the bearer token, removed once the helper stops).
# Deliberately NOT under $RUN_DIR, which is pi-owned.
HELPER_STATE_DIR="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/pi-sandbox-helper.XXXXXX")"
HELPER_INFO_FILE="$HELPER_STATE_DIR/approval-helper-info.json"
WRAPPER_FAIL_MARKER="$HELPER_STATE_DIR/wrapper.failed"
# WRAPPER_LOG lives OUTSIDE HELPER_STATE_DIR (rm -rf'd by the wrapper) so it
# survives for the user to inspect after the detached session ends.
WRAPPER_LOG="$(mktemp --suffix=.log "${TMPDIR:-/tmp}/pi-sandbox-wrapper-$SESSION_NAME.XXXXXX")"
WRAPPER_SCRIPT="$HELPER_STATE_DIR/wrapper.sh"
write_wrapper_script "$WRAPPER_SCRIPT"
chmod +x "$WRAPPER_SCRIPT"

# --- 3. Launch the wrapper, detached, and verify the helper came up
# before this launcher itself returns -----------------------------------
echo "==> --detached: starting the approval helper as you (logs: $WRAPPER_LOG, helper diagnostics: $HELPER_LOG) and a supervisor as 'pi' (logs: $RUN_DIR/supervisor.log)..." >&2
setsid bash "$WRAPPER_SCRIPT" >>"$WRAPPER_LOG" 2>&1 </dev/null &
WRAPPER_PID=$!
disown

for _ in $(seq 1 50); do
  [ -s "$HELPER_INFO_FILE" ] && break
  if [ -e "$WRAPPER_FAIL_MARKER" ] || ! kill -0 "$WRAPPER_PID" 2>/dev/null; then
    echo "error: approval helper failed to start for the detached session -- see $WRAPPER_LOG and $HELPER_LOG. Over SSH/headless, it requires tmux: start tmux first (e.g. 'tmux new -s pi'), then run start-agent.sh from inside that tmux session (so \$TMUX is set)." >&2
    exit 1
  fi
  sleep 0.1
done
if [ ! -s "$HELPER_INFO_FILE" ]; then
  echo "error: approval helper never wrote its startup info file within the timeout -- see $WRAPPER_LOG and $HELPER_LOG." >&2
  exit 1
fi

echo "==> Detached session '$SESSION_NAME' starting (supervisor: $RUN_DIR/supervisor.log, approval helper: $WRAPPER_LOG, helper diagnostics: $HELPER_LOG). Use the ps/attach/stop wrappers to interact with it." >&2
