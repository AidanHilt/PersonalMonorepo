#!/bin/bash
# Harness for utm-macos-test: the fixture osascript and utmctl below are the
# only UTM it talks to, and the only source of host facts.

set -uo pipefail

#include utm-macos-test-harness

VMS_TEMPLATE=$'tmpl-1\tutm-macos-template\tstopped'
VMS_BOTH_STOPPED=$'tmpl-1\tutm-macos-template\tstopped\ntest-1\tutm-macos-test\tstopped'
VMS_BOTH_STARTED=$'tmpl-1\tutm-macos-template\tstarted\ntest-1\tutm-macos-test\tstarted'
VMS_TEST_RUNNING=$'tmpl-1\tutm-macos-template\tstopped\ntest-1\tutm-macos-test\tstarted'

STATE_BASELINE=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_baseline=installed'
STATE_TEST=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_baseline=installed\ntest_name=utm-macos-test\ntest_id=test-1\ntest_provision=pending'
STATE_PROVISIONED=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_baseline=installed\ntest_name=utm-macos-test\ntest_id=test-1\ntest_provision=done'
STATE_NO_BASELINE=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1'
STATE_LEGACY=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=true\ntest_name=utm-macos-test\ntest_id=test-1'
STATE_TEMPLATE_AS_TEST=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=test-1\ntemplate_baseline=installed\ntest_name=utm-macos-test\ntest_id=test-1\ntest_provision=pending'

harness_init

scenario_usage() {
  local out="$ROOT/usage.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" -- --help)"
  assert_status "$status" 0 "--help"
  assert_output_contains "$out" "provision-vm" "--help: the provision-vm command"
  assert_output_contains "$out" "UTM 5.0.9" "--help: the minimum UTM version"
  assert_actions "" "--help: no automation call"

  status="$(run_script "$out" "")"
  assert_status "$status" 2 "no command"
  assert_output_contains "$out" "Missing required argument: COMMAND" "no command: the parse error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$ROOT/x.ipsw")"
  assert_status "$status" 2 "--ipsw-path is refused"
  assert_output_contains "$out" "Unknown option: --ipsw-path" "--ipsw-path is refused: the error"
  assert_no_action create-template-vm "--ipsw-path is refused: nothing created"
}

scenario_argument_validation() {
  local out="$ROOT/args.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" -- create-template --memory-mib 0)"
  assert_status "$status" 2 "zero memory"
  assert_output_contains "$out" "--memory-mib must be a positive integer" "zero memory: the error"

  status="$(run_script "$out" "" -- create-template --cpu-cores -2)"
  assert_status "$status" 2 "negative cores"
  assert_output_contains "$out" "--cpu-cores must be a positive integer" "negative cores: the error"

  status="$(run_script "$out" "" -- create-vm extra)"
  assert_status "$status" 2 "unexpected argument"
  assert_output_contains "$out" "Unexpected argument: extra" "unexpected argument: the parse error"
  assert_no_action create-template-vm "argument validation: nothing created"
}

scenario_host_guards() {
  local out="$ROOT/host.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_ARCH=x86_64 -- create-template)"
  assert_status "$status" 1 "intel host"
  assert_output_contains "$out" "needs Apple Silicon" "intel host: the error"
  assert_no_action create-template-vm "intel host: nothing created"

  status="$(run_script "$out" "" FAKE_UTM_OS_VERSION=26.6.2 -- create-template)"
  assert_status "$status" 1 "host one major behind"
  assert_output_contains "$out" "needs macOS 27 or newer" "host one major behind: the error"
  assert_no_action create-template-vm "host one major behind: nothing created"

  status="$(run_script "$out" "" FAKE_UTM_UTM_VERSION= -- create-template)"
  assert_status "$status" 1 "UTM without automation"
  assert_output_contains "$out" "does not support AppleScript automation" "UTM without automation: the error"
}

