# nix/agentic-ai-stack — Implementers

A Nix-built sandbox for running the Pi coding agent against real projects,
isolated by [nono](https://github.com/nolabs-ai/nono) (Landlock on Linux,
Seatbelt on macOS) and a dedicated, untrusted `pi` user — not a container
boundary. [README.md](README.md) is the usage guide and the root
[IMPLEMENTERS.md](../../IMPLEMENTERS.md) holds the repo-wide convention. This
file is the architecture map: what the pieces are, which file owns each
contract, and what to know before changing one. Read source for detail.

## Goal

- Run Pi against real projects with OS-enforced filesystem and network
  isolation, not app-level prompts alone.
- Reproducible, declarative deployment via Nix on both macOS and NixOS — no
  manual host setup, no config drift.
- Multiple model providers with configurable failover; no local model serving.
- No secrets in the repository or the Nix store.
- The user reviews and authorizes host-side actions.
- Easy to modify, understand and reason about: one persona is one directory,
  one profile is one file, and no behaviour hides behind a hardcoded name.

## Threat model

The stack limits damage from prompt injection, model mistakes and misbehaving
agent processes: destructive commands, access to unrelated files or systems,
data exfiltration, accidental credential disclosure.

The boundary has two layers. **nono** enforces filesystem and network grants at
the OS level before `pi` starts, driven by flake-owned profile JSON
(`personas/shared/common.base.json` plus the persona's own
`personas/<persona>/profile.base.json`), which is the ceiling on what the
sandboxed process can ever do; widening it means relaunching with an added
`--add <path>` and `pi --resume`, on both platforms (nono's Linux-only live
capability expansion is disabled on purpose, so no platform asymmetry appears).
**The untrusted `pi` user** — a dedicated, non-`trusted-users` account with its
home and state under `/var/lib/pi`, entered through a narrow NOPASSWD+SETENV
sudo rule — bounds what a sandboxed process can do with host services, notably
the Nix daemon.

Pi's own permission prompts
(`personas/work/agent/extensions/pi-permission-system/config.json`) are an
additional guardrail, not the boundary, and they govern only Pi's own tool
calls: a subprocess inherits the whole nono grant even where a tool rule is
narrower.

Accepted limitations: not a defense against an attacker who already has local
code execution on the host, and not designed to withstand an actively hostile
agent deliberately seeking to escape or defeat its controls. No availability or
performance guarantees. DNS remains a low-bandwidth exfiltration channel, and
Nix fixed-output fetches are performed on the host side of the sandbox, so they
bypass its network-approval path.

## Layout

```
flake.nix            packages (nono, pi-coding-agent, both bundles,
                     approval-helper), apps (start-agent, attach, ps, stop,
                     shell, gen-kubeconfig, update-pi-extensions), devShell,
                     and the aggregate check
personas/            one directory per persona, plus reserved shared/
scripts/             start-agent.sh, shell.sh, attach.sh, ps.sh, stop.sh,
                     gen-profile.sh, gen-kubeconfig.sh,
                     update-pi-extensions.sh, lib-common.sh, libs/
extensions/          pinned npm/git extensions and patches/
extra-extensions.nix, extra-skills.nix    the two build-time bundles
approval-helper/, helpers/voice-launch-helper/   host-side Go helpers
checks/              checks/nix (a module per subject), checks/javascript
                     (node --test programs), checks/fixtures (eval-time trees)
tests/               the two harnesses that predate the checks/ layout
```

Every stack script is ASSEMBLED at build time: its text carries `#include
<library>` directives that `flake.nix`'s `mkStackApp` resolves through
`nix/scripts`' `assembleScript` with `customLibraryDir = ./scripts/libs`,
inlining each library once, dependency-first, ahead of the body. The libraries
are `scripts/libs/<subject>/lib.sh`, one directory per subject (`stack-paths`,
`personas`, `agent-dirs`, `session`, `share`, `session-bookkeeping`, `git-env`,
`helm-repos`, `pi-writes`, `picrophone-socket`, the `launcher-*` blocks and
`persona-launch`). `scripts/lib-common.sh` is the SOURCE-SIDE aggregator that
`.`-sources the same list in the same order for standalone harnesses; nothing
shipped sources it, so a library's `#include` lines are inert when it is
sourced. Where this file names a `lib-common.sh` symbol, its definition lives in
one of those libraries.

Every app wrapper exports `PI_STACK_INSTANCE` as its own `self.outPath`, and
`STACK_DIR` derives from it, so `personas/`, `gen-profile.sh` and the flake
reference the bundle builds use all resolve from the SELECTED stack copy under
any directory name, including a read-only store copy. Nothing searches the
repository for a stack by name, and nothing it reads is ever written.
Deliberately repository- or host-wide rather than instance-derived:
`$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts` chart discovery,
`/var/lib/pi`, `/tmp/pi-helm` and the host secret locations.

## Personas

A persona is one complete configuration over one shared runtime — the same `pi`
and `nono` builds, the same extension and skill bundle, one optional shared
OAuth store — kept in one directory so the parts cannot drift apart:

```
personas/shared/common.base.json   the nono base every persona extends
personas/shared/web-search.json    web-search config, every persona
personas/shared/agent/             optional shared pi config, layered first
personas/<name>/profile.base.json  the persona's own nono profile
personas/<name>/agent/             its pi agent config tree
personas/<name>/runtime.json       launcher runtime settings (optional)
personas/<name>/launch.json        per-persona launch defaults (optional)
```

[personas/README.md](personas/README.md) is authoritative for those schemas.

