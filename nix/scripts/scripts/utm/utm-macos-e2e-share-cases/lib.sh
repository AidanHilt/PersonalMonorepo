#!/bin/bash
# Scenarios for the per-run shared directory and the guest input driven through
# it: the readback forms a real host returns, the roots a share may never be
# created under, and a guest keyboard that refuses the Spotlight keystroke.
#shellcheck disable=SC2154

#shellcheck disable=SC2329
scenario_share_association_refused() {
  local out="$E2E_ROOT/share.out" status
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_SHARE_ECHO="$E2E_ROOT/other" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "share association mismatch"
  e2e_assert_output_contains "$out" "share association cannot be verified" "share association mismatch: the error"
  e2e_assert_actions $'host-info\nutm-version\nroute\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status\nvm-status\nquery-network\nset-bridge\nquery-network\nset-share\nquery-share' "share association mismatch: nothing boots"
  if [[ -s "$E2E_STDIN" ]]; then
    e2e_fail "share association mismatch: a password was read anyway"
  fi
}

#shellcheck disable=SC2329
scenario_guest_input_and_share_readback() {
  local out="$E2E_ROOT/readback.out" status
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_SHARE_DROP=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "registry readback without the share"
  e2e_assert_output_contains "$out" "0 shared director(ies)" "registry readback without the share: the readback is reported"
  e2e_assert_actions $'host-info\nutm-version\nroute\nlist-vms\nvm-status\nduplicate\nlist-vms\nvm-status\nvm-status\nquery-network\nset-bridge\nquery-network\nset-share\nquery-share' "registry readback without the share: nothing boots"
  if [[ -s "$E2E_STDIN" ]]; then
    e2e_fail "registry readback without the share: a password was read anyway"
  fi

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_NO_DISPLAY=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "no guest display available"
  e2e_assert_output_contains "$out" "UTM automation (show-window) failed" "no guest display available: the automation failure is reported"
  e2e_assert_output_contains "$out" "no Apple display available" "no guest display available: UTM's own reason is reported"
  e2e_assert_output_contains "$out" "could not be opened through UTM's input commands" "no guest display available: the run refuses to continue"
  e2e_assert_no_action input-keystroke "no guest display available: nothing is typed"
  e2e_assert_no_action input-scan-code "no guest display available: no scan code is sent"
  e2e_assert_no_action ssh "no guest display available: nothing connects"
}

#shellcheck disable=SC2329
scenario_command_space_refused() {
  local out="$E2E_ROOT/command-space.out" status
  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_INPUT_FAIL=input-command-space -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "Command-space refused"
  e2e_assert_output_contains "$out" "UTM automation (input-command-space) failed" "Command-space refused: the automation failure is reported"
  e2e_assert_output_contains "$out" "one or more required parameters are missing or invalid" "Command-space refused: UTM's own reason is reported"
  e2e_assert_output_contains "$out" "could not be opened through UTM's input commands" "Command-space refused: the run stops there"
  e2e_assert_no_action input-keystroke "Command-space refused: nothing is typed"
  e2e_assert_no_action input-scan-code "Command-space refused: no scan code is sent"
  e2e_assert_no_action ssh "Command-space refused: nothing connects"
}

