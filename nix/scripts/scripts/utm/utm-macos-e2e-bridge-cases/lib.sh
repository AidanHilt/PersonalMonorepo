#!/bin/bash
# Scenarios for bridging a fresh stopped clone's one network interface to a host
# interface before it first boots: where that interface comes from, what UTM is
# asked to change, and the ways the readback and the interface selection refuse.
#shellcheck disable=SC2154

#shellcheck disable=SC2329
scenario_bridge_configuration() {
  local out="$E2E_ROOT/bridge.out" status

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' UTM_MACOS_E2E_BRIDGE_INTERFACE=en7 -- run --branch utm-test)"
  e2e_assert_status "$status" 0 "an explicitly configured interface"
  e2e_assert_no_action route "an explicitly configured interface: the host's default route is not consulted"
  e2e_assert_action_records set-bridge $'ACTION set-bridge\nARG fixture-vm-1\nARG en7' "an explicitly configured interface: only the fresh clone is bridged, to en7"
  e2e_assert_output_contains "$out" "is bridged to en7" "an explicitly configured interface: the readback verified it"
  e2e_script_has 'set host interface of nic to ifaceName' "an explicitly configured interface: the clone's interface is bridged by the name it was given"
  e2e_script_utm_terms_inside_tell 'of nic|of cfg|of vm|with cfg' "an explicitly configured interface: the network configuration is only read and changed inside the UTM tell block"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' -- run --branch utm-test)"
  e2e_assert_status "$status" 0 "the host's default-route interface"
  e2e_assert_action_records route $'ACTION route\nARG -n\nARG get\nARG default' "the host's default-route interface: the default route is read once"
  e2e_assert_action_records set-bridge $'ACTION set-bridge\nARG fixture-vm-1\nARG en0' "the host's default-route interface: the clone is bridged to what the route reports"
  e2e_assert_output_contains "$out" "bridged to the host interface en0" "the host's default-route interface: it is reported before anything is cloned"
  e2e_assert_action_records query-network $'ACTION query-network\nARG fixture-vm-1\n\nACTION query-network\nARG fixture-vm-1' "the host's default-route interface: only the clone's network is read, never the template's"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_ROUTE_INTERFACE=lo0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a default route on loopback"
  e2e_assert_output_contains "$out" "will not bridge to" "a default route on loopback: the refusal"
  e2e_assert_actions $'host-info\nutm-version\nroute' "a default route on loopback: nothing is cloned or changed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' "UTM_MACOS_E2E_ROUTE=$E2E_ROOT/absent-route" -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "no route tool"
  e2e_assert_output_contains "$out" "No route tool at" "no route tool: the error"
  e2e_assert_actions $'host-info\nutm-version' "no route tool: nothing is cloned or changed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_ROUTE_STATUS=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a default route that cannot be read"
  e2e_assert_output_contains "$out" "The host's default route could not be read" "a default route that cannot be read: the error"
  e2e_assert_output_contains "$out" "not in table" "a default route that cannot be read: the route tool's own reason is reported"
  e2e_assert_actions $'host-info\nutm-version\nroute' "a default route that cannot be read: nothing is cloned or changed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_ROUTE_NO_INTERFACE=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a default route that names no interface"
  e2e_assert_output_contains "$out" "names no interface" "a default route that names no interface: the error"
  e2e_assert_actions $'host-info\nutm-version\nroute' "a default route that names no interface: nothing is cloned or changed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' -- run --branch utm-test --bridge-interface 'bad?iface')"
  e2e_assert_status "$status" 1 "an interface name that is not plain ASCII"
  e2e_assert_output_contains "$out" "is not a host interface name" "an interface name that is not plain ASCII: the refusal"
  e2e_assert_actions $'host-info\nutm-version' "an interface name that is not plain ASCII: nothing is cloned or changed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_BRIDGE_READBACK=mode -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a readback that keeps shared mode"
  e2e_assert_output_contains "$out" "instead of mode 'bridged'" "a readback that keeps shared mode: the refusal"
  e2e_assert_no_action utmctl-start "a readback that keeps shared mode: nothing boots"
  e2e_assert_no_action input-keystroke "a readback that keeps shared mode: nothing is typed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_BRIDGE_READBACK=iface -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a readback that names another interface"
  e2e_assert_output_contains "$out" "on interface 'en9'" "a readback that names another interface: the refusal names it"
  e2e_assert_no_action utmctl-start "a readback that names another interface: nothing boots"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_NETWORK_COUNT=2 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "two network interfaces"
  e2e_assert_output_contains "$out" "2 network interface(s)" "two network interfaces: the refusal counts them"
  e2e_assert_no_action set-bridge "two network interfaces: nothing is changed"
  e2e_assert_no_action utmctl-start "two network interfaces: nothing boots"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_NETWORK_COUNT=0 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "no network interface"
  e2e_assert_output_contains "$out" "0 network interface(s)" "no network interface: the refusal counts them"
  e2e_assert_no_action set-bridge "no network interface: nothing is changed"

  e2e_fixture "$VMS_TEMPLATE" "$STATE_BASELINE" "$SSH_OK"
  status="$(e2e_run "$out" $'p\ny\n' FAKE_UTM_BRIDGE_FAIL=1 -- run --branch utm-test)"
  e2e_assert_status "$status" 1 "a configuration update UTM refuses"
  e2e_assert_output_contains "$out" "did not accept a bridged network on the host interface en0" "a configuration update UTM refuses: the error"
  e2e_assert_output_contains "$out" "the configuration update was refused" "a configuration update UTM refuses: UTM's own reason is reported"
  e2e_assert_no_action utmctl-start "a configuration update UTM refuses: nothing boots"
}
