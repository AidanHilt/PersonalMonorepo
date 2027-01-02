#!/bin/bash
# Bridging a fresh clone's network to one host interface before it first boots,
# starting a managed UTM guest, and reading back the IP address UTM reports for
# it, for the orchestration that runs a test inside the guest.
#include utm-macos-automation
#include utm-macos-test-support
#include printing-and-output

UTM_REPLY="${UTM_REPLY:-}"
UTM_BRIDGE_INTERFACE_COUNT="${UTM_BRIDGE_INTERFACE_COUNT:-0}"
UTM_BRIDGE_MODE="${UTM_BRIDGE_MODE:-}"
UTM_BRIDGE_HOST_INTERFACE="${UTM_BRIDGE_HOST_INTERFACE:-}"

# A host interface this workflow will name to UTM: plain ASCII, starting with a
# letter, and never loopback.
#shellcheck disable=SC2329
utm_bridge_interface_is_plausible() {
  local name="$1"
  case "$name" in
  '' | [0-9._-]* | *[!A-Za-z0-9._-]* | lo | lo0) return 1 ;;
  esac
  [[ "${#name}" -le 32 ]]
}

# 0 prints the interface carrying the host's default route, 1 none could be read.
#shellcheck disable=SC2329
utm_bridge_interface_from_route() {
  local tool="$1" output="" line="" found=""
  if [[ ! -x "$tool" ]]; then
    print_error "No route tool at '$tool', so the host interface carrying the default route cannot be read; pass --bridge-interface to name the interface a clone is bridged to, and nothing was changed" >&2
    return 1
  fi
  if ! output="$("$tool" -n get default 2>&1)"; then
    print_error "The host's default route could not be read ('$tool -n get default' reported: $output); pass --bridge-interface to name the interface a clone is bridged to, and nothing was changed" >&2
    return 1
  fi
  while IFS= read -r line; do
    case "$line" in
    *"interface: "*)
      found="${line#*interface: }"
      found="$(utm_trim "$found")"
      break
      ;;
    esac
  done <<<"$output"
  if [[ -z "$found" ]]; then
    print_error "The host's default route names no interface ('$tool -n get default' answered '$output'); pass --bridge-interface to name the interface a clone is bridged to, and nothing was changed" >&2
    return 1
  fi
  printf '%s' "$found"
}

# 0 prints the host interface a fresh clone is bridged to: the one the caller
# named when it named one, otherwise the one carrying the default route. Nothing
# has been cloned or changed when this refuses.
#shellcheck disable=SC2329
utm_bridge_select_interface() {
  local chosen="$1" route_tool="$2" interface=""
  if [[ -n "$chosen" ]]; then
    if ! utm_bridge_interface_is_plausible "$chosen"; then
      print_error "The bridged interface '$chosen' is not a host interface name this workflow will configure a clone with (plain ASCII, no loopback); nothing was cloned or changed" >&2
      return 1
    fi
    printf '%s' "$chosen"
    return 0
  fi
  if ! interface="$(utm_bridge_interface_from_route "$route_tool")"; then
    return 1
  fi
  if ! utm_bridge_interface_is_plausible "$interface"; then
    print_error "The host's default route is carried by '$interface', which this workflow will not bridge to; pass --bridge-interface to name the interface a clone is bridged to, and nothing was cloned or changed" >&2
    return 1
  fi
  printf '%s' "$interface"
}

# Reads a VM's network interfaces from UTM into UTM_BRIDGE_INTERFACE_COUNT and,
# for a single interface, UTM_BRIDGE_MODE and UTM_BRIDGE_HOST_INTERFACE.
#shellcheck disable=SC2329
utm_bridge_read_network() {
  local id="$1" line mode host count=0
  UTM_BRIDGE_INTERFACE_COUNT=0
  UTM_BRIDGE_MODE=""
  UTM_BRIDGE_HOST_INTERFACE=""
  if ! utm_automation query-network "$id"; then
    return 1
  fi
  while IFS=$'\t' read -r mode host; do
    [[ -z "$mode" ]] && continue
    count=$((count + 1))
    #shellcheck disable=SC2034
    UTM_BRIDGE_MODE="$mode"
    #shellcheck disable=SC2034
    UTM_BRIDGE_HOST_INTERFACE="$host"
  done <<<"$UTM_REPLY"
  #shellcheck disable=SC2034
  UTM_BRIDGE_INTERFACE_COUNT="$count"
  return 0
}

