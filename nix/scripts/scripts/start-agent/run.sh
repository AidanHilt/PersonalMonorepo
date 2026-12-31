#!/bin/bash

#include printing-and-output
#include env-checks

set -euo pipefail

# EXE_/PKG_ are flake runtime-dependency placeholders (see
# nix/scripts/IMPLEMENTERS.md's "Runtime dependencies" section) substituted at
# build time. The declaration below keeps shellcheck from flagging SC2154
# without needing a disable directive.
: "${EXE_nix:=}" # runtime-dependency placeholder, substituted at build time
readonly NIX="${EXE_nix}"

readonly STACK_SUBDIR="nix/agentic-ai-stack"

print_usage() {
  cat <<'EOF'
Usage: start-agent [--profile PERSONA] [start-agent.sh flags]

Launches the pi agent sandbox by delegating to the stack app
(`nix run <monorepo>/nix/agentic-ai-stack#start-agent`, with
PERSONAL_MONOREPO_LOCATION naming the monorepo). This wrapper adds NOTHING of
its own: the persona's launch settings, its default arguments, its default
workdir and its secret retrieval are applied by that app (see
nix/agentic-ai-stack's personas/README.md), so a launch through this wrapper
and a direct `nix run .#start-agent` behave identically.

Flags: every argument is passed through unchanged. The ones worth knowing:

  --profile PERSONA   Which persona to launch (default: work). Its launch.json
                      supplies the default launcher arguments, the default
                      workdir and the secrets to retrieve.
  --workdir PATH      Override the persona's configured default workdir. A
                      caller-provided workdir is never created and must exist.
  --secret NAME=VALUE Your own value wins per NAME: the persona's configured
                      retrieval for that NAME is skipped.
  --dry-run           Print what a launch would do and exit.
  --help, -h          This help; the stack launcher's own --help
                      (`nix run .#start-agent -- --help`) is the full flag
                      reference.

Requires PERSONAL_MONOREPO_LOCATION to point at the monorepo checkout (the
stack app is run from it). See nix/scripts/IMPLEMENTERS.md for what this
wrapper is and is not responsible for.
EOF
}

main() {
  local arg
  for arg in "$@"; do
    case "$arg" in
    --help | -h)
      print_usage
      exit 0
      ;;
    esac
  done
  require_monorepo
  if [ ! -d "$PERSONAL_MONOREPO_LOCATION/$STACK_SUBDIR" ]; then
    print_error "'$PERSONAL_MONOREPO_LOCATION/$STACK_SUBDIR' is not a directory: PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout"
    exit 1
  fi
  # `--` before "$@" keeps every caller argument out of `nix run`'s own flag
  # parsing, so the stack launcher receives them exactly as given -- including
  # values that look like nix flags.
  exec "$NIX" run "$PERSONAL_MONOREPO_LOCATION/$STACK_SUBDIR#start-agent" -- "$@"
}

main "$@"
