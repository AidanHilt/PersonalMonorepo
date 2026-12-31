# --detached execution: the two scripts generated into the per-session state
# dir and launched with `setsid`, so the session (and its approval helper)
# outlive this launcher process -- see IMPLEMENTERS.md's "Detached mode".
#
#   supervisor.sh  pi-owned, runs as `pi`: generates the profile, runs
#                  `nono run --detached`, then polls `nono ps` until the
#                  session is gone.
#   wrapper.sh     invoking-user-owned: starts the approval helper, waits for
#                  its info file, then runs the supervisor through `sudo -u pi`
#                  in the foreground; once that returns, releases the run's
#                  live shares, kills the helper and removes its scratch
#                  directory (which holds the bearer token).

# write_supervisor_script TARGET: writes the supervisor. Its two preconditions
# are that HOME is deliberately NOT assigned (nono must keep the invoking user's
# home -- see IMPLEMENTERS.md) and that the log redirect happens INSIDE the
# sudo'd process.
# shellcheck disable=SC2329
write_supervisor_script() {
  local supervisor_script="$1"
  cat >"$supervisor_script" <<SUPERVISOR
#!/usr/bin/env bash
set -uo pipefail
WEBHOOK_URL="\${1:?supervisor.sh requires the approval webhook URL as its one argument -- started by wrapper.sh, see start-agent.sh}"

TMP_PROFILE="\$(mktemp)"
"$GEN_PROFILE_SH" --base "$BASE_PROFILE" --out "\$TMP_PROFILE" \\
  --webhook-url "\$WEBHOOK_URL" --workdir "$WORKDIR" --state-dir "$STATE_DIR" \\
  $GEN_ARGS_QUOTED
cp "\$TMP_PROFILE" "$RUN_DIR/profile.json"
rm -f "\$TMP_PROFILE"
# The launch profile's extends base resolves relative to the launch
# profile's own directory, so the shared base sits beside it.
cp "$COMMON_PROFILE" "$COMMON_PROFILE_DST"

# NOTE: HOME is deliberately NOT assigned here (unlike the exports below).
# This nono process must keep inheriting the invoking user's HOME, because nono
# protects BOTH its legacy \$HOME/.nono root and its current
# \$XDG_STATE_HOME/nono root: exporting HOME="$PI_USER_HOME" here would create
# the legacy protected root /var/lib/pi/.nono, which overlaps
# system_read_macos' /private/var grant and makes nono refuse to initialize. The
# payload wrapper on the nono command below assigns HOME to the pi process only.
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

# write_wrapper_script TARGET: writes the invoking-user-owned wrapper. The
# approval helper is started through the session library's
# start_approval_helper, so the same stdout-discarding, log-appending launch the
# foreground and shell paths use applies here too -- this wrapper's own output
# is collected in $WRAPPER_LOG, which therefore must never receive the helper's
# startup JSON.
# shellcheck disable=SC2329
write_wrapper_script() {
  local wrapper_script="$1"
  cat >"$wrapper_script" <<WRAPPER
#!/usr/bin/env bash
set -uo pipefail
# lib-common.sh is sourced up front so the approval helper is started through
# its start_approval_helper: the same stdout-discarding, log-appending launch
# the foreground and shell paths use.
export PERSONAL_MONOREPO_LOCATION="$PERSONAL_MONOREPO_LOCATION"
# The stack instance this launch belongs to, so the aggregator below reads the
# SAME source tree this launcher did rather than deriving another one.
export PI_STACK_INSTANCE="$PI_STACK_INSTANCE"
# shellcheck source=lib-common.sh
# shellcheck disable=SC1091
source "$STACK_DIR/scripts/lib-common.sh"
export APPROVAL_HELPER_BIN="$APPROVAL_HELPER_BIN"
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

# The supervisor.log redirect must happen INSIDE the sudo'd process (as
# \`pi\`): the invoking user (this wrapper) has no write access into
# \$RUN_DIR to open that file itself before exec'ing sudo.
sudo -u pi --preserve-env="$PRESERVE_LIST" -- \\
  bash -c 'exec bash "\$1" "\$2" >"\$3" 2>&1 </dev/null' bash \\
  "$SUPERVISOR_SCRIPT" "\$WEBHOOK_URL" "$RUN_DIR/supervisor.log"

# Release every live-shared path recorded for this run, now that the session
# has exited --noninteractive, since this wrapper has no controlling terminal to
# prompt on. A failure is logged and points at nix run .#stop.
while IFS= read -r shared_path; do
  [ -n "\$shared_path" ] || continue
  share_release "\$shared_path" --self-run "$SESSION_NAME" --noninteractive || echo "warning: failed to release live share of \$shared_path -- run 'nix run .#stop -- $SESSION_NAME' to finish restoring ownership/ACLs." >&2
done < <(share_read_paths "$RUN_DIR")

kill "\$HELPER_PID" 2>/dev/null || true
rm -rf "$HELPER_STATE_DIR"
WRAPPER
}
