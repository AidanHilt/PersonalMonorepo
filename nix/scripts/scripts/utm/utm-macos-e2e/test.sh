#!/bin/bash
# Harness for utm-macos-e2e: the fixture osascript, utmctl, ssh, say and probe
# below are the only external tools it talks to, and the only source of host
# facts.

set -uo pipefail

#include utm-macos-e2e-harness
#include utm-macos-e2e-share-cases
#include utm-macos-e2e-readiness-cases

readonly E2E_TIMEOUT="${PKG_coreutils}/bin/timeout"

e2e_script_has() {
  local needle="$1" label="$2"
  if ! grep -q -F -- "$needle" "$E2E_SCRIPT_LOG"; then
    e2e_fail "$label: expected UTM to be sent AppleScript containing '$needle'"
  fi
  return 0
}

e2e_script_lacks() {
  local needle="$1" label="$2"
  if grep -q -F -- "$needle" "$E2E_SCRIPT_LOG"; then
    e2e_fail "$label: UTM must not be sent AppleScript containing '$needle'"
  fi
  return 0
}

VMS_TEMPLATE=$'tmpl-1\tutm-macos-template\tstopped'
VMS_WITH_TEST=$'tmpl-1\tutm-macos-template\tstopped\ntest-1\tutm-macos-test\tstarted'
STATE_BASELINE=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_baseline=installed'
STATE_WITH_TEST=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_baseline=installed\ntest_name=utm-macos-test\ntest_id=test-1\ntest_provision=done'
STATE_LEGACY=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=true'
STATE_NO_BASELINE=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1'
SSH_OK=$'ok\nbootstrap=installer-running\nfinish=unknown\nok=no\n---\nok\nbootstrap=installer-running\nfinish=setup-running\nok=no\n---\nok\nbootstrap=installer-succeeded\nfinish=setup-succeeded\nok=yes'
SSH_FAIL=$'ok\nbootstrap=installer-running\nfinish=unknown\nok=no\n---\nok\nbootstrap=installer-failed exit=1\nfinish=unknown\nok=no'
SSH_FINISH_FAIL=$'ok\nbootstrap=installer-succeeded\nfinish=setup-failed exit=2\nok=no'
SSH_DOWN=$'fail\n---\nfail\n---\nfail'
SSH_STUCK=$'ok\nbootstrap=installer-running\nfinish=unknown\nok=no'
SSH_STALE_MARKER=$'ok\nbootstrap=installer-succeeded\nfinish=setup-succeeded\nok=invalid'
SSH_MARKER_OVERRIDES_FAILURE=$'ok\nbootstrap=installer-failed exit=1\nfinish=setup-succeeded\nok=yes'
HYPERION_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIImw5CsGmsR1WTunv5bvNcozmoUSgJf76RMvy6SZtA2R aidan@hyperion"

e2e_init

scenario_usage() {
  local out="$E2E_ROOT/usage.out" status
  e2e_fixture "" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" -- --help)"
  e2e_assert_status "$status" 0 "--help"
  e2e_assert_output_contains "$out" "cleanup" "--help: the cleanup command"
  e2e_assert_output_contains "$out" "UTM 5.0.9" "--help: the minimum UTM version"
  e2e_assert_actions "" "--help: no automation call"

  status="$(e2e_run "$out" "" -- run --ipsw-path "$E2E_ROOT/x.ipsw" --branch utm-test)"
  e2e_assert_status "$status" 2 "--ipsw-path is refused"
  e2e_assert_output_contains "$out" "Unknown option: --ipsw-path" "--ipsw-path is refused: the error"

  status="$(e2e_run "$out" "" -- frobnicate)"
  e2e_assert_status "$status" 2 "unknown command"
  e2e_assert_output_contains "$out" "Unknown command: frobnicate" "unknown command: the error"
}

