#!/bin/bash

#include printing-and-output
#include env-checks

set -euo pipefail

# EXE_nix is a flake runtime-dependency placeholder (see
# nix/scripts/IMPLEMENTERS.md's "Runtime dependencies" section) substituted
# at build time. The declaration below keeps shellcheck from flagging
# SC2154 without needing a disable directive.
: "${EXE_nix:=}" # runtime-dependency placeholder, substituted at build time
readonly NIX="${EXE_nix}"

# keepass-retrieve-secret is a sibling script in this flake (not a nixpkgs
# package), so it's relied on via PATH rather than the PKG_/EXE_ mechanism,
# same as other cross-script calls in this repo (e.g.
# nixos-remote-install calling nixos-key-retrieval).

require_monorepo

if [[ ! -d "${PERSONAL_MONOREPO_LOCATION}" ]]; then
  print_error "PERSONAL_MONOREPO_LOCATION ('${PERSONAL_MONOREPO_LOCATION}') is not a directory"
  exit 1
fi

print_debug "Retrieving GITHUB_TOKEN from KeePass"
github_token="$(keepass-retrieve-secret --secret-path "Internet/Github" --key-name "PI_GITHUB_TOKEN")"
if [[ -z "${github_token}" ]]; then
  print_error "Failed to retrieve GITHUB_TOKEN from KeePass"
  exit 1
fi

print_debug "Retrieving EXA_API_KEY from KeePass"
exa_api_key="$(keepass-retrieve-secret --secret-path "Internet/Personal Computers, Servers, and Services/Exa AI")"
if [[ -z "${exa_api_key}" ]]; then
  print_error "Failed to retrieve EXA_API_KEY from KeePass"
  exit 1
fi

readonly GITHUB_TOKEN="${github_token}"
readonly EXA_API_KEY="${exa_api_key}"

# LLAMA_API_KEY is the one launcher secret that does NOT come from KeePass. It
# is the agenix secret llama-server-key, which the mono-flake deployment
# already decrypts on this host (agenix's default secret path, /run/agenix/,
# is the same for nix-darwin and NixOS), and the launchers read that file
# directly instead of holding a second copy -- so this script and
# big-boi-desktop's systemd llama-server unit share exactly one token.
# LLAMA_API_KEY_FILE overrides the path for a host with a nonstandard agenix
# mount.
readonly LLAMA_API_KEY_FILE="${LLAMA_API_KEY_FILE:-/run/agenix/llama-server-key}"

print_debug "Reading LLAMA_API_KEY from ${LLAMA_API_KEY_FILE}"
llama_api_key=""
if [[ -f "${LLAMA_API_KEY_FILE}" ]] && [[ -r "${LLAMA_API_KEY_FILE}" ]]; then
  llama_api_key="$(<"${LLAMA_API_KEY_FILE}")"
fi
if [[ -z "${llama_api_key}" ]]; then
  print_error "LLAMA_API_KEY unavailable: '${LLAMA_API_KEY_FILE}' is missing, unreadable, or empty"
  print_error "Fix: declare age.secrets.llama-server-key in nix/mono-flake/modules/roles/universal/personal-development.nix, deploy this host, then rerun (nonstandard agenix path: set LLAMA_API_KEY_FILE)"
  exit 1
fi

readonly LLAMA_API_KEY="${llama_api_key}"

print_status "Launching pi agent sandbox"

# KUBECONFIG points at the MERGED view gen-kubeconfig rebuilds on every
# run, and the whole kubeconfig directory is granted (not just that file)
# so per-cluster refreshes written after launch propagate into the running
# session without a relaunch.
exec "${NIX}" run "${PERSONAL_MONOREPO_LOCATION}/nix/agentic-ai-stack#start-agent" -- \
  --secret "GITHUB_TOKEN=${GITHUB_TOKEN}" \
  --secret "EXA_API_KEY=${EXA_API_KEY}" \
  --secret "LLAMA_API_KEY=${LLAMA_API_KEY}" \
  --secret "KUBECONFIG=${HOME}/.config/pi-sandbox/kubeconfigs/agent-kubeconfig.yaml" \
  --add "${PERSONAL_MONOREPO_LOCATION}" \
  --add "$HOME/.config/pi-sandbox/kubeconfigs" \
  "$@"