scenario_host_fact_separators() {
  local out="$ROOT/facts.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r10\rmacOS\r27.3.1' -- create-template)"
  assert_status "$status" 0 "carriage-return host facts"
  assert_output_contains "$out" "Host: macOS 27.3.1 on arm64, UTM 5.0.9" "carriage-return host facts: all four facts are read"
  assert_arg "5" "carriage-return host facts: half of 10 physical cores"

  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r\n8\r\nmacOS\r\n27.3.1' -- create-template)"
  assert_status "$status" 0 "CRLF host facts"
  assert_output_contains "$out" "Host: macOS 27.3.1 on arm64, UTM 5.0.9" "CRLF host facts: all four facts are read"
  assert_arg "4" "CRLF host facts: half of 8 physical cores"

  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_HOST_REPLY=$'x86_64\r10\rmacOS\r27.3.1' -- create-template)"
  assert_status "$status" 1 "carriage-return host facts on Intel"
  assert_output_contains "$out" "needs Apple Silicon" "carriage-return host facts on Intel: the error"
  assert_no_action create-template-vm "carriage-return host facts on Intel: nothing created"

  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r10\rmacOS\r26.6.2' -- create-template)"
  assert_status "$status" 1 "carriage-return host facts one major behind"
  assert_output_contains "$out" "needs macOS 27 or newer" "carriage-return host facts one major behind: the error"
  assert_no_action create-template-vm "carriage-return host facts one major behind: nothing created"

  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r10\rmacOS' -- create-template)"
  assert_status "$status" 1 "three host facts"
  assert_output_contains "$out" "3 host facts where four are expected" "three host facts: the error"
  assert_no_action create-template-vm "three host facts: nothing created"

  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_HOST_REPLY=$'arm64\r10\rmacOS\r27.3.1\rextra' -- create-template)"
  assert_status "$status" 1 "five host facts"
  assert_output_contains "$out" "5 host facts where four are expected" "five host facts: the error"
  assert_no_action create-template-vm "five host facts: nothing created"
}

scenario_capability() {
  local out="$ROOT/capability.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_UTM_VERSION=5.0.2 -- create-template)"
  assert_status "$status" 1 "create-template on UTM 5.0.2"
  assert_output_contains "$out" "needs UTM 5.0.9 or newer" "create-template on UTM 5.0.2: the error"
  assert_no_action create-template-vm "create-template on UTM 5.0.2: nothing created"

  fixture "$VMS_TEMPLATE" "false:1" "$STATE_BASELINE"
  status="$(run_script "$out" "" FAKE_UTM_UTM_VERSION=4.7.5 -- create-vm)"
  assert_status "$status" 1 "create-vm on UTM 4"
  assert_output_contains "$out" "needs UTM 5.0.9 or newer" "create-vm on UTM 4: the error"
  assert_no_action duplicate "create-vm on UTM 4: nothing cloned"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'y\n' FAKE_UTM_UTM_VERSION=4.7.5 -- destroy)"
  assert_status "$status" 0 "destroy on UTM 4"
  assert_actions $'list-vms\nvm-status\ndelete\nlist-vms' "destroy on UTM 4: management still works"
  assert_state_lacks "test_id=test-1" "destroy on UTM 4: state cleared"
}

scenario_create_template() {
  local out="$ROOT/create.out" status
  fixture "" "true:0 true:0.5 false:1"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 0 "create-template"
  assert_actions $'host-info\nutm-version\nlist-vms\ncreate-template-vm\ninstall\ninstall-state\ninstall-state\ninstall-state\nvm-status' "create-template"
  assert_arg "utm-macos-template" "create-template: default template name"
  assert_arg "8192" "create-template: default memory"
  assert_arg "4" "create-template: half of 8 physical cores"
  assert_arg "65536" "create-template: default disk"
  assert_script_contains "backend:apple" "create-template: the Apple backend selector"
  assert_script_contains "os:macOS" "create-template: the macOS OS selector"
  assert_script_contains "configuration:vmConfiguration" "create-template: properties carry the configuration"
  assert_script_contains '    set vmConfiguration to {name:vmName, os:macOS, memory:memoryMiB, cpu cores:cpuCount, drives:{{guest size:diskMiB}}}' "create-template: the configuration record is built inside the UTM tell block"
  if grep -q -x -F -- '  set vmConfiguration to {name:vmName, os:macOS, memory:memoryMiB, cpu cores:cpuCount, drives:{{guest size:diskMiB}}}' "$SCRIPT_LOG"; then
    fail "create-template: the configuration record is built outside the UTM tell block, where its os:macOS and guest size terms are not recognized"
  fi
  assert_script_contains "drives:{{guest size:diskMiB}}" "create-template: the drive size"
  assert_script_contains "query install" "create-template: the install is queried"
  if grep -q "macRecoveryIpsw" "$SCRIPT_LOG"; then
    fail "create-template: the AppleScript still asks UTM for a recovery image"
  fi
  assert_state_has "state_version=2" "create-template: the state schema version"
  assert_state_has "template_baseline=installed" "create-template: the never-booted baseline is recorded"
  assert_output_contains "$out" "downloads the latest compatible Apple image" "create-template: the download is described"
  assert_output_contains "$out" "never-booted template is recorded as the baseline" "create-template: readiness is claimed"
  assert_output_contains "$out" "Nothing boots this template" "create-template: the template is never booted"
  assert_no_action start "create-template: nothing boots the template"

  fixture "" "false:1" "" ""
  status="$(run_script "$out" "" FAKE_UTM_CPUS=1 -- create-template)"
  assert_status "$status" 0 "single core host"
  assert_arg "1" "single core host: cores clamp to 1"
}

