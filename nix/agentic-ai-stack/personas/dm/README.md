# Persona: dm

A Pathfinder 2e planning assistant: rules answers from its own PF2 knowledge,
refreshed against the Archives of Nethys (`aonprd.com`, `2e.aonprd.com`) and
Paizo (`paizo.com`), working in a campaign folder of markdown notes, encounters
and stat blocks. It has no build tooling and no cluster access at all — no Nix
daemon socket, no mediated `nix`, no Go environment, no `open_port`.

```sh
start-agent --profile dm                    # ~/Documents/Campaigns, created if missing
start-agent --profile dm --workdir ~/Documents/RiseOfTheRunelords
```

## Launch

`--profile dm` selects this persona's nono profile, agent config tree, agent dir
and launch settings. Its `launch.json` supplies a default workdir and its secret
retrievals:

- `workdir` — `${HOME}/Documents/Campaigns`, created when missing. A caller
  `--workdir PATH` overrides it and is never created, like every `--workdir`.
- `EXA_API_KEY` from KeePass and one token read with `cat` from the host's
  agenix file, both retrieved on the host; a caller `--secret NAME=VALUE` for
  one of those NAMEs skips its retrieval.
- no default flags: the campaign folder is shared by the workdir rule, so
  anything else is passed explicitly (`--add`, `--clone`, `--voice`, …).

## Runtime settings (`runtime.json`)

| Field | Value | Effect |
| --- | --- | --- |
| `gitIdentity` | `optional` | A campaign folder is not a git repository, so a missing `user.name`/`user.email` only warns. |
| `go` | `false` | No Go cache/module directories and no `GOCACHE`/`GOPATH`. |
| `mediatedNix` | `false` | No `/tmp/pi-nix-home`, and the profile carries no mediated `nix` command. |
| `auth` | `shared` | `auth.json` is a symlink to the one shared store at `/var/lib/pi/.pi/auth.json`, created on the first such launch; an existing real `auth.json` is never replaced. |

## Reach (`profile.base.json`)

On top of `personas/shared/common.base.json`, this profile adds only the PF2
reference sites (`aonprd.com`, `2e.aonprd.com`, `paizo.com`), a narrower
`open_urls` list (`https://auth.openai.com`) and its own approval webhook, plus
a verbatim copy of the shared base's deny-only system commands — nono validates
a profile before resolving `extends`, so the launcher's `--exec-dir` entry needs
that block in this file to be accepted. It deliberately adds no Nix daemon
socket, no mediated `nix`, no Go environment and no `open_port`; the `dm-profile`
check pins those absences on the RESOLVED profile so an inherited grant cannot
widen this persona silently.

## Models

`agent/settings.json` defaults to `ollama-cloud/glm-5.3-flash` with no
`enabledModels` scope, so the whole available catalogue is cyclable with
`/model`. `agent/models.json` adds custom OpenAI-compatible providers, with
`apiKey` as environment interpolation rather than a value.

## The agent tree

`agent/` mirrors `PI_CODING_AGENT_DIR` one-to-one and is seeded over
`/var/lib/pi/.pi/agent-dm/` on every launch; [agent/README.md](agent/README.md)
is the file-by-file table. It carries `AGENTS.md`, `settings.json`,
`models.json`, the `pi-permission-system` policy (the work tree's with its
Nix-tooling allows pruned) and the `nono-sandbox` extension and skill, and
deliberately has no `agents/`, no `subagents-worktrees.json` and no skills
beyond `nono-sandbox` — this persona dispatches nothing.

## Checks

`dm-profile` pins this persona's resolved nono profile and
`profile-inheritance` pins that the shared base stays persona-neutral and that
the DM profile never gains anything the work profile lacks; both run under
`nix build .#checks.<system>.agent-validate`.
