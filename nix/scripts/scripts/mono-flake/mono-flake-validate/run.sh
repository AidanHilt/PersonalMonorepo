#!/bin/bash

set -euo pipefail

#include printing-and-output
#include args-and-help
#include env-checks
#include mono-flake-validate-capability

: "${EXE_nix:=}" # runtime-dependency placeholder, substituted at build time
: "${EXE_jq:=}"  # runtime-dependency placeholder, substituted at build time

NIX_BIN="${MONO_FLAKE_VALIDATE_NIX:-${EXE_nix}}"
JQ_BIN="${EXE_jq}"
DEFAULT_FLAKE_SUBDIR="nix/mono-flake-refactor"

FLAKE_ARG=""
MAX_PARALLEL=""
LOG_DIR=""
FLAKE_DIR=""
OWN_LOG_DIR=false
ERR_FILE=""
FLAKE_CHECK_STATUS="not run"

declare -a T_LABEL=()
declare -a T_ATTR=()
declare -a T_SYSTEM=()
declare -a T_FEATURES=()
declare -a T_STATUS=()
declare -a T_DETAIL=()
declare -a JOB_PIDS=()

args_description "Build every host toplevel and every check derivation of a mono flake, skipping only the targets no local or configured remote builder can build."
args_example "$(basename "$0")                                     # \$PERSONAL_MONOREPO_LOCATION/$DEFAULT_FLAKE_SUBDIR"
args_example "$(basename "$0") -n 2 --log-dir ./validate-logs ~/src/PersonalMonorepo/nix/mono-flake"
args_value "-n" "--max-parallel" MAX_PARALLEL "JOBS" "Build at most JOBS targets at a time (default: the CPU count)"
args_value "" "--log-dir" LOG_DIR "DIR" "Keep per-target logs in DIR instead of a temporary directory"
args_positional "FLAKE" FLAKE_ARG "Path to the mono flake to validate" optional

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

resolve_flake() {
  local path="${1:-}"
  if [[ -z "$path" ]]; then
    if [[ -z "${PERSONAL_MONOREPO_LOCATION:-}" ]]; then
      print_error "no flake path given and PERSONAL_MONOREPO_LOCATION is unset"
      print_error "pass a flake path as the first argument, or set PERSONAL_MONOREPO_LOCATION to a monorepo checkout"
      exit 1
    fi
    path="${PERSONAL_MONOREPO_LOCATION%/}/${DEFAULT_FLAKE_SUBDIR}"
  fi
  if [[ ! -f "$path/flake.nix" ]]; then
    print_error "not a flake: '$path' holds no flake.nix"
    exit 1
  fi
  FLAKE_DIR="$(cd -- "$path" && pwd)"
}

default_parallel() {
  local n=""
  if command -v nproc >/dev/null 2>&1; then
    n="$(nproc 2>/dev/null || true)"
  elif command -v sysctl >/dev/null 2>&1; then
    n="$(sysctl -n hw.ncpu 2>/dev/null || true)"
  fi
  if [[ ! "$n" =~ ^[1-9][0-9]*$ ]]; then
    n=4
  fi
  printf '%s' "$n"
}

validate_parallel() {
  if [[ -z "$MAX_PARALLEL" ]]; then
    MAX_PARALLEL="$(default_parallel)"
  fi
  if [[ ! "$MAX_PARALLEL" =~ ^[1-9][0-9]*$ ]]; then
    print_error "--max-parallel must be a positive integer, got '$MAX_PARALLEL'"
    exit 1
  fi
}

prepare_log_dir() {
  if [[ -n "$LOG_DIR" ]]; then
    mkdir -p -- "$LOG_DIR"
    LOG_DIR="$(cd -- "$LOG_DIR" && pwd)"
    return 0
  fi
  OWN_LOG_DIR=true
  LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mono-flake-validate.XXXXXXXX")"
}

init_err_file() {
  ERR_FILE="$LOG_DIR/errors"
  : >"$ERR_FILE"
  mkdir -p "$LOG_DIR/status"
}

#shellcheck disable=SC2329
on_exit() {
  if [[ "$OWN_LOG_DIR" == true && -n "$LOG_DIR" ]]; then
    rm -rf -- "$LOG_DIR"
  fi
}

