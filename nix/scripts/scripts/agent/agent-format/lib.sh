#!/bin/bash
# Shared FORMAT-phase check emission for agent-validate. Owns the "what does
# the formatting phase run?" question so it can evolve independently of path
# classification: shell (shfmt), Go (go fmt), Nix (nixfmt), Lua (stylua),
# Terraform (terraform fmt), plain YAML (yamlfmt) and Helm chart templates
# (helmfmt). HCL has no FORMAT entry on purpose: terragrunt's formatter is
# emitted as a read-only per-file LINT check by agent-plan-classify (see its
# HCL profile), so nothing here ever rewrites a .hcl file.
# Terraform directories are handled by whichever of `terraform` or OpenTofu's
# `tofu` is on PATH (see tf_binary in agent-plan-classify).
#
# Usage (from a run.sh that also declares "#include agent-plan-classify"):
#
#   classify_paths "$repo_root" "${path_args[@]}"
#   relativize_paths "$repo_root"
#   eval "$(agent_format_emit_phase)"
#
# The emitted commands are literal invocations over the specific files/dirs
# classify_paths found, not a runtime re-scan -- callers that want checks to
# cover newly created files must re-run classify_paths/relativize_paths
# first. Formatting is deliberately never suppressed for flake-owned paths:
# every classified profile keeps its formatter even when its legacy LINT/
# BUILD_TEST checks are replaced by a flake's own
# checks.<system>.agent-validate aggregate (see agent-plan-classify).
#
# This file never calls "exit" -- callers decide what a failed format check
# means for them.

#include agent-plan-classify

# The classified path arrays (BASH_FILES, GO_MODULE_DIRS, NIX_FILES,
# LUA_FILES, TF_DIRS, YAML_FILES, HELM_TEMPLATE_FILES) and the
# quote_list/tf_binary helpers are provided by agent-plan-classify -- shellcheck
# sees this file on its own, so those cross-lib references are not assigned
# here. YAML_FILES is plain
# YAML only, so yamlfmt and yamllint see the same set; Helm chart templates
# are in HELM_TEMPLATE_FILES and are formatted by helmfmt alone. Flake ownership is
# irrelevant here: formatters run over flake-owned files too.
#shellcheck disable=SC2154

# Emits the concrete `run_check FORMAT "name" cmd...` lines for every
# classified profile that has a formatter, meant to be `eval`'d by a caller
# that defines `run_check` (see agent-validate/run.sh).
#shellcheck disable=SC2329
agent_format_emit_phase() {
  local d tf
  if [[ ${#BASH_FILES[@]} -gt 0 ]]; then
    printf 'run_check FORMAT "shfmt" shfmt -i 2 -w %s\n' "$(quote_list "${BASH_FILES[@]}")"
  fi
  if [[ ${#GO_MODULE_DIRS[@]} -gt 0 ]]; then
    for d in "${GO_MODULE_DIRS[@]}"; do
      printf 'run_check FORMAT "go fmt(%s)" bash -c %s\n' "$d" "$(printf '%q' "cd $(printf '%q' "$d") && go fmt ./...")"
    done
  fi
  if [[ ${#NIX_FILES[@]} -gt 0 ]]; then
    printf 'run_check FORMAT "nixfmt" nixfmt %s\n' "$(quote_list "${NIX_FILES[@]}")"
  fi
  if [[ ${#LUA_FILES[@]} -gt 0 ]]; then
    # stylua rewrites files in place by default (`--check` is the read-only
    # mode), so the bare invocation is the mutating FORMAT step, exactly like
    # shfmt/nixfmt. Formatting config discovery applies as usual: stylua reads
    # the nearest stylua.toml -- today the one at nix/mono-flake's root, which
    # pins indent_type = "Spaces", indent_width = 2 and column_width = 120 --
    # and only falls back to its own defaults where no config exists. That 120
    # is the number luacheck's max_line_length is kept aligned with.
    printf 'run_check FORMAT "stylua" stylua %s\n' "$(quote_list "${LUA_FILES[@]}")"
  fi
  if [[ ${#TF_DIRS[@]} -gt 0 ]]; then
    # Whichever of terraform/tofu is on PATH formats; the label keeps naming
    # the check ("terraform fmt") rather than the resolved binary.
    tf="$(tf_binary)"
    for d in "${TF_DIRS[@]}"; do
      printf 'run_check FORMAT "terraform fmt(%s)" %s fmt %s\n' "$d" "$tf" "$(quote_list "$d")"
    done
  fi
  if [[ ${#YAML_FILES[@]} -gt 0 ]]; then
    # Normal yamlfmt config discovery applies (repository/global config, then
    # built-in defaults); only the classified plain-YAML files are passed.
    printf 'run_check FORMAT "yamlfmt" yamlfmt %s\n' "$(quote_list "${YAML_FILES[@]}")"
  fi
  if [[ ${#HELM_TEMPLATE_FILES[@]} -gt 0 ]]; then
    # Only chart template sources are passed -- never a whole chart directory.
    printf 'run_check FORMAT "helmfmt" helmfmt --files %s\n' "$(quote_list "${HELM_TEMPLATE_FILES[@]}")"
  fi
}
