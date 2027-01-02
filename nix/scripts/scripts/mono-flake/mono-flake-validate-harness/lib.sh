#!/bin/bash
# Support code for mono-flake-validate/test.sh: the assertion helpers, the fake
# `nix` the scenarios run, and the eval/build tables they answer from.

#shellcheck disable=SC2154,SC2034
# ROOT, STUB, WORLD, STATE, FLAKE, SCRIPT and failures are owned by the harness.

#shellcheck disable=SC2329
fail() {
  failures=$((failures + 1))
  FAILURES+=("$*")
  return 0
}

#shellcheck disable=SC2329
assert_status() {
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_output_contains() {
  local file="$1" needle="$2" label="$3"
  if ! grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' in the output; contents were:"
    cat -- "$file" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
assert_output_lacks() {
  local file="$1" needle="$2" label="$3"
  if grep -q -F -- "$needle" "$file"; then
    fail "$label: expected '$needle' to be absent from the output; contents were:"
    cat -- "$file" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
line_count() {
  local file="$1" count=""
  if [[ -f "$file" ]]; then
    count="$(wc -l <"$file")"
  fi
  printf '%s' "${count//[[:space:]]/}"
}

#shellcheck disable=SC2329
assert_line_count() {
  local file="$1" expected="$2" label="$3" actual
  actual="$(line_count "$file")"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected $expected line(s) in ${file##*/}, got $actual:"
    cat -- "$file" >&2
  fi
  return 0
}

#shellcheck disable=SC2329
assert_peak() {
  local expected="$1" label="$2" actual
  actual="$(<"$STATE/max")"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected at most $expected concurrent build(s), saw $actual"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_builds() {
  local expected="$1" label="$2" actual=""
  if [[ -f "$WORLD/builds.log" ]]; then
    actual="$(<"$WORLD/builds.log")"
  fi
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: build invocations differ
--- expected ---
$expected
--- actual ---
$actual"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_dir_contains() {
  local dir="$1" needle="$2" label="$3"
  if ! grep -r -q -F -- "$needle" "$dir"; then
    fail "$label: expected '$needle' in a log below $dir"
  fi
  return 0
}

#shellcheck disable=SC2329
assert_empty_dir() {
  local dir="$1" label="$2" entries=""
  if [[ -d "$dir" ]]; then
    entries="$(ls -A "$dir")"
  fi
  if [[ -n "$entries" ]]; then
    fail "$label: expected $dir to be empty, found: $entries"
  fi
  return 0
}

# The fake nix: `config show`, `eval`, `build` and `flake check` answered from
# $WORLD, with its own concurrency counter so --max-parallel is measurable.
#shellcheck disable=SC2329
write_nix_stub() {
  cat >"$1" <<'STUB'
#!/bin/bash
set -uo pipefail

WORLD="${FAKE_NIX_WORLD:?FAKE_NIX_WORLD is not set}"
STATE="$WORLD/state"
printf '%s\n' "$*" >>"$WORLD/calls.log"

lock() {
  local tries=0
  while ! mkdir "$STATE/lock" 2>/dev/null; do
    tries=$((tries + 1))
    if [[ "$tries" -gt 3000 ]]; then
      return 1
    fi
    sleep 0.01
  done
  return 0
}

unlock() {
  rmdir "$STATE/lock" 2>/dev/null || true
}

read_counter() {
  local value=""
  if [[ -f "$1" ]]; then
    value="$(<"$1")"
  fi
  printf '%s' "${value:-0}"
}

lookup() {
  local file="$1" ref="$2" key value found=1
  if [[ -f "$file" ]]; then
    while IFS=$'\t' read -r key value; do
      if [[ "$key" == "$ref" ]]; then
        printf '%s\n' "$value"
        found=0
        break
      fi
    done <"$file"
  fi
  return "$found"
}

last_positional() {
  local ref=""
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
    --apply) shift ;;
    -*) ;;
    *) ref="$1" ;;
    esac
    shift
  done
  printf '%s' "$ref"
}

command="$1"
shift
case "$command" in
config | show-config)
  if [[ -n "${FAKE_NIX_CONFIG_STATUS:-}" ]]; then
    printf 'fake nix: the configuration is unavailable\n' >&2
    exit "$FAKE_NIX_CONFIG_STATUS"
  fi
  cat "$WORLD/config"
  ;;
eval)
  ref="$(last_positional "$@")"
  if ! value="$(lookup "$WORLD/evals" "$ref")"; then
    printf 'error: attribute %s is not in this fixture\n' "$ref" >&2
    exit 1
  fi
  printf '%s\n' "$value"
  ;;
