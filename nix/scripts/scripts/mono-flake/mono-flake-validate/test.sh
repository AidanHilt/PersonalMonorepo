#!/bin/bash
# Harness for mono-flake-validate. The fake nix it talks to, and the assertion
# helpers and fixture tables its scenarios use, live in the
# mono-flake-validate-harness lib beside it.

#include mono-flake-validate-harness

failures=0
FAILURES=()

ROOT="$(mktemp -d)"
STUB_DIR="$ROOT/bin"
STUB="$STUB_DIR/nix"
WORLD="$ROOT/world"
STATE="$WORLD/state"
MONOREPO="$ROOT/mono"
FLAKE="$MONOREPO/nix/mono-flake-refactor"
ALT="$ROOT/alt/flake"
SCRIPT="${SCRIPT_UNDER_TEST:-}/bin/mono-flake-validate"

cleanup() {
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

if [[ -z "${SCRIPT_UNDER_TEST:-}" ]]; then
  printf '%s\n' 'mono-flake-validate: SCRIPT_UNDER_TEST is empty; this harness needs the built script' >&2
  exit 1
fi

mkdir -p "$STUB_DIR" "$ROOT/tmp" "$FLAKE" "$ALT"
: >"$FLAKE/flake.nix"
: >"$ALT/flake.nix"
write_nix_stub "$STUB"

scenario_help() {
  local out="$ROOT/help.out" status
  reset_world
  status="$(run_script "$out" -- --help)"
  assert_status "$status" 0 "help"
  assert_output_contains "$out" "Usage:" "help: the usage line"
  assert_output_contains "$out" "--max-parallel" "help: the concurrency flag"
  assert_output_contains "$out" "FLAKE" "help: the flake argument"
  assert_line_count "$WORLD/calls.log" 0 "help: no nix invocation"
}

scenario_missing_context() {
  local out="$ROOT/missing.out" status
  reset_world
  status="$(run_script "$out" PERSONAL_MONOREPO_LOCATION= --)"
  assert_status "$status" 1 "no flake and no monorepo"
  assert_output_contains "$out" "PERSONAL_MONOREPO_LOCATION is unset" "no flake and no monorepo: the error"
  assert_line_count "$WORLD/calls.log" 0 "no flake and no monorepo: no nix invocation"

  status="$(run_script "$out" -- "$ROOT/not-a-flake")"
  assert_status "$status" 1 "not a flake"
  assert_output_contains "$out" "holds no flake.nix" "not a flake: the error"
  assert_line_count "$WORLD/calls.log" 0 "not a flake: no nix invocation"
}

scenario_invalid_parallel() {
  local out="$ROOT/parallel.out" status
  reset_world
  status="$(run_script "$out" -- -n 0)"
  assert_status "$status" 1 "parallel 0"
  assert_output_contains "$out" "positive integer" "parallel 0: the error"
  assert_line_count "$WORLD/calls.log" 0 "parallel 0: no nix invocation"
}

scenario_local_matches() {
  local out="$ROOT/local.out" status expected
  reset_world
  add_list nixosConfigurations alpha beta
  add_host nixosConfigurations alpha aarch64-darwin null
  add_host nixosConfigurations beta aarch64-darwin null
  add_list darwinConfigurations mac
  add_host darwinConfigurations mac aarch64-darwin null
  add_list checks aarch64-darwin
  add_list checks.aarch64-darwin unit other
  add_check aarch64-darwin unit aarch64-darwin null
  add_check aarch64-darwin other aarch64-darwin null

  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "local systems"
  assert_output_contains "$out" "built: 5" "local systems: every target built"
  assert_output_contains "$out" "skipped: 0" "local systems: nothing skipped"
  assert_output_contains "$out" "flake check: passed" "local systems: the flake-level check ran"
  assert_line_count "$WORLD/flake-check.log" 1 "local systems: one flake-level check"
  expected="$FLAKE#nixosConfigurations.alpha.config.system.build.toplevel
$FLAKE#nixosConfigurations.beta.config.system.build.toplevel
$FLAKE#darwinConfigurations.mac.config.system.build.toplevel
$FLAKE#checks.aarch64-darwin.unit
$FLAKE#checks.aarch64-darwin.other"
  assert_builds "$expected" "local systems: the flake path and attribute paths"
}

scenario_local_paths_from_flake() {
  local out="$ROOT/paths.out" status expected
  reset_world
  add_eval "$FLAKE#nixosConfigurations" "[]"
  add_eval "$FLAKE#darwinConfigurations" "[]"
  add_eval "$FLAKE#checks" "[]"
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "empty flake"
  assert_output_contains "$out" "built: 0" "empty flake: nothing to build"

  reset_world
  add_eval "$ALT#nixosConfigurations" "$(json_array only)"
  add_eval "$ALT#nixosConfigurations.only.config.system.build.toplevel" '{"system":"aarch64-darwin","features":null}'
  add_eval "$ALT#darwinConfigurations" "[]"
  add_eval "$ALT#checks" "[]"
  status="$(run_script "$out" PERSONAL_MONOREPO_LOCATION= -- -n 1 "$ALT")"
  assert_status "$status" 0 "explicit flake path"
  expected="$ALT#nixosConfigurations.only.config.system.build.toplevel"
  assert_builds "$expected" "explicit flake path: the given flake is used"

  printf '0' >"$STATE/active"
  : >"$WORLD/builds.log"
  if (cd "$ROOT" && env FAKE_NIX_WORLD="$WORLD" MONO_FLAKE_VALIDATE_NIX="$STUB" \
    TMPDIR="$ROOT/tmp" PERSONAL_MONOREPO_LOCATION= "$SCRIPT" alt/flake) >"$out" 2>&1; then
    status=0
  else
    status=$?
  fi
  assert_status "$status" 0 "relative flake path"
  assert_builds "$expected" "relative flake path: resolved to the same flake"
}

scenario_skips_only_succeeds() {
  local out="$ROOT/skip.out" status
  reset_world
  add_list nixosConfigurations remote
  add_host nixosConfigurations remote x86_64-linux null
  add_list darwinConfigurations mac
  add_host darwinConfigurations mac x86_64-linux null
  add_list checks aarch64-darwin
  add_list checks.aarch64-darwin unit
  add_check aarch64-darwin unit x86_64-linux null
  status="$(run_script "$out" -- -n 2)"
  assert_status "$status" 0 "unsupported targets"
  assert_output_contains "$out" "skipped: 3" "unsupported targets: all three skipped"
  assert_output_contains "$out" "built: 0" "unsupported targets: nothing built"
  assert_output_contains "$out" "no local or configured remote builder provides x86_64-linux" "unsupported targets: the reason"
  assert_line_count "$WORLD/builds.log" 0 "unsupported targets: no build attempted"
}

scenario_extra_platforms() {
  local out="$ROOT/extra.out" status
  reset_world
  write_config aarch64-darwin "x86_64-linux" ""
  add_list nixosConfigurations binfmt
  add_host nixosConfigurations binfmt x86_64-linux null
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "extra-platforms"
  assert_output_contains "$out" "built: 1" "extra-platforms: the foreign system is buildable locally"
  assert_output_contains "$out" "local builder" "extra-platforms: matched locally"
}

scenario_remote_builder() {
  local out="$ROOT/remote.out" status
  reset_world
  write_config aarch64-darwin "" "ssh://linux-builder x86_64-linux /root/.ssh/id_ed25519 4 1 benchmark,big-parallel"
  add_list nixosConfigurations builder-host
  add_host nixosConfigurations builder-host x86_64-linux '["benchmark","big-parallel"]'
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "remote builder"
  assert_output_contains "$out" "built: 1" "remote builder: the target is built"
  assert_output_contains "$out" "remote builder ssh://linux-builder" "remote builder: matched through the builder"

  reset_world
  write_config aarch64-darwin "" "ssh://linux-builder x86_64-linux - 4 1 benchmark"
  add_list nixosConfigurations kvm-host
  add_host nixosConfigurations kvm-host x86_64-linux '["kvm"]'
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "remote builder without the feature"
  assert_output_contains "$out" "skipped: 1" "remote builder without the feature: skipped"
  assert_output_contains "$out" "with the required features kvm" "remote builder without the feature: the reason"
  assert_line_count "$WORLD/builds.log" 0 "remote builder without the feature: no build attempted"
}

scenario_builder_file() {
  local out="$ROOT/file.out" status
  reset_world
  printf 'ssh://from-file x86_64-linux - 4 1 big-parallel\n' >"$WORLD/machines"
  write_config aarch64-darwin "" "@$WORLD/machines"
  add_list nixosConfigurations from-file
  add_host nixosConfigurations from-file x86_64-linux '["big-parallel"]'
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "builders from a file"
  assert_output_contains "$out" "remote builder ssh://from-file" "builders from a file: the file entry is used"

  reset_world
  write_config aarch64-darwin "" "@$WORLD/absent-machines"
  add_list nixosConfigurations unused
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 1 "unreadable builders file"
  assert_output_contains "$out" "cannot determine builder capability" "unreadable builders file: the refusal"
  assert_output_contains "$out" "absent-machines" "unreadable builders file: the path"
  assert_line_count "$WORLD/builds.log" 0 "unreadable builders file: no build attempted"

  reset_world
  write_config aarch64-darwin "" "ssh://a x86_64-linux - 4 1 benchmark ssh://b aarch64-linux - 4 1"
  add_list nixosConfigurations unused
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 1 "ambiguous builders value"
  assert_output_contains "$out" "cannot be a single machine" "ambiguous builders value: the refusal"
  assert_line_count "$WORLD/builds.log" 0 "ambiguous builders value: no build attempted"
}

scenario_feature_constraints() {
  local out="$ROOT/features.out" status
  reset_world
  write_config aarch64-darwin "" "" "benchmark"
  add_list nixosConfigurations needs-feature plain
  add_host nixosConfigurations needs-feature aarch64-darwin '["big-parallel"]'
  add_host nixosConfigurations plain aarch64-darwin '[]'
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "local feature gap"
  assert_output_contains "$out" "built: 1" "local feature gap: the plain target is built"
  assert_output_contains "$out" "skipped: 1" "local feature gap: the feature target is skipped"
  assert_output_contains "$out" "with the required features big-parallel" "local feature gap: the reason"

  reset_world
  add_list nixosConfigurations unknown-features
  add_host nixosConfigurations unknown-features aarch64-darwin null
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "unknown features"
  assert_output_contains "$out" "built: 1" "unknown features: matched by system and built"
  assert_output_contains "$out" "requiredSystemFeatures is unavailable" "unknown features: the warning"
}

scenario_unknown_configuration() {
  local out="$ROOT/config.out" status
  reset_world
  add_list nixosConfigurations alpha
  add_host nixosConfigurations alpha aarch64-darwin null
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" FAKE_NIX_CONFIG_STATUS=1 -- -n 1)"
  assert_status "$status" 1 "unknown configuration"
  assert_output_contains "$out" "cannot determine builder capability" "unknown configuration: the refusal"
  assert_output_lacks "$out" "skipped:" "unknown configuration: no target is claimed unsupported"
  assert_line_count "$WORLD/builds.log" 0 "unknown configuration: no build attempted"
}

scenario_discovery_error() {
  local out="$ROOT/discovery.out" status
  reset_world
  add_list nixosConfigurations alpha beta
  add_host nixosConfigurations beta aarch64-darwin null
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 1 "discovery error"
  assert_output_contains "$out" "discovery error" "discovery error: its own category"
  assert_output_contains "$out" "discovery errors: 1" "discovery error: counted"
  assert_output_contains "$out" "not in this fixture" "discovery error: the nix failure is reported"
  assert_output_contains "$out" "built: 1" "discovery error: the other target is still built"
}

scenario_build_failure() {
  local out="$ROOT/failure.out" status
  reset_world
  add_list nixosConfigurations alpha beta gamma
  add_host nixosConfigurations alpha aarch64-darwin null
  add_host nixosConfigurations beta aarch64-darwin null
  add_host nixosConfigurations gamma aarch64-darwin null
  add_build_status "nixosConfigurations.beta.config.system.build.toplevel" 1
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 2)"
  assert_status "$status" 1 "build failure"
  assert_output_contains "$out" "FAILED" "build failure: named in the summary"
  assert_output_contains "$out" "built: 2" "build failure: the other targets are built"
  assert_output_contains "$out" "failed: 1" "build failure: counted"
  assert_output_contains "$out" "failed log:" "build failure: the log is pointed at"
  assert_output_contains "$out" "forced build failure" "build failure: the log tail is shown"
  assert_line_count "$WORLD/builds.log" 3 "build failure: every target is still attempted"
}

