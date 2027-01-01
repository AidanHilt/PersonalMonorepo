#!/bin/bash
# Harness for utm-macos-test: the fixture osascript below is the only UTM it
# talks to, and the only source of host facts.

set -uo pipefail

#include utm-macos-test-harness

VMS_BOTH_STOPPED=$'tmpl-1\tutm-macos-template\tstopped\ntest-1\tutm-macos-test\tstopped'
VMS_BOTH_STARTED=$'tmpl-1\tutm-macos-template\tstarted\ntest-1\tutm-macos-test\tstarted'
VMS_TEMPLATE_ONLY=$'tmpl-1\tutm-macos-template\tstopped'
VMS_TEST_RUNNING=$'tmpl-1\tutm-macos-template\tstopped\ntest-1\tutm-macos-test\tstarted'
VMS_TEMPLATE_RENAMED=$'tmpl-1\trenamed\tstopped'
STATE_NO_TEST=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=true'
STATE_PREPARED=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=true\ntest_name=utm-macos-test\ntest_id=test-1'
STATE_TEMPLATE_AS_TEST=$'template_name=utm-macos-template\ntemplate_id=test-1\ntemplate_prepared=true\ntest_name=utm-macos-test\ntest_id=test-1'
STATE_UNPREPARED=$'template_name=utm-macos-template\ntemplate_id=tmpl-1\ntemplate_prepared=false'

harness_init

scenario_usage() {
  local out="$ROOT/usage.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" -- --help)"
  assert_status "$status" 0 "--help"
  assert_output_contains "$out" "COMMAND" "--help: the COMMAND positional"
  assert_output_contains "$out" "vm-ip" "--help: the vm-ip command"
  assert_actions "" "--help: no automation call"

  status="$(run_script "$out" "")"
  assert_status "$status" 2 "no command"
  assert_output_contains "$out" "Missing required argument: COMMAND" "no command: the parse error"

  status="$(run_script "$out" "" -- frobnicate)"
  assert_status "$status" 2 "unknown command"
  assert_output_contains "$out" "Unknown command: frobnicate" "unknown command: the error"
  assert_actions "" "unknown command: no automation call"
}

scenario_argument_validation() {
  local out="$ROOT/args.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" -- create-template)"
  assert_status "$status" 2 "missing ipsw"
  assert_output_contains "$out" "--ipsw-path is required" "missing ipsw: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$ROOT/absent.ipsw")"
  assert_status "$status" 1 "absent ipsw"
  assert_output_contains "$out" "is not a regular file" "absent ipsw: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW" --memory-mib 0)"
  assert_status "$status" 2 "zero memory"
  assert_output_contains "$out" "--memory-mib must be a positive integer" "zero memory: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW" --disk-mib 4096x)"
  assert_status "$status" 2 "malformed disk"
  assert_output_contains "$out" "--disk-mib must be a positive integer" "malformed disk: the error"

  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW" --cpu-cores -2)"
  assert_status "$status" 2 "negative cores"
  assert_output_contains "$out" "--cpu-cores must be a positive integer" "negative cores: the error"

  status="$(run_script "$out" "" -- mark-prepared extra)"
  assert_status "$status" 2 "unexpected argument"
  assert_output_contains "$out" "Unexpected argument: extra" "unexpected argument: the parse error"
  assert_no_action create-template-vm "argument validation: nothing created"
}

scenario_host_guards() {
  local out="$ROOT/host.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_ARCH=x86_64 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "intel host"
  assert_output_contains "$out" "needs Apple Silicon" "intel host: the error"
  assert_no_action create-template-vm "intel host: nothing created"

  status="$(run_script "$out" "" FAKE_UTM_OS_VERSION=11.7 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "old macOS"
  assert_output_contains "$out" "needs macOS 12 or newer" "old macOS: the error"

  status="$(run_script "$out" "" FAKE_UTM_UTM_VERSION= -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "UTM without automation"
  assert_output_contains "$out" "does not support AppleScript automation" "UTM without automation: the error"
  assert_no_action create-template-vm "UTM without automation: nothing created"
}