# 0 the one network interface of a stopped clone is bridged to `iface`, by UTM's
# own readback; 1 refused, with nothing provisioned.
#shellcheck disable=SC2329
utm_bridge_configure_clone() {
  local id="$1" iface="$2"
  if ! utm_require_stopped "$id" "the clone to bridge"; then
    return 1
  fi
  if ! utm_bridge_interface_is_plausible "$iface"; then
    print_error "The bridged interface '$iface' is not a host interface name this workflow will configure a clone with; $(utm_describe_vm "$id") was not changed and nothing was provisioned"
    return 1
  fi
  if ! utm_bridge_read_network "$id"; then
    print_error "UTM's network configuration for $(utm_describe_vm "$id") could not be read, so it was not changed and nothing was provisioned"
    return 1
  fi
  if [[ "$UTM_BRIDGE_INTERFACE_COUNT" -ne 1 ]]; then
    print_error "UTM reports $UTM_BRIDGE_INTERFACE_COUNT network interface(s) for $(utm_describe_vm "$id") where this workflow bridges exactly one; refusing to change a configuration it does not understand, and nothing was provisioned"
    return 1
  fi
  print_status "Bridging $(utm_describe_vm "$id") to the host interface $iface before its first boot"
  if ! utm_automation set-bridge "$id" "$iface"; then
    print_error "UTM did not accept a bridged network on the host interface $iface for $(utm_describe_vm "$id"); nothing was provisioned, and the template and this host's own network configuration are untouched"
    return 1
  fi
  if ! utm_bridge_read_network "$id"; then
    print_error "UTM accepted the bridged network for $(utm_describe_vm "$id") but its configuration could not be read back; nothing was provisioned"
    return 1
  fi
  if [[ "$UTM_BRIDGE_INTERFACE_COUNT" -ne 1 ]]; then
    print_error "UTM reads back $UTM_BRIDGE_INTERFACE_COUNT network interface(s) for $(utm_describe_vm "$id") after it was bridged; nothing was provisioned"
    return 1
  fi
  if [[ "$UTM_BRIDGE_MODE" != "bridged" || "$UTM_BRIDGE_HOST_INTERFACE" != "$iface" ]]; then
    print_error "UTM reads $(utm_describe_vm "$id") back as mode '$UTM_BRIDGE_MODE' on interface '${UTM_BRIDGE_HOST_INTERFACE:-none}' instead of mode 'bridged' on '$iface'; nothing was provisioned"
    return 1
  fi
  print_status "Verified by UTM's readback that $(utm_describe_vm "$id") is bridged to $iface"
  return 0
}

#shellcheck disable=SC2329
utm_vm_start() {
  local id="$1" label="$2" seconds="$3" attempts="$4" attempt=0 status=""
  if status="$(utm_vm_status "$id")" && [[ "$status" == "started" ]]; then
    print_status "$label $(utm_describe_vm "$id") is already started"
    return 0
  fi
  print_status "Starting $label $(utm_describe_vm "$id")"
  utm_automation start "$id" || return 1
  while [[ "$attempt" -lt "$attempts" ]]; do
    if status="$(utm_vm_status "$id")" && [[ "$status" == "started" ]]; then
      print_status "$label $(utm_describe_vm "$id") is started"
      return 0
    fi
    sleep "$seconds"
    attempt=$((attempt + 1))
  done
  print_error "$label $(utm_describe_vm "$id") did not reach 'started' (UTM reports '${status:-unknown}')"
  return 1
}

# 0 prints the address, 1 means none reported, 2 means the query failed.
#shellcheck disable=SC2329
utm_vm_query_ipv4() {
  local id="$1" line
  if ! utm_automation query-ip "$id" >&2; then
    return 2
  fi
  while IFS= read -r line; do
    line="$(utm_trim "$line")"
    if [[ "$line" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s' "$line"
      return 0
    fi
  done <<<"$UTM_REPLY"
  return 1
}

# 0 prints the address, 1 means none appeared in time, 2 means no query worked.
#shellcheck disable=SC2329
utm_vm_wait_ipv4() {
  local id="$1" label="$2" seconds="$3" attempts="$4" attempt=0 address="" rc=1
  while [[ "$attempt" -lt "$attempts" ]]; do
    if address="$(utm_vm_query_ipv4 "$id")"; then
      printf '%s' "$address"
      return 0
    else
      rc=$?
    fi
    print_status "Waiting for UTM to report an IPv4 address for $label $(utm_describe_vm "$id")" >&2
    sleep "$seconds"
    attempt=$((attempt + 1))
  done
  return "$rc"
}