#shellcheck disable=SC2329
interrupt() {
  local pid
  trap - INT TERM
  print_warning "interrupted; stopping the builds already running"
  for pid in "${JOB_PIDS[@]}"; do
    kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  exit 130
}

add_target() {
  T_LABEL+=("$1")
  T_ATTR+=("$2")
  T_SYSTEM+=("$3")
  T_FEATURES+=("$4")
  T_STATUS+=("pending")
  T_DETAIL+=("")
}

add_discovery_error() {
  T_LABEL+=("$1")
  T_ATTR+=("")
  T_SYSTEM+=("")
  T_FEATURES+=("")
  T_STATUS+=("discovery-error")
  T_DETAIL+=("$2")
}

discover_hosts() {
  local output="$1" names name attr described system features
  if ! names="$(nix_attr_names "$output")"; then
    add_discovery_error "$output" "cannot list hosts: $(error_detail)"
    return 0
  fi
  read_lines "$names"
  for name in "${READ_LINES[@]}"; do
    attr="$output.$(attr_name "$name").config.system.build.toplevel"
    if ! described="$(describe_drv "$attr")"; then
      add_discovery_error "$output.$name" "cannot read its target system: $(error_detail)"
      continue
    fi
    system="${described%%$'\t'*}"
    features="${described#*$'\t'}"
    add_target "$output.$name" "$attr" "$system" "$features"
  done
}

discover_checks() {
  local systems system names name attr described system_of features
  local -a check_names=()
  if ! systems="$(nix_attr_names "checks")"; then
    add_discovery_error "checks" "cannot list check systems: $(error_detail)"
    return 0
  fi
  read_lines "$systems"
  for system in "${READ_LINES[@]}"; do
    if ! names="$(nix_attr_names "checks.$(attr_name "$system")")"; then
      add_discovery_error "checks.$system" "cannot list checks: $(error_detail)"
      continue
    fi
    read_lines "$names"
    check_names=("${READ_LINES[@]}")
    for name in "${check_names[@]}"; do
      attr="checks.$(attr_name "$system").$(attr_name "$name")"
      if ! described="$(describe_drv "$attr")"; then
        add_discovery_error "checks.$system.$name" "cannot read its target system: $(error_detail)"
        continue
      fi
      system_of="${described%%$'\t'*}"
      features="${described#*$'\t'}"
      add_target "checks.$system.$name" "$attr" "$system_of" "$features"
    done
  done
}

discover_targets() {
  discover_hosts nixosConfigurations
  discover_hosts darwinConfigurations
  discover_checks
}

classify_targets() {
  local i detail capability unknown=0
  for i in "${!T_LABEL[@]}"; do
    if [[ "${T_STATUS[$i]}" != "pending" ]]; then
      continue
    fi
    if [[ "${T_FEATURES[$i]}" == "$FEATURES_UNKNOWN" ]]; then
      unknown=$((unknown + 1))
    fi
    capability="$(capability_for "${T_SYSTEM[$i]}" "${T_FEATURES[$i]}")"
    case "$capability" in
    local)
      T_DETAIL[i]="local builder"
      ;;
    builder:*)
      T_DETAIL[i]="remote builder ${capability#builder:}"
      ;;
    *)
      detail="no local or configured remote builder provides ${T_SYSTEM[$i]}"
      if [[ "${T_FEATURES[$i]}" != "$FEATURES_UNKNOWN" && -n "${T_FEATURES[$i]}" ]]; then
        detail="${detail} with the required features ${T_FEATURES[$i]}"
      fi
      T_STATUS[i]="skipped"
      T_DETAIL[i]="$detail"
      ;;
    esac
  done
  if [[ "$unknown" -gt 0 ]]; then
    print_warning "requiredSystemFeatures is unavailable for $unknown target(s); they are matched by system only"
  fi
}

target_log() {
  local slug="${T_LABEL[$1]//[^A-Za-z0-9._-]/-}"
  printf '%s/%03d-%s.log' "$LOG_DIR" "$1" "$slug"
}