scenario_capability() {
  local out="$ROOT/capability.out" status
  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_UTM_VERSION=4.7.5 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "create-template on UTM 4"
  assert_output_contains "$out" "needs UTM 5 or newer" "create-template on UTM 4: the error"
  assert_no_action create-template-vm "create-template on UTM 4: nothing created"
  assert_no_action install "create-template on UTM 4: no install"

  fixture "$VMS_TEMPLATE_ONLY" "false:1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" FAKE_UTM_UTM_VERSION=4.7.5 -- create-vm)"
  assert_status "$status" 1 "create-vm on UTM 4"
  assert_output_contains "$out" "needs UTM 5 or newer" "create-vm on UTM 4: the error"
  assert_no_action duplicate "create-vm on UTM 4: nothing cloned"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' FAKE_UTM_UTM_VERSION=4.7.5 -- recreate)"
  assert_status "$status" 1 "recreate on UTM 4"
  assert_output_contains "$out" "needs UTM 5 or newer" "recreate on UTM 4: the error"
  assert_no_action delete "recreate on UTM 4: nothing deleted"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' FAKE_UTM_UTM_VERSION=4.7.5 -- destroy)"
  assert_status "$status" 0 "destroy on UTM 4"
  assert_actions $'list-vms\nvm-status\ndelete\nlist-vms' "destroy on UTM 4: management still works"
  assert_state_lacks "test_id=test-1" "destroy on UTM 4: state cleared"
}

scenario_create_template() {
  local out="$ROOT/create.out" status
  fixture "" "true:0 true:0.5 false:1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 0 "create-template"
  assert_actions $'host-info\nutm-version\nlist-vms\ncreate-template-vm\ninstall\ninstall-state\ninstall-state\ninstall-state' "create-template"
  assert_arg "utm-macos-template" "create-template: default template name"
  assert_arg "$IPSW" "create-template: the ipsw path"
  assert_arg "8192" "create-template: default memory"
  assert_arg "4" "create-template: half of 8 physical cores"
  assert_arg "65536" "create-template: default disk"
  assert_script_contains "backend:apple" "create-template: the Apple backend selector"
  assert_script_contains "os:macOS" "create-template: the macOS OS selector"
  assert_script_contains "macRecoveryIpsw:ipswPath" "create-template: the IPSW property"
  assert_script_contains "configuration:vmConfiguration" "create-template: properties carry the configuration"
  assert_script_contains "drives:{{guest size:diskMiB}}" "create-template: the drive size"
  assert_script_contains "query install" "create-template: the install is queried"
  assert_script_contains "installing of installState" "create-template: the installing flag is read"
  assert_state_has "template_name=utm-macos-template" "create-template: recorded name"
  assert_state_has "template_id=fixture-vm-1" "create-template: recorded id"
  assert_state_has "template_prepared=false" "create-template: not prepared yet"
  assert_output_contains "$out" "NOT prepared yet" "create-template: readiness is not claimed"
  assert_output_contains "$out" "automatic login" "create-template: the baseline instructions"

  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_CPUS=1 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 0 "single core host"
  assert_arg "1" "single core host: cores clamp to 1"

  fixture "" "false:1"
  status="$(run_script "$out" "" FAKE_UTM_CPUS=3 -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 0 "three core host"
  assert_arg "1" "three core host: half rounds down, clamped to 1"
}

scenario_create_template_overrides_and_quoting() {
  local out="$ROOT/override.out" status
  local name="Weird Name \$(touch pwned) 'quoted' <tag>"
  local ipsw="$ROOT/with space.ipsw"
  printf 'fixture ipsw\n' >"$ipsw"
  fixture "" "false:1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$ipsw" --template-name "$name" \
    --memory-mib 4096 --cpu-cores 6 --disk-mib 20480)"
  assert_status "$status" 0 "overrides"
  assert_arg "$name" "overrides: the template name is one literal argument"
  assert_arg "$ipsw" "overrides: the ipsw path keeps its space"
  assert_arg "4096" "overrides: memory"
  assert_arg "6" "overrides: cores"
  assert_arg "20480" "overrides: disk"
  assert_state_has "template_name=$name" "overrides: recorded name"
  if [[ -e "$ROOT/pwned" || -e "pwned" ]]; then
    fail "quoting: the template name was evaluated by a shell"
  fi
}

