# shellcheck disable=SC2329
write_supervisor_script() {
  local supervisor_script="$1"
  cat >"$supervisor_script" <<SUPERVISOR
#!/usr/bin/env bash
set -uo pipefail
WEBHOOK_URL="\${1:?supervisor.sh requires the approval webhook URL as its one argument -- started by wrapper.sh, see start-agent.sh}"

TMP_PROFILE="\$(mktemp)"
SOUND_ALERT_ARGS=()
if [ -n "\${PI_SOUND_ALERT_SOCKET:-}" ]; then
  SOUND_ALERT_ARGS=(--unix-socket "\$PI_SOUND_ALERT_SOCKET")
fi
"$GEN_PROFILE_SH" --base "$BASE_PROFILE" --out "\$TMP_PROFILE" \\
  --webhook-url "\$WEBHOOK_URL" --workdir "$WORKDIR" --state-dir "$STATE_DIR" \\
  $GEN_ARGS_QUOTED "\${SOUND_ALERT_ARGS[@]}"
cp "\$TMP_PROFILE" "$RUN_DIR/profile.json"
rm -f "\$TMP_PROFILE"
cp "$COMMON_PROFILE" "$COMMON_PROFILE_DST"

export PATH="${EXTRA_PATH:+$EXTRA_PATH:}\$PATH"
export PI_CODING_AGENT_DIR="$AGENT_DIR"
export XDG_STATE_HOME="$NONO_STATE_DIR"
export SSL_CERT_FILE="$CA_BUNDLE"
export NIX_SSL_CERT_FILE="$CA_BUNDLE"
export NODE_EXTRA_CA_CERTS="$CA_BUNDLE"
$GO_ENV_EXPORTS
cd "$WORKDIR"
"$NONO_BIN" run --profile "$RUN_DIR/profile.json" --allow-cwd$NONO_RUN_EXTRA_FLAGS --detached --name "$SESSION_NAME" -- \\
  sh -c 'export HOME="$PI_USER_HOME"; exec "\$@"' sh "$PI_BIN"$PI_RESUME_SUFFIX

while "$NONO_BIN" ps 2>/dev/null | grep -q "$SESSION_NAME"; do
  sleep 5
done
SUPERVISOR
}

# shellcheck disable=SC2329
write_wrapper_script() {
  local wrapper_script="$1"
  cat >"$wrapper_script" <<WRAPPER
#!/usr/bin/env bash
set -uo pipefail
export PERSONAL_MONOREPO_LOCATION="$PERSONAL_MONOREPO_LOCATION"
export PI_STACK_INSTANCE="$PI_STACK_INSTANCE"
# shellcheck source=lib-common.sh
# shellcheck disable=SC1091
source "$STACK_DIR/scripts/lib-common.sh"
export APPROVAL_HELPER_BIN="$APPROVAL_HELPER_BIN"
export JQ_BIN="$JQ_BIN"
export HELPER_LOG="$HELPER_LOG"
if [ "\$(uname -s)" = "Darwin" ]; then
  start_sound_alert_helper
fi
start_approval_helper "$HELPER_INFO_FILE" "$HELPER_LOG"
for _ in \$(seq 1 50); do
  [ -s "$HELPER_INFO_FILE" ] && break
  if ! kill -0 "\$HELPER_PID" 2>/dev/null; then
    echo "approval helper exited before writing its startup info file -- see $HELPER_LOG for its diagnostics (over SSH/headless, it requires tmux: start tmux first, then run start-agent.sh from inside that session so \\\$TMUX is set)." >&2
    touch "$WRAPPER_FAIL_MARKER"
    exit 1
  fi
  sleep 0.1
done
if [ ! -s "$HELPER_INFO_FILE" ]; then
  echo "approval helper never wrote its startup info file within the timeout -- see $HELPER_LOG." >&2
  kill "\$HELPER_PID" 2>/dev/null || true
  touch "$WRAPPER_FAIL_MARKER"
  exit 1
fi
WEBHOOK_URL="\$("$JQ_BIN" -r .url "$HELPER_INFO_FILE")"

sudo -u pi --preserve-env="$PRESERVE_LIST" -- \\
  bash -c 'exec bash "\$1" "\$2" >"\$3" 2>&1 </dev/null' bash \\
  "$SUPERVISOR_SCRIPT" "\$WEBHOOK_URL" "$RUN_DIR/supervisor.log"

while IFS= read -r shared_path; do
  [ -n "\$shared_path" ] || continue
  share_release "\$shared_path" --self-run "$SESSION_NAME" --noninteractive || echo "warning: failed to release live share of \$shared_path -- run 'nix run .#stop -- $SESSION_NAME' to finish restoring ownership/ACLs." >&2
done < <(share_read_paths "$RUN_DIR")

kill "\$HELPER_PID" 2>/dev/null || true
if [ -n "\${SOUND_HELPER_PID:-}" ]; then
  kill "\$SOUND_HELPER_PID" 2>/dev/null || true
fi
if [ -n "\${SOUND_INFO_FILE:-}" ]; then
  rm -f "\$SOUND_INFO_FILE"
fi
rm -rf "$HELPER_STATE_DIR"
WRAPPER
}
