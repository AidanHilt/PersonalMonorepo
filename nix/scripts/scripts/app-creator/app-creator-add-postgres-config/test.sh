#!/bin/bash
# Harness for app-creator-add-postgres-config, run as the flake check
# "app-creator-add-postgres-config-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/app-creator-add-postgres-config)
# against a throwaway monorepo tree and asserts on the catalog entries it actually
# writes; nothing is stubbed and no yq expression is reimplemented here.
#
# Only the ambient environment is faked: PERSONAL_MONOREPO_LOCATION points at a
# mktemp tree holding one postgres-config values.yaml fixture, which is the single
# path the script edits. Nothing here invokes Nix, Git, agent-validate, helm, or a
# project formatter or linter. Assertion helpers always return 0 and only count
# failures, so one broken expectation cannot hide the rest under the builder's
# errexit.

# EXE_yq_go resolves to mikefarah's yq (pkgs.yq-go), the one the script's `eval`
# syntax needs; placing it on PATH also covers a script build that does not carry it.
: "${EXE_yq_go:=}" # runtime-dependency placeholder, substituted at build time
YQ="${EXE_yq_go}"

failures=0

if [[ -z "${SCRIPT_PACKAGE:-}" || -z "$YQ" ]]; then
  printf '%s\n' 'app-creator-add-postgres-config: SCRIPT_PACKAGE and EXE_yq_go must be set; this harness needs the built script and yq' >&2
  exit 1
fi

SCRIPT="$SCRIPT_PACKAGE/bin/app-creator-add-postgres-config"
PATH="$(dirname "$YQ"):$PATH"
export PATH

# --- assertion helpers -----------------------------------------------------

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_status() {
  # assert_status <actual> <expected> <label> [output file]
  local actual="$1" expected="$2" label="$3" output="${4:-}"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
    if [[ -n "$output" && -f "$output" ]]; then
      printf '--- %s ---\n' "$output" >&2
      cat -- "$output" >&2
    fi
  fi
  return 0
}

assert_value() {
  # assert_value <file> <expression> <expected> <label>
  local file="$1" expression="$2" expected="$3" label="$4" actual
  actual="$("$YQ" eval "$expression" "$file")"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected $expression to be '$expected', got '$actual'"
  fi
  return 0
}

assert_output_contains() {
  # assert_output_contains <file> <literal> <label>
  local file="$1" literal="$2" label="$3"
  if ! grep -q -F -- "$literal" "$file"; then
    fail "$label: expected '$literal' in the output"
  fi
  return 0
}

# --- fixture ---------------------------------------------------------------

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
REPO="$WORK_DIR/monorepo"
VALUES_DIR="$REPO/kubernetes/helm-charts/k8s-resources/postgres-config"
VALUES_FILE="$VALUES_DIR/values.yaml"
mkdir -p "$VALUES_DIR"

write_fixture() {
  cat >"$VALUES_FILE" <<'EOF'
cluster:
  enabled: true
  storage: 10Gi
  replicas: 1

# An entry that already exists, already enabled, with its database in place.
firefly-iii:
  enabled: true
  role: firefly-iii
  databases:
    firefly:
      owner: firefly-iii
EOF
}