scenario_create_template_protection() {
  local out="$ROOT/protect.out" status
  fixture $'other-1\tutm-macos-template\tstopped' "false:1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "unmanaged name collision"
  assert_output_contains "$out" "already exists (other-1)" "unmanaged name collision: the error"
  assert_no_action create-template-vm "unmanaged name collision: nothing created"

  fixture $'other-1\tutm-macos-template\tstopped\nother-2\tutm-macos-template\tstopped' "false:1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "ambiguous name"
  assert_output_contains "$out" "More than one UTM virtual machine" "ambiguous name: the error"

  fixture "$VMS_TEMPLATE_ONLY" "false:1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "template already recorded"
  assert_output_contains "$out" "is never overwritten" "template already recorded: the error"
  assert_no_action create-template-vm "template already recorded: nothing created"
  assert_no_action delete "template already recorded: nothing deleted"
}

scenario_install_outcomes() {
  local out="$ROOT/install.out" status
  fixture "" "true:0.1 fail"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "install query failure"
  assert_output_contains "$out" "was not installed into it" "install query failure: the error"
  assert_state_has "template_id=fixture-vm-1" "install query failure: the created template is still recorded"
  assert_no_action delete "install query failure: the template is not deleted"

  fixture "" "true:0.5 false:0.4"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "install aborted"
  assert_output_contains "$out" "stopped at progress '0.4' without completing" "install aborted: the error"
  assert_no_action delete "install aborted: the template is not deleted"

  fixture "" "true:1 true:1 true:1"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 1 "install still running"
  assert_output_contains "$out" "had not finished after 3 install-state checks" "install still running: the error"
  if grep -q -F 'macOS is installed in' "$out"; then
    fail "install still running: completion was claimed while UTM still reported installing"
  fi

  fixture "" "true:0.2 true:0.4 false:1.0"
  status="$(run_script "$out" "" -- create-template --ipsw-path "$IPSW")"
  assert_status "$status" 0 "install finishing between checks"
  assert_output_contains "$out" "macOS is installed in" "install finishing between checks: the report"
}

scenario_mark_prepared() {
  local out="$ROOT/prepared.out" status
  fixture "$VMS_TEMPLATE_ONLY" "false:1"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared without state"
  assert_output_contains "$out" "No template is recorded" "mark-prepared without state: the error"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared while running"
  assert_output_contains "$out" "is not stopped" "mark-prepared while running: the error"
  assert_state_lacks "template_prepared=true" "mark-prepared while running: not marked"

  fixture "$VMS_TEMPLATE_RENAMED" "false:1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared after a rename"
  assert_output_contains "$out" "is now named 'renamed'" "mark-prepared after a rename: the error"

  fixture "test-1	utm-macos-test	stopped" "false:1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 1 "mark-prepared with the template gone"
  assert_output_contains "$out" "is gone from UTM" "mark-prepared with the template gone: the error"

  fixture "$VMS_TEMPLATE_ONLY" "false:1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- mark-prepared)"
  assert_status "$status" 0 "mark-prepared"
  assert_state_has "template_prepared=true" "mark-prepared: recorded"
  assert_output_contains "$out" "marked prepared" "mark-prepared: the report"
}

scenario_create_vm() {
  local out="$ROOT/create-vm.out" status
  fixture "$VMS_TEMPLATE_ONLY" "false:1" "$STATE_UNPREPARED"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm before preparation"
  assert_output_contains "$out" "is not marked prepared" "create-vm before preparation: the error"
  assert_no_action duplicate "create-vm before preparation: nothing cloned"

  fixture $'tmpl-1\tutm-macos-template\tstopped\nstranger\tutm-macos-test\tstopped' "false:1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm with an unmanaged name collision"
  assert_output_contains "$out" "already exists (stranger)" "create-vm collision: the error"
  assert_no_action duplicate "create-vm collision: nothing cloned"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" "" -- create-vm)"
  assert_status "$status" 1 "create-vm with a managed test VM"
  assert_output_contains "$out" "is already recorded" "create-vm already managed: the error"
  assert_no_action duplicate "create-vm already managed: nothing cloned"

  fixture "$VMS_TEMPLATE_ONLY" "false:1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- create-vm --vm-name "utm-macos-test copy")"
  assert_status "$status" 0 "create-vm"
  assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nduplicate' "create-vm"
  assert_arg "tmpl-1" "create-vm: the template id"
  assert_arg "utm-macos-test copy" "create-vm: the overridden name"
  assert_script_contains "configuration:{name:newName}" "create-vm: the clone takes its name from the configuration"
  assert_state_has "test_id=fixture-vm-1" "create-vm: recorded id"
  assert_state_has "test_name=utm-macos-test copy" "create-vm: recorded name"
}

