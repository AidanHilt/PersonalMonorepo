#!/bin/bash
# Scenarios for the single fixed wait before the guest's GUI receives its first
# keystroke, and for the order the run keeps around it: bridged and verified,
# shared and provisioned, then the wait, then the typing, then the endpoint.
#shellcheck disable=SC2154

#shellcheck disable=SC2329
scenario_provisioning_and_gui_wait() {
  local out="$E2E_ROOT/provision.out" status count provision_line wait_line type_line

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_GUI_SETTLE_SECONDS=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 0 "a configured pre-GUI wait"
  e2e_assert_output_contains "$out" "Waiting 1 seconds once before the first guest keystroke" "a configured pre-GUI wait: the wait is reported"
  e2e_assert_output_contains "$out" "not evidence that it is ready" "a configured pre-GUI wait: no readiness is claimed"
  count="$(grep -c -F 'once before the first guest keystroke' "$out" || true)"
  if [[ "$count" != "1" ]]; then
    e2e_fail "a configured pre-GUI wait: expected the wait once and no more, recorded $count"
  fi
  e2e_assert_no_action tcp-probe "a configured pre-GUI wait: the host never probes the guest's sshd"
  e2e_assert_no_action query-ip "a configured pre-GUI wait: UTM is never asked for a bridged clone's address"
  provision_line="$(grep -n -F 'Provisioned and started' "$out" | head -n 1 | cut -d: -f1)"
  wait_line="$(grep -n -F 'once before the first guest keystroke' "$out" | head -n 1 | cut -d: -f1)"
  type_line="$(grep -n -F 'Opening the display window' "$out" | head -n 1 | cut -d: -f1)"
  if [[ -z "$provision_line" || -z "$wait_line" || -z "$type_line" || "$provision_line" -ge "$wait_line" || "$wait_line" -ge "$type_line" ]]; then
    e2e_fail "a configured pre-GUI wait: the wait does not sit between provisioning ($provision_line) and the first keystroke ($type_line), it is at $wait_line"
  fi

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
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_ENDPOINT_POLL_ATTEMPTS=0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "zero endpoint attempts"
  e2e_assert_output_contains "$out" "The endpoint attempt count must be a positive integer" "zero endpoint attempts: the error"
  e2e_assert_actions "" "zero endpoint attempts: nothing ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' FAKE_UTM_GUEST_MODE=delayed FAKE_UTM_GUEST_DELAY_EVENTS=3 -- run --branch utm-test --keep-share)"
  e2e_assert_status "$status" 0 "an endpoint published only after several input events"
  local events=""
  events="$(cat -- "$E2E_GUEST_COUNTER" 2>/dev/null)"
  if ! [[ "$events" =~ ^[0-9]+$ ]] || [[ "$events" -lt 3 ]]; then
    e2e_fail "an endpoint published late: the fixture did not hold it back to the third input event (counter '$events')"
  fi
  e2e_assert_output_contains "$out" "over strictly verified SSH" "an endpoint published late: the host waits, then monitors"
  e2e_assert_file_contains "$(e2e_share_dir)/guest-endpoint.out" "ssh-ed25519" "an endpoint published late: the key that arrived late is the one trusted"
}
