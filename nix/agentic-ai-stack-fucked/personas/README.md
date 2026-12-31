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
optionally `runtime.json`. Nothing else is needed: discovery picks it up and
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