#shellcheck disable=SC2329
scenario_share_readback_identity() {
  local out="$E2E_ROOT/identity.out" status share registered
  ln -sfn "$E2E_ROOT" "$E2E_ROOT/alias"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_SHARE_SUBST="$E2E_ROOT=$E2E_ROOT/alias" -- run --branch utm-test --keep-share)"
  e2e_assert_status "$status" 0 "a readback through an ancestor alias"
  e2e_assert_output_contains "$out" "by the physical path UTM reports" "a readback through an ancestor alias: the identity check ran"
  share="$(e2e_share_dir)"
  registered="$(e2e_registered_share)"
  if [[ -z "$share" || "$registered" != "$(e2e_physical_path "$share")" ]]; then
    e2e_fail "a readback through an ancestor alias: '$registered' is not the physical path of '$share'"
  fi
  e2e_assert_arg "StrictHostKeyChecking=yes" "a readback through an ancestor alias: host keys are strictly checked"
  e2e_assert_no_arg "StrictHostKeyChecking=no" "a readback through an ancestor alias: host checking is never disabled"
  e2e_assert_no_arg "ssh-keyscan" "a readback through an ancestor alias: ssh-keyscan is never used"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' -- run --branch utm-test --share-root "$E2E_ROOT/alias/share-root//" --keep-share)"
  e2e_assert_status "$status" 0 "a root aliased with repeated and trailing separators"
  share="$(e2e_share_dir)"
  registered="$(e2e_registered_share)"
  if [[ -z "$share" || "$registered" != "$(e2e_physical_path "$share")" ]]; then
    e2e_fail "a root aliased with repeated and trailing separators: '$registered' is not the physical path of '$share'"
  fi

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_SHARE_SUBST="@SHARE@=@SHARE@//" -- run --branch utm-test --keep-share)"
  e2e_assert_status "$status" 0 "a readback with trailing separators"
  e2e_assert_output_contains "$out" "by the physical path UTM reports" "a readback with trailing separators: the identity check ran"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  e2e_managed_share "$E2E_SHARE_ROOT/utm-macos-e2e.other0"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_SHARE_SUBST="@SHARE@=$E2E_SHARE_ROOT/utm-macos-e2e.other0" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a readback naming another directory"
  e2e_assert_output_contains "$out" "is not the same physical directory" "a readback naming another directory: the refusal"
  e2e_assert_no_action utmctl-start "a readback naming another directory: nothing boots"
  e2e_assert_no_action ssh "a readback naming another directory: nothing connects"
  e2e_assert_dir_exists "$E2E_SHARE_ROOT/utm-macos-e2e.other0" "a readback naming another directory: it is not removed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  e2e_managed_share "$E2E_ROOT/symlink-target"
  ln -s "$E2E_ROOT/symlink-target" "$E2E_SHARE_ROOT/utm-macos-e2e.link01"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_SHARE_SUBST="@SHARE@=$E2E_SHARE_ROOT/utm-macos-e2e.link01" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a readback whose leaf is a symlink"
  e2e_assert_output_contains "$out" "as a symbolic link" "a readback whose leaf is a symlink: the refusal"
  e2e_assert_no_action utmctl-start "a readback whose leaf is a symlink: nothing boots"
  e2e_assert_dir_exists "$E2E_ROOT/symlink-target" "a readback whose leaf is a symlink: the target survives"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_SHARE_SUBST="@SHARE@=$E2E_SHARE_ROOT/utm-macos-e2e.gone00" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a readback naming a directory that is not there"
  e2e_assert_output_contains "$out" "which does not exist" "a readback naming a directory that is not there: the refusal"
  e2e_assert_no_action utmctl-start "a readback naming a directory that is not there: nothing boots"
  e2e_assert_missing "$E2E_SHARE_ROOT/utm-macos-e2e.gone00" "a readback naming a directory that is not there: nothing is created"
}

#shellcheck disable=SC2329
scenario_share_root_restrictions() {
  local out="$E2E_ROOT/root.out" status
  mkdir -p "$E2E_ROOT/fake-home" "$E2E_ROOT/fake-repo/.git" "$E2E_ROOT/fake-repo/inner"
  ln -sfn "$E2E_ROOT/fake-home" "$E2E_ROOT/home-alias"
  ln -sfn "$E2E_ROOT/fake-repo" "$E2E_ROOT/repo-alias"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" HOME="$E2E_ROOT/fake-home" -- run --branch utm-test --share-root "$E2E_ROOT/home-alias/utm-share")"
  e2e_assert_status "$status" 1 "a root that aliases into home"
  e2e_assert_output_contains "$out" "inside your home directory" "a root that aliases into home: the refusal"
  e2e_assert_no_action set-share "a root that aliases into home: nothing is shared"
  e2e_assert_missing "$E2E_ROOT/fake-home/utm-share" "a root that aliases into home: nothing is created"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" "" HOME="$E2E_ROOT/fake-home" -- run --branch utm-test --share-root "$E2E_ROOT/fake-home/nested/../share")"
  e2e_assert_status "$status" 1 "a root that dot-dots back into home"
  e2e_assert_output_contains "$out" "inside your home directory" "a root that dot-dots back into home: the refusal"
  e2e_assert_no_action set-share "a root that dot-dots back into home: nothing is shared"
  e2e_assert_missing "$E2E_ROOT/fake-home/share" "a root that dot-dots back into home: nothing is created"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(E2E_RUN_CWD="$E2E_ROOT/fake-repo/inner" e2e_run "$out" "" -- run --branch utm-test --share-root "$E2E_ROOT/repo-alias/share")"
  e2e_assert_status "$status" 1 "a root that aliases into the repository"
  e2e_assert_output_contains "$out" "inside the repository" "a root that aliases into the repository: the refusal"
  e2e_assert_no_action set-share "a root that aliases into the repository: nothing is shared"
  e2e_assert_missing "$E2E_ROOT/fake-repo/share" "a root that aliases into the repository: nothing is created"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(E2E_RUN_CWD="$E2E_ROOT/fake-repo/inner" e2e_run "$out" "" -- run --branch utm-test --share-root "$E2E_ROOT/fake-repo/inner/../share")"
  e2e_assert_status "$status" 1 "a root that dot-dots inside the repository"
  e2e_assert_output_contains "$out" "inside the repository" "a root that dot-dots inside the repository: the refusal"
  e2e_assert_no_action set-share "a root that dot-dots inside the repository: nothing is shared"
  e2e_assert_missing "$E2E_ROOT/fake-repo/share" "a root that dot-dots inside the repository: nothing is created"
}