run_script() {
  # run_script <outfile> [args...]: runs the real script with the throwaway monorepo,
  # capturing both streams in <outfile>, and prints its exit status.
  local out="$1"
  shift
  local status=0
  if PERSONAL_MONOREPO_LOCATION="$REPO" "$SCRIPT" "$@" >"$out" 2>&1; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

run_script_interactive() {
  # run_script_interactive <outfile> <inputfile>: runs the real script with no arguments
  # (the prompt-driven path app-creator-create-app uses) on the given stdin.
  local out="$1" input="$2"
  local status=0
  if PERSONAL_MONOREPO_LOCATION="$REPO" "$SCRIPT" >"$out" 2>&1 <"$input"; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

# --- a new application gets a disabled catalog entry ------------------------

write_fixture
out="$WORK_DIR/new.out"
status="$(run_script "$out" --username prowlarr --database prowlarr_main prowlarr)"
assert_status "$status" 0 "new application: exit status" "$out"
assert_value "$VALUES_FILE" '.["prowlarr"].enabled' "false" "new application: stays disabled"
assert_value "$VALUES_FILE" '.["prowlarr"].role' "prowlarr" "new application: role named after the entry"
assert_value "$VALUES_FILE" '.["prowlarr"].databases.["prowlarr_main"].owner' "prowlarr" "new application: database owner"
assert_value "$VALUES_FILE" '.["prowlarr"].databases.["prowlarr_main"].dbName' "null" "new application: SQL name left to default to the CR name"
assert_value "$VALUES_FILE" '.["prowlarr"].roles' "null" "new application: no legacy roles list"
assert_value "$VALUES_FILE" '.["cluster"].storage' "10Gi" "new application: cluster block untouched"
assert_value "$VALUES_FILE" '.["cluster"].roles' "null" "new application: cluster block gets no roles"
assert_value "$VALUES_FILE" '.["cluster"].enabled' "true" "new application: cluster stays enabled"

# --- an existing entry is extended, never reset ----------------------------

out="$WORK_DIR/existing.out"
status="$(run_script "$out" --application firefly-iii --database firefly-import firefly-iii)"
assert_status "$status" 0 "existing application: exit status" "$out"
assert_value "$VALUES_FILE" '.["firefly-iii"].enabled' "true" "existing application: enabled flag preserved"
assert_value "$VALUES_FILE" '.["firefly-iii"].role' "firefly-iii" "existing application: role preserved"
assert_value "$VALUES_FILE" '.["firefly-iii"].databases.["firefly"].owner' "firefly-iii" "existing application: existing database preserved"
assert_value "$VALUES_FILE" '.["firefly-iii"].databases.["firefly-import"].owner' "firefly-iii" "existing application: database added"

# --- several databases for one application ---------------------------------

write_fixture
out="$WORK_DIR/several.out"
status="$(run_script "$out" --application n8n --database n8n n8n --database n8n-queue n8n)"
assert_status "$status" 0 "several databases: exit status" "$out"
assert_value "$VALUES_FILE" '.["n8n"].enabled' "false" "several databases: stays disabled"
assert_value "$VALUES_FILE" '.["n8n"].databases | keys | join(",")' "n8n,n8n-queue" "several databases: both databases present"
assert_value "$VALUES_FILE" '.["n8n"].databases.["n8n-queue"].owner' "n8n" "several databases: second database owner"

# --- a role-only entry -----------------------------------------------------

write_fixture
out="$WORK_DIR/role-only.out"
status="$(run_script "$out" --application paperless)"
assert_status "$status" 0 "role only: exit status" "$out"
assert_value "$VALUES_FILE" '.["paperless"].enabled' "false" "role only: stays disabled"
assert_value "$VALUES_FILE" '.["paperless"].role' "paperless" "role only: role set"
assert_value "$VALUES_FILE" '.["paperless"].databases' "null" "role only: no databases block"

# --- the prompt-driven path ------------------------------------------------

write_fixture
input="$WORK_DIR/interactive.in"
{
  printf '%s\n' 'immich'
  printf '%s\n' 'y'
  printf '%s\n' 'immich'
  printf '%s\n' ''
  printf '%s\n' ''
} >"$input"
out="$WORK_DIR/interactive.out"
status="$(run_script_interactive "$out" "$input")"
assert_status "$status" 0 "interactive: exit status" "$out"
assert_value "$VALUES_FILE" '.["immich"].enabled' "false" "interactive: stays disabled"
assert_value "$VALUES_FILE" '.["immich"].role' "immich" "interactive: role set"
assert_value "$VALUES_FILE" '.["immich"].databases.["immich"].owner' "immich" "interactive: database owner"

# --- help -----------------------------------------------------------------

out="$WORK_DIR/help.out"
status="$(run_script "$out" --help)"
assert_status "$status" 0 "help: exit status" "$out"
assert_output_contains "$out" "--application" "help: usage mentions --application"
assert_output_contains "$out" "--database" "help: usage mentions --database"

# --- unknown argument -----------------------------------------------------

out="$WORK_DIR/unknown.out"
status="$(run_script "$out" --nope)"
assert_status "$status" 1 "unknown argument: exit status" "$out"

if [[ "$failures" -ne 0 ]]; then
  printf '%s failure(s)\n' "$failures" >&2
  exit 1
fi

exit 0
