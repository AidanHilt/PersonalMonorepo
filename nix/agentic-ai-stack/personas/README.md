# personas/

One directory per persona. A persona is a Pi agent configuration plus the nono
profile it runs under and the launcher runtime settings that prepare its
session, kept together so they cannot drift apart.

```
personas/
  README.md            this file
  shared/              reserved: everything every persona shares
    common.base.json   the nono base each persona profile extends
    web-search.json    pi's web-search config (FIXED_WEB_SEARCH_FILE)
  <name>/              one persona
    profile.base.json  its nono profile, extends pi-sandbox-common by name
    agent/             its pi agent config tree, layered onto
                       PI_CODING_AGENT_DIR on every launch
    runtime.json       its launcher runtime settings (optional -- absent
                       means the minimal defaults below)
    launch.json        its launch settings (optional -- absent means no
                       default flags, no default workdir and no configured
                       secrets; see below)
```

## Conventions

- `<name>` matches `^[a-z][a-z0-9-]*$`. `shared` is reserved and is never a
  persona; `.*` directories are ignored.
- A persona directory needs `profile.base.json` and `agent/`. A candidate
  directory whose name is outside the pattern, or that is missing either
  entry, is a BROKEN persona, not an ignored one: `persona_discover`
  (`scripts/libs/personas/lib.sh`) refuses to enumerate the hierarchy, so
  every launch -- including the default `work` one -- fails naming it, rather
  than quietly running with a half-visible hierarchy. The only entries that
  are skipped are ones that cannot be a persona at all: this file at the top
  level and `.*` scratch directories.
- `profile.base.json`, `runtime.json` and `agent/` must be real
  files/directories, not symlinks, and the persona directory itself must not
  be a symlink. Discovery is a plain read of this tree, so a link pointing
  elsewhere is refused instead of followed.
- No script names a persona directory, its profile file, its agent directory
  or its settings file: `PERSONAS_DIR` (`scripts/libs/stack-paths/lib.sh`) is
  the ONE root, and `scripts/libs/personas/lib.sh` derives everything else
  from it.
- The persistent agent dir is derived uniformly from the persona name:
  `/var/lib/pi/.pi/agent-<name>`. There is no special case and no legacy
  alias -- `work` lives at `agent-work/`, exactly like every other persona.
  A host that installed this stack before that name existed reaches its
  pre-hierarchy `agent/` tree through the ONE symlink
  `agent-migrate-persona-state` (`nix/scripts`, a host-side command outside
  this stack) creates before its first launch of the current version: the
  launcher never names `agent/`, and because the nono grant is
  `FIXED_PI_HOME` (the parent of every `agent-<name>`), the alias and the
  directory it resolves to are equally inside the sandbox.
- A persona's profile extends `shared/common.base.json` BY NAME
  (`pi-sandbox-common`), because nono resolves an `extends` name relative to
  the extending profile's own directory; the launcher installs a copy of the
  shared base beside each generated launch profile.

## Runtime settings (`runtime.json`)

