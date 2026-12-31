#!/bin/bash
# Harness for the start-agent host wrapper (nix/scripts), run as the flake
# check "start-agent-test" (see mkTest in nix/scripts/flake.nix).
#
# The wrapper is a THIN DELEGATION to the stack app: it applies no launch
# configuration of its own. A persona's launch settings -- its default
# arguments, default workdir and secret retrieval -- are the stack launcher's
# business (nix/agentic-ai-stack, pinned by its checks/nix/persona-launch-*.nix
# modules), so this harness pins exactly the delegation contract:
#
#   - the flake reference it runs, and that it works from any directory;
#   - that every caller argument arrives at the stack launcher unchanged, in
#     order, and after the `--` that keeps `nix run` from parsing them;
#   - that the launcher's own exit status is the wrapper's, never masked;
#   - that a missing or wrong PERSONAL_MONOREPO_LOCATION fails before any nix
#     invocation;
#   - and that the SHIPPED text carries no launch configuration of its own, so
#     a wrapper launch and a direct `nix run .#start-agent` cannot diverge.
#
# `${EXE_nix}` resolves to a fixture stub at BUILD time (flake.nix's
# startAgentHarnessStubs and mkTest's SCRIPT_UNDER_TEST), so no nix evaluation,
# real flake, network or host state is involved. Assertion helpers always
# return 0 and only count failures, so one broken expectation cannot hide the
# rest.

failures=0

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_status() {
  # assert_status <actual> <expected> <label>
  if [[ "$1" != "$2" ]]; then
    fail "$3: expected exit $2, got $1"
  fi
  return 0
}

assert_contains() {
  # assert_contains <file> <literal> <label>
  if ! grep -q -F -- "$2" "$1" 2>/dev/null; then
    fail "$3: expected '$2' in $1; contents were:"
    cat -- "$1" >&2 || true # a missing/crashed run's file must not abort the harness
    return 0
  fi
  return 0
}

assert_lacks() {
  # assert_lacks <file> <literal> <label>
  if grep -q -F -- "$2" "$1" 2>/dev/null; then
    fail "$3: expected '$2' to be absent from $1; contents were:"
    cat -- "$1" >&2 || true # a missing/crashed run's file must not abort the harness
    return 0
  fi
  return 0
}

# assert_argv <label> <expected-multiline> : the fake nix recorded exactly this
# argv, one argument per line.
assert_argv() {
  local label="$1" expected="$2" actual
  actual="$(cat -- "$STUB_NIX_ARGV" 2>/dev/null)" || actual=""
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: the delegated argv was:
$actual
--- expected: ---
$expected"
  fi
  return 0
}

# --- fixture ---------------------------------------------------------------

if [[ -z "${SCRIPT_UNDER_TEST:-}" ]]; then
  printf '%s\n' 'start-agent: SCRIPT_UNDER_TEST is empty; this harness needs the build-time stub-wired wrapper' >&2
  exit 1
fi

WRAPPER="$SCRIPT_UNDER_TEST/bin/start-agent"
ROOT="$(mktemp -d)"
MONOREPO="$ROOT/mono"
STACK_REF="$MONOREPO/nix/agentic-ai-stack#start-agent"
STUB_DIR="$ROOT/stubs"
STUB_NIX_ARGV="$STUB_DIR/nix.argv"
export STUB_NIX_ARGV

cleanup() {
  rm -rf -- "$ROOT"
}
trap cleanup EXIT

mkdir -p "$MONOREPO/nix/agentic-ai-stack" "$STUB_DIR" "$ROOT/elsewhere/nested"

# run_start OUT ERR [args...]: runs the real wrapper with the fixture monorepo,
# from the caller's own working directory, and prints its exit status.
run_start() {
  local out="$1" err="$2" status
  shift 2
  rm -f "$out" "$err" "$STUB_NIX_ARGV"
  PERSONAL_MONOREPO_LOCATION="$MONOREPO" "$WRAPPER" "$@" >"$out" 2>"$err"
  status=$?
  printf '%s\n' "$status"
}

# --- scenarios -------------------------------------------------------------

# No arguments: one delegation, to the stack app, with an empty argument list --
# and nothing else invented or forwarded.
scenario_default_delegation() {
  local out="$ROOT/default.out" err="$ROOT/default.err" status
  status="$(run_start "$out" "$err")"
  assert_status "$status" 0 "default delegation"
  assert_argv "default delegation" "run
$STACK_REF
--"
  # The wrapper forwards no secrets and no defaults of its own.
  assert_lacks "$out" "PI_SANDBOX__SECRET__" "default delegation: no secret injection"
}

# Every caller argument reaches the stack launcher verbatim, in order, and
# after the `--` that stops `nix run` parsing them -- including values with
# spaces and flags that look like nix's own.
scenario_arguments_forwarded() {
  local out="$ROOT/args.out" err="$ROOT/args.err" status
  status="$(run_start "$out" "$err" \
    --profile dm \
    --name "two words" \
    --secret "KUBECONFIG=/a path/with spaces" \
    --add=/explicit/equals/form \
    --extra-experimental-features \
    --detached)"
  assert_status "$status" 0 "arguments forwarded"
  assert_argv "arguments forwarded" "run
$STACK_REF
--
--profile
dm
--name
two words
--secret
KUBECONFIG=/a path/with spaces
--add=/explicit/equals/form
--extra-experimental-features
--detached"
}

