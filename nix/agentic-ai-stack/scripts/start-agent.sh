#!/usr/bin/env bash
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
#include launcher-sound
#include launcher-detached

GEN_PROFILE_SH="$STACK_DIR/scripts/gen-profile.sh"
GO_CACHE_DIR="/var/lib/pi/Library/Caches"
GO_PATH_DIR="$FIXED_PI_HOME/go"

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
VOICE_FLAG=0
NAME_FLAG=""
RESUME_FLAG=0
DRY_RUN=0
WORKDIR_FLAG=""
ADD_PATHS=()
CLONE_PATHS=()
SECRET_ARGS=()

scan_profile_flag "$@"

persona_require_launchable "$PROFILE_FLAG"
BASE_PROFILE="$(persona_profile_for "$PROFILE_FLAG")"
CONFIG_AGENT_DIR="$(persona_config_dir_for "$PROFILE_FLAG")"
AGENT_DIR="$(agent_dir_for "$PROFILE_FLAG")"
GIT_IDENTITY_MODE=""
persona_git_identity_required "$PROFILE_FLAG" || GIT_IDENTITY_MODE="--optional"
GO_ENABLED=0
if persona_go_enabled "$PROFILE_FLAG"; then GO_ENABLED=1; fi
MEDIATED_NIX_ENABLED=0
if persona_mediated_nix_enabled "$PROFILE_FLAG"; then MEDIATED_NIX_ENABLED=1; fi
AUTH_MODE="$(persona_auth_mode "$PROFILE_FLAG")"

JQ_BIN="$(resolve_stack_bin PI_STACK_JQ_BIN jq)"
CAT_BIN="$(resolve_stack_bin_applet PI_STACK_CAT_BIN cat)"
KEEPASS_RETRIEVE_BIN="$(resolve_stack_bin PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN keepass-retrieve-secret)"
launch_settings_argv "$PROFILE_FLAG" || exit 1

parse_args "${LAUNCH_SETTINGS_ARGS[@]}" "$@"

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

SECRET_NAMES=()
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
seed_default_sound_config
if [ "$(uname -s)" = "Darwin" ]; then
  if ! prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR" "$VOICE_FLAG"; then
    exit 1
  fi
fi

helm_seed_repositories "$HELM_CHARTS_DIR"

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
share_record_paths "$RUN_DIR" "${SHARE_PATHS[@]}"
share_write_workdir_path "$RUN_DIR" "$WORKDIR"
profile_flag_write "$RUN_DIR" "$PROFILE_FLAG"

echo "    building pi-extra-extensions/pi-extra-skills..." >&2
EXTRA_EXT_PATH="$(build_stack_bundle pi-extra-extensions)"
EXTRA_SKILLS_PATH="$(build_stack_bundle pi-extra-skills)"
seed_bundle_as_pi "$EXTRA_EXT_PATH" "$AGENT_DIR/extensions"
seed_bundle_as_pi "$EXTRA_SKILLS_PATH" "$AGENT_DIR/skills"

echo "    layering the shared agent config tree ($SHARED_AGENT_DIR, when present), then $PROFILE_FLAG's own ($CONFIG_AGENT_DIR)..." >&2
layer_agent_config_trees "$SHARED_AGENT_DIR" "$CONFIG_AGENT_DIR" "$AGENT_DIR"
if [ -f "$CONFIG_WEB_SEARCH" ]; then
  sudo -u pi mkdir -p "$(dirname "$FIXED_WEB_SEARCH_FILE")"
  write_as_pi "$FIXED_WEB_SEARCH_FILE" "$CONFIG_WEB_SEARCH"
fi
if [ "$AUTH_MODE" = "shared" ]; then
  seed_shared_auth_link "$AGENT_DIR"
fi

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
if [ "${#ALLOW_VAR_ARGS[@]}" -gt 0 ]; then
  EXTRA_GEN_ARGS+=("${ALLOW_VAR_ARGS[@]}")
fi