scenario_flake_check_failure() {
  local out="$ROOT/flake-check.out" status
  reset_world
  add_empty_list nixosConfigurations
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" FAKE_NIX_FLAKE_CHECK_STATUS=1 -- -n 1)"
  assert_status "$status" 1 "flake check failure"
  assert_output_contains "$out" "flake check: failed" "flake check failure: reported in the summary"
  assert_output_contains "$out" "its log is" "flake check failure: the log is pointed at"
}

scenario_concurrency() {
  local out="$ROOT/concurrency.out" status expected
  reset_world
  add_list nixosConfigurations one two three four
  add_host nixosConfigurations one aarch64-darwin null
  add_host nixosConfigurations two aarch64-darwin null
  add_host nixosConfigurations three aarch64-darwin null
  add_host nixosConfigurations four aarch64-darwin null
  add_empty_list darwinConfigurations
  add_empty_list checks

  status="$(run_script "$out" FAKE_NIX_BUILD_SLEEP=0.3 -- -n 2)"
  assert_status "$status" 0 "concurrency limit 2"
  assert_peak 2 "concurrency limit 2"
  assert_line_count "$WORLD/builds.log" 4 "concurrency limit 2: every target built"

  reset_peak
  status="$(run_script "$out" FAKE_NIX_BUILD_SLEEP=0.1 -- -n 1)"
  assert_status "$status" 0 "concurrency limit 1"
  assert_peak 1 "concurrency limit 1"
  expected="$FLAKE#nixosConfigurations.one.config.system.build.toplevel
$FLAKE#nixosConfigurations.two.config.system.build.toplevel
$FLAKE#nixosConfigurations.three.config.system.build.toplevel
$FLAKE#nixosConfigurations.four.config.system.build.toplevel"
  assert_builds "$expected" "concurrency limit 1: discovery order is kept"
}