scenario_create_template_protection() {
  local out="$ROOT/protect.out" status
  fixture $'other-1\tutm-macos-template\tstopped' "false:1"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 1 "unmanaged name collision"
  assert_output_contains "$out" "already exists (other-1)" "unmanaged name collision: the error"
  assert_no_action create-template-vm "unmanaged name collision: nothing created"

  fixture $'other-1\tutm-macos-template\tstopped\nother-2\tutm-macos-template\tstopped' "false:1"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 1 "ambiguous name"
  assert_output_contains "$out" "More than one UTM virtual machine" "ambiguous name: the error"

  fixture "$VMS_TEMPLATE" "false:1" "$STATE_BASELINE"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 1 "template already recorded"
  assert_output_contains "$out" "is never overwritten" "template already recorded: the error"
  assert_no_action create-template-vm "template already recorded: nothing created"

  fixture "" "false:1" "$STATE_LEGACY"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 1 "legacy state"
  assert_output_contains "$out" "records 'template_prepared'" "legacy state: the error"
  assert_output_contains "$out" "not a pristine baseline" "legacy state: the reason"
  assert_no_action create-template-vm "legacy state: nothing created"
}

scenario_install_outcomes() {
  local out="$ROOT/install.out" status
  fixture "" "true:0.1 fail"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 1 "install query failure"
  assert_output_contains "$out" "install status of template utm-macos-template (fixture-vm-1) could not be read" "install query failure: the status is reported as unknown"
  assert_output_contains "$out" "may still be running" "install query failure: the install might continue"
  assert_output_lacks "$out" "was not installed into it" "install query failure: an unreadable query is not reported as a finished-failed install"
  assert_state_has "template_id=fixture-vm-1" "install query failure: the created template is still recorded"
  assert_state_lacks "template_baseline=installed" "install query failure: no baseline is recorded"
  assert_no_action delete "install query failure: the template is not deleted"
  assert_no_action start "install query failure: nothing boots the template"

  fixture "" "true:0.5 false:0.4"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 1 "install aborted"
  assert_output_contains "$out" "stopped at progress '0.4' without completing" "install aborted: the error"
  assert_output_contains "$out" "stopped before completing" "install aborted: a stopped-early install is reported as such"
  assert_output_lacks "$out" "could not be read" "install aborted: a stopped-early install is not an unreadable query"
  assert_state_lacks "template_baseline=installed" "install aborted: no baseline is recorded"
  assert_no_action delete "install aborted: the template is not deleted"
  assert_no_action start "install aborted: nothing boots the template"

  fixture "" "true:1 true:1 true:1"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 1 "install still running"
  assert_output_contains "$out" "had not finished after 3 install-state checks" "install still running: the error"
  assert_output_lacks "$out" "could not be read" "install still running: a still-running install is not an unreadable query"
  assert_state_lacks "template_baseline=installed" "install still running: no baseline is recorded"
  assert_no_action delete "install still running: the template is not deleted"
  assert_no_action start "install still running: nothing boots the template"

  fixture "" "true:0.2 true:0.4 false:1.0"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 0 "install finishing between checks"
  assert_output_contains "$out" "install progress: 0.4" "install finishing between checks: progress is reported"
  assert_state_has "template_baseline=installed" "install finishing between checks: the baseline is recorded"
  assert_script_contains '    set installingText to (installing of installState) as text' "install finishing between checks: installing is read inside the UTM tell block"
  assert_script_contains '    set progressText to (progress of installState) as text' "install finishing between checks: progress is read inside the UTM tell block"
  assert_script_contains '    return installingText & tab & progressText' "install finishing between checks: the tab-separated interface is returned inside the UTM tell block"
  if grep -q -E '^  [^ ].*of installState' "$SCRIPT_LOG"; then
    fail "install finishing between checks: the install state record is never dereferenced outside the UTM tell block"
  fi
}

