#include session
#include agent-dirs

# The upstream extension reads the sound config from a fixed path under the
# pi account's home, not from the persona's agent dir.
# shellcheck disable=SC2329
seed_default_sound_config() {
  local sound_dir="$FIXED_PI_HOME/agent/sound"
  local config="$sound_dir/sounds.json"
  if sudo -u pi test -e "$config"; then
    echo "==> note: $config already exists -- leaving it as-is (automatic sounds follow your own configuration)." >&2
    return 0
  fi
  sudo -u pi mkdir -p "$sound_dir"
  printf '{\n  "enabled": true,\n  "album_visible": false,\n  "events": {}\n}\n' | sudo -u pi tee "$config" >/dev/null
  echo "==> created the silent default sound config $config (no event sounds until you configure one)." >&2
}

# shellcheck disable=SC2329
start_sound_alert_helper() {
  local sound_alert_helper_bin pid
  sound_alert_helper_bin="$(resolve_stack_bin PI_STACK_SOUND_ALERT_HELPER_BIN sound-alert-helper)"
  # shellcheck disable=SC2034 # read by the launch's cleanup trap and by the generated wrapper
  SOUND_INFO_FILE="$(mktemp -u)"
  "$sound_alert_helper_bin" --info-file "$SOUND_INFO_FILE" --parent-pid "$$" \
    >/dev/null 2>>"$HELPER_LOG" &
  # shellcheck disable=SC2034 # read by the launch's cleanup trap and by the generated wrapper
  SOUND_HELPER_PID=$!
  pid="$SOUND_HELPER_PID"
  for _ in $(seq 1 50); do
    [ -s "$SOUND_INFO_FILE" ] && break
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "error: sound alert helper (pid $pid) exited before writing its startup info file -- see $HELPER_LOG for its diagnostics. It needs /usr/bin/afplay and the fixed system sound, and runs as you." >&2
      exit 1
    fi
    sleep 0.1
  done
  if [ ! -s "$SOUND_INFO_FILE" ]; then
    echo "error: sound alert helper never wrote its startup info file -- check $HELPER_LOG." >&2
    exit 1
  fi
  # shellcheck disable=SC2034 # read by the launch's payload command line
  PI_SOUND_ALERT_SOCKET="$("$JQ_BIN" -r .socket "$SOUND_INFO_FILE")"
  # shellcheck disable=SC2034 # read by the launch's payload command line
  PI_SOUND_ALERT_TOKEN="$("$JQ_BIN" -r .token "$SOUND_INFO_FILE")"
  if [ -z "$PI_SOUND_ALERT_SOCKET" ] || [ -z "$PI_SOUND_ALERT_TOKEN" ]; then
    echo "error: the sound alert helper's info file carries no socket or token." >&2
    exit 1
  fi
  export PI_SOUND_ALERT_SOCKET PI_SOUND_ALERT_TOKEN
  # shellcheck disable=SC2034 # read by the launcher's payload command line
  PRESERVE_LIST="$PRESERVE_LIST,PI_SOUND_ALERT_SOCKET,PI_SOUND_ALERT_TOKEN"
  echo "==> Sound: 'sound_play system-ping' plays the fixed macOS alert through $PI_SOUND_ALERT_SOCKET (helper pid $pid)." >&2
}