VOICE_GEN_ARGS=()
SOUND_GEN_ARGS=()
if [ "$DETACHED_FLAG" != "1" ]; then
  INFO_FILE="$(mktemp -u)"
  HELPER_PID=""
  VOICE_HELPER_PID=""
  VOICE_INFO_FILE=""
  SOUND_HELPER_PID=""
  SOUND_INFO_FILE=""
  # shellcheck disable=SC2329 # invoked indirectly via `trap ... EXIT` below
  stop_helper() {
    if [ -n "$HELPER_PID" ] && kill -0 "$HELPER_PID" 2>/dev/null; then
      kill "$HELPER_PID" 2>/dev/null || true
    fi
    if [ -n "$VOICE_HELPER_PID" ] && kill -0 "$VOICE_HELPER_PID" 2>/dev/null; then
      kill "$VOICE_HELPER_PID" 2>/dev/null || true
    fi
    if [ -n "$SOUND_HELPER_PID" ] && kill -0 "$SOUND_HELPER_PID" 2>/dev/null; then
      kill "$SOUND_HELPER_PID" 2>/dev/null || true
    fi
    rm -f "$INFO_FILE"
    if [ -n "$VOICE_INFO_FILE" ]; then
      rm -f "$VOICE_INFO_FILE"
    fi
    if [ -n "$SOUND_INFO_FILE" ]; then
      rm -f "$SOUND_INFO_FILE"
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
    start_voice_helper
  fi

  if [ "$(uname -s)" = "Darwin" ]; then
    # --- Sound: the host-side fixed alert helper (always on macOS) --------
    start_sound_alert_helper
    SOUND_GEN_ARGS=(--unix-socket "$PI_SOUND_ALERT_SOCKET")
  fi

  echo "==> Approval helper diagnostics: $HELPER_LOG (mode 0600; its stdout -- the startup JSON, bearer token included -- is discarded, never logged)." >&2
  start_approval_helper "$INFO_FILE" "$HELPER_LOG"
  for _ in $(seq 1 50); do
    [ -s "$INFO_FILE" ] && break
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
  "$GEN_PROFILE_SH" --base "$BASE_PROFILE" --out "$TMP_PROFILE" \
    --webhook-url "$WEBHOOK_URL" --workdir "$WORKDIR" --state-dir "$STATE_DIR" \
    "${EXTRA_GEN_ARGS[@]}" "${READ_ROOT_ARGS[@]}" "${EXEC_DIR_ARGS[@]}" "${VOICE_GEN_ARGS[@]}" "${SOUND_GEN_ARGS[@]}"
  write_as_pi "$RUN_DIR/profile.json" "$TMP_PROFILE"
  rm -f "$TMP_PROFILE"
  write_as_pi "$COMMON_PROFILE_DST" "$COMMON_PROFILE"

  export PI_CODING_AGENT_DIR="$AGENT_DIR"
  export XDG_STATE_HOME="$NONO_STATE_DIR"
  export SSL_CERT_FILE="$CA_BUNDLE"
  export NIX_SSL_CERT_FILE="$CA_BUNDLE"
  export NODE_EXTRA_CA_CERTS="$CA_BUNDLE"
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
  sudo -u pi --preserve-env="$PRESERVE_LIST" -- \
    sh -c "cd \"\$1\"; shift; export PATH=\"${EXTRA_PATH:+$EXTRA_PATH:}\$PATH\"; exec \"\$@\"" sh "$WORKDIR" \
    "$NONO_BIN" "${NONO_ARGS[@]}" "${PAYLOAD_ARGS[@]}"
  exit $?
fi

sudo -v

SUPERVISOR_SCRIPT="$RUN_DIR/supervisor.sh"
TMP_SUPERVISOR="$(mktemp)"
GEN_ARGS_QUOTED="$(printf '%q ' "${EXTRA_GEN_ARGS[@]}" "${READ_ROOT_ARGS[@]}" "${EXEC_DIR_ARGS[@]}")"
NONO_RUN_EXTRA_FLAGS=""
[ "$AUDIT_FLAG" = "1" ] && NONO_RUN_EXTRA_FLAGS=" --audit-integrity"
PI_RESUME_SUFFIX=""
[ "$RESUME_FLAG" = "1" ] && PI_RESUME_SUFFIX=" --resume"
GO_ENV_EXPORTS=""
if [ "$GO_ENABLED" = "1" ]; then
  GO_ENV_EXPORTS="export GOCACHE=\"$GO_CACHE_DIR\"
export GOPATH=\"$GO_PATH_DIR\""
fi
write_supervisor_script "$TMP_SUPERVISOR"
write_as_pi "$SUPERVISOR_SCRIPT" "$TMP_SUPERVISOR"
sudo -u pi chmod +x "$SUPERVISOR_SCRIPT"
rm -f "$TMP_SUPERVISOR"

HELPER_STATE_DIR="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/pi-sandbox-helper.XXXXXX")"
HELPER_INFO_FILE="$HELPER_STATE_DIR/approval-helper-info.json"
WRAPPER_FAIL_MARKER="$HELPER_STATE_DIR/wrapper.failed"
WRAPPER_LOG="$(mktemp --suffix=.log "${TMPDIR:-/tmp}/pi-sandbox-wrapper-$SESSION_NAME.XXXXXX")"
WRAPPER_SCRIPT="$HELPER_STATE_DIR/wrapper.sh"
write_wrapper_script "$WRAPPER_SCRIPT"
chmod +x "$WRAPPER_SCRIPT"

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