**Discovery, never a list.** `scripts/libs/personas/lib.sh` is the only code
that knows this layout: `--profile <name>` derives the profile file, config tree
and settings files from the name, and `agent_dir_for` derives the agent dir the
same way. There is no allow-list, no per-persona `case` block and no per-persona
path constant; `persona-discovery` pins both.

- The name matches `^[a-z][a-z0-9-]*$` and the directory holds
  `profile.base.json` and `agent/`. That pattern is the containment rule: no
  `/`, no `..`, no leading `-`, no `.` prefix, so a derived path cannot escape
  `PERSONAS_DIR`.
- `shared` is reserved, the top-level `README.md` and `.*` scratch directories
  are not personas, and anything else that fails the rules is a HARD error
  naming it. `persona_require_launchable` enumerates the whole tree before
  resolving anything, so one broken directory fails EVERY launch.
- The persona directory, its profile file and its agent dir must be real
  entries, never symlinks, so a link out of the checkout is refused instead of
  followed. The shared agent layer obeys the same rule.
- `runtime.json` and `launch.json` fail closed: a symlink, invalid JSON, unknown
  field or wrong type is an error naming the file and field, never a silent fall
  back to defaults, and always before a directory, credential or grant is
  touched.

**Runtime settings** (`runtime.json`) are the whole per-persona behaviour
surface and deliberately small: `gitIdentity` (`required`/`optional`), `go`,
`mediatedNix`, `auth` (`shared`/`local`). An absent file or field means the
minimal defaults — `optional`/`false`/`false`/`shared`. They only decide what
the launcher PREPARES for the payload (git-identity strictness, Go cache and
module directories, the mediated `nix` scratch home, whether `auth.json` is
linked to the shared store); a setting can never grant a nono permission,
because grants live in the profile alone. `work` sets
`required`/`true`/`true`/`local`; `dm` sets `optional`/`false`/`false`/`shared`.

**Launch settings** (`launch.json`) are the per-persona defaults applied to
every launch: default `start-agent.sh` argv tokens (with `${HOME}`,
`${PERSONAL_MONOREPO_LOCATION}` and `${PI_SANDBOX__KUBECONFIG_DIR}` the only
expanded placeholders), an optional default workdir, and the persona's secret
retrieval definitions — a validated environment-variable NAME, exactly one of two
pinned sources (the KeePass helper from this flake's `scripts` input, or `cat`
from coreutils; both store paths are fixed in `flake.nix`, and a keepass helper
outside the store is refused), and an explicit argument list. Retrievals run on
the HOST and reach the session as `PI_SANDBOX__SECRET__<NAME>` environment
variables, never argv; a retrieval's stderr goes to a `0600` private file whose
path, never its contents, is reported. `scripts/libs/persona-launch` is the only
consumer, so a direct `nix run .#start-agent` and the `nix/scripts` wrapper
behave identically; a caller flag wins over a configured one, a caller
`--workdir` beats a configured default, and a configured workdir is created only
for that default.

**Agent dir mapping** is uniform: `/var/lib/pi/.pi/agent-<persona>`
(`agent-work`, `agent-dm`, `agent-<name>`). There is no legacy alias and no
migration code here; a pre-hierarchy install reaches its old `agent/` tree
through the single symlink `agent-migrate-persona-state` (`nix/scripts`) creates
before its first launch, which sits inside the same `FIXED_PI_HOME` grant.

**Configuration locations.** Each persona's `agent/` tree is a 1:1 mirror of its
`PI_CODING_AGENT_DIR`: `settings.json` and `models.json`, `AGENTS.md`,
`agents/*`, `extensions/*/config.json` and `skills/`. Edit the SOURCE under
`personas/<persona>/agent/`, never a deployed copy; a file identical for every
persona belongs in `personas/shared/agent/`, which layers in first and is
overwritten by the persona's copy of the same relative path. Config only, never
a secret.

## The shared base and nono's inheritance contracts

`personas/shared/common.base.json` is the base both personas extend BY NAME
(`pi-sandbox-common`): groups (`node_runtime`, the platform-gated cache and
sysfs groups, `unlink_protection`; `git_config` is not in the base), `security`
(`signal_mode: isolated`, `capability_elevation: false`),
the read-write workdir, `filesystem` (`/tmp` read-write, no `deny` list, the
macOS-gated `unix_socket_dir_bind` on `/tmp/picrophone`), the shared
`network.allow_domain` hosts, `rollback` exclusions, the shared
`environment.allow_vars`, the persona-independent `HELM_*` set_vars, and the six
deny-only system command policies. It is persona-NEUTRAL by contract — a grant
added there widens BOTH personas — and Linux is allow-list only:
`filesystem.deny` is never used, because Landlock refuses to start with deny
inside allow.

`personas/work/profile.base.json` adds only its own reach: the `git_config`
group, the Nix daemon socket, the mediated `nix` policy, `open_port: [6443]`,
GitHub/Go-proxy/Nix-cache egress, its `open_urls`, the `GOCACHE`/`GOPATH` and
`PI_SANDBOX__SECRET__*` allow_vars, and the approval webhook backend whose URL
is the literal placeholder `__APPROVAL_WEBHOOK_URL__`.
`personas/dm/profile.base.json` adds only the PF2 reference sites, a narrower
`open_urls` and the same placeholder; its point is what it does NOT add (no
daemon socket, no mediated `nix`, no `open_port`, no `git_config`, no `GO*`),
which `dm-profile` pins on the RESOLVED profile so a base grant cannot widen it
silently.