scenario_legacy_state_fails_closed() {
  local out="$ROOT/legacy.out" status
  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_LEGACY"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 1 "destroy with legacy state"
  assert_output_contains "$out" "cannot read" "destroy with legacy state: the error"
  assert_no_action delete "destroy with legacy state: nothing deleted"
  assert_state_has "template_prepared=true" "destroy with legacy state: the file is left alone"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_LEGACY"
  status="$(run_script "$out" "" -- provision-vm)"
  assert_status "$status" 1 "provision-vm with legacy state"
  assert_no_action utmctl-start "provision-vm with legacy state: nothing provisioned"

  fixture "$VMS_TEMPLATE" "false:1" "$STATE_NO_BASELINE"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm without a recorded baseline"
  assert_output_contains "$out" "not recorded as an installed, never-booted baseline" "create-vm without a recorded baseline: the error"
  assert_no_action duplicate "create-vm without a recorded baseline: nothing cloned"
}

scenario_create_vm() {
  local out="$ROOT/create-vm.out" status
  fixture $'tmpl-1\tutm-macos-template\tstopped\nstranger\tutm-macos-test\tstopped' "false:1" "$STATE_BASELINE"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm with an unmanaged name collision"
  assert_output_contains "$out" "already exists (stranger)" "create-vm collision: the error"
  assert_no_action duplicate "create-vm collision: nothing cloned"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm with a managed test VM"
  assert_output_contains "$out" "is already recorded" "create-vm already managed: the error"
  assert_no_action duplicate "create-vm already managed: nothing cloned"

  fixture "$VMS_TEMPLATE" "false:1" "$STATE_BASELINE"
  status="$(run_script "$out" "" -- create-vm --vm-name "utm-macos-test copy")"
  assert_status "$status" 0 "create-vm"
  assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status' "create-vm"
  assert_arg "tmpl-1" "create-vm: the template id"
  assert_arg "utm-macos-test copy" "create-vm: the overridden name"
  assert_script_contains 'duplicate (first virtual machine whose id is sourceId) with properties {configuration:{name:newName}}' "create-vm: the duplicate acts on the source id with the target name"
  if grep -q 'set newVm' "$SCRIPT_LOG"; then
    fail "create-vm: the duplicate's missing return value is captured"
  fi
  assert_state_has "test_id=fixture-vm-1" "create-vm: recorded id"
  assert_state_has "test_provision=pending" "create-vm: the clone still needs its first boot"
}

scenario_clone_identification() {
  assert_clone_refused "clone reports nothing" "no new virtual machine named 'utm-macos-test' appeared" "$VMS_TEMPLATE" "$STATE_BASELINE" FAKE_UTM_DUPLICATE_IGNORED=1
  assert_clone_refused "an unrelated new VM" "no new virtual machine named 'utm-macos-test' appeared" "$VMS_TEMPLATE" "$STATE_BASELINE" FAKE_UTM_DUPLICATE_IGNORED=1 FAKE_UTM_DUPLICATE_EXTRA=$'other-2\tunrelated\tstopped'
  assert_vm_ids "tmpl-1 other-2" "an unrelated new VM: the unrelated VM is untouched"
  assert_clone_refused "two candidate clones" "UTM lists 2 new virtual machines named 'utm-macos-test'" "$VMS_TEMPLATE" "$STATE_BASELINE" FAKE_UTM_DUPLICATE_EXTRA=$'fixture-vm-9\tutm-macos-test\tstopped'
  assert_clone_refused "a running clone" "rather than stopped" "$VMS_TEMPLATE" "$STATE_BASELINE" FAKE_UTM_DUPLICATE_STATUS=started
  assert_clone_refused "a clone reusing a recorded id" "no new virtual machine named 'utm-macos-test' appeared" $'tmpl-1\tutm-macos-template\tstopped\nother-1\tother\tstopped' "$STATE_BASELINE" FAKE_UTM_DUPLICATE_ID=other-1
  assert_clone_refused "a duplicate that errors after cloning" "whether 'utm-macos-test' was created is unknown" "$VMS_TEMPLATE" "$STATE_BASELINE" FAKE_UTM_DUPLICATE_FAIL_AFTER=1
  assert_vm_ids "tmpl-1 fixture-vm-1" "a duplicate that errors after cloning: the orphan is left alone"
  assert_clone_refused "an unreadable inventory after the duplicate" "could not be read back" "$VMS_TEMPLATE" "$STATE_BASELINE" FAKE_UTM_LIST_FAIL_IF_ID=fixture-vm-1
  assert_clone_refused "a renamed template" "instead of 'utm-macos-template'" "$VMS_TEMPLATE" "$STATE_BASELINE" FAKE_UTM_DUPLICATE_RENAME_SOURCE=1
}