Small, optional, and deliberately the ONLY per-persona behaviour switch the
launcher has. Every field may be omitted; an absent file is the same as an
empty object, and both mean the minimal defaults. It controls what the
launcher PREPARES for the payload -- it can never grant a nono permission
(those live in the persona's `profile.base.json` alone).

```json
{
  "gitIdentity": "required",
  "go": true,
  "mediatedNix": true,
  "auth": "local"
}
```

| Field | Values | Default | Meaning |
| --- | --- | --- | --- |
| `gitIdentity` | `required`, `optional` | `optional` | `required` aborts the launch when the workdir's effective `user.name`/`user.email` cannot be resolved; `optional` only warns (a campaign folder is not a git repository). |
| `go` | `true`, `false` | `false` | Create the Go cache/module directories, export and preserve `GOCACHE`/`GOPATH`, and grant the cache path to the sandbox. |
| `mediatedNix` | `true`, `false` | `false` | Create the mediated `nix` command's scratch `HOME` (`/tmp/pi-nix-home`). The mediated command policy itself is the persona profile's business. |
| `auth` | `shared`, `local` | `shared` | `shared` points this persona's `auth.json` at the one shared OAuth store (`/var/lib/pi/.pi/auth.json`), creating it only if this persona has no `auth.json` at all. `local` leaves the persona's own credentials untouched. |

The file is validated before any state is created: a symlink, a non-regular
file, invalid JSON, a non-object, an unknown field, or a wrong type or value
fails the launch with a message naming the persona and the field. Nothing is
ever inferred from the persona's NAME, so `work` and `dm` are configured
exactly the way a new persona would be.

## Adding a persona

Create `personas/<name>/` with `profile.base.json` and `agent/`, and
optionally `runtime.json` and `launch.json` (see "Launch settings" above for
the shape of that one). Nothing else is needed: discovery picks it up and
`--profile <name>` launches it, with the persistent agent dir
`/var/lib/pi/.pi/agent-<name>`, the minimal defaults for anything its
`runtime.json` does not set, and the shared extension/skill bundle layered
under its own `agent/` tree. A persona that wants a mediated `nix` command
must also carry the command policy for it in its own `profile.base.json`
(the shared base is persona-neutral); the launcher's `--exec-dir` entry is
composed into the launch profile either way, repeating the shared base's
deny-only commands when the persona file declares none of its own.

Moving nono grants between `shared/common.base.json` and
`<name>/profile.base.json` works the way it always did: the shared base is
persona-NEUTRAL (a grant added there widens every persona), and a persona's
own file carries only that persona's reach.

## Launch settings (`launch.json`)

The per-persona defaults the launcher applies to every launch of this persona
(both a direct `nix run .#start-agent` and the `nix/scripts` `start-agent` host
wrapper, which is a pure delegation to that app): the default launcher
arguments, an optional default workdir, and the persona's secret retrieval
definitions. The file is part of this hierarchy because it is per-persona
configuration the personas library names (`PERSONA_LAUNCH_BASENAME`) and
validates (`persona_launch_problem` -- the one copy of the schema, run by the
launcher's `persona-launch` library before it retrieves or creates anything).
It is trusted repository configuration: it names the host-readable files and
KeePass entries the persona's launches retrieve, with no separate allowlist or
approval -- editing it changes that persona's future launches.

```json
{
  "flags": [
    "--add", "${PERSONAL_MONOREPO_LOCATION}",
    "--secret", "KUBECONFIG=${PI_SANDBOX__KUBECONFIG_DIR}/agent-kubeconfig.yaml"
  ],
  "secrets": [
    {
      "name": "EXA_API_KEY",
      "source": "keepass",
      "args": ["--secret-path", "Internet/Personal Computers, Servers, and Services/Exa AI"]
    },
    {
      "name": "LLAMA_API_KEY",
      "source": "cat",
      "args": ["/run/agenix/llama-server-key"]
    }
  ],
  "workdir": {"path": "${HOME}/Documents/Campaigns", "create": true}
}
```

| Field | Values | Default | Meaning |
| --- | --- | --- | --- |
| `flags` | array of strings (`--add`, `--clone`, `--secret`, `--name`, `--audit`, `--voice`, `--detached`, `--resume`, `--dry-run`) | none | Default launcher arguments, treated as argv tokens -- never shell code, never `eval`'d -- and parsed BEFORE any argument the caller passes, so a caller flag wins. `--profile` and `--workdir` are refused here: the profile selects which file supplies the defaults, and the workdir goes in the `workdir` field. Values are expanded for exactly `${HOME}`, `${PERSONAL_MONOREPO_LOCATION}` and `${PI_SANDBOX__KUBECONFIG_DIR}`; any other placeholder-shaped text is refused. `${PI_SANDBOX__KUBECONFIG_DIR}` expands to that variable when it is set and non-empty and to `$HOME/.config/pi-sandbox/kubeconfigs` otherwise -- the same override and the same fallback `gen-kubeconfig` applies to the directory it writes, so a launch follows a relocated sandbox kubeconfig directory without a second setting. |
| `secrets` | array of objects | none | Each: a validated environment-variable `name`, a `source` of exactly `keepass` or `cat`, and an explicit string `args` list. The two allowed executables are pinned by the stack flake to Nix store paths -- KeePass's `keepass-retrieve-secret` helper (a `scripts`-flake leaf, refused if it is not inside the store) and coreutils' `cat` -- so a configuration can never invoke another binary, a shell or an arbitrary command, and nothing a file says can redirect either one. A retrieved value is exported as `PI_SANDBOX__SECRET__<NAME>` and delivered into the session as the bare variable -- never written to a file, argv or log. A retrieval tool's own stderr is captured to a private, mode-`0600` file under a fixed `/tmp` (`start-agent-secret-<NAME>-XXXXXX`, no environment variable moves it) that is kept after success and after failure alike, so its path -- never its contents -- is what a launch reports; those files may hold sensitive host detail, so delete them when the diagnosis is no longer needed. |
| `workdir` | `{"path": "...", "create": bool?}` | none | A default workdir for the launcher's `--workdir`: expanded like the flags, required absolute (no `..` segments), created only when `create` is true, and used only when the caller gave no `--workdir`. A caller-provided `--workdir` always overrides it and is never created. |

`secrets` and `workdir` are validated independently of each other: a file
carrying both has to satisfy both rules, so well-formed secrets can never
carry a broken workdir past the check.

Caller precedence (also in the launcher's `--help`): an explicit caller
`--secret` wins per NAME (the configured retrieval for that NAME is skipped),
a caller `--workdir`/`--name` overrides the configured default, and repeatable
flags come config-first with caller flags after. A launch configuration that
fails validation aborts the launch BEFORE any secret retrieval or directory
creation.

A `--secret NAME=VALUE` entry in `flags` is for NON-secret configuration
values only (today: work's kubeconfig path); it puts its value on the
launcher's argv, which is exactly why retrieved secret VALUES use the
environment route above instead.
