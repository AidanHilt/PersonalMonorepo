#include session
#include picrophone-socket

# picrophone's `/voice` host-side launch helper (macOS, --voice only).
#
# The sandbox cannot start Picrophone.app, so the helper runs as the invoking
# user on a private per-session socket and the generated profile gets connect
# access to exactly that socket. Its token reaches `pi` through the environment
# only -- never argv, never a log.

# start_voice_helper: starts the helper as a child of this launcher, waits for
# the helper's startup report, and fills VOICE_HELPER_PID, VOICE_INFO_FILE,
# PI_VOICE_LAUNCH_SOCKET/PI_VOICE_LAUNCH_TOKEN, the two preserve-env additions
# and VOICE_GEN_ARGS. Exits non-zero rather than starting a session whose
# `/voice` could never connect.
# shellcheck disable=SC2329
start_voice_helper() {
  local voice_launch_helper_bin voice_app_bundle pid
  voice_launch_helper_bin="$(resolve_stack_bin PI_STACK_VOICE_LAUNCH_HELPER_BIN voice-launch-helper)"
  voice_app_bundle="$EXTRA_EXT_PATH/node_modules/picrophone-darwin/bin/Picrophone.app"
  # Same fd discipline as the approval helper (see the session library's
  # start_approval_helper): the TUI owns this terminal, so the helper's own
  # output goes to this launch's helper log instead.
  VOICE_INFO_FILE="$(mktemp -u)"
  "$voice_launch_helper_bin" --info-file "$VOICE_INFO_FILE" --parent-pid "$$" \
    --app "$voice_app_bundle" --stt-dir "$PICROPHONE_SOCKET_DIR" \
    >/dev/null 2>>"$HELPER_LOG" &
  # shellcheck disable=SC2034 # read by the launcher's EXIT trap
  VOICE_HELPER_PID=$!
  pid="$VOICE_HELPER_PID"
  for _ in $(seq 1 50); do
    [ -s "$VOICE_INFO_FILE" ] && break
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "error: voice launch helper (pid $pid) exited before writing its startup info file -- see $HELPER_LOG for its diagnostics. --voice needs the pinned Picrophone.app in $EXTRA_EXT_PATH and a pi-owned $PICROPHONE_SOCKET_DIR." >&2
      exit 1
    fi
    sleep 0.1
  done
  if [ ! -s "$VOICE_INFO_FILE" ]; then
    echo "error: voice launch helper never wrote its startup info file -- check $HELPER_LOG." >&2
    exit 1
  fi
  PI_VOICE_LAUNCH_SOCKET="$("$JQ_BIN" -r .socket "$VOICE_INFO_FILE")"
  PI_VOICE_LAUNCH_TOKEN="$("$JQ_BIN" -r .token "$VOICE_INFO_FILE")"
  if [ -z "$PI_VOICE_LAUNCH_SOCKET" ] || [ -z "$PI_VOICE_LAUNCH_TOKEN" ]; then
    echo "error: the voice launch helper's info file carries no socket or token." >&2
    exit 1
  fi
  export PI_VOICE_LAUNCH_SOCKET PI_VOICE_LAUNCH_TOKEN
  # shellcheck disable=SC2034 # read by the launcher's payload command line
  PRESERVE_LIST="$PRESERVE_LIST,PI_VOICE_LAUNCH_SOCKET,PI_VOICE_LAUNCH_TOKEN"
  # shellcheck disable=SC2034 # read by the launcher's gen-profile.sh invocation
  VOICE_GEN_ARGS=(--unix-socket "$PI_VOICE_LAUNCH_SOCKET")
  echo "==> Voice: Picrophone.app launches through $PI_VOICE_LAUNCH_SOCKET (helper pid $pid, app $voice_app_bundle)." >&2
}