scenario_provision_vm() {
  local out="$ROOT/provision.out" status
  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'Sup3rSecret!\n' -- provision-vm)"
  assert_status "$status" 0 "provision-vm"
  assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nutmctl-start\nvm-status' "provision-vm"
  assert_arg "start" "provision-vm: the utmctl subcommand"
  assert_arg "test-1" "provision-vm: the recorded test VM id"
  assert_arg "test" "provision-vm: the provisioned user"
  assert_arg "--provision-password-stdin" "provision-vm: the password arrives on stdin"
  assert_arg "--provision-auto-login" "provision-vm: auto-login is requested"
  assert_arg "--provision-ssh" "provision-vm: Remote Login is requested"
  assert_file_is "$STDIN_FILE" "Sup3rSecret!" "provision-vm: utmctl reads the password from stdin"
  assert_state_has "test_provision=done" "provision-vm: the first boot is recorded as done"
  assert_output_contains "$out" "password is unchanged" "provision-vm: the password stays available for sudo"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script_traced "$out" $'TraceSecret-42\n' -- provision-vm)"
  assert_status "$status" 0 "provision-vm under xtrace"
  assert_output_lacks "$out.stderr" "TraceSecret-42" "provision-vm under xtrace: the password is absent from the trace"
  assert_output_lacks "$out" "TraceSecret-42" "provision-vm under xtrace: the password is absent from stdout"
  assert_output_lacks "$LOG" "TraceSecret-42" "provision-vm under xtrace: the password is absent from argv"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PROVISIONED"
  status="$(run_script "$out" $'x\n' -- provision-vm)"
  assert_status "$status" 1 "provision-vm twice"
  assert_output_contains "$out" "never attempted twice" "provision-vm twice: the error"
  assert_no_action utmctl-start "provision-vm twice: nothing provisioned"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_BOTH_FAILED"
  status="$(run_script "$out" $'x\n' -- provision-vm)"
  assert_status "$status" 1 "provision-vm after a failed attempt"
  assert_output_contains "$out" "is never retried" "provision-vm after a failed attempt: the error"
  assert_no_action utmctl-start "provision-vm after a failed attempt: nothing provisioned"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'x\n' -- provision-vm)"
  assert_status "$status" 1 "provision-vm on a booted clone"
  assert_output_contains "$out" "no longer a fresh clone" "provision-vm on a booted clone: the error"
  assert_no_action utmctl-start "provision-vm on a booted clone: nothing provisioned"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'Sup3rSecret!\n' FAKE_UTMCTL_STATUS=7 -- provision-vm)"
  assert_status "$status" 1 "utmctl failure"
  assert_output_contains "$out" "never retried automatically" "utmctl failure: the error"
  assert_state_has "test_provision=failed" "utmctl failure: the failure is recorded"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEMPLATE_AS_TEST"
  status="$(run_script "$out" $'x\n' -- provision-vm)"
  assert_status "$status" 1 "provision-vm pointed at the template"
  assert_output_contains "$out" "refusing to provision the template" "provision-vm pointed at the template: the error"
  assert_no_action utmctl-start "provision-vm pointed at the template: nothing provisioned"
}