# The launch works from any directory: the stack reference is absolute, so
# nothing resolves through the caller's $PWD.
scenario_runs_from_any_cwd() {
  local out="$ROOT/cwd.out" err="$ROOT/cwd.err" status
  cd "$ROOT/elsewhere/nested" || fail "cwd: the fixture directory is missing"
  status="$(run_start "$out" "$err" --profile work)"
  cd "$ROOT" || true
  assert_status "$status" 0 "runs from any cwd"
  assert_argv "runs from any cwd" "run
$STACK_REF
--
--profile
work"
}

# The launcher's own exit status is the wrapper's outcome, never masked.
scenario_launcher_failure_propagates() {
  local out="$ROOT/prop.out" err="$ROOT/prop.err" status
  rm -f "$STUB_NIX_ARGV"
  status=0
  FAKE_NIX_STATUS=42 PERSONAL_MONOREPO_LOCATION="$MONOREPO" "$WRAPPER" >"$out" 2>"$err" || status=$?
  assert_status "$status" 42 "launcher failure propagates"
  assert_contains "$err" "forced failure" "launcher failure propagates: the launcher's stderr is not swallowed"
}

# A missing PERSONAL_MONOREPO_LOCATION fails before any nix invocation.
scenario_missing_monorepo() {
  local out="$ROOT/missing.out" err="$ROOT/missing.err" status
  rm -f "$STUB_NIX_ARGV"
  status=0
  env -u PERSONAL_MONOREPO_LOCATION "$WRAPPER" >"$out" 2>"$err" || status=$?
  assert_status "$status" 1 "missing monorepo"
  # print_error writes to stdout (printing-and-output), so the message is
  # asserted against the captured stdout file.
  assert_contains "$out" "PERSONAL_MONOREPO_LOCATION must be set" "missing monorepo: the refusal names the variable"
  if [[ -e "$STUB_NIX_ARGV" ]]; then
    fail "missing monorepo: no nix invocation may have happened"
  fi
}

# A PERSONAL_MONOREPO_LOCATION that does not hold the stack fails the same way.
scenario_monorepo_without_stack() {
  local out="$ROOT/nostack.out" err="$ROOT/nostack.err" status
  rm -f "$STUB_NIX_ARGV"
  status=0
  PERSONAL_MONOREPO_LOCATION="$ROOT/not-a-monorepo" "$WRAPPER" >"$out" 2>"$err" || status=$?
  assert_status "$status" 1 "monorepo without the stack"
  assert_contains "$out" "is not a directory" "monorepo without the stack: the refusal names the path"
  if [[ -e "$STUB_NIX_ARGV" ]]; then
    fail "monorepo without the stack: no nix invocation may have happened"
  fi
}

# --help is answered locally (so it works without a monorepo or nix) and names
# the flags and the delegation, instead of starting a launch.
scenario_help() {
  local out="$ROOT/help.out" err="$ROOT/help.err" status
  rm -f "$STUB_NIX_ARGV"
  status=0
  env -u PERSONAL_MONOREPO_LOCATION "$WRAPPER" --help >"$out" 2>"$err" || status=$?
  assert_status "$status" 0 "--help"
  assert_contains "$out" "--profile PERSONA" "--help: the profile flag"
  assert_contains "$out" "#start-agent" "--help: the stack app it delegates to"
  assert_contains "$out" "launch.json" "--help: where the launch settings live"
  assert_contains "$out" "--dry-run" "--help: a launcher flag users pass through"
  if [[ -e "$STUB_NIX_ARGV" ]]; then
    fail "--help must not invoke the stack launcher"
  fi
}

# The SHIPPED wrapper carries no launch configuration of its own: no launch
# settings path, no secret retrieval, no executable selection. That is what
# makes a wrapper launch and a direct `nix run .#start-agent` identical, and it
# is pinned here so the logic cannot drift back into this flake.
scenario_thin_alias() {
  local shipped="$SCRIPT_PACKAGE/bin/start-agent"
  if [[ ! -r "$shipped" ]]; then
    fail "thin alias: the shipped package is missing or unreadable ($shipped)"
    return 0
  fi
  assert_contains "$shipped" "#start-agent" "thin alias: the shipped wrapper delegates to the stack app"
  # Pinned by the absence of the MACHINERY, not of the word: the --help text
  # names launch.json (scenario_help requires it), while a wrapper that read
  # the settings would have to build its name here.
  assert_lacks "$shipped" "PERSONA_LAUNCH_BASENAME" "thin alias: no launch settings filename is built here"
  assert_lacks "$shipped" "PI_STACK_" "thin alias: no launcher environment wiring here"
  assert_lacks "$shipped" "keepass" "thin alias: no secret source is selected here"
  assert_lacks "$shipped" "PI_SANDBOX__SECRET__" "thin alias: no secret is injected here"
  assert_lacks "$shipped" "parse_args" "thin alias: arguments are not parsed here"
  assert_lacks "$shipped" "START_AGENT_NIX_BIN" "thin alias: no environment variable picks an executable"
}

scenario_default_delegation
scenario_arguments_forwarded
scenario_runs_from_any_cwd
scenario_launcher_failure_propagates
scenario_missing_monorepo
scenario_monorepo_without_stack
scenario_help
scenario_thin_alias

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  for diag in "$ROOT"/*.err "$ROOT"/*.out "$STUB_NIX_ARGV"; do
    [ -e "$diag" ] || continue
    printf '%s\n' "--- ${diag}: ---" >&2
    cat -- "$diag" >&2 || true # never abort the harness from the dump itself
  done
  exit 1
fi

printf 'start-agent: all assertions passed\n'
