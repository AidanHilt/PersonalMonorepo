#!/bin/bash
# Harness for agent-plan-classify + agent-format, run as the flake check
# "<name>-test" (see mkTest in nix/scripts/flake.nix). The builder inlines
# both libs above this text via #include, so these scenarios exercise exactly
# the code agent-validate builds and runs.
#
# Nothing here invokes Nix, Git, agent-validate, or a project formatter or
# linter: every fixture is a throwaway tree created below and every check
# only calls the classification/emission functions. Classification globals
# (BASH_FILES, YAML_FILES, AFFECTED_FLAKE_DIRS, ...) are shared, so each
# scenario resets them first; assertion helpers always return 0 and only
# count failures, so one broken expectation cannot hide the rest under the
# builder's errexit.

#include agent-plan-classify
#include agent-format

failures=0

# --- assertion helpers -----------------------------------------------------

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
}

reset_state() {
  BASH_FILES=()
  GO_MODULE_DIRS=()
  YAML_FILES=()
  HELM_TEMPLATE_FILES=()
  HELM_CHART_DIRS=()
  NIX_FILES=()
  LUA_FILES=()
  TF_DIRS=()
  HCL_FILES=()
  DOCKERFILES=()
  AFFECTED_FLAKE_DIRS=()
  FLAKE_CHECK_DIRS=()
  # Only ever written by the lib (callers read it), so shellcheck would see
  # this reset as the array's only appearance.
  #shellcheck disable=SC2034
  UNKNOWN_PATHS=()
  #shellcheck disable=SC2034
  DOCS_FILES=()
  #shellcheck disable=SC2034
  FLAKE_OWNED_ASSETS=()
  NIX_SYSTEM=""
}

describe_array() {
  local -n _describe_arr="$1"
  local x out=""
  for x in "${_describe_arr[@]+"${_describe_arr[@]}"}"; do
    out+="$(printf '%q' "$x") "
  done
  printf '[%s]' "${out% }"
}

assert_contains() {
  # assert_contains <array-name> <expected> <label>
  local -n _contains_arr="$1"
  local needle="$2" label="$3" x
  for x in "${_contains_arr[@]+"${_contains_arr[@]}"}"; do
    if [[ "$x" == "$needle" ]]; then
      return 0
    fi
  done
  fail "$label: expected $(printf '%q' "$needle") in $1 = $(describe_array "$1")"
  return 0
}

assert_not_contains() {
  local -n _not_contains_arr="$1"
  local needle="$2" label="$3" x
  for x in "${_not_contains_arr[@]+"${_not_contains_arr[@]}"}"; do
    if [[ "$x" == "$needle" ]]; then
      fail "$label: did not expect $(printf '%q' "$needle") in $1 = $(describe_array "$1")"
      return 0
    fi
  done
  return 0
}