build_one() {
  local i="$1" log
  log="$(target_log "$i")"
  print_status "building ${T_LABEL[$i]} (${T_SYSTEM[$i]}, ${T_DETAIL[$i]})"
  if "$NIX_BIN" build --no-link "$(flake_ref "${T_ATTR[$i]}")" >"$log" 2>&1; then
    printf 'built' >"$LOG_DIR/status/$i"
  else
    printf 'failed' >"$LOG_DIR/status/$i"
  fi
}

build_targets() {
  local i running=0
  for i in "${!T_LABEL[@]}"; do
    if [[ "${T_STATUS[$i]}" != "pending" ]]; then
      continue
    fi
    while [[ "$running" -ge "$MAX_PARALLEL" ]]; do
      wait -n 2>/dev/null || true
      running=$((running - 1))
    done
    build_one "$i" &
    JOB_PIDS+=("$!")
    running=$((running + 1))
  done
  wait 2>/dev/null || true
  for i in "${!T_LABEL[@]}"; do
    if [[ -f "$LOG_DIR/status/$i" ]]; then
      T_STATUS[i]="$(<"$LOG_DIR/status/$i")"
    fi
  done
}

count_status() {
  local i n=0
  for i in "${!T_STATUS[@]}"; do
    if [[ "${T_STATUS[$i]}" == "$1" ]]; then
      n=$((n + 1))
    fi
  done
  printf '%s' "$n"
}

run_flake_check() {
  local log="$LOG_DIR/flake-check.log"
  print_status "evaluating the flake (nix flake check --no-build --all-systems)"
  if "$NIX_BIN" flake check --no-build --all-systems "$FLAKE_DIR" >"$log" 2>&1; then
    FLAKE_CHECK_STATUS="passed"
    return 0
  fi
  FLAKE_CHECK_STATUS="failed"
  print_warning "nix flake check failed; its log is $log"
}

print_summary() {
  local i verdict built failed skipped errors
  built="$(count_status built)"
  failed="$(count_status failed)"
  skipped="$(count_status skipped)"
  errors="$(count_status discovery-error)"
  printf '\n'
  print_status "mono-flake-validate: $FLAKE_DIR"
  for i in "${!T_LABEL[@]}"; do
    case "${T_STATUS[$i]}" in
    built) verdict="built" ;;
    skipped) verdict="skipped" ;;
    failed) verdict="FAILED" ;;
    discovery-error) verdict="discovery error" ;;
    *) verdict="${T_STATUS[$i]}" ;;
    esac
    printf '  %-16s %s' "$verdict" "${T_LABEL[$i]}"
    if [[ -n "${T_SYSTEM[$i]}" ]]; then
      printf ' [%s]' "${T_SYSTEM[$i]}"
    fi
    if [[ -n "${T_DETAIL[$i]}" ]]; then
      printf ' - %s' "${T_DETAIL[$i]}"
    fi
    printf '\n'
  done
  printf '\n'
  printf 'built: %s\n' "$built"
  printf 'skipped: %s\n' "$skipped"
  printf 'failed: %s\n' "$failed"
  printf 'discovery errors: %s\n' "$errors"
  printf 'flake check: %s\n' "$FLAKE_CHECK_STATUS"
  if [[ "$failed" -gt 0 ]]; then
    printf '\n'
    for i in "${!T_LABEL[@]}"; do
      if [[ "${T_STATUS[$i]}" == "failed" ]]; then
        printf 'failed log: %s (last 20 lines)\n' "$(target_log "$i")"
        tail -n 20 "$(target_log "$i")" || true
      fi
    done
  fi
}

resolve_flake "$FLAKE_ARG"
validate_parallel
prepare_log_dir
trap on_exit EXIT
trap interrupt INT TERM
init_err_file
print_status "validating $FLAKE_DIR with up to $MAX_PARALLEL concurrent builds"

if ! load_nix_config; then
  capability_setup "'nix config show' and 'nix show-config' both failed: $(error_detail)"
fi
parse_nix_config
capability_init
run_flake_check
discover_targets
classify_targets
build_targets
print_summary

outcome=0
if [[ "$(count_status failed)" -gt 0 || "$(count_status discovery-error)" -gt 0 || "$FLAKE_CHECK_STATUS" == "failed" ]]; then
  outcome=1
fi
exit "$outcome"