The non-obvious nono contracts the split rests on, each pinned by a check:

- **`extends` resolves by NAME only** — a built-in, a package profile,
  `<name>.json` in the profile directory, or, for a profile given by path, a
  SIBLING `<name>.json` in that directory. Paths are rejected and names allow
  alphanumerics and hyphens only, which is why the file is `common.base.json`
  while the name is `pi-sandbox-common`. This is also why the launcher installs
  the base beside every generated launch profile as `pi-sandbox-common.json`:
  validating a persona file on its own (`nono profile show`) fails with "base
  profile not found" until it sits there.
- **Merge semantics**: array fields (`filesystem.*`, `allow_domain`,
  `open_port`, `rollback.*`, `groups.include`, `environment.allow_vars`) append
  and dedupe, so resolved order is base-then-child; `command_policies.commands`
  and `environment.set_vars` merge per entry; scalars are child-wins;
  `open_urls` REPLACES wholesale, which is why both persona files carry their
  own copy and why the webhook placeholder never lives in the shared base.
  `nono profile show --json` omits `environment` entirely, so the `allow_vars`
  append is pinned through `nono profile guide` instead.
- **A document is validated BEFORE `extends` resolves.** Any
  `command_policies` field beside an empty or absent `commands` object is
  rejected (`invalid command_policies: inactive_non_empty`), so
  `executable_dirs` must sit beside a commands object IN THAT FILE; an inherited
  one does not license it, and `gen-profile.sh` refuses to emit the field into a
  document with no commands of its own. That is why DM repeats the six
  deny-only commands verbatim — a local deny resolves identically to an
  inherited one, so the repeat is a licence, not policy.
- **Read implies exec, and the tool sandbox gates exec separately.** The read
  grant list IS the exec ceiling, but every launch resolves with a
  `command_policies.commands` object, so nono's tool sandbox builds the
  session's EXECUTE grant from the trusted directories on `PATH` plus
  `command_policies.executable_dirs`; read grants do not satisfy it.
- **Brokered opens are the only way a URL leaves the sandbox.** Neither profile
  allows LaunchServices and the launcher never passes
  `--allow-launch-services`.
- **Widening needs a relaunch.** There is no live-sandbox API, so the nono
  denial skill and extension tell the agent to ask for
  `start-agent.sh --add <path> --name <same-session-name>` plus `pi --resume`,
  and never to run `nono run --allow` or draft its own profile — the untrusted
  `pi` user has no business applying its own sandbox policy.

## Profile composition (`scripts/gen-profile.sh`)

`gen-profile.sh` turns one base profile plus per-launch grants into the JSON
`nono run --profile` receives. It never calls `nono`, never resolves, merges or
renames `extends`, and `--self-test` exercises its dedupe and substitution
against fixtures with no `nix`/`nono` dependency.