scenario_gates() {
  local out="$E2E_ROOT/gates.out" status
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" FAKE_UTM_OS_VERSION=26.6.2 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "host one major behind"
  e2e_assert_output_contains "$out" "needs macOS 27 or newer" "host one major behind: the error"
  e2e_assert_actions $'host-info' "host one major behind: nothing else ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_LEGACY" "$SSH_OK"
  status="$(e2e_run "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r10\rmacOS\r27.3.1' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "carriage-return host facts"
  e2e_assert_output_contains "$out" "Host: macOS 27.3.1 on arm64, UTM 5.0.9" "carriage-return host facts: all four facts are read"
  e2e_assert_output_contains "$out" "records 'template_prepared'" "carriage-return host facts: the run continues past the host preflight"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_LEGACY" "$SSH_OK"
  status="$(e2e_run "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r\n8\r\nmacOS\r\n27.3.1' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "CRLF host facts"
  e2e_assert_output_contains "$out" "Host: macOS 27.3.1 on arm64, UTM 5.0.9" "CRLF host facts: all four facts are read"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" FAKE_UTM_HOST_REPLY=$'x86_64\r10\rmacOS\r27.3.1' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "carriage-return host facts on Intel"
  e2e_assert_output_contains "$out" "needs Apple Silicon" "carriage-return host facts on Intel: the error"
  e2e_assert_actions $'host-info' "carriage-return host facts on Intel: nothing else ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r10\rmacOS' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "three host facts"
  e2e_assert_output_contains "$out" "3 host facts where four are expected" "three host facts: the error"
  e2e_assert_actions $'host-info' "three host facts: nothing else ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" FAKE_UTM_UTM_VERSION=5.0.2 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "UTM too old"
  e2e_assert_output_contains "$out" "needs UTM 5.0.9 or newer" "UTM too old: the error"
  e2e_assert_actions $'host-info\nutm-version' "UTM too old: nothing else ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_LEGACY" "$SSH_OK"
  status="$(e2e_run "$out" "" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "legacy state"
  e2e_assert_output_contains "$out" "records 'template_prepared'" "legacy state: the error"
  e2e_assert_actions $'host-info\nutm-version' "legacy state: nothing else ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_NO_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "no recorded baseline"
  e2e_assert_output_contains "$out" "not recorded as an installed, never-booted baseline" "no recorded baseline: the error"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" -- run --branch 'bad?branch')"
  e2e_assert_status "$status" 1 "invalid branch"
  e2e_assert_output_contains "$out" "Invalid branch" "invalid branch: the error"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" -- run --branch utm-test --run-id '../escape')"
  e2e_assert_status "$status" 1 "invalid run id"
  e2e_assert_output_contains "$out" "Invalid run id" "invalid run id: the error"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" -- run --branch utm-test --share-root "$HOME/utm-share")"
  e2e_assert_status "$status" 1 "share root inside home"
  e2e_assert_output_contains "$out" "inside your home directory" "share root inside home: the error"
  e2e_assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status' "share root inside home: nothing shared"
}

scenario_timing_knobs() {
  local out="$E2E_ROOT/timing.out" status
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" UTM_MACOS_E2E_MONITOR_POLL_SECONDS=0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "zero poll interval"
  e2e_assert_output_contains "$out" "must be a positive whole number of seconds" "zero poll interval: the error"
  e2e_assert_actions "" "zero poll interval: nothing ran"

  status="$(e2e_run "$out" "" UTM_MACOS_E2E_MONITOR_TIMEOUT_SECONDS=1.5 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "fractional monitor timeout"
  e2e_assert_output_contains "$out" "must be a positive whole number of seconds" "fractional monitor timeout: the error"

  status="$(e2e_run "$out" "" UTM_MACOS_E2E_MONITOR_TIMEOUT_SECONDS=0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "zero monitor timeout"
  e2e_assert_output_contains "$out" "must be a positive whole number of seconds" "zero monitor timeout: the error"

  status="$(e2e_run "$out" "" UTM_MACOS_E2E_KEY_POLL_SECONDS=soon -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "non-numeric key poll interval"
  e2e_assert_output_contains "$out" "must be a whole number of seconds" "non-numeric key poll interval: the error"
}

