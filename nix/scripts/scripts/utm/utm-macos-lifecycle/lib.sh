#!/bin/bash
# Starting a managed UTM guest and reading back the IP address UTM reports for
# it, for the orchestration that runs a test inside the guest.
#include utm-macos-automation
#include utm-macos-test-support
#include printing-and-output

UTM_REPLY="${UTM_REPLY:-}"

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