1. Substitutes `__APPROVAL_WEBHOOK_URL__` with the per-launch webhook URL.
2. On Linux, merges the Nix closure of `/run/current-system/sw` (so grants track
   `update`) and, for every `--read` path under `/nix/store`, that path's own
   closure — falling back to the bare path — into `filesystem.read` (read-only,
   never `filesystem.allow`, never nono's `nix_runtime` group), through an
   ORDER-PRESERVING dedupe (`awk '!seen[$0]++'`, never `sort -u`, which would
   destroy closure ordering).
3. On macOS, skips closure expansion and grants each `--read` path as given.
4. Adds read-write grants (`filesystem.allow`) for `--workdir`, `--state-dir`
   (this session's transient scratch, NOT the agent dir), every `--add` and
   every `--clone`.
5. Appends every `--read` path outside `/nix/store` to the `fs_read` array of
   each `command_policies.commands[].from.session.sandbox` that already has one.
   It never creates one, so the mediated `nix` policy's nono-expanded
   `@git:toplevel`/`@git:common-dir` tokens stay exactly where the base put them.
6. Appends each `--allow-var NAME` to the top-level `environment.allow_vars`,
   after whatever the base lists. Names only, never values: the launcher hands
   over the names it exports secrets under so nono's own filter does not strip a
   bare, dynamically named variable.
7. Appends each `--exec-dir` to `command_policies.executable_dirs`, keeping the
   base's entries first and deduping the same way; `--common-profile` lets it
   repeat the shared base's commands into the generated document for a persona
   that declares none. Without either licence the step FAILS rather than
   dropping the entries, so a new persona cannot silently lose its exec dirs.
   `start-agent.sh` passes `<git-pkg>/libexec/git-core` here, recomputed per
   launch and only when that directory exists: `git worktree add` re-execs its
   own helpers by absolute path and otherwise fails with `fatal: cannot exec
   reset: Permission denied`, which would block every worktree-isolated
   dispatch.
8. Appends each `--unix-socket` to `filesystem.unix_socket` (the CONNECT grant),
   so a per-launch socket is granted as exactly one path.
9. Validates with `jq empty` and writes atomically (a temp file in `--out`'s own
   directory, then `mv -f`).

## Launch lifecycle (`scripts/start-agent.sh`)

Flags: `--profile <name>` (default `work`), `--workdir`, `--add`/`--clone`
(real host paths, live-shared), `--secret NAME=VALUE` /
`PI_SANDBOX__SECRET__<NAME>`, `--voice` (macOS, foreground only), `--detached`,
`--audit`, `--name` (nono's own session name), `--resume`, and `--dry-run`
(prints the resolved command, the redacted secret NAMES and the ACL actions, and
creates nothing).

Per launch it validates the persona and its settings, applies `launch.json`
ahead of the caller's flags, checks and prepares the live-shared paths, starts
the approval helper, seeds the agent dir, composes the profile from the persona
file plus the per-launch grants, and runs `nono run --profile <generated>` as
`pi`.

**Read as the invoking user, write as `pi`.** Every write under `/var/lib/pi`
goes through a narrow `sudo -u pi <cmd>`; every read of the invoker's own files
runs as the invoker, and `write_as_pi`/`tar_copy_to_pi` stream bytes through a
pipe rather than granting either identity access into the other's trust domain.

**Seeding is additive and idempotent.** Each launch re-syncs the persona's
`extensions/` and `skills/` from the built bundles (`seed_bundle_as_pi`, which
preserves and then restores the store's file modes, so the signed macOS app
bundle keeps its exec bits and its signature), then layers
`personas/shared/agent/` and then `personas/<persona>/agent/` over it
(`layer_agent_config_trees`, both made owner-writable because a store source is
read-only), plus `personas/shared/web-search.json`. Nothing deletes the agent
dir or the web-search file, which is what makes `pi --resume` and Pi's own
session history meaningful across every `--name` of a persona.

**`--name` selects only transient bookkeeping** under
`$SESSIONS_ROOT/<name>-<timestamp>/` (`/tmp/pi-sessions`, overridable via
`PI_STACK_SESSIONS_ROOT`): this run's scratch `--state-dir`, the recorded shared
paths and workdir, the `profile-flag`, the generated `profile.json`, and — in
`--detached` mode — the supervisor and helper logs. A live session is
discovered through `nono ps` against the shared nono state dir, never by that
directory existing.

**`HOME` goes on the payload, never on nono.** Every sandboxed process (`pi`, a
`shell.sh` bash, the detached supervisor's `pi`) runs with `HOME=/var/lib/pi`
(`PI_USER_HOME`), because `sudo -u pi` does not reset `$HOME` and the invoker's
home is unreadable to `pi`. Exporting it before nono starts would make nono
create its legacy protected root `/var/lib/pi/.nono` inside an allowed path and
refuse to initialize; `allow_parent_of_protected` is macOS-only, so the
assignment lives in an inner `sh -c` wrapper on the payload and `HOME` is never
in the preserved-env list. The invoker's own `$HOME` stays host-side for the
clone cache, `share_path_check`, the git identity lookup and the ACL handling.

**Git identity and `safe.directory`** travel as `GIT_CONFIG_*` environment
variables, never a written gitconfig: the workdir's effective `user.name` and
`user.email` are read host-side (so repo-local config wins), forwarded, and a
missing identity is a hard early error — a warning where the persona's
`gitIdentity` is `optional`. `git_safe_dir_env` covers the ownership mismatch
between `pi` and the invoker sharing one live path.

**Environment filtering.** The shared base's `environment.allow_vars`
allow-lists `PATH`, `HOME`, `USER`, `TERM`, `LANG`, `LC_*`, `TZ`, `PI_*`, the
`GIT_CONFIG_*` triple and the CA-trust variables; work adds `GOCACHE`/`GOPATH`.
Secret NAMES are only known at launch, so they are allow-listed dynamically
through `--allow-var`, and nothing is exported for them until the payload runs.
`set_vars` is injected AFTER that filter, which is why the four `HELM_*` paths
and the mediated `nix` sandbox's `HOME` (`/tmp/pi-nix-home`, a third home the
launcher creates when `mediatedNix` is on) appear in no `allow_vars` list.

**CA trust.** No default store is reachable inside the sandbox, so the launcher
resolves a host bundle (`$PI_STACK_CA_BUNDLE`, then `$NIX_SSL_CERT_FILE`/
`$SSL_CERT_FILE`, then the system paths), grants its PARENT directory read-only,
and exports the three CA variables to the payload.

**Detached mode** splits the lifecycle so the approval helper runs as the invoker
(its tmux fallback needs a real terminal) while the session runs as `pi`: a
pi-owned `supervisor.sh` takes the webhook URL, composes the profile, runs `nono
run --detached` and polls `nono ps`; an invoker-owned `wrapper.sh` starts the
helper, waits for its info file, runs the supervisor under `sudo -u pi`, then
kills the helper and removes its scratch directory (which holds the bearer
token); the launcher starts the wrapper under `setsid` and prints both log
locations.

## Approval helper (`approval-helper/`)

Stdlib-only Go (`vendorHash = null`), run OUTSIDE the sandbox on loopback, and
an implementation of nono's unsigned webhook v1 approval protocol. The bearer
token lives in the URL path, so a request to any other path gets a bare 404 with
NO log line — logging even an access line could leak the token. Startup prints
one `{port, token, url}` JSON line (optionally to a `0600` info file), which is
how the launcher learns the webhook URL. `decide()` applies a per-host session
cache, then a short per-`host:port` deny cache, then in-flight prompt dedupe,
then the prompter; a UI error or timeout always maps to `denied`, never a grant.
`--ui auto` uses `osascript` on Darwin, `kdialog` only with a display and no SSH
session, then `tmux` only when `$TMUX` is already set, and otherwise refuses to
start with an actionable error instead of silently denying every approval.
`--parent-pid` is a liveness poll, which is why a detached launch points it at
the invoker-owned `wrapper.sh` rather than a `pi`-owned process. Its own prompt
timeout (55s) sits below the profile's webhook `timeout_secs` (60s), so it
always fires first and is logged with a reason.

## Sessions, state and live sharing

- **One nono state dir** for every session (`nono_state_dir`; Linux
  `/var/lib/pi/nono-xdg-state`, macOS `/Users/Shared/pi-nono-state`, overridable
  via `PI_STACK_NONO_STATE_ROOT`), so one `nono ps` lists everything. The
  launcher wipes it before a launch only when no other session is live;
  `stop.sh` wipes it after a successful stop only when nothing else is left; both
  preserve `nono/audit`.
- **`attach`/`shell`/`stop` take an optional `<name>`**: with none, exactly one
  live MAIN session must exist (`<name>-shell` entries excluded), otherwise a
  hard error lists the candidates. `shell.sh --dry-run` always requires the name,
  because auto-select would need a live `nono ps`. `stop.sh` also folds in
  leftover `$SESSIONS_ROOT/<name>` bookkeeping with no live session, which is
  the recovery path after a crashed launch, and it refuses to run while a
  `<name>-shell` session is live.
- **`shell.sh`** opens its own nono session (`<name>-shell`) from a COPY of the
  run's `profile.json` with only the webhook URL rewritten — `nono attach` fails
  outright on a foreground run, so entering a session means a second one. It
  follows the run's `profile-flag` back through `persona_require_launchable`
  (so a DM shell gets the DM agent dir and DM settings), starts its own helper,
  and never carries voice.
- **Live sharing** (`share_grant`/`share_release`/`share_path_check`): the
  workdir and every `--add`/`--clone` extra are shared live and read-write at
  their real host path — POSIX ACLs on Linux, NFSv4-style ACLs on macOS — plus a
  bare traverse grant on the parents `pi` cannot already traverse and the invoker
  owns. Every path is checked up front (no `/`, no `$HOME`, must be
  invoker-owned) so a late refusal never leaves partial grants, and a failure
  partway through a batch releases what that same call granted. Release
  normalizes anything `pi` left behind back to the invoker (interactive `sudo`,
  or `--noninteractive` from the detached wrapper) and removes the entries,
  except on a parent another live session still needs — from the launcher's
  `EXIT` trap, the detached wrapper, or `stop.sh`.

## Credentials

No secret lives in the repo or in the Nix store. Two mechanisms, usable
together:

- **Environment-based secrets (preferred).** A persona's `launch.json` retrieval
  entries, or `PI_SANDBOX__SECRET__<NAME>` host variables. Retrievals run on the
  host and their values reach the session as environment variables only, then
  are threaded through `sudo --preserve-env=<comma-separated names>` — that
  argv carries names, never values, so a `ps` of the launcher recovers nothing.
- **`--secret NAME=VALUE`** (repeatable) for an ad-hoc key. It becomes a real
  environment variable on the launcher process and is never appended to any
  child's argv, but the VALUE is in the launcher's own argv and in shell
  history, so prefer the environment routes. The name is validated against
  `^[A-Za-z_][A-Za-z0-9_]*$` at argument-parse time, before any grant or
  per-run state exists.
- Both spellings land under the BARE name inside the session: the
  `PI_SANDBOX__SECRET__` prefix is stripped, a `--secret` wins per name, and a
  duplicate name is exported and allow-listed once. Each name is allow-listed
  into that launch's generated profile so nono's filter keeps it; `--dry-run`
  prints names only.
- **OAuth** is Pi's own `/login` inside a session; `auth.json` is written into
  that persona's persistent `PI_CODING_AGENT_DIR`, which is never deleted. A
  persona whose `runtime.json` says `auth: shared` gets `agent-<persona>/
  auth.json` as a symlink to the one shared store
  `/var/lib/pi/.pi/auth.json`, created pi-owned, mode `0600`, holding `{}` if
  absent. An `auth.json` that already exists in any form — notably a real file
  from an earlier login — is left untouched: nothing is merged, rewritten,
  deleted or logged. A `local` persona keeps its own file and its agent dir is
  not touched at all.

## Extensions, skills and patches

`extra-extensions.nix` builds `pi-extra-extensions` from
`extensions/package.json` + `package-lock.json` (npm, resolved through
`buildNpmPackage`'s fixed-output cache) and `extensions/git-extensions.nix`
(`fetchFromGitHub`); `extra-skills.nix` builds the pinned skills bundle. Both are
built once and laid into every persona's agent dir — the persona difference is
configuration-layer only, so do not build reduced bundles. A launch verifies the
bundle's shape before seeding (`node_modules/` present, at least one
`<skill>/SKILL.md`) and refuses rather than falling back to a source tree. The
add-an-extension workflow is [extensions/README.md](extensions/README.md).

Four post-processing steps happen at BUILD time and are easy to miss:

- **Native binaries** — opt-in `autoPatchelf` per extension, Linux only.
- **Runtime libraries** — a patched extension may import a plain npm package
  (picrophone's acknowledgments parse YAML). Such a dependency is named in
  `runtimeLibraryDeps`: it stays in the shared `node_modules` but is filtered
  out of the flat `$out/<dir>/` copies AND out of `packagesListFragment`, so Pi
  neither discovers nor loads it as an extension.
- **Source patches** — an npm-published extension ships untranspiled TypeScript,
  so a behavioural fix patches the RESOLVED package in `npmExtensions`'
  `installPhase`, after `node_modules` is copied: entirely post-cache, so
  neither `npmDepsHash` nor the lockfile moves when a patch changes. Each patch
  is paired with a `grep -Fq` assertion against the patched text, so a version
  bump that rewrites the file fails the build loudly instead of dropping the
  patch.
- **Platform gating** — `linuxOmittedExtensions` (picrophone has no Linux
  implementation, so `/voice` is never discovered there) and `trimImmuneDirs` (a
  code-signed app bundle must not lose files, which would invalidate its
  signature and the macOS TCC grants tied to it) are name-keyed and exported so a
  check can pin them without building the other platform's bundle.

**Patch discovery is filesystem-driven in both dimensions.**
`extensions/patches/default.nix` discovers the extension directories by name and
each directory's `NN-<words>.sh` fragments by name, and the exactly-two-digit
prefix is what makes lexicographic order the execution order. Nothing in
`extra-extensions.nix` names a directory, a fragment or a module. Each patch
directory is itself a module (`{ lib }: { install ? []; passthru ? {}; }`), and
each `<words>.mjs` payload file derives its own two names from its file name:
the `$<EXTENSION>_<WORDS>` shell variable its fragment copies from, and the
`<extension><Words>` passthru export the checks read. The assembly assigns the
module variables, then the fragments, then the module's own `install` lines. A
malformed module, a fragment outside `NN-<words>.sh`, an unexpected regular file
in a patch directory, or a duplicate passthru export is an evaluation error —
never a silent skip or override. **The one exception is a `*.yaml`/`*.yml` data
file in a patch directory**: it is accepted and ignored, deriving neither a shell
variable nor a passthru export, which is how picrophone's
`acknowledgments.yaml` ships beside its module.

Current patches: `@gotgenes/pi-subagents-worktrees` and `picrophone`.
The subagents one force-adds `.agent/validated.json` right after `stageAll()`
(tolerating its absence), because `git add -A` respects the repo's `.agent/`
ignore and `agent-stage` reads that artifact back FROM the branch. The
picrophone payloads are committed `.mjs` files under
`extensions/patches/picrophone/` rather than strings in a `.nix` file, because a
flake source tree carries exactly the tracked files and their text is what the
checks run; `mac.ts` itself only gets one-line `substituteInPlace` edits,
asserted the same way. `picrophone`'s lockfile also carries a `{ version,
optional: true }` placeholder for `picrophone-win32`, which npm never published
and whose absence `npm ci` refuses; `update-pi-extensions.sh` re-adds it after
every regeneration (see [extensions/README.md](extensions/README.md)).

### Voice input (`picrophone`, macOS only)

[picrophone](https://github.com/zenyui/picrophone) is a trial: macOS 13+, no
Linux implementation, opt-in per launch with `--voice`, refused on any other OS
and together with `--detached`, and never carried by `shell.sh`. Usage, config
and the failure messages are in [README.md](README.md); what follows is the
trust boundary.

**The trust boundary is `pi` plus the invoking user.** The app must run outside
the sandbox: a sandboxed process has no GUI session, no LaunchServices and no
macOS audio (a sandboxed `tts` is silent as `pi` while audible as the invoker).
So `voice-launch-helper` — a sibling of `approval-helper`, stdlib-only Go, run as
the invoker — launches the pinned `Picrophone.app` with the fixed
`/usr/bin/open` and an argv it builds itself, and plays replies through that
bundle's own `tts` binary with the text on the child's STDIN, keeping the
connection open until the audio has finished. The helper binds a socket in a
fresh `0700` directory, keeps it `0600`, adds exactly two ACL entries for `pi`
(`search` on the directory, `write` on the socket) with absolute `/bin/chmod`
and re-reads them with `/bin/ls -lde` before announcing anything, then writes
`{socket, token}` to a `0600` `O_EXCL` info file and never prints the token. The
launcher exports `PI_VOICE_LAUNCH_SOCKET`/`PI_VOICE_LAUNCH_TOKEN` (environment
only — the `PI_*` allow_vars pattern carries them) and passes `--unix-socket
<path>` to `gen-profile.sh`, which is why the helper starts BEFORE the profile is
composed. One newline-terminated JSON request per connection, token compared in
constant time, carrying exactly one of `argv` (picrophone's own bounded `stt`
option list, with the socket required to be a direct child of `/tmp/picrophone`,
`pi`-owned and not a symlink) or `tts` (`{text, engine, voice, rate}`, bounded,
the text never in argv, environment, a file or a log). A launch is refused
unless the app path is a store path named `Picrophone.app` and not
group/other-writable. The token authenticates a request, not a process:
anything else running as `pi` reads the same environment and could speak for the
session — which is the same trust picrophone's own unauthenticated callback
socket rests on.

**The one socket grant.** `pi` binds `tmpdir()/picrophone/stt-<pid>-<time>.sock`,
and Seatbelt treats a pathname `bind(2)` as a NETWORK operation, so `/tmp` being
read-write grants nothing there. The shared base therefore carries exactly one
macOS-gated entry — `filesystem.unix_socket_dir_bind` on `/tmp/picrophone` — and
the form matters: `_dir_bind` rather than `unix_socket` (the filename is
generated at runtime) or `_subtree_bind` (sockets live directly in the
directory, and the recursive variant would grant whatever an attacker created
below it), `when: macos`, and in the shared base only, because both personas
share one bundle and re-declaring a key would replace the base's entry. It adds
no path reach beyond the `/tmp` write both profiles already have.

**Directory preparation.** Because `/tmp` is world-writable, the launcher creates
`/tmp/picrophone` pi-owned mode `0700` before nono starts for every persona, and
reports rather than repairs a foreign-owned one — `pi` then simply cannot bind,
which fails closed, and removing it is a human decision. `0700` also excludes the
one client that must connect, so a `--voice` launch adds exactly two ACL entries
for the invoker — `search` on the directory and
`write,file_inherit,only_inherit` for the sockets created in it, through `sudo -u
pi /bin/chmod` — idempotently (every stale entry for that user is deleted, in
descending index order, and the two re-added), refusing to touch a directory
carrying a wider grant for any other principal. Those entries PERSIST: no
shutdown path knows `PICROPHONE_SOCKET_DIR`, so another session's teardown can
never break a concurrent voice session.

**Still UNVERIFIED on hardware**: whether the sandbox can reach the helper's
socket, and whether the bind grant is the operative fix for the original `listen
EPERM` (`nono why --unix-socket <path> --socket-op bind` reports macOS socket
binds as unrestricted under nono 0.82.0, so the entry may be intent-encoding
plus implied filesystem access). Do not add TCC, LaunchServices or socket grants
on speculation; README.md's "Voice input" section has the manual checklist.

## Permission model (Pi-level guardrail)

`@gotgenes/pi-permission-system` (`personas/work/agent/extensions/
pi-permission-system/config.json`, and the DM tree's own copy) provides
pattern-based allow/ask/deny rules for `edit`/`write`/`read`/`bash`. Rules are
last-match-wins within a surface, which is why every exception sits AFTER the
broad rule it overrides: the exactly-spelled `"git status": "allow"` follows
`"git *": "deny"` and exists because a planning session must check the tree is
clean before `agent-stage` (which refuses a dirty tree with a generic error);
`git status --short` still falls through to the deny. Rules reach the sandbox
only through launch-time seeding, so a change takes effect at the NEXT launch.
The DM copy prunes the work copy's Nix/Helm bash allows, the `nixos-managing`
skill allow and that `git status` exception (it dispatches nothing), and its
`path_write` entries point at `/var/lib/pi/.pi/agent-dm/...` so a DM session can
never be granted writes into the work agent tree. Keep any other rule change in
sync unless the difference is itself persona-specific.

## Checks and `agent-validate`

`agent-validate` preflights every affected flake for
`checks.<system>.agent-validate` and builds exactly that aggregate (`nix build
<local-flake-dir>#checks.<system>.agent-validate`); without the attribute it
refuses to validate any path at or below this flake's root (exit 24) before
running a single check. That ATTRIBUTE name is fixed by the contract.

`flake.nix`'s `aggregateCheck` derivation is deliberately named
`aggregate-check`, never `agent-validate`, so it is not confused with the
`agent-validate` SCRIPT package from the `nix/scripts` flake (also wired into
`devShells.default` here). It is an empty-output marker whose `buildInputs` are
every derivation in `packages.<system>`, every private `stackApps` derivation
(the public `apps.<system>` entries are derived from those, because `nix flake
check` rejects an app carrying anything but `type`/`program`), and every
discovered check — so a failure anywhere in the flake fails the aggregate.

- **Module contract**: each `checks/nix/*.nix` file is a function of exactly
  `{ pkgs, pkgsUnstable, self, system }` returning check name -> derivation, one
  subject per file, each file under 500 lines. That argument set is the module's
  whole dependency surface; anything else it needs it takes as an argument or
  references by its own relative path.
- **Discovery**: `flake.nix` reads the directory with `builtins.readDir`, keeps
  the regular `.nix` files and sorts them, so merge order never depends on the
  filesystem. Adding a check means adding a file and nothing else.
- **Duplicate names are fatal**, so a copied module cannot shadow a real check;
  keep names globally unique. `aggregate-check` depends only on packages, apps and
  the modules, no module reaches into the flake's lexical scope, and no check may
  depend on `aggregate-check` — so fixtures stay in `checks/nix/` modules and
  never in `packages`/`apps`.
- A check that asserts something about a SCRIPT's text assembles it at eval time
  (`self.inputs.scripts.lib.assembleScript` with `customLibraryDir =
  ../../scripts/libs`, so `#include` directives resolve), which also keeps the
  check's own `PATH` in charge of any shim it needs.
- JavaScript test programs live in `checks/javascript/` and are `cp`ed into the
  build by the check; only the payload they test stays a committed `.mjs` under
  `extensions/patches/<extension>/`, exported through the bundle's passthru.
- `checks/fixtures/` holds fixture TREES a check imports at EVAL time, which no
  derivation can create for it; `tests/` keeps the two harnesses that predate
  this layout.

Each module's own assertions are the authority on what its check pins; any
fixture stays individually buildable for debugging.

## Making changes

- **Adding a persona**: create `personas/<name>/` with `profile.base.json` and
  `agent/`, and optionally `runtime.json` and `launch.json`. That is the whole
  change — discovery picks it up, `--profile <name>` launches it through the
  same mechanism as `work` and `dm`, and it gets the standard
  `/var/lib/pi/.pi/agent-<name>` dir. Pin the result in
  `checks/nix/persona-discovery.nix` and, if it ships a `launch.json`, in the
  launch checks.
- **Changing what EVERY persona gets**: edit
  `personas/shared/common.base.json`, knowing a grant there widens both
  personas at once; `profile-inheritance` pins its neutrality. Resolve BOTH
  personas the way a launch does before believing a result — `nono profile show`
  on a bare repo file cannot see the base.
- **Changing one persona's reach**: edit that persona's `profile.base.json`
  (static content) or `scripts/gen-profile.sh` (per-launch composition). For DM,
  extend `dm-profile`'s reductions rather than relaxing them.
- **Adding a permanent egress domain**: the persona file whose `allow_domain`
  should grow, or the shared base only when both personas legitimately need it
  (model/search providers, chart-repository hosts and LAN hosts belong there).
  For a one-off, let the approval helper prompt — those grants are
  session-scoped.
- **Adding a helm chart repository**: commit the `Chart.lock` and the next launch
  seeds its `repositories.yaml` entry (`helm_seed_repositories`, derived from
  every `http(s)://` URL named by any `Chart.lock` under
  `$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts`; `oci://` and `file://`
  need no entry, and an existing file is never rewritten). DO add its hosts to
  the shared base's `allow_domain`, or every dependency build prompts and fails
  closed.
- **Changing agent config**: the source under `personas/<persona>/agent/`, or
  `personas/shared/agent/` for a file every persona shares — never a deployed
  copy, never a secret.
- **Changing models or providers**: `personas/work/agent/settings.json`
  (default, `enabledModels`), `personas/shared/agent/models.json` (the one
  catalogue both personas receive; a persona-specific one is a `models.json` in
  its own tree), the DM settings file, and the Codex→Ollama-Cloud fallback in
  `personas/work/agent/extensions/codex-failover-router/index.ts`. A dispatch
  that needs a different model gets it through `agent-plan-create --model <id>`:
  `IMPLEMENT` and its slot copies are `locked: true`, so a dispatch-time model
  override is ignored.
- **Updating pinned extensions**: `nix run .#update-pi-extensions` REWRITES
  `extensions/package-lock.json`/`git-extensions.nix` in the stack it is run
  from (it is outside the launch path and does not follow a renamed stack
  directory); see [extensions/README.md](extensions/README.md).
- **Patching an extension**: add an `NN-<words>.sh` fragment (one
  `substituteInPlace` + `grep -Fq` pair per concern) under
  `extensions/patches/<extension>/`, and a `<words>.mjs` file for any multi-line
  payload. A NEW extension to patch also needs the directory's `default.nix`. No
  list is edited and no lockfile or `npmDepsHash` regeneration is involved.
- **Updating pinned skills**: edit `extra-skills.nix` (sources and `enable`);
  see README.md's "Agent skills".
- **The `IMPLEMENT` template and worktrees**:
  `personas/work/agent/agents/IMPLEMENT.md` is the base template, and
  `personas/work/agent/subagents-worktrees.json` opts it and its
  `IMPLEMENT-1`..`IMPLEMENT-10` slot copies into isolated worktrees; that slot
  count must stay in sync with `MAX_SLOTS` in `nix/scripts`'
  `agent-plan-create`. See `personas/work/agent/AGENTS.md` ("Worktrees").

## Composing long tool arguments (`agent-plan-create` and
`agent-command-suggest`)

`agent-plan-create` takes long, multi-paragraph prose (`--context`, `--steps`,
`--out-of-scope`, and optionally `--research`, `--notes`, `--style-guide`).
Passing that inline is where dispatch most often breaks: a single unguarded
`(`/`)` or apostrophe inside plan prose ends the shell word early and bash fails
with `unexpected EOF while looking for matching ...` before the script runs at
all, and embedded newlines are fragile even when the quoting survives. The same
failure class hits every long single-argument tool call, notably
`agent-command-suggest --body`, whose value is a whole script and routinely
contains quotes, backslashes and backticks.

The pattern that works is heredoc-to-variable, one heredoc block per argument,
then each variable double-quoted at use:

```bash
read -r -d '' CTX <<'EOF'
Document a discovered shell-ergonomics pattern for dispatch workflows.
When agents invoke agent-plan-create with long --context/--steps prose,
inline quoting breaks easily; newlines are fragile too.
EOF

agent-plan-create \
  --paths nix/agentic-ai-stack/IMPLEMENTERS.md \
  --context "$CTX" \
  --steps "$STEPS" \
  --out-of-scope "$OUT"
```

What each piece is doing:

- **`<<'EOF'` (quoted delimiter)** makes the heredoc body fully literal: no
  `$VAR` expansion, no command substitution, no backslash processing. Plan prose
  routinely contains `$`, backticks and `$(...)`; an unquoted `<<EOF` would try
  to expand those before `read` ever sees them.
- **`read -r -d '' VAR`** slurps the ENTIRE heredoc into the variable: `-d ''`
  sets the delimiter to the empty string, i.e. read to EOF, so newlines are kept
  verbatim. `-r` stops `read` interpreting backslashes.
- **`"$VAR"` at use** keeps the embedded newlines as ONE argument. An unquoted
  `$VAR` would word-split on the newlines and glob the result.
- **`read -r -d '' VAR` exits 1 by design** once it hits EOF, so this idiom
  needs `|| true` at the end of the call under `set -e`.

Per-argument heredoc blocks (rather than one giant block split apart) keep each
plan section readable and independently copy-pasteable. Short, single-paragraph
values (`--out-of-scope 'No code changes.'`) are fine inline; the heredoc
discipline is for the multi-paragraph ones. The script itself is unchanged by
all of this — this is purely how to invoke it from bash without the shell eating
the plan.

## Where the details live

| Subject | Authority |
| --- | --- |
| usage, flags, failure messages | [README.md](README.md) |
| persona, profile, launch schemas | [personas/README.md](personas/README.md) |
| adding or patching extensions | [extensions/README.md](extensions/README.md) |
| per-persona config files | `personas/<persona>/agent/README.md` |
| plan/dispatch/validate workflow | `personas/work/agent/AGENTS.md` |
| host message inbox, voice usage | [README.md](README.md) |
| profile semantics nono enforces | `nono profile guide`, `nono profile show` |