scenario_ssh_key_selection() {
  local out="$E2E_ROOT/key.out" status keys="$E2E_ROOT/keys" matching="" pk_mid='PRIVATE' pk_last='KEY' pk_dashes='-----'
  mkdir -p "$keys"
  matching="$keys/id_ed25519"
  printf '%s\n' "-----BEGIN OPENSSH $pk_mid $pk_last$pk_dashes" 'fixture-key-body' "-----END OPENSSH $pk_mid $pk_last$pk_dashes" >"$matching"
  chmod 600 "$matching"
  printf '%s\n' "$HYPERION_KEY" >"$matching.pub"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' -- run --branch utm-test --ssh-key "$matching")"
  e2e_assert_status "$status" 0 "a key the guest authorizes"
  e2e_assert_arg "IdentitiesOnly=yes" "a key the guest authorizes: only that identity is offered"
  e2e_assert_arg "$matching" "a key the guest authorizes: the key path"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  printf '%s\n' "-----BEGIN OPENSSH $pk_mid $pk_last$pk_dashes" 'other-key-body' "-----END OPENSSH $pk_mid $pk_last$pk_dashes" >"$keys/other"
  chmod 600 "$keys/other"
  printf '%s\n' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIForeignAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA stranger@example' >"$keys/other.pub"
  status="$(e2e_run "$out" "" -- run --branch utm-test --ssh-key "$keys/other")"
  e2e_assert_status "$status" 1 "a key the guest does not authorize"
  e2e_assert_output_contains "$out" "not one of the two keys the guest authorizes" "a key the guest does not authorize: the error"
  e2e_assert_actions "" "a key the guest does not authorize: nothing ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" -- run --branch utm-test --ssh-key "$keys/missing")"
  e2e_assert_status "$status" 1 "a missing key"
  e2e_assert_output_contains "$out" "not a readable regular file" "a missing key: the error"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  ln -s "$matching" "$keys/link"
  status="$(e2e_run "$out" "" -- run --branch utm-test --ssh-key "$keys/link")"
  e2e_assert_status "$status" 1 "a symlinked key"
  e2e_assert_output_contains "$out" "symbolic link" "a symlinked key: the error"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  printf '%s\n' 'not a private key' >"$keys/plain"
  chmod 600 "$keys/plain"
  status="$(e2e_run "$out" "" -- run --branch utm-test --ssh-key "$keys/plain")"
  e2e_assert_status "$status" 1 "a file that is not a key"
  e2e_assert_output_contains "$out" "private-key header" "a file that is not a key: the error"
}

