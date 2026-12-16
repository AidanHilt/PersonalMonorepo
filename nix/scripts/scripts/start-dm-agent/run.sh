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

# Default campaign folder: the DM session's live-shared workdir. Overridable
# with --campaign; see print_usage below.
readonly DEFAULT_CAMPAIGN_DIR="${HOME}/Documents/Campaigns"

print_usage() {
  cat <<'EOF'
Usage: start-dm-agent [--campaign PATH] [-- extra start-agent args]

Launches the DM (Pathfinder 2e planning assistant) pi agent sandbox: `nix run
.#start-agent` from nix/agentic-ai-stack with `--profile dm`, the campaign
folder as the session's workdir, EXA_API_KEY pulled from KeePass, and
LLAMA_API_KEY read from this host's agenix-decrypted llama-server-key.
Runnable from anywhere.

Flags:
  --campaign PATH   Campaign folder to use as the session's live-shared
                    workdir (default: ~/Documents/Campaigns). Created if it
                    doesn't exist yet; must be an absolute path.
  --help, -h        Show this help and exit.

Any other arguments are passed straight through to `nix run .#start-agent --`,
after the --profile/--workdir/--secret flags this script adds itself. --profile
and --workdir are set by this script and are rejected here rather than passed
through (use --campaign to choose the workdir).

The sandbox itself is the DM profile: no Nix daemon, no mediated `nix`, no Go
toolchain, no Kubernetes access, and only the PF2 reference sites
(aonprd.com/2e.aonprd.com/paizo.com) plus the model/search providers
allow-listed. See nix/agentic-ai-stack/README.md's "Two personas" section.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  print_usage
  exit 0
fi

require_monorepo

if [[ ! -d "${PERSONAL_MONOREPO_LOCATION}" ]]; then
  print_error "PERSONAL_MONOREPO_LOCATION ('${PERSONAL_MONOREPO_LOCATION}') is not a directory"
  exit 1
fi

campaign_dir="${DEFAULT_CAMPAIGN_DIR}"
while [[ $# -gt 0 ]]; do
  case $1 in
  --campaign)
    campaign_dir="${2:?--campaign requires a PATH argument}"
    shift 2
    ;;
  --campaign=*)
    campaign_dir="${1#--campaign=}"
    shift
    ;;
  --profile | --profile=*)
    # Rejected here rather than passed through: this wrapper OWNS the
    # profile flag (dm), and a duplicate would either be silently
    # overridden by start-agent's own last-wins parsing or change the
    # persona out from under the campaign workdir. The conservative
    # choice is to refuse with a clear error.
    print_error "--profile is set by this wrapper ('dm') -- drop it and pass any other start-agent flags through instead"
    exit 1
    ;;
  --workdir | --workdir=*)
    # Same reasoning: --workdir IS the campaign dir here.
    print_error "--workdir is set by this wrapper (the campaign folder) -- use --campaign PATH instead"
    exit 1
    ;;
  --)
    shift
    break
    ;;
  *)
    # First unrecognized argument: everything from here on belongs to
    # start-agent.sh.
    break
    ;;
  esac
done

# The campaign dir becomes the session's workdir, so it goes through the
# same shape checks start-agent.sh's own workdir does, only earlier and with
# a clearer message: absolute, and no '..' segments (a traversal trick that a
# bare realpath would happily resolve into a different directory than the
# one the user named).
if [[ "${campaign_dir}" != /* ]]; then
  print_error "--campaign must be an absolute path (got: '${campaign_dir}')"
  exit 1
fi
IFS='/' read -r -a campaign_parts <<<"${campaign_dir}"
for campaign_part in "${campaign_parts[@]}"; do
  if [[ "${campaign_part}" == ".." ]]; then
    print_error "--campaign must not contain '..' path segments (got: '${campaign_dir}')"
    exit 1
  fi
done

print_debug "Ensuring campaign directory ${campaign_dir} exists"
mkdir -p "${campaign_dir}"
# Symlink-resolved, so the session and start-agent.sh's own share_path_check
# agree on ONE path (that check realpaths anyway; this keeps the printed
# value honest too).
campaign_dir="$(cd "${campaign_dir}" && pwd -P)"

print_debug "Retrieving EXA_API_KEY from KeePass"
exa_api_key="$(keepass-retrieve-secret --secret-path "Internet/Personal Computers, Servers, and Services/Exa AI")"
if [[ -z "${exa_api_key}" ]]; then
  print_error "Failed to retrieve EXA_API_KEY from KeePass"
  exit 1
fi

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

cd "${PERSONAL_MONOREPO_LOCATION}/nix/agentic-ai-stack"

print_status "Launching the DM (Pathfinder 2e) pi agent sandbox in ${campaign_dir}"

# --workdir carries the campaign folder so `pi`'s own cwd is the campaign
# folder even though nix itself has to run from the stack flake's directory
# (nix run needs the flake in cwd).
exec "${NIX}" run .#start-agent -- \
  --profile dm \
  --workdir "${campaign_dir}" \
  --secret "EXA_API_KEY=${EXA_API_KEY}" \
  --secret "LLAMA_API_KEY=${LLAMA_API_KEY}" \
  "$@"