build)
  ref="$(last_positional "$@")"
  printf '%s\n' "$ref" >>"$WORLD/builds.log"
  lock
  active=$(( $(read_counter "$STATE/active") + 1 ))
  printf '%s' "$active" >"$STATE/active"
  if [[ "$active" -gt "$(read_counter "$STATE/max")" ]]; then
    printf '%s' "$active" >"$STATE/max"
  fi
  unlock
  sleep "${FAKE_NIX_BUILD_SLEEP:-0}"
  status="$(lookup "$WORLD/build-status" "$ref" || printf '0')"
  lock
  active=$(( $(read_counter "$STATE/active") - 1 ))
  printf '%s' "$active" >"$STATE/active"
  unlock
  if [[ "$status" != "0" ]]; then
    printf 'fake nix: forced build failure for %s\n' "$ref"
  fi
  exit "$status"
  ;;
flake)
  subcommand="${1:-}"
  if [[ "$subcommand" != "check" ]]; then
    printf 'fake nix: unsupported flake subcommand %s\n' "$subcommand" >&2
    exit 91
  fi
  printf '%s\n' "$*" >>"$WORLD/flake-check.log"
  exit "${FAKE_NIX_FLAKE_CHECK_STATUS:-0}"
  ;;
*)
  printf 'fake nix: unsupported command %s\n' "$command" >&2
  exit 92
  ;;
esac
STUB
  chmod 0755 "$1"
}

#shellcheck disable=SC2329
json_array() {
  local item out="[" sep=""
  for item in "$@"; do
    out="$out$sep\"$item\""
    sep=","
  done
  printf '%s]' "$out"
}

#shellcheck disable=SC2329
write_config() {
  local local_system="${1:-aarch64-darwin}"
  local extra="${2:-}"
  local builders="${3:-}"
  local features="${4:-benchmark big-parallel nixos-test}"
  {
    printf 'system = %s\n' "$local_system"
    printf 'extra-platforms = %s\n' "$extra"
    printf 'system-features = %s\n' "$features"
    printf 'builders = %s\n' "$builders"
    printf 'max-jobs = 4\n'
  } >"$WORLD/config"
}

#shellcheck disable=SC2329
reset_world() {
  rm -rf -- "$WORLD"
  mkdir -p "$STATE"
  : >"$WORLD/evals"
  : >"$WORLD/build-status"
  : >"$WORLD/calls.log"
  : >"$WORLD/builds.log"
  : >"$WORLD/flake-check.log"
  printf '0' >"$STATE/active"
  printf '0' >"$STATE/max"
  write_config aarch64-darwin "" ""
}

#shellcheck disable=SC2329
add_eval() {
  printf '%s\t%s\n' "$1" "$2" >>"$WORLD/evals"
}

#shellcheck disable=SC2329
add_list() {
  local attr="$1"
  shift
  add_eval "$FLAKE#$attr" "$(json_array "$@")"
}

#shellcheck disable=SC2329
add_empty_list() {
  add_eval "$FLAKE#$1" "[]"
}

#shellcheck disable=SC2329
add_drv() {
  local attr="$1" target_system="$2" features="$3"
  add_eval "$FLAKE#$attr" "{\"system\":\"$target_system\",\"features\":$features}"
}

#shellcheck disable=SC2329
add_host() {
  add_drv "$1.$2.config.system.build.toplevel" "$3" "$4"
}

#shellcheck disable=SC2329
add_check() {
  add_drv "checks.$1.$2" "$3" "$4"
}

#shellcheck disable=SC2329
add_build_status() {
  printf '%s\t%s\n' "$FLAKE#$1" "${2:-0}" >>"$WORLD/build-status"
}

#shellcheck disable=SC2329
reset_peak() {
  printf '0' >"$STATE/max"
}

# Runs the script under test against the current world and prints its exit
# status; the caller passes `KEY=VALUE` overrides before a `--` and then the
# script's own arguments.
#shellcheck disable=SC2329
run_script() {
  local out="$1"
  local status=0
  shift
  local -a envs=(
    "FAKE_NIX_WORLD=$WORLD"
    "MONO_FLAKE_VALIDATE_NIX=$STUB"
    "TMPDIR=$ROOT/tmp"
    "PERSONAL_MONOREPO_LOCATION=$MONOREPO"
  )
  while [[ "$#" -gt 0 && "$1" != "--" ]]; do
    envs+=("$1")
    shift
  done
  if [[ "$#" -gt 0 ]]; then
    shift
  fi
  mkdir -p "$STATE"
  printf '0' >"$STATE/active"
  : >"$WORLD/calls.log"
  : >"$WORLD/builds.log"
  : >"$WORLD/flake-check.log"
  if env "${envs[@]}" "$SCRIPT" "$@" >"$out" 2>&1; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}
