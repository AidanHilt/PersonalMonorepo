#!/bin/bash
# Scenarios for reaching the guest's sshd socket and for the single fixed wait
# before the guest's GUI receives its first keystroke.
#shellcheck disable=SC2154

#shellcheck disable=SC2329
scenario_probe_and_gui_wait() {
  local out="$E2E_ROOT/probe.out" status count share

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_PROBE_POLL_ATTEMPTS=3 FAKE_UTM_PROBE_FAILS=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 0 "a port that opens on a later probe"
  e2e_assert_output_contains "$out" "accepted a TCP connection on port 22 after 2 attempt(s)" "a port that opens on a later probe: the wait is reported"
  count="$(grep -c -x -F 'ACTION tcp-probe' "$E2E_LOG" || true)"
  if [[ "$count" != "2" ]]; then
    e2e_fail "a port that opens on a later probe: expected 2 probes and then no more, recorded $count"
  fi

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' FAKE_UTM_PROBE_FAILS=99 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a port that never opens"
  e2e_assert_output_contains "$out" "never accepted a TCP connection on port 22 in 2 attempt(s)" "a port that never opens: the bound is reported"
  e2e_assert_output_contains "$out" "Connection refused" "a port that never opens: the probe's own reason is reported"
  e2e_assert_output_contains "$out" "host-key verification is never weakened" "a port that never opens: no weakening"
  e2e_assert_no_action show-window "a port that never opens: no guest window is opened"
  e2e_assert_no_action input-keystroke "a port that never opens: nothing is typed"
  e2e_assert_no_action ssh "a port that never opens: nothing connects"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' "UTM_MACOS_E2E_PROBE=$E2E_ROOT/absent-nc" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "no probe tool"
  e2e_assert_output_contains "$out" "No TCP probe tool at" "no probe tool: the error"
  e2e_assert_no_action show-window "no probe tool: no guest window is opened"
  e2e_assert_no_action ssh "no probe tool: nothing connects"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_PROBE_POLL_ATTEMPTS=0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "zero probe attempts"
  e2e_assert_output_contains "$out" "The TCP probe attempt count must be a positive integer" "zero probe attempts: the error"
  e2e_assert_actions "" "zero probe attempts: nothing ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_PROBE_CONNECT_SECONDS=0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "zero probe connect timeout"
  e2e_assert_output_contains "$out" "must be a positive whole number of seconds" "zero probe connect timeout: the error"
  e2e_assert_actions "" "zero probe connect timeout: nothing ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_GUI_SETTLE_SECONDS=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 0 "a configured pre-GUI wait"
  e2e_assert_output_contains "$out" "Waiting 1 seconds once before the first guest keystroke" "a configured pre-GUI wait: the wait is reported"
  e2e_assert_output_contains "$out" "not evidence that it is ready" "a configured pre-GUI wait: no readiness is claimed"
  count="$(grep -c -F 'once before the first guest keystroke' "$out" || true)"
  if [[ "$count" != "1" ]]; then
    e2e_fail "a configured pre-GUI wait: expected the wait once and no more, recorded $count"
  fi
  e2e_assert_action_records tcp-probe $'ACTION tcp-probe\nARG -z\nARG -w\nARG 1\nARG 192.168.64.2\nARG 22' "a configured pre-GUI wait: the probe precedes the wait"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_GUI_SETTLE_SECONDS=1.5 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "fractional pre-GUI wait"
  e2e_assert_output_contains "$out" "The pre-GUI settle time must be a whole number of seconds" "fractional pre-GUI wait: the error"
  e2e_assert_actions "" "fractional pre-GUI wait: nothing ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_SETTLE_SECONDS=soon -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "non-numeric inter-action settle"
  e2e_assert_output_contains "$out" "The provision settle time must be a whole number of seconds" "non-numeric inter-action settle: the inter-action setting is still validated separately"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' FAKE_UTM_GUEST_MODE=delayed FAKE_UTM_GUEST_DELAY_EVENTS=3 -- run --branch utm-test --keep-share)"
  e2e_assert_status "$status" 0 "a host key published only after several input events"
  local events=""
  events="$(cat -- "$E2E_GUEST_COUNTER" 2>/dev/null)"
  if ! [[ "$events" =~ ^[0-9]+$ ]] || [[ "$events" -lt 3 ]]; then
    e2e_fail "a delayed host key: the fixture did not hold the key back to the third input event (counter '$events')"
  fi
  e2e_assert_output_contains "$out" "over strictly verified SSH" "a delayed host key: the host waits, then monitors"
  share="$(e2e_share_dir)"
  e2e_assert_file_contains "$share/guest-host-key.out" "ssh-ed25519" "a delayed host key: the key that arrived late is the one trusted"
}