scenario_happy_path() {
  local out="$E2E_ROOT/happy.out" status share known_hosts pk_mid='PRIVATE' pk_last='KEY' pk_dashes='-----'
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'GuestPass-77\n' -- run --branch utm-test --run-id run-1 --keep-share)"
  e2e_assert_status "$status" 0 "run"
  e2e_assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status\nset-share\nquery-share\nutmctl-start\nvm-status\nquery-ip\ntcp-probe\nshow-window\ninput-command-space\ninput-keystroke\ninput-scan-code\ninput-keystroke\ninput-scan-code\nssh\nssh\nssh' "run: the whole sequence in order"
  e2e_assert_arg "fixture-vm-1" "run: the clone id is the only id driven"
  e2e_assert_no_arg "--ipsw-path" "run: no restore image is ever selected"
  e2e_assert_arg "--provision-password-stdin" "run: the password arrives on stdin"
  e2e_assert_arg "--provision-auto-login" "run: auto-login is requested"
  e2e_assert_arg "--provision-ssh" "run: Remote Login is requested"
  e2e_assert_file_is "$E2E_STDIN" "GuestPass-77" "run: utmctl reads the password from stdin"
  e2e_assert_state_has "test_provision=done" "run: the first boot is recorded as done"
  e2e_assert_output_contains "$out" "Trust model" "run: the trust assumption is stated"
  e2e_assert_output_lacks "$out" "GuestPass-77" "run: the password is absent from stdout"
  e2e_assert_output_contains "$out" "is the clone's only shared directory" "run: the share readback is exact"
  e2e_script_has 'set vm to (first virtual machine whose id is targetId)' "run: the share and input snippets address the VM by id"
  e2e_script_has 'update registry vm with {(POSIX file sharePath)}' "run: the share is registered on the VM's registry"
  e2e_script_has 'set shareList to registry of vm' "run: the registry is read back from the VM"
  e2e_script_has 'set out to out & (POSIX path of (shareEntry as text)) & linefeed' "run: the registry entries are read back as one POSIX path per line"
  e2e_script_has 'input keystroke of vm text typedText' "run: keystrokes go through the dictionary's own command"
  e2e_script_has 'input keystroke of vm text " " with modifiers {command}' "run: Spotlight is opened through the dictionary's own modified keystroke"
  e2e_script_has 'input scan code of vm codes codeList' "run: scan codes go through the dictionary's own command"
  e2e_assert_action_records input-command-space $'ACTION input-command-space\nARG fixture-vm-1' "run: Command-space is one dedicated action on the clone and nothing else"
  e2e_assert_action_records input-scan-code $'ACTION input-scan-code\nARG fixture-vm-1\nARG 28\nARG 156\n\nACTION input-scan-code\nARG fixture-vm-1\nARG 28\nARG 156' "run: both Returns are pressed and released in one call each"
  e2e_assert_action_records tcp-probe $'ACTION tcp-probe\nARG -z\nARG -w\nARG 1\nARG 192.168.64.2\nARG 22' "run: the guest endpoint is probed once over bare TCP on port 22"
  e2e_assert_no_arg "91" "run: no raw Left Command scan code is sent"
  e2e_assert_no_arg "57" "run: no raw Space scan code is sent"
  e2e_script_has 'activate' "run: UTM is activated for the guest display"
  e2e_script_lacks 'registry entry' "run: no registry-entry object is addressed"
  e2e_script_lacks 'shared directories of' "run: no nonexistent shared-directories property is read"
  e2e_script_lacks 'show window' "run: the unsupported show window command is gone"
  e2e_script_lacks 'input (first virtual machine' "run: the old input form is gone"

  share="$(e2e_share_dir)"
  if [[ -z "$share" ]]; then
    e2e_fail "run: no per-run shared directory was kept"
    return 0
  fi
  e2e_assert_file_contains "$share/authorized-keys.pub" "aidan@hyperion" "run: the first public key"
  e2e_assert_file_contains "$share/authorized-keys.pub" "aidan@big-boi-desktop" "run: the second public key"
  e2e_assert_file_contains "$share/bootstrap-command" "bootstrap.sh" "run: the typed command names the fixed bootstrap"
  e2e_assert_file_contains "$share/run-marker" "run_id=run-1" "run: the share carries this run's marker"
  e2e_assert_file_contains "$share/run-marker" "clone=fixture-vm-1" "run: the share is bound to the clone"
  e2e_assert_file_contains "$share/guest-host-key.out" "ssh-ed25519" "run: the guest published its host key"
  if ! grep -q -F "keys-installing" "$share/bootstrap.sh" || ! grep -q -F "installer-fetching" "$share/bootstrap.sh"; then
    e2e_fail "run: the guest bootstrap does not separate key installation from the installer"
  else
    local keys_line installer_line
    keys_line="$(grep -n "keys-installing" "$share/bootstrap.sh" | cut -d: -f1)"
    installer_line="$(grep -n "installer-fetching" "$share/bootstrap.sh" | cut -d: -f1)"
    if [[ -z "$keys_line" || -z "$installer_line" || "$keys_line" -ge "$installer_line" ]]; then
      e2e_fail "run: the guest bootstrap runs the installer before installing the authorized keys"
    fi
  fi
  if grep -q -F "BEGIN OPENSSH $pk_mid $pk_last" "$share/bootstrap.sh"; then
    e2e_fail "run: the guest bootstrap carries private key material"
  fi
  if ! grep -q -F "host_key_checks=" "$share/bootstrap.sh" || ! grep -q -F 'while [ ! -f ' "$share/bootstrap.sh"; then
    e2e_fail "run: the guest bootstrap does not wait boundedly for the guest's host key"
  else
    local wait_line phase_line
    wait_line="$(grep -n -F "host_key_checks=" "$share/bootstrap.sh" | cut -d: -f1)"
    phase_line="$(grep -n -F "phase failed-no-host-key" "$share/bootstrap.sh" | cut -d: -f1)"
    if [[ -z "$wait_line" || -z "$phase_line" || "$wait_line" -ge "$phase_line" ]]; then
      e2e_fail "run: the guest bootstrap reports a missing host key before waiting for one"
    fi
  fi
  e2e_assert_arg "StrictHostKeyChecking=yes" "run: SSH host keys are strictly checked"
  e2e_assert_no_arg "StrictHostKeyChecking=no" "run: SSH host checking is never disabled"
  e2e_assert_no_arg "ssh-keyscan" "run: ssh-keyscan is never used"
  if ! grep -q "^ARG UserKnownHostsFile=$E2E_SHARE_ROOT/ssh\." "$E2E_LOG"; then
    e2e_fail "run: the SSH connection does not use an isolated per-run known_hosts"
  fi
  known_hosts="$(e2e_known_hosts_dir)"
  e2e_assert_file_contains "$known_hosts/known_hosts" "192.168.64.2 ssh-ed25519" "run: known_hosts pins the exact guest endpoint"
  e2e_assert_file_contains "$E2E_SAY_LOG" "ARG Daniel" "run: the closest Daniel voice is used"
  e2e_assert_output_contains "$out" "carries run=run-1 and completed=finish-setup" "run: the completion marker is reported"
  e2e_assert_output_contains "$out" "succeeded" "run: success is announced"
}

