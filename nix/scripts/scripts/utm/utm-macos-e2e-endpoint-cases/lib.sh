#!/bin/bash
# Scenarios for the one record the guest publishes through the per-run share:
# the fixed bootstrap that asks the guest's own sshd for a host key and then
# publishes that key with the address its default route gives it, every way the
# host refuses a record, and the monitor's own remote command replayed for real.
#shellcheck disable=SC2154

#shellcheck disable=SC2329
scenario_guest_bootstrap_endpoint() {
  local out="$E2E_ROOT/bootstrap.out" status share trigger_line wait_line record_line write_line
  local pk_mid='PRIVATE' pk_last='KEY'
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' -- run --branch utm-test --keep-share)"
  e2e_assert_status "$status" 0 "the fixed guest bootstrap"
  share="$(e2e_share_dir)"
  if [[ -z "$share" ]]; then
    e2e_fail "the fixed guest bootstrap: no per-run shared directory was kept"
    return 0
  fi
  if grep -q -F "BEGIN OPENSSH $pk_mid $pk_last" "$share/bootstrap.sh"; then
    e2e_fail "the fixed guest bootstrap: the payload carries private key material"
  fi
  e2e_assert_file_contains "$share/bootstrap.sh" "/dev/tcp/127.0.0.1/" "the fixed guest bootstrap: it asks its own localhost sshd for a host key"
  e2e_assert_file_contains "$share/bootstrap.sh" "sshd_trigger_checks=" "the fixed guest bootstrap: the localhost connection is bounded"
  e2e_assert_file_contains "$share/bootstrap.sh" "route -n get default" "the fixed guest bootstrap: the address comes from the guest's own default route"
  e2e_assert_file_contains "$share/bootstrap.sh" "ipv4_usable" "the fixed guest bootstrap: the published address is validated in the guest"
  e2e_assert_file_contains "$share/bootstrap.sh" "guest-endpoint.tmp" "the fixed guest bootstrap: the record is written under a temporary name"
  e2e_assert_file_contains "$share/bootstrap.sh" "guest-endpoint.out" "the fixed guest bootstrap: the record is renamed into place"
  trigger_line="$(grep -n -F 'sshd-triggering' "$share/bootstrap.sh" | cut -d: -f1)"
  wait_line="$(grep -n -F 'endpoint-waiting' "$share/bootstrap.sh" | cut -d: -f1)"
  record_line="$(grep -n -F 'guest-endpoint.tmp' "$share/bootstrap.sh" | head -n 1 | cut -d: -f1)"
  if [[ -z "$trigger_line" || -z "$wait_line" || -z "$record_line" || "$trigger_line" -ge "$wait_line" || "$wait_line" -ge "$record_line" ]]; then
    e2e_fail "the fixed guest bootstrap: the localhost trigger, the endpoint wait and the publish are not in that order ($trigger_line/$wait_line/$record_line)"
  fi
  write_line="$(grep -n -F 'phase installer-fetching' "$share/bootstrap.sh" | cut -d: -f1)"
  if [[ -z "$write_line" || "$record_line" -ge "$write_line" ]]; then
    e2e_fail "the fixed guest bootstrap: the endpoint is not published before the installer runs ($record_line/$write_line)"
  fi
  if ! grep -q -F "keys-installing" "$share/bootstrap.sh"; then
    e2e_fail "the fixed guest bootstrap: it does not report installing the authorized keys"
  fi
  if grep -q -F "ssh-keyscan" "$share/bootstrap.sh"; then
    e2e_fail "the fixed guest bootstrap: it must never reach for ssh-keyscan"
  fi
  e2e_assert_output_contains "$out" "The guest published its endpoint 192.168.64.2 and its own host public key" "the fixed guest bootstrap: the host reads the address and the key from the share alone"
}

#shellcheck disable=SC2329
scenario_endpoint_record_refusals() {
  local out="$E2E_ROOT/endpoint.out" status mode
  for mode in \
    'stale:refusing a stale record' \
    'badkey:only accepts ssh-ed25519' \
    'symlink:is a symbolic link' \
    'no-address:where an address=<ipv4> line is expected' \
    'loopback:is not a usable IPv4 address' \
    'link-local:is not a usable IPv4 address' \
    'unspecified:is not a usable IPv4 address' \
    'malformed:is not a usable IPv4 address'; do
    e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
    status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_GUEST_MODE="${mode%%:*}" -- run --branch utm-test)"
    e2e_assert_status "$status" 1 "endpoint record: ${mode%%:*}"
    e2e_assert_output_contains "$out" "${mode#*:}" "endpoint record: ${mode%%:*}: the refusal"
    e2e_assert_no_action ssh "endpoint record: ${mode%%:*}: nothing connects"
  done

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_GUEST_MODE=partial -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "endpoint record: a write that never finished"
  e2e_assert_output_contains "$out" "no usable endpoint record" "endpoint record: a write that never finished: the timeout"
  e2e_assert_no_action ssh "endpoint record: a write that never finished: nothing connects"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_GUEST_MODE=none -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "endpoint record: the guest never starts"
  e2e_assert_output_contains "$out" "never started the fixed bootstrap" "endpoint record: the guest never starts: the share is never used"
  e2e_assert_output_contains "$out" "no address or key was accepted from any other source" "endpoint record: the guest never starts: no fallback"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_GUEST_MODE=failed-phase -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "endpoint record: the bootstrap fails first"
  e2e_assert_output_contains "$out" "stopped at 'failed-installer-fetch'" "endpoint record: the bootstrap fails first: the phase is reported"
  e2e_assert_no_action ssh "endpoint record: the bootstrap fails first: nothing connects"
}

