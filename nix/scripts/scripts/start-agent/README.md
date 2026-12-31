# start-agent

Thin host alias for the pi agent sandbox launcher: it execs `nix run
$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#start-agent -- "$@"`, so it
works from any directory and adds nothing of its own. Replaces the retired
`start-pi-agent` (work) and `start-dm-agent` (DM) wrappers — one command for
every persona.

The launch itself — the persona's `launch.json` (default launcher arguments, an
optional default workdir, the secrets to retrieve), its validation, its
precedence against the caller's own flags, and the secret retrieval — belongs to
`nix/agentic-ai-stack`'s launcher (`scripts/libs/persona-launch` there, schema
in `nix/agentic-ai-stack/personas/README.md`). That is what makes a launch
through this wrapper and a direct `nix run .#start-agent` identical: there is
exactly one implementation, and it is not here.

## Usage

```sh
start-agent --profile dm          # the Pathfinder 2e persona, campaign workdir
start-agent                       # the work (coding) persona
start-agent --profile dm --workdir ~/Documents/RiseOfTheRunelords
start-agent --dry-run             # any other flag forwards to the stack launcher
```

Every argument is forwarded unchanged, after `--`, so `nix run` never parses
one. Useful ones (the stack launcher's own `--help`, i.e.
`nix run .#start-agent -- --help`, is the full list):

| Flag | Effect |
| --- | --- |
| `--profile PERSONA` | Which persona to launch (default `work`); its `launch.json` supplies the defaults and the secrets |
| `--workdir PATH` | Overrides the persona's configured default workdir. A configured default (DM's campaign folder) is created for that default; a caller-provided `--workdir` is NOT — it must already exist |
| `--secret NAME=VALUE` | Wins per NAME: the persona's configured retrieval for that NAME is skipped entirely |
| `--name NAME` | Overrides a `--name` default from the persona's `launch.json` |
| `--add` / `--clone` | Repeatable: persona defaults come first, caller flags after |

## What this wrapper is responsible for

- `PERSONAL_MONOREPO_LOCATION`, which has to be set and to hold the stack
  checkout; both failures are a named error, before any nix invocation.
- The delegation itself: an absolute flake reference (so the launch works from
  any directory), the caller's argv after `--`, and the stack launcher's exit
  status as this command's own.
- `--help`, answered locally so it works without a monorepo or nix.

It selects no executable, reads no launch configuration, retrieves no secret and
validates no flag; the `start-agent-test` harness pins that, so this script
cannot drift back into being a second configuration for the same launch.

## Prerequisites

`PERSONAL_MONOREPO_LOCATION` set to the personal monorepo checkout, and `nix`.
Everything else a launch needs — `keepassxc-cli`/`age` plus the KeePass config
environment for keepass-source secrets, the agenix-decrypted
`llama-server-key` for `LLAMA_API_KEY` — is documented where it is used: the
stack launcher, `nix/agentic-ai-stack/personas/README.md` (the launch-settings
schema) and
[keepass-retrieve-secret](../keepass-retrieve-secret/README.md). A host whose
`llama-server-key` lives at a different path edits the `args` of that secret
entry in its persona's `launch.json`; there is no `LLAMA_API_KEY_FILE`
override.