scenario_share_and_key_failures() {
  local out="$E2E_ROOT/share.out" status mode
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' FAKE_UTM_SHARE_ECHO="$E2E_ROOT/other" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "share association mismatch"
  e2e_assert_output_contains "$out" "share association cannot be verified" "share association mismatch: the error"
  e2e_assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status\nset-share\nquery-share' "share association mismatch: nothing boots"
  if [[ -s "$E2E_STDIN" ]]; then
    e2e_fail "share association mismatch: a password was read anyway"
  fi

  for mode in 'stale:refusing a stale record' 'badkey:only accepts ssh-ed25519' 'symlink:is a symbolic link'; do
    e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
    status="$(e2e_run "$out" $'p\n' FAKE_UTM_GUEST_MODE="${mode%%:*}" -- run --branch utm-test)"
    e2e_assert_status "$status" 1 "guest host key: ${mode%%:*}"
    e2e_assert_output_contains "$out" "${mode#*:}" "guest host key: ${mode%%:*}: the refusal"
    e2e_assert_no_action ssh "guest host key: ${mode%%:*}: nothing connects"
  done

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' FAKE_UTM_GUEST_MODE=partial -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "guest host key: partial write"
  e2e_assert_output_contains "$out" "no usable host key" "guest host key: partial write: the timeout"
  e2e_assert_no_action ssh "guest host key: partial write: nothing connects"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' FAKE_UTM_GUEST_MODE=none -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "guest host key: none"
  e2e_assert_output_contains "$out" "never started the fixed bootstrap" "guest host key: none: the share is never used"
  e2e_assert_output_contains "$out" "no key was accepted from any other source" "guest host key: none: no fallback"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' FAKE_UTM_GUEST_MODE=failed-phase -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "early bootstrap failure"
  e2e_assert_output_contains "$out" "stopped at 'failed-installer-fetch'" "early bootstrap failure: the phase is reported"
  e2e_assert_no_action ssh "early bootstrap failure: nothing connects"
}

scenario_monitor_outcomes() {
  local out="$E2E_ROOT/monitor.out" status started elapsed
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_FAIL"
  status="$(e2e_run "$out" $'p\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "bootstrap failure"
  e2e_assert_output_contains "$out" "installer-failed" "bootstrap failure: the guest phase is reported"
  e2e_assert_output_contains "$out" "failed in the guest" "bootstrap failure: the failure is announced"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_FINISH_FAIL"
  status="$(e2e_run "$out" $'p\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "finish failure"
  e2e_assert_output_contains "$out" "setup-failed" "finish failure: the guest phase is reported"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_STALE_MARKER"
  status="$(e2e_run "$out" $'p\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a marker that is not this run's"
  e2e_assert_output_contains "$out" "does not carry 'run=" "a marker that is not this run's: the refusal"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_MARKER_OVERRIDES_FAILURE"
  status="$(e2e_run "$out" $'p\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a success marker over a failed phase"
  e2e_assert_output_contains "$out" "never overrides a failed or unfinished phase" "a success marker over a failed phase: the refusal"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_STUCK"
  started=$SECONDS
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_MONITOR_TIMEOUT_SECONDS=2 -- run --branch utm-test)"
  elapsed=$((SECONDS - started))
  e2e_assert_status "$status" 3 "a run that never finishes"
  e2e_assert_output_contains "$out" "No finish marker appeared within 2 seconds" "a run that never finishes: the deadline is reported"
  if [[ "$elapsed" -gt 25 ]]; then
    e2e_fail "a run that never finishes: the deadline did not bound the wait (${elapsed}s)"
  fi

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_DOWN"
  started=$SECONDS
  status="$(e2e_run "$out" $'p\n' UTM_MACOS_E2E_MONITOR_TIMEOUT_SECONDS=2 -- run --branch utm-test)"
  elapsed=$((SECONDS - started))
  e2e_assert_status "$status" 3 "unreachable guest"
  e2e_assert_output_contains "$out" "host-key verification is never weakened" "unreachable guest: no weakening"
  e2e_assert_output_contains "$out" "timed out" "unreachable guest: the timeout is announced"
  if [[ "$elapsed" -gt 25 ]]; then
    e2e_fail "unreachable guest: the deadline did not bound the wait (${elapsed}s)"
  fi
}