scenario_start_vm() {
  local out="$ROOT/start.out" status
  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 1 "start-vm without a recorded test VM"
  assert_output_contains "$out" "No test VM is recorded" "start-vm without a recorded test VM: the error"
  assert_no_action start "start-vm without a recorded test VM: nothing started"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 0 "start-vm"
  assert_actions $'list-vms\nvm-status\nstart\nvm-status' "start-vm"
  assert_arg "test-1" "start-vm: the recorded test VM id"
  assert_script_contains "start (first virtual machine whose id is targetId)" "start-vm: the start command"
  assert_output_contains "$out" "is started" "start-vm: the report"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 0 "start-vm on a running VM"
  assert_actions $'list-vms\nvm-status' "start-vm on a running VM: nothing started"
  assert_no_action start "start-vm on a running VM: nothing started"
  assert_output_contains "$out" "already started" "start-vm on a running VM: the report"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" "" FAKE_UTM_START_IGNORED=1 -- start-vm)"
  assert_status "$status" 1 "start ignored"
  assert_output_contains "$out" "did not reach 'started'" "start ignored: the error"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEMPLATE_AS_TEST"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 1 "start-vm pointed at the template"
  assert_output_contains "$out" "refusing to start the template" "start-vm pointed at the template: the error"
  assert_no_action start "start-vm pointed at the template: nothing started"

  fixture "$VMS_TEMPLATE_ONLY" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" "" -- start-vm)"
  assert_status "$status" 1 "start-vm with the test VM gone"
  assert_output_contains "$out" "is gone from UTM" "start-vm with the test VM gone: the error"
}

scenario_vm_ip() {
  local out="$ROOT/ip.out" status
  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_NO_TEST"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip without a recorded test VM"
  assert_output_contains "$out" "No test VM is recorded" "vm-ip without a recorded test VM: the error"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED" "192.168.64.2"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip on a stopped VM"
  assert_output_contains "$out" "start it with" "vm-ip on a stopped VM: the error"
  assert_no_action query-ip "vm-ip on a stopped VM: no address query"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PREPARED" "fe80::1,192.168.64.2"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 0 "vm-ip"
  assert_output_is "$out" "192.168.64.2" "vm-ip: only the IPv4 address reaches stdout"
  assert_script_contains "query ip (first virtual machine whose id is targetId)" "vm-ip: the ip query"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PREPARED" "none 192.168.64.9"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 0 "vm-ip after waiting"
  assert_output_is "$out" "192.168.64.9" "vm-ip after waiting: the address appears once UTM reports it"
  assert_actions $'list-vms\nvm-status\nquery-ip\nquery-ip' "vm-ip after waiting: the query is repeated"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PREPARED" "none none"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip without an address"
  assert_output_contains "$out" "reported no IPv4 address" "vm-ip without an address: the error"
  assert_output_contains "$out" "never weaken SSH host verification" "vm-ip without an address: host verification is not compromised"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PREPARED" "fail fail"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip with an unsupported query"
  assert_output_contains "$out" "cannot report IP addresses" "vm-ip with an unsupported query: the error"

  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_TEMPLATE_AS_TEST" "192.168.64.2"
  status="$(run_script "$out" "" -- vm-ip)"
  assert_status "$status" 1 "vm-ip pointed at the template"
  assert_output_contains "$out" "refusing to query the template" "vm-ip pointed at the template: the error"
  assert_no_action query-ip "vm-ip pointed at the template: no address query"
}

scenario_destroy_refusals() {
  local out="$ROOT/destroy.out" status
  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'n\n' -- destroy)"
  assert_status "$status" 1 "destroy refused"
  assert_output_contains "$out" "Refused; nothing was changed" "destroy refused: the refusal"
  assert_output_contains "$out" "Target: test VM utm-macos-test (test-1)" "destroy refused: the target is printed"
  assert_no_action stop "destroy refused: no stop"
  assert_no_action delete "destroy refused: no delete"
  assert_state_has "test_id=test-1" "destroy refused: state intact"

  status="$(run_script "$out" "" -- destroy)"
  assert_status "$status" 1 "destroy at end of input"
  assert_output_contains "$out" "No confirmation could be read" "destroy at end of input: the error"
  assert_no_action delete "destroy at end of input: no delete"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_NO_TEST"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 1 "destroy without a recorded test VM"
  assert_output_contains "$out" "nothing to destroy" "destroy without a recorded test VM: the error"
  assert_no_action delete "destroy without a recorded test VM: no delete"

  fixture $'tmpl-1\tutm-macos-template\tstopped\nstranger\tutm-macos-test\tstopped' "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 1 "destroy with an unknown recorded id"
  assert_output_contains "$out" "is gone from UTM" "destroy with an unknown recorded id: the error"
  assert_no_action delete "destroy with an unknown recorded id: no delete"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_TEMPLATE_AS_TEST"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 1 "destroy with the template id as the target"
  assert_output_contains "$out" "refusing to delete the template" "destroy with the template id as the target: the error"
  assert_no_action delete "destroy with the template id as the target: no delete"
}

