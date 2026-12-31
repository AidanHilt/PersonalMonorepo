# Persona: work

The default persona — coding sessions against the monorepo checkout
`PERSONAL_MONOREPO_LOCATION` points at, with the plan/dispatch/validate
workflow described in the [stack README](../../README.md) and a mediated `nix`
command, the Go toolchain and GitHub egress.

## Launch

```sh
nix run .#start-agent            # from nix/agentic-ai-stack
start-agent                      # the nix/scripts host wrapper
start-agent --help               # every flag
```

Your working directory is the session's live-shared workdir; `--workdir PATH`
replaces it and has to exist, `--add`/`--clone` add more live shares. The
persona's own launch settings (`launch.json`) supply defaults before yours:

- `--add ${PERSONAL_MONOREPO_LOCATION}` and `--add ${PI_SANDBOX__KUBECONFIG_DIR}`
  — the monorepo and the sandbox's kubeconfig directory, both shared live.
- `--secret KUBECONFIG=${PI_SANDBOX__KUBECONFIG_DIR}/agent-kubeconfig.yaml` —
  a non-secret configuration value, which is why it travels as a caller-style
  flag rather than through a retrieval.
- two secrets retrieved on the host: `GITHUB_TOKEN` and `EXA_API_KEY` from
  KeePass, plus one token read with `cat` from the host's agenix file. A caller
  `--secret NAME=VALUE` for one of those NAMEs skips its retrieval entirely.

`${PI_SANDBOX__KUBECONFIG_DIR}` is the variable's value when it is set and
non-empty and `$HOME/.config/pi-sandbox/kubeconfigs` otherwise, exactly as
`gen-kubeconfig` resolves the directory it writes.

## Runtime settings (`runtime.json`)

| Field | Value | Effect |
| --- | --- | --- |
| `gitIdentity` | `required` | The launch aborts when the workdir's effective `user.name`/`user.email` cannot be resolved. |
| `go` | `true` | `GOCACHE`/`GOPATH` are created, exported and granted. |
| `mediatedNix` | `true` | Creates the mediated `nix` command's scratch `HOME` at `/tmp/pi-nix-home`. |
| `auth` | `local` | This persona keeps its own `auth.json` at `/var/lib/pi/.pi/agent-work/auth.json` and never uses the shared OAuth store. |

## Reach (`profile.base.json`)

On top of `personas/shared/common.base.json`:

- the Nix daemon socket, with the mediated `nix` command policy that allows
  `build`, `eval`, `develop`, `flake check`, `flake show` and `--version` and
  denies `--option`, `--extra-substituters`, `--accept-flake-config`,
  `profile` and `copy`;
- the `git_config` group, the `GOCACHE`/`GOPATH` allow-vars and the per-launch
  approval webhook the launcher fills in;
- `network.open_port: [6443]` for the Kubernetes API server;
- its own egress: `github.com`, `api.github.com`, `raw.githubusercontent.com`,
  `codeload.github.com`, `proxy.golang.org` and `nix-community.cachix.org`;
- `open_urls` origins `https://auth.openai.com` and `https://github.com`.

The shared base carries the rest — the runtime groups, the read-write workdir,
`/tmp`, the `HELM_*` `set_vars`, the LAN hosts, the chart repositories,
`api.exa.ai`, `ollama.com`, `auth.openai.com` and `pi.dev` — so a grant added
there widens this persona too.

## Models

`agent/settings.json` sets the default model to the `codex-failover/auto` router
and scopes `enabledModels` to that router, the Codex models it can reach and its
Ollama Cloud fallback: the router is the virtual model registered by the local
extension `agent/extensions/codex-failover-router/`, which sends each turn to
its primary and falls back while that provider's usage window is exhausted (the
[stack README](../../README.md) covers the semantics). `agent/models.json` adds
custom OpenAI-compatible providers, with `apiKey` as environment interpolation
rather than a value.

## The agent tree

`agent/` is a 1:1 mirror of `PI_CODING_AGENT_DIR`, seeded over
`/var/lib/pi/.pi/agent-work/` on every launch; [agent/README.md](agent/README.md)
is the file-by-file table. The parts worth knowing here:

- `agent/AGENTS.md` is layered onto every run and carries the planning
  contract: read-only planning, `agent-plan-create`/`IMPLEMENT` dispatch,
  worktrees, `agent-validate`, `agent-stage`, the host command handoff, the
  message inbox and the nono sandbox rules.
- `agent/agents/IMPLEMENT.md` is the implementation agent template (`locked:
  true`), copied per dispatch to `IMPLEMENT-1`..`IMPLEMENT-10`.
- `agent/subagents-worktrees.json` opts those ten slot copies into isolated git
  worktrees; its slot count must stay in sync with `MAX_SLOTS` in
  `nix/scripts/scripts/agent/agent-plan-create/run.sh`.
- `agent/extensions/pi-permission-system/config.json` is the allow/ask/deny
  policy, and `agent/extensions/nono-sandbox/` plus `agent/skills/nono-sandbox/`
  diagnose a real sandbox denial.

## Kubernetes

The persona's launch settings share and point `KUBECONFIG` at the merged sandbox
kubeconfig, so `kubectl --context pi-sandbox-agent@<context>` works with no
further setup. The credentials are a read-only ServiceAccount token that
`gen-kubeconfig` refreshes by being re-run, and the permission extension's
`deny` rules on `kubectl apply`/`delete`/`exec` sit on top of that RBAC rather
than replacing it. The stack README's "Kubernetes access" section has the
cluster setup and the file layout.

## Checks

`work-profile` pins this persona's resolved nono profile and
`profile-inheritance` pins that the shared base stays persona-neutral; both run
under `nix build .#checks.<system>.agent-validate`.
