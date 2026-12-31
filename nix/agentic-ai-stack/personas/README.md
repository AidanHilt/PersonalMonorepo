# personas/

One directory per persona. A persona is a Pi agent configuration plus the nono
profile it runs under, kept together so the two cannot drift apart.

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
```

## Conventions

- `<name>` matches `^[a-z][a-z0-9-]*$`. `shared` is reserved and is never a
  persona; `.*` directories are ignored.
- A persona directory needs both entries above. A candidate directory whose
  name is outside the pattern, or that is missing `profile.base.json` or
  `agent/`, is a BROKEN persona, not an ignored one: `persona_discover`
  (`scripts/libs/personas/lib.sh`) refuses to enumerate the hierarchy, so
  every launch -- including the default `work` one -- fails naming it, rather
  than quietly running with a half-visible hierarchy. The only entries that
  are skipped are ones that cannot be a persona at all: this file at the top
  level and `.*` scratch directories.
- `profile.base.json` and `agent/` must be real files/directories, not
  symlinks, and the persona directory itself must not be a symlink. Discovery
  is a plain read of this tree, so a link pointing elsewhere is refused
  instead of followed.
- No script names a persona directory, its profile file or its agent
  directory: `PERSONAS_DIR` (`scripts/libs/stack-paths/lib.sh`) is the ONE
  root, and `scripts/libs/personas/lib.sh` derives everything else from it.
- A persona's profile extends `shared/common.base.json` BY NAME
  (`pi-sandbox-common`), because nono resolves an `extends` name relative to
  the extending profile's own directory; the launcher installs a copy of the
  shared base beside each generated launch profile.

## Adding a persona

A new directory is DISCOVERED as soon as it holds those two entries, but only
`work` and `dm` are LAUNCHABLE: their runtime behaviour is defined (agent dir,
shared OAuth store, Go/Nix toolchain environment, and the script that starts
them). `--profile <name>` for any other discovered persona is refused with a
message naming it, and discovery never treats an unknown persona as `work` or
`dm`. Defining a new persona's runtime behaviour is a separate change: its
agent dir (`/var/lib/pi/.pi/agent-<name>`), its credential handling, its
toolchain environment and the wrapper that starts it all have to be decided
before it can launch.

Moving nono grants between `shared/common.base.json` and
`<name>/profile.base.json` works the way it always did: the shared base is
persona-NEUTRAL (a grant added there widens every persona), and a persona's
own file carries only that persona's reach.
