#!/bin/bash
# Scenarios for the single fixed wait before the guest's GUI receives its first
# keystroke, and for the order the run keeps around it: bridged and verified,
# shared and provisioned, then the wait, then the manual Full Disk Access step,
# then the typing, then the endpoint.
#shellcheck disable=SC2154

# The texts typed into the guest, in order, one per input-keystroke call.
#shellcheck disable=SC2329
readiness_typed_texts() {
  awk '
    /^ACTION input-keystroke$/ { pending = 1; seen = 0; next }
    /^ACTION / { pending = 0; next }
    pending && /^ARG / { seen++; if (seen == 2) { print substr($0, 5); pending = 0 } }
  ' "$E2E_LOG"
}

#shellcheck disable=SC2329
readiness_typed_at() {
  readiness_typed_texts | awk -v at="$1" 'NR == at'
}

#shellcheck disable=SC2329
readiness_assert_bootstrap_typed() {
  local label="$1"
  if ! grep -q '^ARG bash ' "$E2E_LOG"; then
    e2e_fail "$label: the fixed bootstrap command was never typed"
  fi
  return 0
}

#shellcheck disable=SC2329
readiness_assert_bootstrap_not_typed() {
  local label="$1"
  if grep -q '^ARG bash ' "$E2E_LOG"; then
    e2e_fail "$label: the fixed bootstrap command must not be typed"
  fi
  return 0
}

#shellcheck disable=SC2329
scenario_provisioning_and_gui_wait() {
  local out="$E2E_ROOT/provision.out" status count provision_line wait_line type_line

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' UTM_MACOS_E2E_GUI_SETTLE_SECONDS=1 -- run --branch utm-test)"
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
  status="$(e2e_run "$out" $'p\ny\n' UTM_MACOS_E2E_GUI_SETTLE_SECONDS=1.5 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "fractional pre-GUI wait"
  e2e_assert_output_contains "$out" "The pre-GUI settle time must be a whole number of seconds" "fractional pre-GUI wait: the error"
  e2e_assert_actions "" "fractional pre-GUI wait: nothing ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' UTM_MACOS_E2E_SETTLE_SECONDS=soon -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "non-numeric inter-action settle"
  e2e_assert_output_contains "$out" "The provision settle time must be a whole number of seconds" "non-numeric inter-action settle: the inter-action setting is still validated separately"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' UTM_MACOS_E2E_ENDPOINT_POLL_ATTEMPTS=0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "zero endpoint attempts"
  e2e_assert_output_contains "$out" "The endpoint attempt count must be a positive integer" "zero endpoint attempts: the error"
  e2e_assert_actions "" "zero endpoint attempts: nothing ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_GUEST_MODE=delayed FAKE_UTM_GUEST_DELAY_EVENTS=3 -- run --branch utm-test --keep-share)"
  e2e_assert_status "$status" 0 "an endpoint published only after several input events"
  local events=""
  events="$(cat -- "$E2E_GUEST_COUNTER" 2>/dev/null)"
  if ! [[ "$events" =~ ^[0-9]+$ ]] || [[ "$events" -lt 3 ]]; then
    e2e_fail "an endpoint published late: the fixture did not hold it back to the third input event (counter '$events')"
  fi
  e2e_assert_output_contains "$out" "over strictly verified SSH" "an endpoint published late: the host waits, then monitors"
  e2e_assert_file_contains "$(e2e_share_dir)/guest-endpoint.out" "ssh-ed25519" "an endpoint published late: the key that arrived late is the one trusted"
}