scenario_attribute_quoting() {
  local out="$ROOT/quoting.out" status expected
  reset_world
  add_eval "$FLAKE#nixosConfigurations" "$(json_array "odd host")"
  add_eval "$FLAKE#nixosConfigurations.\"odd host\".config.system.build.toplevel" '{"system":"aarch64-darwin","features":null}'
  add_eval "$FLAKE#darwinConfigurations" "[]"
  add_eval "$FLAKE#checks" "$(json_array aarch64-darwin)"
  add_eval "$FLAKE#checks.aarch64-darwin" "$(json_array "check.with.dots" "2fast")"
  add_eval "$FLAKE#checks.aarch64-darwin.\"check.with.dots\"" '{"system":"aarch64-darwin","features":null}'
  add_eval "$FLAKE#checks.aarch64-darwin.\"2fast\"" '{"system":"aarch64-darwin","features":null}'
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "attribute quoting"
  expected="$FLAKE#nixosConfigurations.\"odd host\".config.system.build.toplevel
$FLAKE#checks.aarch64-darwin.\"check.with.dots\"
$FLAKE#checks.aarch64-darwin.\"2fast\""
  assert_builds "$expected" "attribute quoting: names are quoted in the attribute path"
}

scenario_logs() {
  local out="$ROOT/logs.out" status
  reset_world
  add_list nixosConfigurations alpha
  add_host nixosConfigurations alpha aarch64-darwin null
  add_build_status "nixosConfigurations.alpha.config.system.build.toplevel" 1
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1 --log-dir "$ROOT/logs")"
  assert_status "$status" 1 "log dir"
  assert_dir_contains "$ROOT/logs" "forced build failure" "log dir: the per-target log is kept"
  assert_output_contains "$WORLD/flake-check.log" "--no-build" "log dir: the flake-level check never builds"
  assert_output_contains "$WORLD/flake-check.log" "--all-systems" "log dir: the flake-level check covers every system"
}

scenario_temporary_cleanup() {
  local out="$ROOT/temp.out" status
  reset_world
  add_list nixosConfigurations alpha
  add_host nixosConfigurations alpha aarch64-darwin null
  add_empty_list darwinConfigurations
  add_empty_list checks
  status="$(run_script "$out" -- -n 1)"
  assert_status "$status" 0 "temporary logs"
  assert_empty_dir "$ROOT/tmp" "temporary logs: the temporary directory is removed"
}

scenario_help
scenario_missing_context
scenario_invalid_parallel
scenario_local_matches
scenario_local_paths_from_flake
scenario_skips_only_succeeds
scenario_extra_platforms
scenario_remote_builder
scenario_builder_file
scenario_feature_constraints
scenario_unknown_configuration
scenario_discovery_error
scenario_build_failure
scenario_flake_check_failure
scenario_concurrency
scenario_attribute_quoting
scenario_logs
scenario_temporary_cleanup

if [[ "$failures" -ne 0 ]]; then
  for message in "${FAILURES[@]}"; do
    printf 'FAIL: %s\n' "$message" >&2
  done
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf '%s\n' 'mono-flake-validate: all assertions passed'