assert_empty() {
  local -n _empty_arr="$1"
  local label="$2"
  if [[ ${#_empty_arr[@]} -ne 0 ]]; then
    fail "$label: expected no entries in $1, got $(describe_array "$1")"
  fi
  return 0
}

assert_count() {
  local -n _count_arr="$1"
  local expected="$2" label="$3"
  if [[ ${#_count_arr[@]} -ne $expected ]]; then
    fail "$label: expected $expected entries in $1, got ${#_count_arr[@]}: $(describe_array "$1")"
  fi
  return 0
}

assert_output_contains() {
  local out="$1" needle="$2" label="$3"
  if [[ "$out" != *"$needle"* ]]; then
    fail "$label: expected emitted output to contain '$needle'; got:"
    printf '%s\n' "$out" >&2
  fi
  return 0
}

assert_output_not_contains() {
  local out="$1" needle="$2" label="$3"
  if [[ "$out" == *"$needle"* ]]; then
    fail "$label: emitted output must not contain '$needle'; got:"
    printf '%s\n' "$out" >&2
  fi
  return 0
}

assert_emitted_before() {
  # assert_emitted_before <output> <first> <second> <label>: check order
  # matters where a later check depends on an earlier one having succeeded.
  local out="$1" first="$2" second="$3" label="$4"
  if [[ "$out" != *"$first"*"$second"* ]]; then
    fail "$label: expected '$first' to be emitted before '$second'; got:"
    printf '%s\n' "$out" >&2
  fi
  return 0
}

line_with() {
  # Prints the first line of <output> containing <marker>, if any.
  local out="$1" marker="$2" line
  while IFS= read -r line; do
    if [[ "$line" == *"$marker"* ]]; then
      printf '%s\n' "$line"
      return 0
    fi
  done <<<"$out"
  return 0
}

assert_tool_required() {
  local tool_list="$1" tool="$2" label="$3"
  if ! printf '%s\n' "$tool_list" | grep -qx -- "$tool"; then
    fail "$label: expected required tool '$tool'; got:"
    printf '%s\n' "$tool_list" >&2
  fi
  return 0
}

assert_tool_not_required() {
  local tool_list="$1" tool="$2" label="$3"
  if printf '%s\n' "$tool_list" | grep -qx -- "$tool"; then
    fail "$label: tool '$tool' should not be required; got:"
    printf '%s\n' "$tool_list" >&2
  fi
  return 0
}

# with_path <dir> <command...>: run a lib helper in a subshell whose PATH is
# exactly <dir>, so a `command -v` probe (tf_binary) is fully controlled and a
# real binary in the build sandbox or on a developer's host cannot leak into an
# expectation. Helpers run this way must be pure bash: nothing external may be
# needed once PATH is narrowed.
with_path() {
  local dir="$1"
  shift
  (
    PATH="$dir"
    "$@"
  )
}

# --- fixtures -------------------------------------------------------------
#
# $ROOT is the repo root for every classification below. It deliberately has
# no flake.nix, so $PLAIN is a non-flake area while $FLAKED has its own flake
# root (plus a nested one holding only docs).
ROOT="$(realpath -m -- "$(mktemp -d)")"
PLAIN="$ROOT/plain"
FLAKED="$ROOT/flaked"
# A filename with an embedded newline: classification must carry it through
# unsplit, so it is kept in a variable rather than written inline.
NEWLINE_YAML_NAME=$'line\nbreak.yaml'

cleanup() {
  rm -rf "$ROOT"
}
trap cleanup EXIT

# mkfile <path>: create an empty file and its parents. Only names and
# extensions matter to classification (the extensionless shebang sniff is not
# exercised here).
mkfile() {
  mkdir -p "$(dirname "$1")"
  : >"$1"
}

# A chart: Chart.yaml, values, crds/ and templates/ sources.
mkfile "$PLAIN/chart/Chart.yaml"
mkfile "$PLAIN/chart/values.yaml"
mkfile "$PLAIN/chart/crds/crd.yaml"
mkfile "$PLAIN/chart/templates/deploy.yaml"
mkfile "$PLAIN/chart/templates/service.yml"
mkfile "$PLAIN/chart/templates/_helpers.tpl"
mkfile "$PLAIN/chart/templates/NOTES.gotmpl"
# A chart-root .gotmpl doc: not below templates/, so not a template source.
mkfile "$PLAIN/chart/docs/example.gotmpl"

# Charts with declared dependencies. This is exactly the state a dispatch
# worktree checks out: no charts/ directory at all, because the `charts/*.tgz`
# subcharts that dependency resolution writes are gitignored build artifacts.
DEPCHART="$PLAIN/chart-with-deps"
mkfile "$DEPCHART/templates/deploy.yaml"
printf '%s\n' \
  'apiVersion: v2' \
  'name: chart-with-deps' \
  'version: 0.1.0' \
  'dependencies:' \
  '  - name: common' \
  '    repository: file://../../lib/common' \
  '    version: 0.1.0' >"$DEPCHART/Chart.yaml"
# The lock file `helm dependency build` builds from.
mkfile "$DEPCHART/Chart.lock"

# The same shape, but its dependency cannot be resolved (nothing exists at the
# file:// path).
BROKENDEPCHART="$PLAIN/chart-broken-dep"
mkfile "$BROKENDEPCHART/templates/deploy.yaml"
printf '%s\n' \
  'apiVersion: v2' \
  'name: chart-broken-dep' \
  'version: 0.1.0' \
  'dependencies:' \
  '  - name: missing' \
  '    repository: file://../../lib/does-not-exist' \
  '    version: 0.1.0' >"$BROKENDEPCHART/Chart.yaml"
mkfile "$BROKENDEPCHART/Chart.lock"

# A chart that declares dependencies but ships no Chart.lock: `helm dependency
# build` refuses to run without one, so only lint may be emitted for it.
NOLOCKCHART="$PLAIN/chart-no-lock"
mkfile "$NOLOCKCHART/templates/deploy.yaml"
printf '%s\n' \
  'apiVersion: v2' \
  'name: chart-no-lock' \
  'version: 0.1.0' \
  'dependencies:' \
  '  - name: common' \
  '    repository: https://example.invalid/helm-charts/' \
  '    version: 0.1.0' >"$NOLOCKCHART/Chart.yaml"

# A chart with an explicitly empty dependency list: nothing to resolve, so no
# dependency build either.
EMPTYDEPSCHART="$PLAIN/chart-empty-deps"
mkfile "$EMPTYDEPSCHART/templates/deploy.yaml"
printf '%s\n' \
  'apiVersion: v2' \
  'name: chart-empty-deps' \
  'version: 0.1.0' \
  'dependencies: []' >"$EMPTYDEPSCHART/Chart.yaml"
mkfile "$EMPTYDEPSCHART/Chart.lock"

# Non-flake shells and Nix files.
mkfile "$PLAIN/script.sh"
mkfile "$PLAIN/tool.nix"
# Lua, both outside and inside a flake root.
mkfile "$PLAIN/lua/config.lua"
mkfile "$FLAKED/home/lua/flake-owned.lua"

# Terragrunt HCL, both outside and inside a flake root. The repository's real
# *.hcl files are all terragrunt configs, so the fixture mirrors that layout.
mkfile "$PLAIN/terragrunt/qa-cluster/vault/terragrunt.hcl"
mkfile "$FLAKED/home/hcl/flake-owned.hcl"

# Filenames with a space and with a newline.
mkfile "$PLAIN/spaces/with space.yaml"
mkfile "$PLAIN/spaces/$NEWLINE_YAML_NAME"

# Flake-owned area, including a nested flake root that holds only docs.
mkfile "$FLAKED/flake.nix"
mkfile "$FLAKED/script.sh"
mkfile "$FLAKED/README.md"
mkfile "$FLAKED/nested/flake.nix"
mkfile "$FLAKED/nested/notes.md"

# Documentation, and a file type that only looks like one (.txt): Markdown is
# recognized as check-free docs, everything else stays unknown.
mkfile "$PLAIN/docs/README.md"
mkfile "$PLAIN/docs/notes.markdown"
mkfile "$PLAIN/docs/README.txt"

# JavaScript, inside and outside a flake root, in all three extensions.
# Nothing here runs node: the fixtures only exercise classification, and no
# scenario needs the network.
mkfile "$FLAKED/js/app.js"
mkfile "$FLAKED/js/mod.mjs"
mkfile "$FLAKED/js/legacy.cjs"
mkfile "$PLAIN/js/outside.js"

# --- scenarios ------------------------------------------------------------

# Chart layout: Chart.yaml/values/crds are plain YAML, only *.yaml/*.yml/
# *.tpl/*.gotmpl below templates/ are Helm template sources, chart-root docs
# are ignored by traversal, yamlfmt and helmfmt each get their own set, and a
# non-flake chart keeps its legacy lint checks (helm lint, no kubeconform).
scenario_chart_profiles() {
  reset_state

  local chart="$PLAIN/chart"
  classify_paths "$ROOT" "$chart"

  assert_contains YAML_FILES "$chart/Chart.yaml" "chart: Chart.yaml is plain YAML"
  assert_contains YAML_FILES "$chart/values.yaml" "chart: values.yaml is plain YAML"
  assert_contains YAML_FILES "$chart/crds/crd.yaml" "chart: crds/ is plain YAML"
  assert_count HELM_CHART_DIRS 1 "chart: every chart path records the same chart root once"
  assert_contains HELM_CHART_DIRS "$chart" "chart: the chart root is recorded"

  local tpl
  for tpl in deploy.yaml service.yml _helpers.tpl NOTES.gotmpl; do
    assert_contains HELM_TEMPLATE_FILES "$chart/templates/$tpl" "chart: templates/$tpl is a Helm template source"
    assert_not_contains YAML_FILES "$chart/templates/$tpl" "chart: templates/$tpl must stay out of YAML_FILES"
  done

  assert_not_contains HELM_TEMPLATE_FILES "$chart/docs/example.gotmpl" "chart: chart-root docs/*.gotmpl is not a template source"
  assert_not_contains YAML_FILES "$chart/docs/example.gotmpl" "chart: chart-root docs/*.gotmpl is not plain YAML"
  assert_not_contains UNKNOWN_PATHS "$chart/docs/example.gotmpl" "chart: directory traversal must not report docs/*.gotmpl as unknown"

  local fmt yaml_line helm_line
  fmt="$(agent_format_emit_phase)"
  yaml_line="$(line_with "$fmt" 'run_check FORMAT "yamlfmt"')"
  helm_line="$(line_with "$fmt" 'run_check FORMAT "helmfmt"')"
  assert_output_contains "$yaml_line" "$chart/Chart.yaml" "format: yamlfmt gets Chart.yaml"
  assert_output_contains "$yaml_line" "$chart/values.yaml" "format: yamlfmt gets values.yaml"
  assert_output_contains "$yaml_line" "$chart/crds/crd.yaml" "format: yamlfmt gets crds/"
  assert_output_not_contains "$yaml_line" "$chart/templates/" "format: yamlfmt must never see chart templates"
  assert_output_contains "$helm_line" "--files" "format: helmfmt is invoked with --files"
  assert_output_contains "$helm_line" "$chart/templates/deploy.yaml" "format: helmfmt gets templates/*.yaml"
  assert_output_contains "$helm_line" "$chart/templates/service.yml" "format: helmfmt gets templates/*.yml"
  assert_output_contains "$helm_line" "$chart/templates/_helpers.tpl" "format: helmfmt gets templates/*.tpl"
  assert_output_contains "$helm_line" "$chart/templates/NOTES.gotmpl" "format: helmfmt gets templates/*.gotmpl"
  assert_output_not_contains "$helm_line" "$chart/Chart.yaml" "format: helmfmt must not get Chart.yaml"
  assert_output_not_contains "$helm_line" "$chart/values.yaml" "format: helmfmt must not get values.yaml"

  local lint build
  lint="$(emit_lint_phase)"
  build="$(emit_build_test_phase)"
  assert_output_contains "$lint" 'run_check LINT "yamllint"' "lint: a non-flake chart keeps legacy yamllint"
  assert_output_contains "$lint" "helm lint" "lint: a non-flake chart keeps legacy helm lint"
  assert_output_not_contains "$build" "kubeconform" "build: a non-flake chart gets no kubeconform check"
  assert_output_not_contains "$build" "helm template" "build: a non-flake chart gets no helm template check"
}

# Filenames with spaces and newlines survive classification unsplit.
scenario_array_safety() {
  reset_state

  local spaces="$PLAIN/spaces"
  classify_paths "$ROOT" "$spaces"

  assert_count YAML_FILES 2 "spaces: only the two fixture YAML files are classified"
  assert_contains YAML_FILES "$spaces/with space.yaml" "spaces: a filename with a space survives unsplit"
  assert_contains YAML_FILES "$spaces/$NEWLINE_YAML_NAME" "spaces: a filename with a newline survives NUL-safe traversal"
}

# A docs-only change still registers its enclosing flake and emits no legacy
# checks -- and, because Markdown is recognized as check-free documentation, it
# is recorded as docs rather than reported as an unrecognized file type (that
# report is what produced the "No checks generated for: README.md" warning on
# every plan allocation touching a README).
scenario_file_docs_flake_ownership() {
  reset_state

  local doc="$FLAKED/README.md"
  classify_paths "$ROOT" "$doc"

  assert_contains AFFECTED_FLAKE_DIRS "$FLAKED" "docs: a changed README still makes its flake affected"
  assert_contains DOCS_FILES "$doc" "docs: a Markdown file is classified as check-free documentation"
  assert_not_contains UNKNOWN_PATHS "$doc" "docs: a Markdown file must not be reported as unknown"

  if ! any_checks_emitted; then
    fail "docs: a flake-owned docs-only change must still count as checkable"
  fi

  local lint
  lint="$(emit_lint_phase)"
  if [[ -n "$lint" ]]; then
    fail "docs: a flake-owned docs-only change must emit no legacy LINT, got: $lint"
  fi
}

# Docs classification: both Markdown extensions are docs, a non-Markdown file
# that merely looks like documentation stays unknown, and docs paths ask for no
# tools and emit no checks.
scenario_docs_classification() {
  reset_state

  local docs="$PLAIN/docs"
  classify_paths "$ROOT" "$docs/README.md" "$docs/notes.markdown" "$docs/README.txt"

  assert_contains DOCS_FILES "$docs/README.md" "docs: *.md is documentation"
  assert_contains DOCS_FILES "$docs/notes.markdown" "docs: *.markdown is documentation"
  assert_not_contains UNKNOWN_PATHS "$docs/README.md" "docs: *.md is not an unknown path"
  assert_not_contains UNKNOWN_PATHS "$docs/notes.markdown" "docs: *.markdown is not an unknown path"
  assert_count DOCS_FILES 2 "docs: only the two Markdown fixtures are documentation"
  assert_contains UNKNOWN_PATHS "$docs/README.txt" "docs: README.txt is still an unrecognized file type"
  assert_not_contains DOCS_FILES "$docs/README.txt" "docs: an unrecognized file type is not documentation"

  local lint build tool_list
  lint="$(emit_lint_phase)"
  build="$(emit_build_test_phase)"
  if [[ -n "$lint" || -n "$build" ]]; then
    fail "docs: docs paths must emit no LINT/BUILD_TEST checks, got: $lint$build"
  fi

  tool_list="$(required_tools_for_profiles)"
  assert_tool_not_required "$tool_list" nix "docs: no affected flake, so no nix"
  assert_tool_not_required "$tool_list" shfmt "docs: docs paths need no formatter"
  assert_tool_not_required "$tool_list" shellcheck "docs: docs paths need no legacy linter"
}

# An explicit directory override discovers every nested flake root, including
# one holding only docs, without inventing UNKNOWN_PATHS entries.
scenario_directory_override_flakes() {
  reset_state

  classify_paths "$ROOT" "$FLAKED"

  assert_contains AFFECTED_FLAKE_DIRS "$FLAKED" "override: the override directory's own flake is affected"
  assert_contains AFFECTED_FLAKE_DIRS "$FLAKED/nested" "override: a nested flake root is discovered even though it holds only docs"
  assert_empty UNKNOWN_PATHS "override: flake discovery must not report unknown paths of its own"
  assert_contains NIX_FILES "$FLAKED/flake.nix" "override: flake.nix itself is classified"
  assert_contains NIX_FILES "$FLAKED/nested/flake.nix" "override: the nested flake.nix is classified"
  assert_contains BASH_FILES "$FLAKED/script.sh" "override: the flake-owned script is classified"
}

# FORMAT is never suppressed, while legacy LINT/BUILD_TEST only cover the
# non-flake paths.
scenario_format_and_legacy_split() {
  reset_state

  classify_paths "$ROOT" "$FLAKED" "$PLAIN/script.sh" "$PLAIN/tool.nix"

  local fmt lint build
  fmt="$(agent_format_emit_phase)"
  lint="$(emit_lint_phase)"
  build="$(emit_build_test_phase)"

  assert_output_contains "$fmt" 'run_check FORMAT "shfmt" shfmt -i 2 -w' "split: shfmt still runs"
  assert_output_contains "$fmt" "$FLAKED/script.sh" "split: a flake-owned shell file keeps shfmt"
  assert_output_contains "$fmt" "$PLAIN/script.sh" "split: a non-flake shell file keeps shfmt"
  assert_output_contains "$fmt" 'run_check FORMAT "nixfmt" nixfmt' "split: nixfmt still runs"
  assert_output_contains "$fmt" "$FLAKED/flake.nix" "split: a flake-owned flake.nix keeps nixfmt"
  assert_output_contains "$fmt" "$PLAIN/tool.nix" "split: a non-flake .nix file keeps nixfmt"

  assert_output_contains "$lint" 'run_check LINT "shellcheck"' "split: a non-flake shell file keeps legacy shellcheck"
  assert_output_contains "$lint" "$PLAIN/script.sh" "split: legacy shellcheck covers the non-flake script"
  assert_output_not_contains "$lint" "$FLAKED/script.sh" "split: a flake-owned shell file must not reach legacy shellcheck/bash -n"
  assert_output_contains "$lint" "statix check" "split: a non-flake .nix file keeps legacy statix"
  assert_output_contains "$lint" "$PLAIN/tool.nix" "split: legacy statix covers the non-flake .nix file"
  assert_output_not_contains "$lint" "$FLAKED/flake.nix" "split: a flake-owned flake.nix must not reach legacy statix"
  assert_output_not_contains "$lint" "$FLAKED/nested/flake.nix" "split: a nested flake-owned flake.nix must not reach legacy statix"

  if [[ -n "$build" ]]; then
    fail "split: BUILD_TEST should be empty for this classification, got: $build"
  fi
}

# Lua: *.lua is its own profile. stylua formats every lua file (FORMAT is
# never suppressed), while luacheck is a legacy LINT check and therefore only
# covers the non-flake-owned files.
scenario_lua_profiles() {
  reset_state

  local lua_dir="$PLAIN/lua"
  local flaked_lua_dir="$FLAKED/home/lua"
  classify_paths "$ROOT" "$lua_dir" "$flaked_lua_dir"

  assert_count LUA_FILES 2 "lua: only the two fixture .lua files are classified"
  assert_contains LUA_FILES "$lua_dir/config.lua" "lua: a non-flake .lua file is classified"
  assert_contains LUA_FILES "$flaked_lua_dir/flake-owned.lua" "lua: a flake-owned .lua file is classified"
  assert_empty UNKNOWN_PATHS "lua: a recognized .lua file must not be reported as unknown"

  local fmt lint
  fmt="$(agent_format_emit_phase)"
  assert_output_contains "$fmt" 'run_check FORMAT "stylua"' "lua: stylua is the FORMAT check"
  assert_output_contains "$fmt" "$lua_dir/config.lua" "lua: stylua gets the non-flake lua file"
  assert_output_contains "$fmt" "$flaked_lua_dir/flake-owned.lua" "lua: a flake-owned lua file keeps stylua"

  lint="$(emit_lint_phase)"
  assert_output_contains "$lint" 'run_check LINT "luacheck(' "lua: a non-flake lua file keeps legacy luacheck"
  assert_output_contains "$lint" "luacheck($lua_dir/config.lua)" "lua: the luacheck label names the file it covers"
  assert_output_not_contains "$lint" "$flaked_lua_dir/flake-owned.lua" "lua: a flake-owned lua file must not reach legacy luacheck"
}

# Lua tools: stylua always (a formatter), luacheck only when a non-flake lua
# file will actually reach it.
scenario_lua_tools() {
  reset_state

  classify_paths "$ROOT" "$PLAIN/lua"

  local tool_list
  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" stylua "lua-tools: stylua for a non-flake lua file"
  assert_tool_required "$tool_list" luacheck "lua-tools: luacheck for a non-flake lua file"
  assert_tool_not_required "$tool_list" nix "lua-tools: no affected flake, so no nix"

  reset_state
  classify_paths "$ROOT" "$FLAKED/home/lua"

  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" stylua "lua-tools: stylua still runs for a flake-owned lua file"
  assert_tool_required "$tool_list" nix "lua-tools: an affected flake requires nix"
  assert_tool_not_required "$tool_list" luacheck "lua-tools: flake-owned lua files never require legacy luacheck"
}

# Terragrunt HCL: *.hcl is its own profile, gated per file. Each changed
# config gets exactly one read-only `terragrunt hcl fmt --file <path> --check`
# LINT check. Deliberately neither `terragrunt hcl validate` (an
# evaluation-time check: get_env, run_cmd, `generate` nix builds) nor a
# whole-tree `hcl fmt --check` (terragrunt reports every heredoc file as
# unformatted whatever its layout -- terragrunt/root.hcl is the case here -- so
# a whole-tree run could never be green).
scenario_hcl_per_file_lint() {
  reset_state

  local module="$PLAIN/terragrunt/qa-cluster/vault/terragrunt.hcl"
  classify_paths "$ROOT" "$module" "$PLAIN/script.sh"

  assert_contains HCL_FILES "$module" "hcl: a terragrunt config is classified"
  assert_empty UNKNOWN_PATHS "hcl: a recognized .hcl file must not be reported as unknown"
  assert_not_contains BASH_FILES "$module" "hcl: a .hcl file is not classified as bash"
  assert_empty GO_MODULE_DIRS "hcl: a .hcl file is not classified as a Go package"
  assert_contains BASH_FILES "$PLAIN/script.sh" "hcl: a shell file still classifies as bash"

  local lint
  lint="$(emit_lint_phase)"
  assert_output_contains "$lint" "terragrunt hcl fmt($module)" \
    "hcl: the LINT label names the file it covers"
  assert_output_contains "$lint" "terragrunt hcl fmt --file $module --check" \
    "hcl: the check is read-only and per file"
  assert_output_not_contains "$lint" "hcl validate" "hcl: hcl validate is deliberately not a gate"
  assert_output_contains "$lint" 'run_check LINT "shellcheck"' "hcl: a shell file keeps its legacy shellcheck"
}

# The HCL profile's one tool is terragrunt, required only when a non-flake
# `.hcl` file will actually reach the check.
scenario_hcl_tools() {
  reset_state

  classify_paths "$ROOT" "$PLAIN/terragrunt/qa-cluster/vault/terragrunt.hcl"

  local tool_list
  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" terragrunt "hcl-tools: terragrunt for a non-flake .hcl file"
  assert_tool_not_required "$tool_list" nix "hcl-tools: no affected flake, so no nix"
  assert_tool_not_required "$tool_list" shellcheck "hcl-tools: a .hcl file needs no shellcheck"

  reset_state
  classify_paths "$ROOT" "$FLAKED/home/hcl"

  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" nix "hcl-tools: an affected flake requires nix"
  assert_tool_not_required "$tool_list" terragrunt "hcl-tools: flake-owned .hcl files never require terragrunt"

  local lint
  lint="$(emit_lint_phase)"
  assert_output_not_contains "$lint" "terragrunt hcl fmt(" \
    "hcl-tools: a flake-owned .hcl file must not reach the legacy LINT check"
}

# Terraform directories: terraform-or-OpenTofu. tf_binary picks whichever
# binary is on PATH and both emitted phases invoke it, while the check labels
# keep naming terraform -- they name the check, not the binary.
scenario_tf_or_tofu() {
  reset_state

  local tf="$PLAIN/tf"
  local tf_bin="$PLAIN/bin-terraform"
  local tofu_bin="$PLAIN/bin-tofu"
  local no_bin="$PLAIN/bin-empty"
  mkfile "$tf/main.tf"
  mkfile "$tf_bin/terraform"
  mkfile "$tofu_bin/tofu"
  mkdir -p "$no_bin"
  chmod +x "$tf_bin/terraform" "$tofu_bin/tofu"

  classify_paths "$ROOT" "$tf"
  assert_contains TF_DIRS "$tf" "tf: a .tf file records its directory"

  local tool_list lint fmt tf_line

  # terraform installed: the classic path.
  tool_list="$(with_path "$tf_bin" required_tools_for_profiles)"
  assert_tool_required "$tool_list" terraform "tf: terraform is required when it is on PATH"
  assert_tool_not_required "$tool_list" tofu "tf: tofu is not required when terraform is on PATH"

  lint="$(with_path "$tf_bin" emit_lint_phase)"
  tf_line="$(line_with "$lint" 'run_check LINT "terraform validate(')"
  assert_output_contains "$tf_line" "terraform validate($tf)" "tf: the LINT label keeps naming terraform"
  # The emitted command is shell-quoted by the emitter (printf %q), so the
  # binary and its verb appear as 'terraform\ validate', not unescaped.
  assert_output_contains "$tf_line" 'terraform\ validate' "tf: the LINT check runs terraform when it is installed"

  fmt="$(with_path "$tf_bin" agent_format_emit_phase)"
  tf_line="$(line_with "$fmt" 'run_check FORMAT "terraform fmt(')"
  assert_output_contains "$tf_line" "terraform fmt($tf)" "tf: the FORMAT label keeps naming terraform"
  assert_output_contains "$tf_line" ')" terraform fmt ' "tf: the FORMAT check runs terraform when it is installed"

  # Only OpenTofu installed: tofu is the resolved binary for both phases.
  tool_list="$(with_path "$tofu_bin" required_tools_for_profiles)"
  assert_tool_required "$tool_list" tofu "tf: tofu is required when only tofu is on PATH"
  assert_tool_not_required "$tool_list" terraform "tf: terraform is not required when tofu is on PATH"

  lint="$(with_path "$tofu_bin" emit_lint_phase)"
  tf_line="$(line_with "$lint" 'run_check LINT "terraform validate(')"
  assert_output_contains "$tf_line" "terraform validate($tf)" "tf: the LINT label keeps naming terraform under tofu"
  assert_output_contains "$tf_line" 'tofu\ validate' "tf: the LINT check runs tofu when terraform is absent"

  fmt="$(with_path "$tofu_bin" agent_format_emit_phase)"
  tf_line="$(line_with "$fmt" 'run_check FORMAT "terraform fmt(')"
  assert_output_contains "$tf_line" "terraform fmt($tf)" "tf: the FORMAT label keeps naming terraform under tofu"
  assert_output_contains "$tf_line" ')" tofu fmt ' "tf: the FORMAT check runs tofu when terraform is absent"

  # Neither installed: fall back to naming terraform, so the preflight error
  # points at the binary a user is most likely to know.
  tool_list="$(with_path "$no_bin" required_tools_for_profiles)"
  assert_tool_required "$tool_list" terraform "tf: the fallback still requires terraform when neither binary exists"
  assert_tool_not_required "$tool_list" tofu "tf: the fallback does not invent a tofu requirement"
}

# Required tools: formatters always, nix for every affected flake, legacy
# tools only for paths that will actually reach them.
scenario_tools_non_flake() {
  reset_state

  classify_paths "$ROOT" "$PLAIN/chart"

  local tool_list
  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" yamlfmt "tools: yamlfmt for plain YAML"
  assert_tool_required "$tool_list" helmfmt "tools: helmfmt for chart templates"
  assert_tool_required "$tool_list" yamllint "tools: yamllint for non-flake plain YAML"
  assert_tool_required "$tool_list" helm "tools: helm for a non-flake chart"
  assert_tool_not_required "$tool_list" kubeconform "tools: kubeconform is no longer a required tool"
  assert_tool_not_required "$tool_list" nix "tools: no affected flake, so no nix"
  assert_tool_not_required "$tool_list" nixfmt "tools: no .nix files, so no nixfmt"
  assert_tool_not_required "$tool_list" shellcheck "tools: no shell files, so no legacy shellcheck"
}

scenario_tools_flake_owned() {
  reset_state

  classify_paths "$ROOT" "$FLAKED"

  local tool_list
  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" shfmt "tools: formatters still run for flake-owned shell files"
  assert_tool_required "$tool_list" nixfmt "tools: formatters still run for flake-owned .nix files"
  assert_tool_required "$tool_list" nix "tools: every affected flake requires nix"
  assert_tool_not_required "$tool_list" shellcheck "tools: flake-owned files never require legacy shellcheck"
  assert_tool_not_required "$tool_list" statix "tools: flake-owned files never require legacy statix"
  assert_tool_not_required "$tool_list" yamllint "tools: no plain YAML, so no yamllint"
}

scenario_tools_mixed() {
  reset_state

  classify_paths "$ROOT" "$FLAKED" "$PLAIN/script.sh"

  local tool_list
  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" shfmt "tools: shfmt for the changed shell files"
  assert_tool_required "$tool_list" nixfmt "tools: nixfmt for the changed .nix files"
  assert_tool_required "$tool_list" nix "tools: nix for the affected flake"
  assert_tool_required "$tool_list" shellcheck "tools: legacy shellcheck for the non-flake script"
  assert_tool_required "$tool_list" bash "tools: bash -n is paired with legacy shellcheck"
  assert_tool_not_required "$tool_list" statix "tools: every .nix file here is flake-owned, so no statix"
}

# The aggregate build command: one per affected flake with a contract, with an
# explicit ./ so Nix reads a relative path as a local flake.
scenario_flake_build_phase() {
  reset_state

  NIX_SYSTEM="x86_64-linux"
  FLAKE_CHECK_DIRS=("nix/scripts" "$FLAKED")

  local out
  out="$(emit_flake_build_phase)"
  assert_output_contains "$out" \
    "nix build ./nix/scripts#checks.x86_64-linux.agent-validate" \
    "aggregate: a relative flake dir gets an explicit ./ prefix"
  assert_output_contains "$out" \
    "nix build $FLAKED#checks.x86_64-linux.agent-validate" \
    "aggregate: an absolute flake dir stays absolute"

  reset_state
  out="$(emit_flake_build_phase)"
  if [[ -n "$out" ]]; then
    fail "aggregate: no FLAKE_CHECK_DIRS must emit no aggregate build, got: $out"
  fi
}

scenario_helm_dependency_build() {
  reset_state

  classify_paths "$ROOT" "$DEPCHART" "$BROKENDEPCHART"
  assert_count HELM_CHART_DIRS 2 "deps: both dependency-bearing charts are recorded once each"
  assert_contains HELM_CHART_DIRS "$DEPCHART" "deps: the chart with a resolvable file:// dependency is recorded"
  assert_contains HELM_CHART_DIRS "$BROKENDEPCHART" "deps: the chart with an unresolvable dependency is recorded"

  local lint
  lint="$(emit_lint_phase)"

  # A resolvable dependency, in a checkout with no charts/ directory: the
  # dependency build runs first, then the lint that now has its subchart.
  assert_output_contains "$lint" "helm dependency build($DEPCHART)" \
    "deps: a resolvable dependency gets its own dependency-build check"
  assert_output_contains "$lint" "helm lint($DEPCHART)" "deps: the lint check is still emitted after the resolution"
  assert_emitted_before "$lint" "helm dependency build($DEPCHART)" "helm lint($DEPCHART)" \
    "deps: the resolvable chart's dependency build is emitted before its lint"

  # An unresolvable dependency: the failure belongs to the dependency build,
  # which is emitted (and therefore labelled) separately from the lint.
  assert_output_contains "$lint" "helm dependency build($BROKENDEPCHART)" \
    "deps: an unresolvable dependency gets its own dependency-build check"
  assert_emitted_before "$lint" "helm dependency build($BROKENDEPCHART)" "helm lint($BROKENDEPCHART)" \
    "deps: the unresolvable chart's failure is attributed to its dependency build, not its lint"
}

# Nothing to resolve means helm is never asked to resolve: a chart without a
# Chart.lock cannot be dependency-built at all, and an explicitly empty
# dependency list has nothing to build. Both are still linted as before.
scenario_helm_no_dependency_build() {
  reset_state

  classify_paths "$ROOT" "$NOLOCKCHART" "$EMPTYDEPSCHART"

  local lint
  lint="$(emit_lint_phase)"
  assert_output_not_contains "$lint" "helm dependency build($NOLOCKCHART)" \
    "deps: a chart without a Chart.lock gets no dependency build"
  assert_output_not_contains "$lint" "helm dependency build($EMPTYDEPSCHART)" \
    "deps: an explicitly empty dependency list gets no dependency build"
  assert_output_contains "$lint" "helm lint($NOLOCKCHART)" "deps: a lock-less chart is still linted as before"
  assert_output_contains "$lint" "helm lint($EMPTYDEPSCHART)" "deps: an empty-dependency chart is still linted as before"
}

# JavaScript has no checker in this repo, but a flake-owned .js/.mjs/.cjs path
# does have an owner: the enclosing flake's checks.<system>.agent-validate
# aggregate (nix/agentic-ai-stack builds the JavaScript test suites that live
# there). Such a path must therefore select that flake and emit its aggregate
# build, must not be reported as an unrecognized file type, and must not invent
# a standalone JavaScript lint or test that nothing runs.
scenario_javascript_flake_owned_assets() {
  reset_state

  local js="$FLAKED/js"
  classify_paths "$ROOT" "$js/app.js" "$js/mod.mjs" "$js/legacy.cjs"

  assert_contains AFFECTED_FLAKE_DIRS "$FLAKED" "js: a JavaScript-only change selects the flake that owns it"
  assert_contains FLAKE_OWNED_ASSETS "$js/app.js" "js: .js inside a flake is a flake-owned asset"
  assert_contains FLAKE_OWNED_ASSETS "$js/mod.mjs" "js: .mjs inside a flake is a flake-owned asset"
  assert_contains FLAKE_OWNED_ASSETS "$js/legacy.cjs" "js: .cjs inside a flake is a flake-owned asset"
  assert_count FLAKE_OWNED_ASSETS 3 "js: only the three JavaScript fixtures are flake-owned assets"
  assert_empty UNKNOWN_PATHS "js: a flake-owned JavaScript file must not be reported as unknown"

  local lint build fmt
  lint="$(emit_lint_phase)"
  build="$(emit_build_test_phase)"
  fmt="$(agent_format_emit_phase)"
  if [[ -n "$lint" || -n "$build" || -n "$fmt" ]]; then
    fail "js: a flake-owned JavaScript change must emit no standalone check, got: $lint$build$fmt"
  fi

  local tool_list
  tool_list="$(required_tools_for_profiles)"
  assert_tool_required "$tool_list" nix "js: the owning flake's aggregate requires nix"
  assert_tool_not_required "$tool_list" node "js: no JavaScript toolchain is claimed or required"

  # The emitted build is the owning flake's aggregate, and it is the only check
  # that covers the change.
  NIX_SYSTEM="x86_64-linux"
  FLAKE_CHECK_DIRS=("$FLAKED")
  local out
  out="$(emit_flake_build_phase)"
  assert_output_contains "$out" \
    "nix build $FLAKED#checks.x86_64-linux.agent-validate" \
    "js: the emitted build targets the owning flake's agent-validate aggregate"
  assert_output_contains "$out" 'run_check BUILD_TEST "nix build(' \
    "js: the aggregate is the BUILD_TEST check that covers the change"
}

# Outside a flake there is no aggregate to own a JavaScript file and no check of
# its own, so it keeps the unknown-path warning: the suppression above is about
# flake ownership, not about JavaScript. A genuinely unsupported file type stays
# unknown either way.
scenario_javascript_unowned_and_unsupported_paths() {
  reset_state

  local js="$PLAIN/js"
  classify_paths "$ROOT" "$js/outside.js" "$PLAIN/docs/README.txt"

  assert_empty AFFECTED_FLAKE_DIRS "js-unowned: a non-flake JavaScript path selects no flake"
  assert_contains UNKNOWN_PATHS "$js/outside.js" \
    "js-unowned: a non-flake JavaScript file is still an unrecognized file type"
  assert_not_contains FLAKE_OWNED_ASSETS "$js/outside.js" \
    "js-unowned: a non-flake JavaScript file is not a flake-owned asset"
  assert_contains UNKNOWN_PATHS "$PLAIN/docs/README.txt" \
    "js-unowned: a genuinely unsupported file type stays unrecognized"

  local tool_list
  tool_list="$(required_tools_for_profiles)"
  assert_tool_not_required "$tool_list" nix "js-unowned: no affected flake, so no nix"

  local lint build
  lint="$(emit_lint_phase)"
  build="$(emit_build_test_phase)"
  if [[ -n "$lint" || -n "$build" ]]; then
    fail "js-unowned: no flake aggregate must be emitted, got: $lint$build"
  fi
}

scenario_chart_profiles
scenario_array_safety
scenario_file_docs_flake_ownership
scenario_docs_classification
scenario_javascript_flake_owned_assets
scenario_javascript_unowned_and_unsupported_paths
scenario_directory_override_flakes
scenario_format_and_legacy_split
scenario_tf_or_tofu
scenario_lua_profiles
scenario_lua_tools
scenario_hcl_per_file_lint
scenario_hcl_tools
scenario_tools_non_flake
scenario_tools_flake_owned
scenario_tools_mixed
scenario_flake_build_phase
scenario_helm_dependency_build
scenario_helm_no_dependency_build

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'agent-plan-classify: all assertions passed\n'