#shellcheck disable=SC2329
scenario_full_disk_access_gate() {
  local out="$E2E_ROOT/access.out" status
  local pane_command="open 'x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles'"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 0 "Full Disk Access confirmed"
  e2e_assert_file_contains "$E2E_SAY_LOG" "ARG Enable Terminal Full Disk Access" "Full Disk Access confirmed: the instruction is spoken"
  e2e_assert_output_contains "$out" "Enable Terminal Full Disk Access" "Full Disk Access confirmed: the instruction is displayed"
  e2e_assert_actions $'host-info\nutm-version\nroute\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status\nvm-status\nquery-network\nset-bridge\nquery-network\nset-share\nquery-share\nutmctl-start\nvm-status\nshow-window\ninput-command-space\ninput-keystroke\ninput-scan-code\ninput-keystroke\ninput-scan-code\nshow-window\ninput-command-space\ninput-keystroke\ninput-scan-code\ninput-keystroke\ninput-scan-code\nssh\nssh\nssh' "Full Disk Access confirmed: the pane is opened before the bootstrap and SSH follows it"
  if [[ "$(readiness_typed_at 1)" != "Terminal" ]]; then
    e2e_fail "Full Disk Access confirmed: the guest Terminal is opened first, got '$(readiness_typed_at 1)'"
  fi
  if [[ "$(readiness_typed_at 2)" != "$pane_command" ]]; then
    e2e_fail "Full Disk Access confirmed: the fixed System Settings command is typed into the guest Terminal next, got '$(readiness_typed_at 2)'"
  fi
  if [[ "$(readiness_typed_at 3)" != "Terminal" ]]; then
    e2e_fail "Full Disk Access confirmed: the guest Terminal is brought back after the confirmation, got '$(readiness_typed_at 3)'"
  fi
  case "$(readiness_typed_at 4)" in
  "bash '"*"/bootstrap.sh'") ;;
  *) e2e_fail "Full Disk Access confirmed: the bootstrap is typed into the guest Terminal last, got '$(readiness_typed_at 4)'" ;;
  esac
  if [[ -n "$(readiness_typed_at 5)" ]]; then
    e2e_fail "Full Disk Access confirmed: nothing is typed after the bootstrap, got '$(readiness_typed_at 5)'"
  fi
  readiness_assert_bootstrap_typed "Full Disk Access confirmed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' -- run --branch utm-test --no-say)"
  e2e_assert_status "$status" 0 "--no-say on the Full Disk Access step"
  e2e_assert_output_contains "$out" "Enable Terminal Full Disk Access" "--no-say: the instruction is still displayed"
  if [[ -s "$E2E_SAY_LOG" ]]; then
    e2e_fail "--no-say: nothing is spoken, the say log holds: $(cat -- "$E2E_SAY_LOG")"
  fi

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\nn\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "Full Disk Access refused"
  e2e_assert_output_contains "$out" "Enable Terminal Full Disk Access" "Full Disk Access refused: the instruction is still given"
  e2e_assert_output_contains "$out" "was not confirmed" "Full Disk Access refused: the run says what it did not do"
  e2e_assert_arg "$pane_command" "Full Disk Access refused: the pane is still opened first"
  if [[ -n "$(readiness_typed_at 3)" ]]; then
    e2e_fail "Full Disk Access refused: nothing is typed after the settings command, got '$(readiness_typed_at 3)'"
  fi
  readiness_assert_bootstrap_not_typed "Full Disk Access refused"
  e2e_assert_no_action ssh "Full Disk Access refused: nothing connects"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "no Full Disk Access confirmation at end of input"
  e2e_assert_output_contains "$out" "No confirmation could be read" "no confirmation at end of input: the refusal"
  e2e_assert_output_contains "$out" "was not confirmed" "no confirmation at end of input: the run says what it did not do"
  readiness_assert_bootstrap_not_typed "no confirmation at end of input"
  e2e_assert_no_action ssh "no confirmation at end of input: nothing connects"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "an empty answer to the Full Disk Access confirmation"
  e2e_assert_output_contains "$out" "Refused; nothing was changed" "an empty answer: the default is no"
  readiness_assert_bootstrap_not_typed "an empty answer"
  e2e_assert_no_action ssh "an empty answer: nothing connects"
}