scenario_start_vm_and_ip() {
  local out="$ROOT/start.out" status
  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 1 "start-vm on an unprovisioned clone"
  assert_output_contains "$out" "has never been provisioned" "start-vm on an unprovisioned clone: the error"
  assert_no_action start "start-vm on an unprovisioned clone: nothing started"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PROVISIONED"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 0 "start-vm"
  assert_actions $'list-vms\nvm-status\nstart\nvm-status' "start-vm"
  assert_arg "test-1" "start-vm: the recorded test VM id"
  assert_output_contains "$out" "is started" "start-vm: the report"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PROVISIONED"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 0 "start-vm on a running VM"
  assert_no_action start "start-vm on a running VM: nothing started"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PROVISIONED" "fe80::1,192.168.64.2"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 0 "vm-ip"
  assert_output_is "$out" "192.168.64.2" "vm-ip: only the IPv4 address reaches stdout"
  assert_script_contains "query ip (first virtual machine whose id is targetId)" "vm-ip: the ip query"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PROVISIONED" "none 192.168.64.9"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 0 "vm-ip after waiting"
  assert_output_is "$out" "192.168.64.9" "vm-ip after waiting: the address appears once UTM reports it"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PROVISIONED" "192.168.64.2"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip on a stopped VM"
  assert_output_contains "$out" "before asking UTM for its address" "vm-ip on a stopped VM: the error"
  assert_no_action query-ip "vm-ip on a stopped VM: no address query"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PROVISIONED" "fail fail"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip with an unsupported query"
  assert_output_contains "$out" "cannot report IP addresses" "vm-ip with an unsupported query: the error"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PROVISIONED" "none none"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip without an address"
  assert_output_contains "$out" "reported no IPv4 address" "vm-ip without an address: the error"
  assert_output_contains "$out" "never weaken SSH host verification" "vm-ip without an address: host verification is not compromised"
}

scenario_destroy_and_recreate() {
  local out="$ROOT/destroy.out" status
  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'n\n' -- destroy)"
  assert_status "$status" 1 "destroy refused"
  assert_output_contains "$out" "Refused; nothing was changed" "destroy refused: the refusal"
  assert_output_contains "$out" "Target: test VM utm-macos-test (test-1)" "destroy refused: the target is printed"
  assert_no_action delete "destroy refused: no delete"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 0 "destroy a running test VM"
  assert_actions $'list-vms\nvm-status\nstop\nvm-status\ndelete\nlist-vms' "destroy a running test VM"
  assert_vm_ids "tmpl-1" "destroy a running test VM: the template survives"
  assert_state_lacks "test_id=test-1" "destroy a running test VM: state cleared"
  assert_state_has "template_baseline=installed" "destroy a running test VM: the template stays recorded"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'y\n' FAKE_UTM_STOP_IGNORED=1 -- destroy)"
  assert_status "$status" 1 "stop ignored"
  assert_output_contains "$out" "did not stop" "stop ignored: the error"
  assert_no_action delete "stop ignored: no delete"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'y\n' FAKE_UTM_DELETE_IGNORED=1 -- destroy)"
  assert_status "$status" 1 "delete ignored"
  assert_output_contains "$out" "still lists it" "delete ignored: the error"
  assert_state_has "test_id=test-1" "delete ignored: state intact"

  fixture "$VMS_TEST_RUNNING" "false:1" "$STATE_TEST"
  status="$(run_script "$out" $'y\n' -- recreate)"
  assert_status "$status" 0 "recreate"
  assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nvm-status\nstop\nvm-status\ndelete\nlist-vms\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status' "recreate"
  assert_arg "test-1" "recreate: the deleted test VM"
  assert_arg "tmpl-1" "recreate: the cloned template"
  assert_vm_ids "tmpl-1 fixture-vm-1" "recreate: one fresh test VM"
  assert_state_has "test_id=fixture-vm-1" "recreate: the new id is recorded"
  assert_state_has "test_provision=pending" "recreate: the replacement needs its first boot"
}

STATE_BOTH_FAILED=$'state_version=2\ntemplate_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_baseline=installed\ntest_name=utm-macos-test\ntest_id=test-1\ntest_provision=failed'

scenario_usage
scenario_argument_validation
scenario_host_guards
scenario_host_fact_separators
scenario_capability
scenario_create_template
scenario_create_template_protection
scenario_install_outcomes
scenario_legacy_state_fails_closed
scenario_create_vm
scenario_clone_identification
scenario_provision_vm
scenario_start_vm_and_ip
scenario_destroy_and_recreate

harness_report