scenario_recreate_and_status() {
  local out="$E2E_ROOT/recreate.out" status
  e2e_fixture "$VMS_WITH_TEST" "$STATE_WITH_TEST" "$SSH_OK"
  status="$(e2e_run "$out" $'n\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "recreate refused"
  e2e_assert_output_contains "$out" "Refused; nothing was changed" "recreate refused: the refusal"
  e2e_assert_actions $'host-info\nutm-version\nlist-vms' "recreate refused: nothing deleted or cloned"

  e2e_fixture "$VMS_WITH_TEST" "$STATE_WITH_TEST" "$SSH_OK"
  status="$(e2e_run "$out" $'y\np\n' -- run --branch utm-test --run-id run-2)"
  e2e_assert_status "$status" 0 "recreate accepted"
  e2e_assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nstop\nvm-status\ndelete\nlist-vms\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status\nset-share\nquery-share\nutmctl-start\nvm-status\nquery-ip\ntcp-probe\nshow-window\ninput-command-space\ninput-keystroke\ninput-scan-code\ninput-keystroke\ninput-scan-code\nssh\nssh\nssh' "recreate accepted: one fresh clone is provisioned"

  e2e_fixture "" "$STATE_BASELINE" "$SSH_OK"
  mkdir -p "$E2E_STATE_DIR/runs"
  printf '%s\n' "host log line for run-2" >"$E2E_STATE_DIR/runs/run-2.log"
  status="$(e2e_run "$out" "" -- status --run-id run-2)"
  e2e_assert_status "$status" 0 "status"
  e2e_assert_output_contains "$out" "host log line for run-2" "status: the tail of the run log"

  status="$(e2e_run "$out" "" -- status --run-id missing-run)"
  e2e_assert_status "$status" 1 "status of an unknown run"
  e2e_assert_output_contains "$out" "No host log for run" "status of an unknown run: the error"
}

scenario_clone_identification() {
  e2e_clone_refused "clone reports nothing" "no new virtual machine named 'utm-macos-test' appeared" "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK" FAKE_UTM_DUPLICATE_IGNORED=1
  e2e_clone_refused "an unrelated new VM" "no new virtual machine named 'utm-macos-test' appeared" "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK" FAKE_UTM_DUPLICATE_IGNORED=1 FAKE_UTM_DUPLICATE_EXTRA=$'other-2\tunrelated\tstopped'
  e2e_clone_refused "two candidate clones" "UTM lists 2 new virtual machines named 'utm-macos-test'" "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK" FAKE_UTM_DUPLICATE_EXTRA=$'fixture-vm-9\tutm-macos-test\tstopped'
  e2e_clone_refused "a running clone" "rather than stopped" "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK" FAKE_UTM_DUPLICATE_STATUS=started
  e2e_clone_refused "a duplicate that errors after cloning" "whether 'utm-macos-test' was created is unknown" "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK" FAKE_UTM_DUPLICATE_FAIL_AFTER=1
  e2e_clone_refused "an unreadable inventory after the duplicate" "could not be read back" "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK" FAKE_UTM_LIST_FAIL_IF_ID=fixture-vm-1
}