# The monitor's own remote command is replayed by a real shell against fixture
# directories, because a command that cannot report a phase without a log that
# does not exist yet turns a reported guest failure into a transport failure.
#shellcheck disable=SC2329
scenario_monitor_probe_command() {
  local out="$E2E_ROOT/probe.out" status cmd share_dir run_dir share_name run_name probe_out probe_status
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' -- run --branch utm-test --run-id run-4)"
  e2e_assert_status "$status" 0 "the run whose monitor command is replayed"
  cmd="$(e2e_last_ssh_arg)"
  case "$cmd" in
  *"bootstrap.phase"*"finish-setup.log"*) ;;
  *)
    e2e_fail "the monitor's remote command no longer reports the guest's phases and logs: '$cmd'"
    return 0
    ;;
  esac
  share_name="${cmd#*'/Volumes/My Shared Files/'}"
  share_name="${share_name%%/*}"
  run_name="${cmd#*'/Users/test/utm-test-runs/'}"
  run_name="${run_name%%/*}"
  if [[ -z "$share_name" || -z "$run_name" || "$share_name" == "$cmd" || "$run_name" == "$cmd" ]]; then
    e2e_fail "the monitor's remote command does not name the guest share directory and the guest run directory: '$cmd'"
    return 0
  fi
  share_dir="$E2E_ROOT/probe/guest-share"
  run_dir="$E2E_ROOT/probe/guest-run"
  mkdir -p "$share_dir/$share_name" "$run_dir/$run_name"
  cmd="${cmd//\/Volumes\/My Shared Files/$share_dir}"
  cmd="${cmd//\/Users\/test\/utm-test-runs/$run_dir}"
  probe_out="$E2E_ROOT/probe/shell.out"
  printf 'failed-installer-fetch\n' >"$share_dir/$share_name/bootstrap.phase"
  printf '%s\n' 'could not fetch darwin-install.sh for branch utm-test' >"$share_dir/$share_name/bootstrap.log"
  probe_status=0
  bash -c "$cmd" >"$probe_out" 2>&1 || probe_status=$?
  e2e_assert_status "$probe_status" 0 "the remote command with no finish-setup.log"
  e2e_assert_output_contains "$probe_out" "bootstrap=failed-installer-fetch" "the remote command still prints the guest's phases without a finish log"
  e2e_assert_output_contains "$probe_out" "finish=unknown" "the remote command reports an absent finish phase as unknown"
  e2e_assert_output_contains "$probe_out" "ok=no" "the remote command reports no completion marker"
  e2e_assert_output_contains "$probe_out" "could not fetch darwin-install.sh" "the remote command prints the bootstrap log it does have"

  printf 'setup-running\n' >"$run_dir/$run_name/phase"
  probe_status=0
  bash -c "$cmd" >"$probe_out" 2>&1 || probe_status=$?
  e2e_assert_status "$probe_status" 0 "the remote command with a finish phase and still no finish log"
  e2e_assert_output_contains "$probe_out" "finish=setup-running" "the remote command reports the finish phase it reads"

  printf 'run=run-4\ncompleted=finish-setup\n' >"$run_dir/$run_name/finish-setup.ok"
  probe_status=0
  bash -c "$cmd" >"$probe_out" 2>&1 || probe_status=$?
  e2e_assert_status "$probe_status" 0 "the remote command with this run's marker"
  e2e_assert_output_contains "$probe_out" "ok=yes" "the remote command reports this run's marker as valid"

  printf 'run=other-run\ncompleted=finish-setup\n' >"$run_dir/$run_name/finish-setup.ok"
  probe_status=0
  bash -c "$cmd" >"$probe_out" 2>&1 || probe_status=$?
  e2e_assert_status "$probe_status" 0 "the remote command with another run's marker"
  e2e_assert_output_contains "$probe_out" "ok=invalid" "the remote command reports another run's marker as invalid"
}