scenario_destroy_running_vm() {
  local out="$ROOT/destroy-run.out" status
  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- destroy)"
  assert_status "$status" 0 "destroy a running test VM"
  assert_actions $'list-vms\nvm-status\nstop\nvm-status\ndelete\nlist-vms' "destroy a running test VM"
  assert_vm_ids "tmpl-1" "destroy a running test VM: the template survives"
  assert_state_lacks "test_id=test-1" "destroy a running test VM: state cleared"
  assert_state_has "template_id=tmpl-1" "destroy a running test VM: template still recorded"
  assert_output_contains "$out" "Deleted test VM utm-macos-test (test-1)" "destroy a running test VM: the report"
}

scenario_destroy_failures() {
  local out="$ROOT/stop.out" status
  fixture "$VMS_BOTH_STARTED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' FAKE_UTM_STOP_IGNORED=1 -- destroy)"
  assert_status "$status" 1 "stop ignored"
  assert_output_contains "$out" "did not stop" "stop ignored: the error"
  assert_no_action delete "stop ignored: no delete"
  assert_state_has "test_id=test-1" "stop ignored: state intact"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' FAKE_UTM_DELETE_IGNORED=1 -- destroy)"
  assert_status "$status" 1 "delete ignored"
  assert_output_contains "$out" "still lists it" "delete ignored: the error"
  assert_state_has "test_id=test-1" "delete ignored: state intact"
}

scenario_recreate() {
  local out="$ROOT/recreate.out" status
  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_UNPREPARED"
  status="$(run_script "$out" $'y\n' -- recreate)"
  assert_status "$status" 1 "recreate without a prepared template"
  assert_output_contains "$out" "nothing was deleted" "recreate without a prepared template: the error"
  assert_no_action delete "recreate without a prepared template: no delete"

  fixture "test-1	utm-macos-test	stopped" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- recreate)"
  assert_status "$status" 1 "recreate with the template gone"
  assert_output_contains "$out" "is gone from UTM" "recreate with the template gone: the error"
  assert_no_action delete "recreate with the template gone: no delete"
  assert_no_action duplicate "recreate with the template gone: nothing cloned"

  fixture "$VMS_BOTH_STOPPED" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'n\n' -- recreate)"
  assert_status "$status" 1 "recreate refused"
  assert_no_action delete "recreate refused: no delete"
  assert_no_action duplicate "recreate refused: nothing cloned"

  fixture "$VMS_TEST_RUNNING" "false:1" "$STATE_PREPARED"
  status="$(run_script "$out" $'y\n' -- recreate)"
  assert_status "$status" 0 "recreate"
  assert_actions $'host-info\nutm-version\nlist-vms\nvm-status\nvm-status\nstop\nvm-status\ndelete\nlist-vms\nduplicate' "recreate"
  assert_arg "test-1" "recreate: the deleted test VM"
  assert_arg "tmpl-1" "recreate: the cloned template"
  assert_vm_ids "tmpl-1 fixture-vm-1" "recreate: one fresh test VM"
  assert_state_has "test_id=fixture-vm-1" "recreate: the new id is recorded"
  assert_state_has "template_id=tmpl-1" "recreate: the template is still recorded"
  assert_output_contains "$out" "Created test VM utm-macos-test (fixture-vm-1)" "recreate: the report"
}

scenario_usage
scenario_argument_validation
scenario_host_guards
scenario_capability
scenario_create_template
scenario_create_template_overrides_and_quoting
scenario_create_template_protection
scenario_install_outcomes
scenario_mark_prepared
scenario_create_vm
scenario_start_vm
scenario_vm_ip
scenario_destroy_refusals
scenario_destroy_running_vm
scenario_destroy_failures
scenario_recreate

harness_report