scenario_cleanup() {
  local out="$E2E_ROOT/cleanup.out" status share kept
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"

  share="$E2E_SHARE_ROOT/utm-macos-e2e.aaa111"
  e2e_managed_share "$share" "run-7" "fixture-vm-1"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 0 "cleanup"
  e2e_assert_missing "$share" "cleanup: the shared directory is gone"

  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 0 "cleanup twice"
  e2e_assert_output_contains "$out" "already gone" "cleanup twice: the second run is a no-op"

  status="$(e2e_run "$out" "" -- cleanup --share-dir "/")"
  e2e_assert_status "$status" 1 "cleanup of a foreign directory"
  e2e_assert_output_contains "$out" "Refusing to remove" "cleanup of a foreign directory: the refusal"

  share="$E2E_SHARE_ROOT/utm-macos-e2e.nomark"
  mkdir -p "$share" "$share/nested"
  chmod 700 "$share"
  printf '%s\n' "irreplaceable" >"$share/nested/user-data"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 1 "cleanup of an owned directory with no marker"
  e2e_assert_output_contains "$out" "carries no regular run-marker" "cleanup of an owned directory with no marker: the refusal"
  e2e_assert_dir_exists "$share/nested" "cleanup of an owned directory with no marker: the data survives"

  share="$E2E_ROOT/other-root/utm-macos-e2e.aaa222"
  e2e_managed_share "$share"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 1 "cleanup outside the shared-directory root"
  e2e_assert_output_contains "$out" "not directly under the workflow's shared-directory root" "cleanup outside the shared-directory root: the refusal"
  e2e_assert_dir_exists "$share" "cleanup outside the shared-directory root: nothing removed"

  share="$E2E_SHARE_ROOT/utm-macos-e2e.symlin"
  e2e_managed_share "$E2E_ROOT/symlink-target"
  ln -s "$E2E_ROOT/symlink-target" "$share"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 1 "cleanup of a symlink"
  e2e_assert_output_contains "$out" "symbolic link" "cleanup of a symlink: the refusal"
  e2e_assert_dir_exists "$E2E_ROOT/symlink-target" "cleanup of a symlink: the target survives"

  share="$E2E_SHARE_ROOT/utm-macos-e2e.wide01"
  e2e_managed_share "$share"
  chmod 755 "$share"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 1 "cleanup of a directory that is not private"
  e2e_assert_output_contains "$out" "not private (mode 0700)" "cleanup of a directory that is not private: the refusal"
  e2e_assert_dir_exists "$share" "cleanup of a directory that is not private: nothing removed"

  share="$E2E_SHARE_ROOT/utm-macos-e2e.badmrk"
  e2e_managed_share "$share"
  printf '%s\n' "notes" >"$share/run-marker"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 1 "cleanup with a malformed marker"
  e2e_assert_output_contains "$out" "not a run id this workflow writes" "cleanup with a malformed marker: the refusal"
  e2e_assert_dir_exists "$share" "cleanup with a malformed marker: nothing removed"

  share="$E2E_SHARE_ROOT/ssh.aaa333"
  mkdir -p "$share"
  chmod 700 "$share"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$share")"
  e2e_assert_status "$status" 1 "cleanup of a known_hosts directory with no known_hosts"
  e2e_assert_output_contains "$out" "carries no regular known_hosts" "cleanup of a known_hosts directory with no known_hosts: the refusal"
  e2e_assert_dir_exists "$share" "cleanup of a known_hosts directory with no known_hosts: nothing removed"
  e2e_managed_known_hosts "$E2E_SHARE_ROOT/ssh.aaa444"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$E2E_SHARE_ROOT/ssh.aaa444")"
  e2e_assert_status "$status" 0 "cleanup of a managed known_hosts directory"
  e2e_assert_missing "$E2E_SHARE_ROOT/ssh.aaa444" "cleanup of a managed known_hosts directory: it is gone"

  e2e_managed_share "$E2E_SHARE_ROOT/utm-macos-e2e.run001" "run-a" "clone-a"
  kept="$E2E_SHARE_ROOT/utm-macos-e2e.run002"
  e2e_managed_share "$kept" "run-b" "clone-b"
  status="$(e2e_run "$out" "" -- cleanup --share-dir "$E2E_SHARE_ROOT/utm-macos-e2e.run001")"
  e2e_assert_status "$status" 0 "cleanup of one run"
  e2e_assert_missing "$E2E_SHARE_ROOT/utm-macos-e2e.run001" "cleanup of one run: that run is gone"
  e2e_assert_dir_exists "$kept" "cleanup of one run: another run's directory is untouched"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 0 "run without keeping the share"
  e2e_assert_no_entries "$E2E_SHARE_ROOT" "utm-macos-e2e." "run: the shared directory is removed after success"
  e2e_assert_no_entries "$E2E_SHARE_ROOT" "ssh." "run: the per-run known_hosts directory is removed after success"
}

scenario_usage
scenario_gates
scenario_timing_knobs
scenario_ssh_key_selection
scenario_happy_path
scenario_share_and_key_failures
scenario_guest_input_and_share_readback
scenario_command_space_refused
scenario_share_readback_identity
scenario_share_root_restrictions
scenario_probe_and_gui_wait
scenario_monitor_outcomes
scenario_recreate_and_status
scenario_clone_identification
scenario_cleanup

e2e_report
