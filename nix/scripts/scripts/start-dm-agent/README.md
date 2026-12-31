# start-dm-agent

Launches the DM persona's pi agent sandbox (`nix run .#start-agent` from
`nix/agentic-ai-stack` with `--profile dm`) with `EXA_API_KEY` pulled from
KeePass, `LLAMA_API_KEY` read from the host's agenix-decrypted
`llama-server-key` file, and a campaign folder as the session's workdir,
runnable from anywhere.

The DM profile is a Pathfinder 2e planning assistant: no Nix daemon, no
mediated `nix`, no Go toolchain, no Kubernetes access, and only the PF2
reference sites (`aonprd.com`, `2e.aonprd.com`, `paizo.com`) plus the
model/search providers allow-listed. Its agent config tree is
`nix/agentic-ai-stack/personas/dm/agent/`, seeded into its own
`/var/lib/pi/.pi/agent-dm/` — separate from the work persona's agent dir,
but sharing one `auth.json` and one extensions/skills bundle.

## Usage

```sh
start-dm-agent [--campaign PATH] [-- extra start-agent args]
```

- `--campaign PATH` — the campaign folder to use as the session's
  live-shared workdir. Default `~/Documents/Campaigns`, created if it
  doesn't exist. Must be an absolute path.
- Any other arguments are passed straight through to `nix run
  .#start-agent --`, after the `--profile`/`--workdir`/`--secret` flags this
  script adds itself. `--profile` and `--workdir` are rejected here rather
  than passed through, because this wrapper owns both (use `--campaign` to
  choose the workdir).

## What it does

- Requires `PERSONAL_MONOREPO_LOCATION` to be set and point at an existing
  directory.
- Creates the campaign folder if needed (`mkdir -p`, as you) and resolves
  it to a symlink-free absolute path — the same folder is then shared LIVE
  and read-write with the sandboxed `pi` user, which is what makes the
  assistant's edits land in your own campaign notes.
- Retrieves `EXA_API_KEY` (`Internet/Personal Computers, Servers, and
  Services/Exa AI`, default `Password` field) via
  `keepass-retrieve-secret`.
- Reads `LLAMA_API_KEY` from `/run/agenix/llama-server-key`, the file the
  mono-flake deployment already has agenix decrypt on this host (see
  [Prerequisites](#prerequisites)). This is the one deliberate exception
  to the KeePass convention: the token is the bearer credential for
  `big-boi-desktop.lan:8010`'s `llama-server` (the `bbd-local` provider in
  the personas' `models.json`), whose systemd unit consumes the same
  agenix secret — one copy of the token, not two. Set `LLAMA_API_KEY_FILE`
  to override the path on a host with a nonstandard agenix mount. If the
  file is missing, unreadable, or empty, the script prints an actionable
  error and exits non-zero; it never falls back to KeePass or to a
  placeholder key.
- Those two secrets are all the DM persona gets — no `GITHUB_TOKEN`, no
  `KUBECONFIG`.
- `cd`s into `$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack` and execs
  `nix run .#start-agent -- --profile dm --workdir <campaign dir> --secret
  EXA_API_KEY=... --secret LLAMA_API_KEY=... "$@"` (single line in
  practice). Nix has to run from the stack flake's own directory, which is
  why the campaign folder is carried in as `--workdir` instead of relying
  on the invoking shell's cwd.
- Teardown (ACL release, `nix run .#stop`) is exactly the work persona's —
  the same launcher manages it, whatever the profile.

## Prerequisites

- Same as [keepass-retrieve-secret](../keepass-retrieve-secret/README.md):
  `keepassxc-cli`/`age` on `PATH`, KeePass config env vars set.
- `PERSONAL_MONOREPO_LOCATION` set to the personal monorepo checkout.
- The host must declare and have deployed `age.secrets.llama-server-key`
  (declared in `nix/mono-flake`'s
  `modules/roles/universal/personal-development.nix`, sourced from the
  mono-flake's `secrets/llama-server-key.age`), which makes agenix decrypt
  it to `/run/agenix/llama-server-key` — the same default path on NixOS
  and nix-darwin. Add the declaration and rebuild the host if the launcher
  reports the file as missing.
