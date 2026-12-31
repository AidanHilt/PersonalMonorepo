# nix/agentic-ai-stack — Implementers

A Nix-built sandbox for running the Pi coding agent against real
projects, isolated by [nono](https://github.com/nolabs-ai/nono)
(Landlock on Linux, Seatbelt on macOS) and a dedicated, untrusted `pi`
user — not a container boundary. See the [root IMPLEMENTERS.md](../../IMPLEMENTERS.md)
for the repo-wide convention, and [README.md](README.md) for the
practical "how do I run it" usage guide — this file is architecture/
design, not a usage guide.

## Goal

- A hard, OS-level isolation boundary around the agent (filesystem and
  network), not just app-level permission prompts.
- Reproducible, declarative deployment via Nix — no manual host setup, no
  config drift.
- Multi-provider frontier model access, no local model serving.
- No secrets ever committed to the repo or baked into the Nix store.

Supported on both macOS and Linux (NixOS).

## Threat model

**In scope:** a prompt-injection or misbehaving-agent scenario where `pi`
is induced to run destructive commands, exfiltrate data, or reach
systems/hosts it shouldn't; accidental credential leakage (into git, into
the Nix store, into logs).

**Explicitly out of scope / accepted risk:** a fully malicious, targeted
attack against the host OS itself (not a hard security boundary against a
determined attacker with local code execution already on the host).
Availability/performance guarantees. A low-bandwidth DNS exfiltration
channel and fixed-output-derivation Nix fetches that bypass the sandbox's
network-approval path entirely (see "Improvements (not built)" below).

**Key architectural principle:** `pi`'s own permission system (ask/allow/
deny prompts, `personas/work/agent/extensions/pi-permission-system/config.json`)
is a *habit-forming guardrail*, not the security boundary. The actual
boundary is two independent layers:

1. **nono** enforces filesystem and network limits at the OS level
   (Landlock on Linux, Seatbelt on macOS) before `pi` even starts, driven
   by a flake-owned JSON profile (`personas/shared/common.base.json` plus the
   persona's own `personas/<persona>/profile.base.json`) that is the
   **ceiling** on what the sandboxed process can ever do. nono's own
   capability-expansion path (seccomp-notify, Linux-only) is disabled and
   never used: Seatbelt profiles can't be updated live, so relying on a
   mechanism that only works on Linux would create a platform asymmetry.
   Escalating beyond a running session's grants means relaunching with an
   added `--add <path>` and `pi --resume` — uniform across platforms.
2. **The untrusted `pi` user** is a dedicated, non-`trusted-users` system
   account (`nix/mono-flake` provisions it, with home/state under
   `/var/lib/pi`) that `pi` always runs as, via a narrow NOPASSWD+SETENV
   sudo rule. This is what prevents trusted-user-style abuse of the Nix
   daemon access the sandbox grants (see "Nix daemon access" below), and
   is the reason `pi-permission-system`'s own prompts can stay a
   guardrail rather than a boundary.

`pi`'s own tool-call permission floor (`pi-permission-system`) constrains
only `pi`'s own calls within the nono ceiling; subprocesses it spawns get
the full nono ceiling, so a deterministic tool spawned as a subprocess may
end up wider than the `pi` tool itself.

## Personas: the hierarchy and the shared base

Each persona has its own flake-owned static profile, agent config tree,
agent dir and runtime settings, plus ONE shared base all of them extend. Each
persona is one directory under `personas/`; the shared base and the shared
web-search config live in the reserved `personas/shared/`. They share
the runtime as well (one `pi`/`nono` build, one
`pi-extra-extensions`/`pi-extra-skills` bundle, one optional shared
`auth.json` store) — the difference is entirely configuration-layer. Two
personas ship today (`work`, the coding persona, and `dm`, the Pathfinder 2e
planning assistant), and the launcher treats them exactly like any persona
added tomorrow: see "Persona discovery" below.

- `personas/shared/common.base.json` — the shared base: everything the two
  personas have in common. Groups (`node_runtime`,
  `user_caches_{macos,linux}` and `linux_sysfs_read` platform-gated,
  `unlink_protection`); `security` (`signal_mode = isolated`,
  `capability_elevation = false`); `workdir` read-write; `filesystem`
  (`/tmp` read-write, no `deny` list, and the macOS-gated
  `filesystem.unix_socket_dir_bind` on `/tmp/picrophone` — picrophone's
  voice socket, see "Voice input (`picrophone`, macOS only)" below); the
  shared `network.allow_domain` hosts (model/search providers, the helm
  chart repositories, the LAN hosts); `rollback` exclusions; the shared
  `environment.allow_vars` list and the persona-independent `HELM_*`
  `set_vars`; and the six deny-only system command policies. Extends
  nono's built-in `default`. It is persona-NEUTRAL by contract: a grant
  added here widens BOTH personas, so persona-specific reach never
  belongs in it (`profile-inheritance` pins that it carries no
  `filesystem.unix_socket`, no `open_port`, no mediated `nix`, no
  approval webhook, no `@git` scratch `HOME`, and none of the
  persona-only egress hosts). Linux is allow-list only: `filesystem.deny`
  is never used, since Landlock refuses to start with deny-inside-allow
  — macOS (Seatbelt) doesn't have this restriction but the profile stays
  allow-list-shaped on both for consistency. There is deliberately NO
  `allow_launch_services` (see "Voice input (`picrophone`, macOS only)"
  below).
- `personas/work/profile.base.json` — the work (coding) persona:
  `extends: ["pi-sandbox-common"]` plus only its own reach —
  `groups.include: git_config`, the Nix daemon socket
  (`/nix/var/nix/daemon-socket/socket`) in `filesystem.unix_socket`, the
  mediated `nix` command policy, `network.open_port: [6443]`, its own
  `network.allow_domain` entries (GitHub, the Go proxy, the Nix cache),
  `open_urls` (`auth.openai.com`, `github.com`, plus `allow_localhost`),
  the `GOCACHE`/`GOPATH`/`PI_SANDBOX__SECRET__*` `allow_vars` additions,
  and `network.approval_backends`/`approval_defaults` pointing at a
  `webhook` backend whose URL is the literal placeholder token
  `__APPROVAL_WEBHOOK_URL__` (filled in at launch time by
  `scripts/gen-profile.sh` once the approval helper is running).
- `personas/dm/profile.base.json` — the DM (Pathfinder 2e planning assistant)
  persona: `extends: ["pi-sandbox-common"]` plus the PF2 reference sites
  (`aonprd.com`, `2e.aonprd.com`, `paizo.com`), its narrower `open_urls`
  (just `https://auth.openai.com`, plus `allow_localhost`), and the same
  approval webhook placeholder. Its reductions are what the file does
  NOT add, and they are the point (pinned by the `dm-profile` check, see
  "Checks" below); the one thing it does add beyond its own egress is a
  repeat of the shared base's deny-only command block, explained below:
  - **no `filesystem.unix_socket` at all** (no Nix daemon socket) and
    **no mediated `nix` command policy** — there is nothing for one to
    talk to, and that persona has no business evaluating flakes. The one
    socket grant it does carry comes from the shared base: the macOS-only
    `filesystem.unix_socket_dir_bind` on `/tmp/picrophone`, because both
    personas share one extension bundle and so both need picrophone's
    voice socket to be bindable; it is direct-children-only and adds no
    reach beyond `/tmp`, which both profiles already grant read-write;
  - `command_policies.commands` resolves to exactly the six deny-only
    system commands (`update`, `nixos-rebuild`, `darwin-rebuild`,
    `home-manager`, `nix-env`, `nix-channel`), all
    `{"from": {"session": "deny"}}`, declared in the file itself as a
    verbatim repeat of the shared base's block. Those entries are what
    nono calls LEGACY BLOCKED commands: they deny direct exec of those
    binaries and activate command mediation for the resolved profile
    while adding no per-command sandbox of their own. The repeat is not
    policy — a deny declared here resolves identically to the same deny
    inherited (`dm-profile` pins it against the base's block) — it is a
    LICENCE: nono validates a profile DOCUMENT before it resolves
    `extends`, so `command_policies.executable_dirs` (the launcher's
    `--exec-dir` entry for multi-call tools) is only accepted in a file
    that declares a commands object of its own. That rule is
    load-bearing here; a persona file that declares none gets the same
    effect from `gen-profile.sh --common-profile`, which repeats the
    shared base's block into the generated document; see "Exec gate
    under command mediation" below;
  - `groups.include` adds nothing, so `git_config` is absent (a campaign
    folder is not a git repository) while the base's groups stay;
  - `network.allow_domain` adds only the PF2 sites, with **no
    `open_port`** (no Kubernetes API grant);
  - `open_urls.allow_origins` is just `https://auth.openai.com`;
  - `environment` is absent, so the base's allow-list comes through
    unchanged. That list keeps `PI_*` (which is what lets
    `start-agent.sh`'s exported `PI_CODING_AGENT_DIR` reach the payload —
    without it the DM session would silently fall back to the work agent
    dir), and it carries no `GOCACHE`/`GOPATH` (no Go toolchain in either
    persona's base; the work file adds them) and no
    `PI_SANDBOX__SECRET__*` leftover (that one is work-only, and secret
    names are allow-listed dynamically anyway — see "Environment
    variable filtering").

### How nono resolves the shared base

`extends` resolves by NAME only — a built-in profile, a package profile,
`<name>.json` in the user profile directory, or, for a profile given by
file path, a sibling `<name>.json` in that profile's OWN directory. Paths
(relative or absolute) are rejected outright (`invalid base profile
name`), and profile names allow alphanumerics and hyphens only — which is
why the repo file is `common.base.json` while the name both personas
extend is `pi-sandbox-common`.

The file `nono run --profile` actually reads is the GENERATED launch
profile under `$SESSIONS_ROOT/<name>-<timestamp>/`, so `start-agent.sh`
installs `personas/shared/common.base.json` beside it as
`pi-sandbox-common.json` on every launch (foreground via `write_as_pi`,
the `--detached` supervisor by a plain `cp`, since that already runs as
`pi`), and `shell.sh` installs it beside its own `shell-profile.json`
copy when the run has none. Validating a persona profile on its own
therefore means putting `common.base.json` beside it under that name
first; `nono profile show` on the bare repo file fails with "base profile
'pi-sandbox-common' not found".

What the split relies on from nono, and what the checks pin: array fields
(`filesystem.*`, `allow_domain`, `open_port`, `rollback.*`,
`groups.include`, `environment.allow_vars`) append and dedupe (so resolved
order is base-then-child, which is why the checks compare sorted sets);
`command_policies.commands` and `environment.set_vars` merge per entry;
scalars are child-wins; and `open_urls` REPLACES wholesale when the child
provides it — which is why both personas keep their own `open_urls`, and
why the webhook URL placeholder lives in the persona file rather than the
shared base: `gen-profile.sh` substitutes tokens only in the launch-time
copy it writes, and no other file nono reads for a session may carry one.
The one rule no resolved JSON exposes is the `allow_vars` append
(`nono profile show --json` omits `environment` entirely), so
`profile-inheritance` asserts the rule is still documented in
`nono profile guide`.

Inheritance never comes to the rescue of a malformed CHILD document: nono
validates the profile it is handed before it resolves `extends`, so a field
that is only valid beside a non-empty `command_policies.commands` object has
to sit beside one IN THAT FILE, and an inherited `commands` object cannot
satisfy it. That is why `personas/dm/profile.base.json` repeats the shared
base's six deny-only commands instead of receiving them by inheritance
alone, and why `gen-profile.sh` refuses (composition step 7 below) to emit
`command_policies.executable_dirs` into a document that declares no command
policy of its own.

### Persona discovery (`personas/`)

One directory per persona, plus the reserved `personas/shared/` holding the
nono base every persona extends and the web-search config every persona gets
(see [personas/README.md](personas/README.md)):

```
personas/shared/common.base.json      the shared nono base (COMMON_PROFILE)
personas/shared/web-search.json       CONFIG_WEB_SEARCH
personas/shared/agent/                optional shared pi agent config tree
                                      (SHARED_AGENT_DIR), layered into every
                                      persona's agent dir
personas/<name>/profile.base.json     the persona's own nono profile
personas/<name>/agent/                its pi agent config tree
personas/<name>/runtime.json          its launcher runtime settings
```

**The shared agent layer (`personas/shared/agent/`).** Optional, and the
only part of `personas/shared/` that lands in an agent dir: the launcher
layers it into `$AGENT_DIR` BEFORE `personas/<persona>/agent/`, so a file
both trees carry ends up with the persona's bytes. It holds files whose
content is identical for every persona (the `bbd-local` model catalogue
today); a persona that needs a different value for one of them ships that
same relative path in its own tree instead of a second copy here. Absent is
normal and harmless (nothing is copied); present but not a real directory
(a symlink, a regular file) is a hard error from
`persona_require_launchable` (`persona_shared_agent_problem`), because the
layer is copied into a pi-owned directory and must not be a link out of the
checkout, matching the rule for `personas/<persona>/agent/` itself.

Nothing outside `scripts/libs/personas/lib.sh` names any of those: the
launcher resolves `--profile <name>` by listing `personas/` and deriving the
profile file, config tree and settings file from the name, and `agent_dir_for`
derives the agent dir the same way. There is no per-persona `case` block and no
per-persona path constant left in any script (`persona-discovery` pins both).

**What makes a directory a persona.** The name matches
`^[a-z][a-z0-9-]*$`, and it holds `profile.base.json` and `agent/`. That
pattern is the containment rule: it admits no `/`, no `..`, no leading `-` and
no `.` prefix, so a path derived from a validated name cannot leave
`PERSONAS_DIR`. The persona directory, its profile file and its agent
directory must each be a real entry rather than a symlink, so a link pointing
outside the checkout is refused instead of followed. A top-level FILE (the
directory's own `README.md`) and a `.*` scratch directory are not personas;
every other entry that fails those rules — a directory whose name is not a
persona name, or one missing `profile.base.json` or `agent/` — is a HARD
error naming it. `persona_require_launchable` enumerates the whole tree before
it resolves anything, so that error fails EVERY launch, not just one aimed at
the broken directory: a hierarchy that cannot be enumerated fully is never
silently narrowed into a working launch.

**Every valid persona launches.** There is no allow-list and no persona name
is a behaviour switch: `work`, `dm` and a persona added tomorrow go through the
same `persona_require_launchable` gate and the same settings mechanism. The
gate is discovery plus the persona's own `runtime.json` — an unknown name is
refused with the list of what WAS discovered, and an unusable settings file is
refused with a message naming the persona, the file and the offending field,
always before any directory, credential or grant is touched.

**Runtime settings (`personas/<name>/runtime.json`).** The whole per-persona
behaviour surface, and deliberately small: `gitIdentity` (`required` |
`optional`), `go` (boolean), `mediatedNix` (boolean) and `auth` (`shared` |
`local`). Every field is optional and an absent file is the same as an empty
object; both mean the minimal defaults — `gitIdentity: optional`, `go: false`,
`mediatedNix: false`, `auth: shared`. The file only decides what the launcher
PREPARES for the payload (the git-identity lookup's strictness, the Go
cache/module directories and env, the mediated `nix` scratch `HOME`, and
whether `auth.json` is linked to the shared store); it can never grant a nono
permission, because those live in the persona's `profile.base.json` alone.
A symlink, a non-regular file, invalid JSON, a non-object, an unknown field or
a wrong type/value is a hard error, never a silent fallback to the defaults.
`work` sets all four (`required`/`true`/`true`/`local`) and `dm` sets
`optional`/`false`/`false`/`shared`, which is exactly the behaviour those two
personas had when the launcher branched on their names.

**Launch settings (`personas/<name>/launch.json`).** The per-persona defaults
the launcher applies to every launch of that persona: default `start-agent.sh`
flags (argv tokens, with the three placeholders `${HOME}`,
`${PERSONAL_MONOREPO_LOCATION}` and `${PI_SANDBOX__KUBECONFIG_DIR}` the only
expanded ones -- the last one carries gen-kubeconfig's own
`${PI_SANDBOX__KUBECONFIG_DIR:-$HOME/.config/pi-sandbox/kubeconfigs}` fallback,
so a relocated sandbox kubeconfig directory needs one setting, not two), an
optional default workdir, and the persona's secret retrieval definitions — each a validated
environment-variable NAME, a selector for exactly the KeePass retrieval helper
or `cat`, and an explicit argument list; retrievals run on the HOST and their
values reach the session as `PI_SANDBOX__SECRET__<NAME>` environment
variables, never argv. The launcher's `persona-launch` library is the only
consumer, and it applies the file the same way for a direct
`nix run .#start-agent` and for the thin `nix/scripts` wrapper, which is a pure
delegation to this app. Validation lives in the personas library
(`persona_launch_problem`) — the ONE copy of that schema — so the launcher and
`persona-launch-config` cannot drift apart; `secrets` and `workdir` are
validated INDEPENDENTLY, so well-formed secrets can never carry a broken
workdir past the check (and that check drives both directions). The two
executables a file may name are pinned by `flake.nix`'s prelude to store paths
(`cat` from coreutils, the keepass helper from this flake's `scripts` input),
and a keepass helper outside the store is refused. `cat` is run through the
pinned path AS WRITTEN: coreutils ships one multi-call binary plus a `cat`
symlink to it and picks the applet from argv[0], so resolving that symlink
would run the package binary, which is no applet at all and fails every `cat`
retrieval. See
`personas/README.md` for the schema and the caller precedence (explicit caller
secrets win per NAME; a caller `--workdir` overrides a configured default, and a
configured campaign workdir is created only for the default).

**Agent dir mapping.** The persistent agent dir is derived uniformly as
`/var/lib/pi/.pi/agent-<persona>` — `agent-work` for `work`, `agent-dm` for
`dm`, `agent-<name>` for anything new. `agent_dir_for` only ever names the
standard path: it has no legacy alias and this stack carries no migration
code. A host that installed the stack before the hierarchy existed holds its
work state at `agent/`, and reaches it through the ONE symlink
`agent-migrate-persona-state` (`nix/scripts`, a host-side command outside this
stack) creates — `/var/lib/pi/.pi/agent-work -> agent` — exactly as documented
in [README.md](README.md). Nothing in this stack moves, copies or merges state,
and `auth.json` is neither read nor modified by that link.

## `gen-profile.sh` composition

- `scripts/gen-profile.sh` — composes a launch-ready profile from a base
  profile plus per-launch filesystem grants, per-launch environment
  variable NAMES to allow-list (`--allow-var`, see "Environment variable
  filtering" below) and per-launch exec directories for multi-call tools
  (`--exec-dir`, see "Exec gate under command mediation" below) and
  per-launch Unix socket paths to grant connect access to (`--unix-socket`,
  see "Voice input (`picrophone`, macOS only)" below). Never
  calls `nono` itself —
  it only produces the JSON `nono run --profile <out>` is later given.
  `--self-test` exercises its dedupe/substitution logic against fixture
  data with no dependency on `nix`/`nono` (`GEN_PROFILE_CLOSURE_CMD`
  overrides the closure lookup).

`extends` is copied through untouched: this script composes grants onto ONE
profile file and never resolves, merges or renames the inheritance chain, so
the persona file's `pi-sandbox-common` entry reaches `nono run` verbatim (`--self-test`
pins that pass-through). The cost is a layout constraint, not a logic one: the
named base has to sit beside `--out` by the time nono reads the output — see
"How nono resolves the shared base" above for who puts it there. The same
split is why a composed field may have to be judged against the document
ALONE: nono validates a profile document before it resolves `extends`, so
`command_policies.executable_dirs` cannot be licensed by an inherited
`commands` object (see composition step 7 and "Exec gate under command
mediation" below).

**Composition steps:**

1. Substitutes `__APPROVAL_WEBHOOK_URL__` everywhere it appears in the
   base profile with the actual per-launch webhook URL.
2. On Linux, computes the Nix closure (`nix-store -qR`) of
   `/run/current-system/sw` (the host's system profile, so grants track
   `update`; always implicit) plus, for every `--read` path that is
   itself under `/nix/store`, that path's own closure — falling back to
   granting just that path if the closure lookup fails. `--read` paths
   OUTSIDE `/nix/store` are never closure-expanded, just granted as-is.
   Everything is merged, in order, with an **order-preserving dedupe**
   (`awk '!seen[$0]++'`, never `sort -u`, which would destroy closure
   ordering) into `filesystem.read` (read-only, never `filesystem.allow`,
   and never nono's `nix_runtime` group, which spikes confirmed grants
   the whole Nix store).
3. On macOS, skips the closure merge entirely and grants every `--read`
   path exactly as given, rather than guessing at a workable Seatbelt
   closure substitute.
4. Adds read-write grants (`filesystem.allow`) for `--workdir`,
   `--state-dir` (this session's own transient scratch space under
   `$SESSIONS_ROOT/<name>/state/`, NOT `PI_CODING_AGENT_DIR` — the fixed
   agent dir is granted separately via its own `--add`, see "Fixed agent
   dir" below), every `--add`, and every `--clone`.
5. Every `--read` path that is NOT under `/nix/store` is also appended to
   the `fs_read` array of every `command_policies.commands[].from.
   session.sandbox` that already has one (store paths need not be — those
   sandboxes already grant `/nix/store` itself, e.g. `work.base.json`'s
   `nix` command policy). Never creates an `fs_read` array, or a
   `command_policies` block, where one doesn't already exist. This append
   is additive and order-preserving, so the `nix` policy's dynamic
   `@git:toplevel`/`@git:common-dir` tokens (`work.base.json`, see "Nix
   daemon access" below) stay exactly where the base profile put them and
   are never resolved or reordered here — they are nono-expanded tokens,
   not paths on disk.
6. Appends every `--allow-var NAME` to the top-level
   `environment.allow_vars`, after whatever the base profile already
   lists there. These are environment variable NAMES only (never values)
   — the names `start-agent.sh` exports secrets under, handed over so
   nono's own `allow_vars` filter does not strip a bare, dynamically
   named variable (see "Environment variable filtering" below). Skipped
   entirely when no names are given, so a base profile without an
   `environment` block never grows an empty `allow_vars` list.
7. Appends every `--exec-dir` path to the top-level
   `command_policies.executable_dirs` array, keeping any entries the base
   profile already lists (in order) ahead of the new ones and passing the
   merged list through the same order-preserving dedupe as step 2, so
   re-listing an existing entry never duplicates it. Nothing is written
   when no `--exec-dir` is given. When one IS given, the document it is
   written into must declare a non-empty `command_policies.commands`
   object: nono validates that document before it resolves `extends` and
   rejects `executable_dirs` on one with no commands ("invalid
   command_policies: inactive_non_empty"), so an inherited deny-only
   `commands` object cannot license the field by inheritance alone. A
   persona profile that declares commands of its own (work's mediated
   `nix` policy, DM's verbatim repeat of the six deny-only entries) is
   licensed as written; for one that inherits them, `--common-profile
   <the shared base it extends>` makes this step repeat that base's
   `command_policies.commands` into the generated document verbatim, which
   is the same resolution (a deny declared locally resolves identically to
   the same deny inherited) and grants nothing. Without either, the step
   FAILS instead of dropping the entries, so a newly added persona can never
   silently lose its exec dirs. These are
   multi-call tools' libexec directories (`git`'s `libexec/git-core`),
   which nono's tool sandbox denies for exec unless they are listed there
   — see "Exec gate under command mediation" below.
8. Appends every `--unix-socket` path to the top-level
   `filesystem.unix_socket` array (the CONNECT grant) after any entries the
   base profile already lists, through the same order-preserving dedupe, so
   a per-launch socket (the voice launch helper's) can be granted as exactly
   one path instead of a directory range. Nothing is written when no
   `--unix-socket` is given.
9. Validates the result with `jq empty` and writes it atomically (a temp
   file in `--out`'s own directory, then `mv -f` over the final path).

**Exec ceiling (Linux)**: the nono read-grant list *is* the exec ceiling
on Linux — read implies exec, there is no "read-only but not executable"
state. The profile's store grants are the closure of the host's system
profile, recomputed at each launch so grants track `update`, plus this
stack's own tools (`pi`, `agent-validate`/`agent-plan-create` if present).
This is defence in depth, not a hard guarantee: interpreters already
present in the baseline closure can still run agent-written scripts.

**Exec gate under command mediation (`command_policies.executable_dirs`)**:
EVERY launch profile resolves with `command_policies.commands` present — the
shared base carries the six deny-only system commands — so nono's tool
sandbox is always active for this stack. That gate builds the session's
EXECUTE grant from every trusted directory on `PATH` (see nono's [Tool
Sandbox](https://nono.sh/docs/cli/features/tool-sandbox) docs): a binary
living outside `PATH` is denied unless it is reachable through `PATH`,
added to `command_policies.executable_dirs`, or modeled as a
command-policy hop of its own. Read grants do NOT satisfy it:
`nono why --self` reports both paths as read-allowed while exec is still
refused.
Multi-call tools break on this because they re-exec their own helpers by
ABSOLUTE path: `git worktree add` re-runs
`<git-pkg>/libexec/git-core/git` and failed with `fatal: cannot exec
reset: Permission denied`, which blocked every worktree-isolated
`IMPLEMENT` dispatch in this repo (`gawk`'s `libexec/awk` is the same
class of issue but currently blocks nothing). So `start-agent.sh`
resolves `git` at every launch, takes its package root (`dirname` twice of
the resolved `bin/git`) and passes `<pkg>/libexec/git-core` to
`gen-profile.sh --exec-dir`, which merges it into the generated profile's
top-level `command_policies.executable_dirs` (composition step 7 above).
It must be recomputed per launch, because those store paths churn on
`update`, and it is only added when the directory actually exists on the
host, so a missing/relocated `git` degrades to no exec-dir entry rather
than a broken launch. The mechanism generalizes to any other multi-call
tool that needs it; nothing else is granted this way today.

**`executable_dirs` needs a `commands` object in the SAME file.** nono
validates each profile document before it resolves `extends`, and a document
whose `command_policies` carries any field other than a non-empty `commands`
is rejected outright: `nono: Profile parse error: invalid command_policies:
inactive_non_empty: command_policies has no policy-controlled commands but
contains other command-policy fields`. The resolved profile's inherited
commands do not count — the check is on the document as written. The work
persona's file carries the mediated `nix` policy, so it satisfies the rule on
its own, and the DM persona's file repeats the shared base's six deny-only
commands verbatim for the same reason (a deny declared locally resolves
identically to the same deny inherited). A persona file that declares no
commands of its own — the normal shape for a new, minimal persona — is handled
by `gen-profile.sh --common-profile`, which repeats the shared base's
`command_policies.commands` into the generated document before composing
the exec dirs (step 7 above). So every persona's launch profile —
and the shell profile `shell.sh` derives from `profile.json` by rewriting only
the webhook URL — carries the launcher's `--exec-dir` entry and passes
`nono profile validate`, without any persona having to hand-copy a policy it
only inherits.

**Nix daemon access** (work profile only — the DM profile has no daemon
socket and no mediated `nix` command at all): the daemon socket plus read
access on the store
paths actually needed. `nix` is mediated via `command_policies`'
`invocation_policy`: allows `build`, `eval`, `develop`, `flake check`,
`flake show`, and `--version`; denies `profile`, `copy`, `--option`,
`--extra-substituters`, `--accept-flake-config`, and denies system-
rebuild commands entirely (`update`, `nixos-rebuild`, `darwin-rebuild`,
`home-manager`, `nix profile`, `nix-env`). The untrusted `pi` user is
what prevents trusted-user-style abuse of these allowances. `--version`
is in that allow list because `agent-validate` records `nix --version` in
the artifact it writes (`.agent/validated.json`); it reports a version
string and reads nothing, so it sits at the same trust level as the
other read-only subcommands (and its allow rule is the exact prefix
`["--version"]`, not a general escape hatch).

**The mediated `nix` sandbox starts from a minimal baseline, not from
this session.** A nono COMMAND sandbox inherits none of the session's
CWD access, broad profile groups, or filesystem grants — only what its
own policy block lists. With the payload `HOME` at `/var/lib/pi` and
implementation worktrees under `/tmp`, a `nix` process in that minimal
sandbox could neither stat `$HOME` nor `getcwd()`. Three pieces fix
that without widening the trust boundary:

- **A dedicated scratch `HOME`.**
  `command_policies.commands.nix.from.session.sandbox.environment.
  set_vars.HOME` is `/tmp/pi-nix-home`
  (`scripts/lib-common.sh`'s `NIX_COMMAND_HOME`) — a THIRD home,
  distinct from `PI_USER_HOME` (the payload's real home, see "Sandbox
  `HOME` and the Go toolchain env" below) and from the invoking user's
  inherited `HOME` (which nono itself keeps). `set_vars` values are
  static and injected after `allow_vars` filtering, so this is the value
  the real mediated `nix` process sees. The scratch dir is `sudo -u pi
  mkdir -p`'d by `start-agent.sh` alongside its other pi-owned
  directories (and again by `shell.sh`, so a shell session survives a
  `/tmp` sweep between the main launch and the shell), and is the one
  exact `fs_write` grant the policy carries for it. Deliberately NOT
  exported to `pi`, to `shell.sh`'s bash, or to the `--detached`
  supervisor: only the mediated `nix` process's `HOME` is redirected, so
  the flake evaluator never gets read access to pi's real home (auth
  state, agent config) and the rest of the payload keeps the home it
  needs.
- **Dynamic worktree grants.** `fs_read` and `fs_write` include
  `@git:toplevel` (the current checkout root — the linked implementation
  worktree when applicable), which is what makes `getcwd()` and flake
  archiving work inside a worktree; `fs_read` additionally includes
  `@git:common-dir`, so the main repository's Git metadata is readable
  when `nix` archives a linked worktree. These must stay LITERAL strings
  in the JSON — nono expands them at mediated-command launch, the same
  way it already expands `$WORKDIR`. `/tmp` wholesale and any part of
  `/var/lib/pi` are deliberately NOT granted.
- **The pre-existing grants.** `/nix/store`, `/nix/var/nix`, `$WORKDIR`,
  and the daemon socket bind are unchanged. The old `$HOME/.cache`
  `fs_write` entry is gone: once `HOME` is the scratch dir it pointed
  nowhere useful, and it made the effective policy depend on whichever
  home `$HOME` happened to expand against.

**Environment variable filtering**: `common.base.json`'s top-level
`environment.allow_vars` — shared by both personas — allow-lists `PATH`,
`HOME`, `USER`, `TERM`,
`LANG`, `LC_*`, `TZ`, `PI_*`; `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_*`/
`GIT_CONFIG_VALUE_*` and `SSL_CERT_FILE`/`NIX_SSL_CERT_FILE`/
`NODE_EXTRA_CA_CERTS` are there too, for `safe.directory`
registration plus forwarded git author identity, and CA trust
respectively (see "Credentials" below). `work.base.json` adds only
`GOCACHE`/`GOPATH` and the `PI_SANDBOX__SECRET__*` leftover, and its `nix`
command policy keeps a nested `sandbox.environment` of its own.

Those entries are all STATIC, and the secret-related one only matches the
`PI_SANDBOX__SECRET__*` host-env spelling — which never reaches the
payload, because the launcher strips that prefix and exports each secret
under its BARE name (see "Secrets handoff" below). So the secret NAMES in
play are only known at launch time and are allow-listed dynamically:
`start-agent.sh` passes one `gen-profile.sh --allow-var NAME` per distinct
secret (from `--secret NAME=VALUE` and `PI_SANDBOX__SECRET__<NAME>` alike),
and composition step 6 above appends them to the generated profile's own
top-level `environment.allow_vars`. Without that handoff nono would filter
e.g. a bare `GITHUB_TOKEN` out before the payload `pi` ever started. Values
are never involved: only names are passed, and only names land in the
profile. (`PI_SANDBOX__SECRET__*` stays in `work.base.json` as harmless
leftover; nothing depends on it any more.)

`allow_vars` only filters what is INHERITED; the `nix` sandbox's `HOME`
is overwritten afterwards by `set_vars` (see "Nix daemon access" above),
which is why `HOME` still appears in that block's own `allow_vars`.
`set_vars` is also how the payload gets the `HELM_*` config/cache
locations, which is why those appear in no `allow_vars` list at all — see
"Helm config/cache and chart repositories" below.

The DM persona declares no `environment` block at all, so it resolves to
exactly the base's list: no `GOCACHE`/`GOPATH` (that
persona has no Go toolchain) and no `PI_SANDBOX__SECRET__*` leftover.
It DOES get `PI_*`, which is
load-bearing rather than cosmetic: `start-agent.sh` exports
`PI_CODING_AGENT_DIR` for the payload, and without the `PI_*` pattern
nono would strip it, leaving the DM session pointed at `pi`'s own
`$HOME`-relative default — i.e. the WORK agent dir. It also has no `nix`
command policy, so there is no nested `sandbox.environment` to keep in
sync there.

## Launcher and approval helper

### Approval helper (`approval-helper/`)

A stdlib-only Go module (`vendorHash = null` — nothing to vendor). Runs
OUTSIDE the sandbox, on loopback only, and implements nono's unsigned
webhook v1 approval protocol:

- Listens on `127.0.0.1:<os-assigned port>`; the bearer token lives in
  the URL path (`/<token>`). A request to any other path gets a bare 404
  with **no log line at all** — logging even an access line would risk
  leaking the token into a log file. Startup prints one JSON line
  `{port, token, url}` to stdout once listening (and optionally to
  `--info-file`, mode `0600`) — that's how `start-agent.sh` reads the
  webhook URL back.
- `server.go`'s `decide()` applies, in order: a per-HOST
  `granted_session` cache (kept for the helper's whole process
  lifetime), a per-`host:port` deny cache (`--deny-cache-secs`, default
  30s), then in-flight prompt dedupe (concurrent requests for the same
  `host:port` share one prompt), before falling back to `prompt.go`'s
  `prompter` interface. A UI error or `--timeout` (default 55s) expiry is
  always mapped to `denied` — fail closed, never a grant — and logged
  with the reason.
- UI selection (`--ui auto|osascript|kdialog|tmux|deny-all`): `auto`
  tries `osascript` on Darwin; on Linux, tries `kdialog` only if
  `DISPLAY`/`WAYLAND_DISPLAY` is set AND neither `SSH_CONNECTION` nor
  `SSH_TTY` is set; then tries `tmux` only if `$TMUX` is already
  non-empty (both as the Linux fallback and as Darwin's own fallback when
  `osascript` isn't found). If nothing matches, `selectPrompter` returns
  an error with an actionable message rather than silently denying every
  approval — a misconfigured host (most commonly SSH with no tmux) fails
  loudly at helper startup instead of quietly denying every approval it's
  asked about later.
- `--parent-pid PID`: polls (every 1s, via `kill(PID, 0)`) and shuts down
  once that PID is gone. In `--detached` mode this points at the
  invoking-user-owned `wrapper.sh` process (see "Detached mode" below),
  not any `pi`-owned process — a liveness check only works when both
  processes share the same user.
- **Timeout alignment**: the helper's own prompt timeout (55s) is kept
  deliberately below the `network.approval_backends.dialog.timeout_secs`
  the nono profiles set for the webhook backend (60s), so the helper's
  own timeout always fires first and gets logged with a reason, rather
  than nono's own timeout winning the race silently.

### Launcher (`scripts/start-agent.sh`)

Flags: `--profile work|dm` (which persona — see "Profiles: work and DM"
above; default `work`), `--workdir PATH` (replaces the invoking shell's
`$PWD` as the session's live-shared workdir — same
`share_path_check` gate; it overrides a workdir the persona's launch settings
configure, is used only when given, and is never created), `--audit` (->
`nono --audit-integrity`),
`--detached`
(-> `nono run --detached`), `--voice` (macOS only, foreground only ->
starts the host-side `voice-launch-helper` and grants the generated
profile connect access to exactly its socket; default OFF, refused
outright on any other OS and together with `--detached` — see "Voice
input (`picrophone`, macOS only)" for what it does), `--add`/`--clone` (real host paths, live-
shared — see "Live file sharing" below), `--secret`/
`PI_SANDBOX__SECRET__<NAME>`, `--name` (nono's own session name),
`--resume` (pi's own flag, forwarded after `--`), `--dry-run` (prints the
resolved command INCLUDING the per-persona base profile, config tree,
agent dir, launch settings and workdir, and the personas it discovered,
secrets redacted by
name only, performs no
directory creation/sudo/nono calls).

**Before the flag loop runs**, the launcher reads the caller's own `--profile`
and applies that persona's launch settings (`scripts/libs/persona-launch`):
the settings file is validated (the personas library's
`persona_launch_problem`), its `flags` become the argument list `parse_args`
parses AHEAD of the caller's (so a caller flag wins), and its workdir is
validated but neither created nor resolved yet. After the loop, the configured
workdir default is created (only when the caller gave no `--workdir` and the
file asks for creation) and the configured secrets are retrieved into
`PI_SANDBOX__SECRET__<NAME>` for the namespace scan below. That is what makes a
direct `nix run .#start-agent` and the thin `nix/scripts` wrapper identical —
see "Launch settings" above and `personas/README.md`.

**Per-persona wiring**: `PROFILE_FLAG` is resolved by DISCOVERY, not by a
`case` block: `scripts/libs/personas/lib.sh` derives the base nono profile
(`personas/<persona>/profile.base.json`), the agent config tree
(`personas/<persona>/agent/`) and the settings file
(`personas/<persona>/runtime.json`), and -- through
`scripts/lib-common.sh`'s `agent_dir_for` -- the agent dir from the persona
name alone. `persona_require_launchable` gates the launch on discovery plus a
usable settings file (see "Persona discovery" above); there is no allow-list,
so every valid persona launches. Every launch additionally
installs `personas/shared/common.base.json` beside the generated launch profile as
`pi-sandbox-common.json` (see "How nono resolves the shared base" above).
Everything else that differs between personas is a runtime setting, so there
are no other hardcoded persona paths and no persona-name branches in the
launcher:

- the seeding destinations (`$AGENT_DIR`);
  the seeding invariants are unchanged — never delete the agent dir,
  only add/overwrite specific paths, `sudo -u pi` for every write under
  `/var/lib/pi`, tar-pipe copies for the config trees — the
  extension/skills bundles go through the launcher's own `seed_bundle_as_pi`
  instead, which keeps the store's file modes; see "Voice input
  (`picrophone`, macOS only)" below);
- **`go`**: with the setting off, no `GOCACHE`/`GOPATH` export/creation, no
  `--add` grant or `PRESERVE_LIST` entry for them, and no Go env lines in the
  `--detached` supervisor heredoc (the two modes stay consistent: the Go
  exports are written into the heredoc from a precomputed string that is empty
  when the setting is off, the same trick `NONO_RUN_EXTRA_FLAGS` uses).
  NOT a setting, deliberately: picrophone's socket directory (see "Voice input
  (`picrophone`, macOS only)" below) is prepared on macOS for EVERY persona,
  because they all share one extension bundle;
- **`mediatedNix`**: with the setting off, no `NIX_COMMAND_HOME`
  (`/tmp/pi-nix-home`) creation, in the launcher and in `shell.sh` alike. The
  mediated command policy itself comes from the persona's own profile file;
- **`gitIdentity`**: `git_author_identity_env` runs for every persona, with
  `--optional` when the setting is `optional`, so a campaign folder with no
  `user.name`/`user.email` warns instead of aborting the launch (commits are
  not part of that persona's usage). `git_safe_dir_env` always runs — it is
  env-only and harmless without a repo;
- **`auth`**: after seeding, a `shared` persona gets `$AGENT_DIR/auth.json` as
  a symlink to the one shared store `/var/lib/pi/.pi/auth.json` (created
  pi-owned, mode 0600, if absent). An `auth.json` that already exists in that
  agent dir in any form — notably a real file from an earlier login — is left
  untouched, and nothing is ever merged, rewritten, deleted or logged. A
  `local` persona keeps its own credentials and its agent dir is not touched at
  all (see "Credentials" below).

**Read-as-invoking-user / write-as-`pi` split**: every write under
`/var/lib/pi` (the profile's agent dir and the launcher's own per-session
/tmp bookkeeping, as opposed to the live-shared workdir/`--add`/`--clone`
paths) goes through a narrow `sudo -u pi <cmd>` invocation (`mkdir`,
`tee`, `tar -xf`, `ln -s`, `chmod`, `cp` from a world-readable Nix store
path); every read
of the invoking user's own files (`personas/<persona>/agent/` in
particular) runs as
the invoking user. The `tar_copy_to_pi`/`write_as_pi` helpers stream
bytes through a pipe rather than granting either user direct filesystem
access into the other's trust domain — this is what lets the launcher
work without the invoking user needing traversal rights into pi-owned
directories.

**Fixed agent dir (one per persona)**: every `start-agent.sh`/`shell.sh`
session of a given persona, whatever
its `--name`, shares that persona's `PI_CODING_AGENT_DIR` —
`/var/lib/pi/.pi/agent-<persona>/` for every persona
(`agent-work/` for work, `agent-dm/` for DM), all resolved through
`agent_dir_for`, which derives the name uniformly and special-cases nothing;
`FIXED_PI_HOME` (in `scripts/libs/agent-dirs/lib.sh`) is their shared parent.
there is no more per-run `pi/agent/` subtree. A pre-hierarchy installation's
work state lives at the legacy `agent/` name, which
`agent-migrate-persona-state` (`nix/scripts`) links to `agent-work/` ONCE,
explicitly, before that installation's first launch of this version (see
[README.md](README.md)); this stack contains no legacy-alias or migration logic
of its own. Because the nono grant is `$FIXED_PI_HOME` — the parent, never a
persona's own agent dir — a migrated `agent-work` symlink and the `agent/`
directory it resolves to are both inside that one grant, and the shipped
permission rules name the standard spelling and its `/private` realpath
(`persona-discovery` pins all of that). `PI_CODING_AGENT_DIR` is
still `export`ed explicitly by every script that launches `pi` or a
shell inside the sandbox (`start-agent.sh`, `shell.sh`, the detached
supervisor), rather than relying on `pi`'s own `$HOME`-relative default,
since `sudo -u pi` is not guaranteed to reset `$HOME` the way a full
login shell would. NEITHER directory (nor their sibling
`/var/lib/pi/.pi/web-search.json` — see `FIXED_WEB_SEARCH_FILE`, shared
by every persona; its
location is an inference from pi's own default ($HOME/.pi/agent and its
web-search.json sibling), since `pi`'s own source isn't vendored in this
checkout) is EVER deleted by any script in
this stack; every launch only adds/overwrites specific paths inside it
(see "Idempotent seeding / `--resume`" below). Both are granted to the
sandbox via the one `--add "$FIXED_PI_HOME"` passed to `gen-profile.sh`
(folded into
`EXTRA_GEN_ARGS`, shared by both the foreground and `--detached`
code paths — the old equivalent grant, `--add "$RUNS_ROOT"`, used to live
only in the foreground branch, so `--detached` sessions never actually
had access to their own agent dir; this has since been fixed).

```
/var/lib/pi/.pi/                 <- FIXED_PI_HOME (granted whole, rw)
  agent-work/                    <- work PI_CODING_AGENT_DIR (agent_dir_for work)
    extensions/, skills/         <- pi-extra-extensions/pi-extra-skills
                                     build output (same bundle as agent-dm)
    settings.json, AGENTS.md, agents/*, extensions/pi-permission-system/,
    models.json
                                 <- personas/shared/agent/ laid down first
                                    (models.json, any file identical for
                                    every persona), then personas/work/agent/
                                    over it (extensions/skills first, those
                                    trees on top, never destructively)
    auth.json                   <- pi's own OAuth file for the work persona
                                    (see "Credentials" below)
  agent-dm/                      <- DM PI_CODING_AGENT_DIR (agent_dir_for dm)
    extensions/, skills/, settings.json, AGENTS.md,
    extensions/pi-permission-system/, models.json
                                 <- the SAME runtime bundle, then the SAME
                                    personas/shared/agent/ layer, then
                                    personas/dm/agent/ on top
    auth.json                    <- SYMLINK to ../auth.json (one shared
                                    OAuth store across personas)
  auth.json                      <- the shared OAuth store a shared-auth
                                    persona points at (DM today)
  go/                            <- GOPATH where the runtime settings
                                    enable Go (work today)
  web-search.json                <- personas/shared/web-search.json (every persona)
```

**Per-session state layout** (`$SESSIONS_ROOT/<name>-<timestamp>/`,
`SESSIONS_ROOT` defaulting to `/tmp/pi-sessions`, overridable via
`PI_STACK_SESSIONS_ROOT`; `<name>` defaulting to `"pi"`). This replaces
the old `/var/lib/pi/runs/<name>/` — everything here is TRANSIENT
bookkeeping for this one launch, not relied on to survive a reboot or a
`/tmp` cleaner sweep (a live nono session is always independently
discoverable via `nono ps` against the shared nono state dir — see
"Single nono state dir" below — never by this directory existing):
```
state/sessions/       <- the gen-profile.sh --state-dir grant (scratch
                         space for this run; NOT where auth.json lives)
shared-paths          <- one realpath per line (workdir first, then
                         every --add/--clone extra) -- see "Live file
                         sharing" below
workdir-path          <- the single realpath of this run's live-shared
                         workdir
profile-flag          <- the profile this run was launched with (`work`
                         or `dm`) -- how `shell.sh` follows the run's
                         own profile; absent means `work`
profile.json          <- the gen-profile.sh output passed to
                         `nono run --profile`
supervisor.sh, supervisor.log, approval-helper-info.json
                      <- --detached mode only, see "Detached mode" below
```

**Idempotent seeding / `--resume`**: every launch re-syncs
`agent/{extensions,skills}/` (under that persona's own agent dir; through
`seed_bundle_as_pi`, which also restores the store's file modes), then
layers `personas/shared/agent/` (when present) and
`personas/<persona>/agent/` over it through one
`layer_agent_config_trees` call — which, like the bundle seeding, restores
owner write on every layer it copies, because a stack source tree in the Nix
store is read-only and the next layer, and `pi` itself, must still be able to
write there — plus
`personas/shared/web-search.json`, but NEVER
deletes that directory first — it only adds/overwrites those specific
paths. Since this is the same directory for every `--name` of a
persona, anything
`pi` itself writes there (its own session history, included) survives
across EVERY launch of that profile, whatever `--name` is given — that's
what makes
`--resume` meaningful. `--name` (and its timestamp-suffixed nono session
name) only selects the transient per-session bookkeeping above and which
workdir/`--add`/`--clone` paths get re-shared/merged for that name root.
The work persona's agent dir is never touched by a DM launch (and vice
versa): the two personas are separate config trees in separate
directories, sharing only the runtime bundle and the OAuth store.

**Live file sharing** (see "Live-share ACLs" below for the mechanism):
the workdir and every `--add`/`--clone` extra are shared LIVE and
read-write at their real host path via `scripts/lib-common.sh`'s
`share_grant`. `--clone` is treated as `--add` once the host-side
clone/fetch is done — both get the identical read-write grant.

**Secrets handoff**: `--secret NAME=VALUE` / `PI_SANDBOX__SECRET__<NAME>`
are `export`ed as real environment variables on the launcher process
itself (never appended to any command's argv), then threaded through
`sudo --preserve-env=<comma-separated names>` — the `sudo` invocation's
own argv only ever lists variable NAMES, never values, so a `ps` of the
launcher process cannot recover a secret value. This relies on the
NOPASSWD+SETENV sudo rule in `nix/mono-flake`'s `_pi-user-linux.nix`/
`_pi-user-darwin.nix`.

Two name-level details follow from that:

- The `PI_SANDBOX__SECRET__` prefix is stripped before exporting, so both
  spellings end up as the same BARE variable name inside the session
  (`--secret GITHUB_TOKEN=...` wins over
  `PI_SANDBOX__SECRET__GITHUB_TOKEN=...` and a duplicate name is only
  exported/allow-listed once). `--secret NAME` is validated against
  `^[A-Za-z_][A-Za-z0-9_]*$` at argument-parse time, before any grant or
  per-run state exists, rather than failing later at `export`.
- Those bare names would otherwise be filtered out by nono itself: the
  payload's inherited environment is passed through the generated
  profile's top-level `environment.allow_vars`, which the static base
  profile can only fill with patterns. So the same deduped NAME list is
  also turned into `gen-profile.sh --allow-var NAME` arguments, added to
  the shared `EXTRA_GEN_ARGS` array that BOTH the foreground invocation
  and the `--detached` supervisor's generated `GEN_ARGS_QUOTED` use — i.e.
  the names are allow-listed in `profile.json` for that launch (see
  "Environment variable filtering" above). Names only, again: no value
  reaches `gen-profile.sh`, its argv, or the profile. `--dry-run` prints
  the resulting allow-list alongside the redacted secret names.

**Detached mode** splits the lifecycle across three pieces, so the
approval helper can run as the invoking user (required for its tmux
fallback to reach a real terminal) while the agent session itself runs
as `pi`:

1. **`supervisor.sh`** (pi-owned, runs as `pi`): takes the already-running
   helper's webhook URL as its one argument, generates the profile, runs
   `nono run --detached`, then polls `nono ps` every 5s until the session
   is gone.
2. **`wrapper.sh`** (owned and run by the invoking user, in a scratch
   directory under `$XDG_RUNTIME_DIR`/`$TMPDIR`/`/tmp`): starts the
   approval helper, waits for its info file, then runs `sudo -u pi --
   supervisor.sh <webhook-url>` in the foreground; once that returns,
   kills the helper and cleans up its scratch directory (which holds the
   bearer token).
3. **The launcher itself**, still attached to the terminal, starts the
   wrapper (`setsid`, backgrounded, disowned) and blocks briefly to
   confirm the helper actually came up before returning control to the
   user, printing both the wrapper's and the supervisor's log locations.

**CA trust-store handling**: the sandbox has no default CA trust store
reachable inside it. `start-agent.sh` calls
`lib-common.sh`'s `resolve_ca_bundle` to find a host CA bundle
(`$PI_STACK_CA_BUNDLE` override, then `$NIX_SSL_CERT_FILE`/
`$SSL_CERT_FILE`, then the usual system paths), grant its PARENT
DIRECTORY (not the bundle file itself) via `--read`, and export
`SSL_CERT_FILE`/`NIX_SSL_CERT_FILE`/`NODE_EXTRA_CA_CERTS` set to the
resolved bundle path, threaded through `sudo -u pi --preserve-env`.

**Sandbox `HOME` and the Go toolchain env**: every SANDBOXED process
(`pi` in `start-agent.sh`, `bash -i` in `shell.sh`, and the `pi` process
the `--detached` branch's `supervisor.sh` launches) runs with
`HOME=/var/lib/pi` — the `pi` user's real, pi-owned home
(`scripts/lib-common.sh`'s `PI_USER_HOME`, as declared by
nix/mono-flake's `_pi-user.nix`; distinct from `FIXED_PI_HOME` =
`$PI_USER_HOME/.pi`). The reason it can't be left implicit: `sudo -u pi`
does not reset `$HOME` the way a full login shell would, so the sandbox
would otherwise inherit the INVOKING user's home (e.g. `/Users/aidan`) —
a directory `pi` cannot read, which also makes Nix warn about a home
directory the `pi` user doesn't own.

**Which process gets that `HOME` matters — it goes on the payload, never
on nono.** `nono` itself keeps inheriting the invoking user's `$HOME`;
`HOME="$PI_USER_HOME"` is assigned only to the PAYLOAD nono launches —
the inner `sh -c 'export HOME="$PI_USER_HOME"; exec "$@"'` wrapper
appended after `nono run … --` in `start-agent.sh`'s foreground launch,
`shell.sh`'s launch, and the generated `--detached` `supervisor.sh`. The
OUTER `sh -c` wrapper that already pins `PATH` on the `sudo -u pi` launch
(foreground and `shell.sh`) and the `--detached` supervisor's own
environment do NOT export `HOME` at all, and `HOME` is never added to
`PRESERVE_LIST`.

Why: nono **always** protects BOTH its legacy `$HOME/.nono` root AND its
current `$XDG_STATE_HOME/nono` root (see "Single nono state dir" above).
Exporting `HOME=/var/lib/pi` before nono starts therefore also creates
the legacy protected root `/var/lib/pi/.nono` (resolved
`/private/var/lib/pi/.nono` on macOS), which overlaps
`system_read_macos`' `/private/var` grant — and nono refuses to
initialize at all rather than run with a protected root inside an
allowed one. `allow_parent_of_protected` is NOT an acceptable fix
because it is a macOS-only knob; the launcher has to stay correct on
both platforms. Deferring the assignment to the payload leaves nono's
legacy protected root wherever the invoking user's own `$HOME` already
puts it (typically `$HOME/.nono`, absent unless they use nono
themselves), so the macOS overlap never arises. On Linux the same split
is correct-and-harmless rather than load-bearing: nono's protected roots
are equally unchanged there (they simply resolve under the invoking
user's real home), and the sandboxed process still gets the pi-owned
home it needs — no `allow_parent_of_protected` equivalent is needed
either way.

The invoking user's own `$HOME` stays strictly host-side and unchanged:
the launcher process itself, `--clone`'s cache
(`$HOME/.cache/pi-sandbox/clones`), `share_path_check`'s "refusing to
share your entire `$HOME`" guard, the git author-identity lookup behind
`git_author_identity_env` (see "Live file sharing" below), git
credentials and ACL handling all still resolve against it, never against
`$PI_USER_HOME` — and nono now sees exactly the same value those code
paths do.

The flip side of a correct payload `HOME` is that the sandbox no longer
sees the invoking user's global git config, so a `git commit` inside a
shared worktree failed with "Author identity unknown". Rather than
writing a gitconfig or minting a separate agent identity, the invoking
repository's EFFECTIVE `user.name`/`user.email` are resolved host-side
(`git -C <workdir> config --get ...`, run as the invoking user before
`sudo`/nono, so repo-local config wins over the user's global config) and
forwarded into the sandbox payload as `GIT_CONFIG_KEY_i=user.name` /
`GIT_CONFIG_VALUE_i=<value>` pairs by `git_author_identity_env`, appended
after the `safe.directory` entries of the same mechanism and threaded
through the same `PRESERVE_LIST`/`sudo --preserve-env` path (foreground,
`--detached` and `shell.sh` alike). If either value is missing, the
launcher fails early with an actionable error (naming the `git -C ...
config` commands to fix it) instead of letting a later commit fail
inside the sandbox. Nothing beyond `user.name`/`user.email` is forwarded,
and no gitconfig (either user's) is ever written.

`start-agent.sh` additionally pins `GOCACHE`/`GOPATH` explicitly for a
persona whose `runtime.json` sets `go: true` — `work` today, and nothing else
(without it a launch neither creates those directories, exports
these variables, preserves them, nor `--add`s the cache path — and a
persona without Go has no `GO*` entry in its profile's `allow_vars` either) —
now for determinism rather than because `$HOME` is wrong: Go's own defaults
(`$HOME/Library/Caches/go-build` and `$HOME/go` on macOS) would land
under the pi-owned home and be readable, but pinning them means a future
`HOME` change can never silently relocate the build cache or module
cache out from under an existing grant. `GOCACHE=/var/lib/pi/Library/
Caches` (a dedicated path, NOT under `$FIXED_PI_HOME`, so it needs its
own `--add` folded into `EXTRA_GEN_ARGS` — see "Fixed agent dir" above
for why `$FIXED_PI_HOME` itself is granted whole) and
`GOPATH=$FIXED_PI_HOME/go` (already covered by that grant, so no
separate `--add` is needed). Both directories are created (`sudo -u pi
mkdir -p`) alongside the agent dir's own seeding step; both vars are
exported and added to `PRESERVE_LIST` in the foreground launch path
(mirroring `SSL_CERT_FILE` et al. above), and exported inside the
`--detached` branch's `supervisor.sh` heredoc, so both code paths behave
identically. Unlike `HOME`, `GOCACHE`/`GOPATH` stay exported in the
supervisor's own environment (and are preserved to the payload): they
only steer Go's cache paths, they say nothing about nono's protected
roots.

A THIRD home exists for the mediated `nix` command only:
`scripts/lib-common.sh`'s `NIX_COMMAND_HOME` (`/tmp/pi-nix-home`), fed to
that command sandbox via `work.base.json`'s
`command_policies.commands.nix.from.session.sandbox.environment.
set_vars.HOME`. It is neither `PI_USER_HOME` nor the invoking user's
inherited `HOME`, and it is deliberately NOT exported to `pi`, to
`shell.sh`'s bash, or to the `--detached` supervisor — only the `nix`
process nono launches in its own minimal command sandbox gets it. See
"Nix daemon access" above for why (that sandbox inherits almost nothing
from the session), and note that its directory is created `sudo -u pi
mkdir -p` by `start-agent.sh` next to the other pi-owned dirs, and again
by `shell.sh` so a `/tmp` sweep can't leave the sandboxed `nix` command
without a `HOME`. Both of those creations are gated on the persona's
`mediatedNix` runtime setting: with it off (the default, and `dm`'s setting) a
launch and a shell attached to it skip them entirely, since that profile has
no mediated `nix` command to give a `HOME` to — see "Persona discovery" above.

## Helm config/cache and chart repositories (`HELM_*`)

The plan/dispatch/validate workflow runs `helm dependency build` before
`helm lint` for every chart that declares dependencies and has a
`Chart.lock` (see `nix/scripts`' `agent-plan-classify`). Inside the sandbox
that failed for most of this repository's application charts, for two
independent reasons — both environment state, neither of them about the
chart:

1. **helm derives its config/cache locations from `$HOME`**
   (`$HOME/Library/Preferences/helm`, `$HOME/Library/Caches/helm`,
   `$HOME/Library/helm` on macOS; `$HOME/.config/helm` and friends on
   Linux). Every sandboxed process's `HOME` is the pi user's own
   `$PI_USER_HOME` (see above), and helm insists on being able to write
   `repositories.yaml`/`repositories.lock` and its chart index cache.
2. **A fresh session has no `repositories.yaml` at all**, so helm has no
   definition for the `http(s)://` repository a chart's `Chart.lock`
   names, and fails with `Error: no repository definition for
   https://bjw-s-labs.github.io/helm-charts/`. `helm repo add` (remembered
   manual state, per session) was the only remedy.

Both are fixed flake-side, on every launch, without touching the host:

- **`environment.set_vars` in the shared base profile** pins
  `HELM_CONFIG_HOME` (`/tmp/pi-helm/config`), `HELM_CACHE_HOME`
  (`/tmp/pi-helm/cache`), `HELM_DATA_HOME` (`/tmp/pi-helm/data`) and
  `HELM_REPOSITORY_CONFIG` (`/tmp/pi-helm/config/repositories.yaml`);
  `set_vars` merges as a map, so both personas resolve with all four.
  These are static values injected into the payload *after* nono's
  `allow_vars` filtering, which is why no `HELM_*` entry appears in
  `environment.allow_vars` and why nothing here is exported or
  `--preserve-env`'d by the launcher (the opposite of `GOCACHE`/`GOPATH`,
  which are inherited vars and therefore need both). The root is a fixed,
  pi-owned scratch path under `/tmp` (already granted read-write by both
  profiles), shared across sessions on purpose so the chart index cache is
  reused. It is deliberately persona-INDEPENDENT: what it fixes is a
  property of the sandbox's `HOME`, not of a persona's tooling, so it
  lives in `common.base.json` rather than in either persona's file.
- **`scripts/lib-common.sh`'s `helm_seed_repositories`** creates those
  pi-owned directories and, only if `$HELM_REPOSITORY_CONFIG` does not
  exist yet, writes it from `helm_repositories_yaml`'s scan of
  `$HELM_CHARTS_DIR` (`kubernetes/helm-charts`): one entry per distinct
  `http(s)://` repository URL named by any `Chart.lock` under it
  (`bjw-s-labs.github.io/helm-charts/` and `valkey.io/valkey-helm/`
  today), with the repo NAME derived from the URL — helm resolves a
  dependency by URL, not by name, so the name is only a stable label.
  `file://` dependencies (this repository's own `lib/` charts) and
  `oci://` ones (`oci://registry-1.docker.io/cloudpirates`) are skipped
  deliberately: helm resolves both directly and neither has anything to
  look up in `repositories.yaml`. Idempotent and non-destructive: an
  existing file — including one an agent extended with `helm repo add` — is
  never rewritten, so a relaunch or `--resume` can't clobber it. Called by
  `start-agent.sh` (next to its other `sudo -u pi` seeding) and again by
  `shell.sh`, so a `/tmp` sweep between launch and shell can't leave helm
  without its config either — and with no DM skip, unlike
  `NIX_COMMAND_HOME`.
- **Egress**: the chart-repository hosts those dependencies live on
  (`bjw-s-labs.github.io`, `valkey.io`, `registry-1.docker.io`) are on both
  profiles' static `network.allow_domain`, so a dependency build needs no
  approval prompt. They are the only hosts in that list that exist for
  tooling rather than for a persona's own work.

A newly committed chart with an `http(s)://` dependency therefore needs no
profile edit: the next launch's scan covers it. Three checks pin the
mechanism — `work-profile` asserts the shared base's four `HELM_*` set_vars
equal
`lib-common.sh`'s constants (so the seeding location and the profile's own
environment can never drift apart), `dm-profile` asserts they reach the
resolved DM profile, and the `helm-repositories` fixture pins the derivation
itself against a fixture chart tree.

## Single nono state dir

Every session this stack starts (every `start-agent.sh` run, and every
`shell.sh` `"<name>-shell"`) now shares ONE nono `XDG_STATE_HOME`
(`scripts/lib-common.sh`'s `nono_state_dir`: `/var/lib/pi/nono-xdg-state`
on Linux, `/Users/Shared/pi-nono-state` on macOS by default — either
overridable via `PI_STACK_NONO_STATE_ROOT` — macOS still can't live under
`/var`, see that function's own comment for why). This replaces the old
per-run `/var/lib/pi/<name>-nono-xdg-state` siblings of `$RUNS_ROOT`. A
single `nono ps` against this one directory now lists every live session
at once (see `ps.sh` below), and `attach.sh`/`stop.sh`/`shell.sh` all
resolve the exact same path.

**Wipe-before-launch / wipe-after-stop**: `start-agent.sh` wipes this
shared state dir before launching, but ONLY if `nono ps` against it shows
NO other session already live (`lib-common.sh`'s
`nono_any_session_running`) — a live sibling session's state must never
be torn out from under it just because a new, unrelated session is
starting. `stop.sh` does the same check AFTER a successful `nono stop`
of its own session, wiping only if nothing else is left live. Both wipes
preserve `nono/audit` (`lib-common.sh`'s
`nono_state_wipe_preserving_audit`) exactly as `stop.sh` always did.
nono's exact `nono ps` "nothing running" output isn't documented in this
checkout, so this conservatively treats any non-empty `nono ps` output as
"something's live".

## Auto-select (`attach`/`shell`/`stop` with no `<name>`)

`attach.sh`, `shell.sh`, and `stop.sh` all accept an OPTIONAL `<name>`
now. When omitted, `lib-common.sh`'s `resolve_name_or_auto` lists live
MAIN sessions (`nono_list_live_main_sessions`: best-effort parsing of
`nono ps`'s output, best-effort since nono's
exact output schema isn't documented here — minus any `"<name>-shell"`
entries) and auto-selects when exactly one is live; zero or several live
sessions is a hard error listing the candidates, same as passing an
invalid/ambiguous name today. `shell.sh --dry-run` always requires an
explicit `<name>` (auto-select needs a live `sudo -u pi nono ps` call,
which `--dry-run` must never make). `stop.sh` additionally folds in
leftover `$SESSIONS_ROOT/<name>` bookkeeping directories that have NO
live session at all (main or shell) — the recovery path for a crashed/
interrupted launch — into the same "exactly one candidate" rule.
`ps.sh` and `update-pi-extensions.sh`/`gen-kubeconfig.sh`
take no session name at all and are unaffected.

## Session wrappers

### `scripts/libs/` — the shared shell libraries

Every stack script is ASSEMBLED at build time: its text carries `#include
<library>` directives, and `flake.nix`'s `mkStackApp` resolves them through
`nix/scripts`' exported assembler (`scripts.lib.assembleScript`, with
`customLibraryDir = ./scripts/libs`), inlining each library once in
dependency-first order ahead of the script body. The layout is
`scripts/libs/<subject>/lib.sh`, one directory per subject:

- `stack-paths` — `PERSONAL_MONOREPO_LOCATION` (required, checked where it is
  first read), `PI_STACK_INSTANCE`, `STACK_DIR`, and `PERSONAS_DIR` (the ONE root
  every persona path is derived from — see "Persona discovery" below);
  `SESSIONS_ROOT=/tmp/pi-sessions` (overridable via
  `PI_STACK_SESSIONS_ROOT` — transient, per-session bookkeeping only, see
  "Per-session state layout" above). `PI_STACK_INSTANCE` is the stack INSTANCE
  these scripts were built from: every app wrapper in `flake.nix` exports it as
  `self.outPath`, i.e. the flake's own source tree — a read-only store copy for a
  flake reference — and `lib-common.sh` derives it from its own location for a
  standalone harness. Nothing in this library names a directory in the
  repository, so the stack runs under any stack-directory name and from any
  working directory. `STACK_DIR` IS that instance, and every runtime resource
  resolves from it: `personas/`, `gen-profile.sh`, and the flake reference
  `stack_flake_ref` derives for the extension and skill bundle builds (see
  "Bundle builds" below). Intentional repository-wide paths (the `helm-repos`
  library's `$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts` chart discovery),
  external persistent state (`/var/lib/pi`, `/tmp/pi-helm`) and host secret
  locations stay where they are.
- `personas` — the persona hierarchy: `PERSONAS_DIR`'s layout constants
  (`PERSONA_PROFILE_BASENAME`, `PERSONA_AGENT_SUBDIR`, `PERSONA_RUNTIME_BASENAME`,
  the reserved `PERSONA_SHARED_NAME`), the shared
  `COMMON_PROFILE`/`COMMON_PROFILE_NAME`/`CONFIG_WEB_SEARCH`/`SHARED_AGENT_DIR`,
  `DEFAULT_PERSONA`,
  the discovery API (`persona_name_is_valid`, `persona_problem`, `persona_discover`,
  `persona_dir_for`, `persona_profile_for`, `persona_config_dir_for`,
  `persona_runtime_file_for`), the shared agent layer's guard
  (`persona_shared_agent_problem`), the launch gate (`persona_require_launchable`),
  and the runtime settings API (`persona_runtime_problem`,
  `persona_runtime_field`, `persona_git_identity_required`,
  `persona_go_enabled`, `persona_mediated_nix_enabled`, `persona_auth_mode` and
  the `PERSONA_RUNTIME_*_DEFAULT` constants) — see "Persona discovery"
  above.
- `agent-dirs` — `PI_USER_HOME` (the `pi` user's actual home, `/var/lib/pi`,
  assigned to the sandboxed process's `HOME` — see "Sandbox `HOME` and the Go
  toolchain env" above), `NIX_COMMAND_HOME`, `FIXED_PI_HOME`/
  `FIXED_WEB_SEARCH_FILE` (the shared parent of every persona's persistent
  agent dir, and the shared web-search config file — see "Fixed agent dir"
  above), and `agent_dir_for` (the single authority on per-persona agent dirs:
  `$FIXED_PI_HOME/agent-<persona>` for every persona — `agent-work`, `agent-dm`
  — derived from the name with no special case and no legacy alias; anything
  not a discovered persona is a hard error rather than a silent fall-back to
  work).
- `session` — process and session handling: `stack_bin_path`/`resolve_stack_bin`/
  `resolve_stack_bin_applet` (a tool's path from the environment variable that
  pins it, else `command -v` on `PATH`; the second resolves symlinks, the third
  keeps them, because a multi-call package picks its applet from argv[0] — see
  "Launch settings" above),
  `validate_run_name` (anchors a run name to `^[A-Za-z0-9._-]+$`, rejecting path
  traversal), `require_run_dir`, `nono_state_dir` (the single, shared nono
  `XDG_STATE_HOME` — see "Single nono state dir" above),
  `nono_state_wipe_preserving_audit`, `nono_any_session_running`,
  `nono_list_live_sessions`/`nono_list_live_main_sessions`, `resolve_name_or_auto`
  (see "Auto-select" above), `nono_session_running`, `resolve_ca_bundle`,
  `resolve_shell_env_grants` (resolves `/etc/profile`/`/etc/bashrc`-and-whatever-
  they-source grants to their real, symlink-free targets at launch time), plus
  the host-side helper startup every launch path shares (`helper_log_path`,
  `start_approval_helper` — see "Launcher and approval helper" below).
- `share` — the live-file-sharing primitives (`share_path_check`,
  `share_grant`, `share_release` and the macOS ACL helpers behind them), see
  "Live-share ACLs" below.
- `session-bookkeeping` — `profile_flag_write`/`profile_flag_read`
  (records/reads `RUN_DIR/profile-flag`, the per-run record of which profile a
  session was launched with — `profile_flag_read` falls back to `work` when the
  file is absent so a pre-existing run keeps behaving exactly as it did) and
  `share_record_paths`/`share_read_paths`/`share_write_workdir_path`/
  `share_read_workdir_path`.
- `git-env` — `git_safe_dir_env`/`git_author_identity_env` and the
  `GIT_CONFIG_*` bookkeeping behind them.
- `helm-repos` — the `HELM_*` constants and `helm_seed_repositories`/
  `helm_repositories_yaml`, see "Helm config/cache and chart repositories"
  above.
- `pi-writes` — `write_as_pi`.
- `picrophone-socket` — `PICROPHONE_SOCKET_DIR` and the socket-directory ACL
  logic, see "Voice input (`picrophone`, macOS only)" below.
- `launcher-help`, `launcher-args`, `launcher-prepare`, `launcher-voice`,
  `launcher-detached` — the launcher's own cohesive blocks (`--help` text,
  argument handling, the bundle builds plus the `pi`-owned seeding
  (`layer_agent_config_trees`: the optional shared agent tree first, the
  persona's own over it) and `--dry-run` report, the voice helper launch, and
  the generated `--detached` supervisor/wrapper).
- `persona-launch` — applying a persona's launch settings
  (`personas/<name>/launch.json`): `launch_settings_argv` (validation through
  the personas library's `persona_launch_problem` plus the default argument
  list the launcher parses ahead of the caller's), `launch_workdir_default`
  and `launch_secrets_retrieve` (the two steps that run after parsing), and the
  `LAUNCH_*` constants — see "Launch settings" above.

`scripts/lib-common.sh` remains the SOURCE-SIDE aggregator: it `.`-sources the
same libraries, in the same dependency order, resolved from its own directory,
for the standalone harnesses that need them outside an assembled script
(`tests/share-cleanup.test.sh`, and the checks that exercise one helper in
isolation). Nothing in the shipped apps sources it — a library's `#include`
lines are inert when it is sourced, which is why that list has to be the full
dependency order. It deliberately does NOT source `picrophone-socket`: nothing
on a shutdown path may so much as know that directory's name.

Because a library is inlined into several apps, each of its functions carries
`# shellcheck disable=SC2329` ("never invoked") — the app that owns the call
site is not necessarily the one being built.

Where the rest of this document names `scripts/lib-common.sh`'s `<symbol>`, the
definition lives in the `scripts/libs/<subject>/lib.sh` listed above; the
aggregator only re-exports it, so the name still resolves for a standalone
harness.

### The selected stack instance

Every app wrapper exports `PI_STACK_INSTANCE` (`flake.nix`'s `mkStackApp`): the
flake's own source tree, so exactly the stack directory the app was built from.
That value is what makes the stack runnable under any stack-directory name — a
copy installed as `nix/anything-else`, or one invoked through a `github:`/`path:`
flake reference — instead of the literal `nix/agentic-ai-stack` this stack used
to read `personas/`, `gen-profile.sh` and its extension/skill bundles from.
`lib-common.sh` derives the same value from its own location, so a standalone
harness (and `tests/share-cleanup.test.sh` in any layout) agrees with it.

A launch reads stack-owned resources from that instance and from nothing else:
`personas/` (the profile hierarchy and every persona's agent config tree),
`gen-profile.sh`, `lib-common.sh` (the `--detached` wrapper sources it), and the
flake reference `stack_flake_ref` derives for the extension/skill bundle builds.
There is NO checkout lookup: nothing searches the repository for a stack
by directory name or by matching `flake.nix`, so a second stack beside this one —
under any name, even a byte-identical copy — is never read, and a READ-ONLY store
copy (which is what a flake reference builds the apps from) runs every launch
path unchanged. Nothing it reads is ever written, so immutability costs nothing.

Resources that are deliberately repository-wide or host-wide stay as they are
and are NOT derived from the instance: the `helm-repos` library's
`$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts` chart discovery, the
persistent Pi state under `/var/lib/pi`, `/tmp/pi-helm`, and the host secret
locations.

The one tool that rewrites the stack's own source is `update-pi-extensions`
(`extensions/package-lock.json`, `extensions/git-extensions.nix`,
`extra-extensions.nix`). It is not part of the launch path, it keeps its own
checkout-relative behaviour, and it is not covered by any of the above: it does
NOT follow a renamed stack directory.

`--dry-run` reports the resolved tree on its `stack source:` line.
`stack-instance-launch`, `stack-instance-detached`, `stack-instance-source` and
`stack-bundle-reference` (`checks/nix/stack-instance.nix`) pin the resolution
against a monorepo that also holds two other copies of this stack — the name this
stack used to hard-code, and a second name, each with a persona of its own — with
a read-only instance, a working directory outside every copy, the generated
`--detached` wrapper, the source-side aggregator laid out in a fixture tree, and
the bundle references themselves (see "Bundle builds" below).

### Bundle builds

Both runtime bundles come from the selected instance through
`build_stack_bundle` (`scripts/libs/launcher-prepare/lib.sh`), which builds
`$(stack_flake_ref)#<bundle>` and then verifies the output before it is seeded:
`pi-extra-extensions` has to carry its hoisted `node_modules/`, `pi-extra-skills`
at least one `<skill>/SKILL.md`. Anything else is refused with an error naming the
reference and the missing entry — there is deliberately no fallback, because a
stack source tree in an agent dir would quietly replace a launch's extensions and
skills with repository files.

The `path:` scheme in `stack_flake_ref` is load-bearing. A store copy of this
monorepo is a Git work tree, and a SCHEMELESS `<instance>#<attr>` reference inside
one is resolved through that repository: it evaluates against the instance's
source tree and answers with it, so `pi-extra-extensions` resolves to a directory
with no `node_modules` — the reported failure was `--voice` being handed such a
tree as Picrophone.app's parent. `path:` states that the directory IS the flake,
so the attribute comes from it and the answer is the package output. Both bundles
get the same treatment, since one launcher line used to feed both.

### `scripts/ps.sh` (`nix run .#ps`)

Now a single `nono ps` call against the one shared nono state dir (see
"Single nono state dir" above) — no more looping over per-run state
directories.

### `scripts/attach.sh [<name>]` / `scripts/stop.sh [<name>]`

`<name>` is optional on both now (see "Auto-select" above); when given
explicitly it's still validated via `validate_run_name`. Both run `nono
attach <name>` / `nono stop <name>` as `pi`, against the single shared
nono `XDG_STATE_HOME` — `attach.sh` deliberately does NOT require a
`$SESSIONS_ROOT/<name>` bookkeeping directory to exist first (that
directory is transient /tmp scratch — a live session must stay
attachable even if it's been cleaned up by the OS in the meantime).

`stop.sh`, on a successful `nono stop`, first releases every live-shared
path recorded for this run (`share_release`, interactive sudo — skipped
with a note if `$SESSIONS_ROOT/<name>` doesn't exist, since there's
nothing recorded to release in that case), then — ONLY if no other
session is live anywhere, since the nono state dir is now shared — wipes
its contents except `nono/audit` (worth keeping; everything else is
disposable scratch state; see "Single nono state dir" above). This is
also the documented recovery path for a crashed/interrupted
`start-agent.sh` launch whose own teardown never ran. `stop.sh` refuses
outright, before stopping or deleting anything, if a `"<name>-shell"`
session is still running — exit the shell first (see `shell.sh` below).
The approval helper's lifecycle is NOT `stop.sh`'s job: it's owned by the
launcher process (foreground) or the invoking-user wrapper (detached),
both of which stop it once `nono stop` makes the session they're
watching exit.

### `scripts/shell.sh [<name>]` (`nix run .#shell [-- <name>]`)

Opens a separate, interactive `bash -i` inside its OWN nono session
(`"<name>-shell"`), sharing the single, shared nono `XDG_STATE_HOME`
with every other session (so it's labelled alongside them in `nono
ps`/`ps.sh`) and a per-invocation COPY of that run's own `profile.json`
— not a call into `gen-profile.sh` — with only its webhook approval URL
rewritten. This exists because `nono attach` attaches to `pi`'s own TUI
PTY and fails outright for a foreground run ("Session <name> already has
an active attached client").

`<name>` is optional (see "Auto-select" above), except under `--dry-run`,
which always requires it explicitly. Starts its own approval helper (as
the invoking user), so it works whether or not the run's own `pi` session
is still alive. Refuses to start if a `"<name>-shell"` session is already
running — one shell per run. Requires the target run to already have a
`profile.json` under its `$SESSIONS_ROOT/<name>/` bookkeeping dir (i.e.
to have been started at least once via `start-agent.sh`). Re-shares the
run's recorded workdir/`--add`/`--clone` paths for the shell's lifetime
and releases them on exit, but never while the run's own main session is
still live and also shares that path.

**Profile-following**: `shell.sh` reuses the run's own setup, so it reads
that run's `profile-flag` back (see `scripts/lib-common.sh` above),
gates that persona through `persona_require_launchable` exactly as a launch
does, and resolves `PI_CODING_AGENT_DIR` from it via `agent_dir_for` — a shell
attached to a DM run points at `/var/lib/pi/.pi/agent-dm/`, and one attached to
a work run at `agent-work/`. The same persona drives the settings this script
shares with the launcher: it creates `NIX_COMMAND_HOME` only where
`mediatedNix` is on, and it runs `git_author_identity_env` with `--optional`
unless `gitIdentity` is `required`, so a campaign-folder shell only warns about
a missing git identity instead of refusing to start. A run with no
`profile-flag` file falls back to `work`. A shell session never carries voice:
the voice launch helper is
tied to the launcher process that started it, so `/voice` inside a shell
reports the same "relaunch with `--voice`" warning a non-voice session
does. `stop.sh` needs no profile knowledge
at all: nothing in its code
path (stop, release shares, wipe the shared nono state dir) touches an
agent dir.

## Live-share ACLs

`scripts/lib-common.sh`'s `share_grant`/`share_release` share the
invoking user's workdir and every `--add`/`--clone` extra LIVE,
read-write, at their real host path — not a `pi`-owned copy and not an
`agent-stage`-style sync-back:

- **Grant** (`share_grant`): POSIX ACLs on Linux (`setfacl -R -m
  u:pi:rwX`, plus default entries on directories for both `pi` and the
  invoking user); NFSv4-style ACLs on macOS (`chmod +a`, split into
  separate file/directory entries since macOS rejects inheritance flags
  on regular files, and the invoking user's own file entries omit
  `execute` so `access(2)`-based tools like pre-commit's
  `check-executables-have-shebangs` don't see every shared file as
  executable). Plus (`share_ensure_parent_traverse`) a bare traverse
  (`x`/`search`) grant on every parent directory up to (excluding) `/` —
  but only where `pi` can't already traverse it AND the invoking user
  owns it; a parent neither condition covers fails the whole grant
  loudly instead of ever escalating with `sudo`.
- **Checks** (`share_path_check`): every path is checked — refuses `/`,
  the invoking user's own `$HOME`, or a path not owned by the invoking
  user — for ALL paths up front, before granting any of them, so a late
  refusal never leaves a partial set of grants behind. A failure partway
  through a batch releases everything already granted in that same call.
- **Release** (`share_release`): normalizes ownership of anything `pi`
  left behind back to the invoking user (interactive `sudo` by default;
  `--noninteractive` for the detached-mode wrapper, which has no
  controlling terminal), then removes the ACL entries `share_grant`
  added — on the path itself, and on each parent UNLESS some other still-
  live run's own share still needs that parent, or the parent isn't owned
  by the invoking user (nothing of ours to remove there). "Still live" is
  checked via `nono_session_running` against either run's main or shell
  session. Three call sites: `start-agent.sh`'s own foreground `EXIT`
  trap, the detached-mode wrapper once its supervisor returns
  (`--noninteractive`), and `stop.sh` (interactive, the recovery path for
  a crashed launch).
- **`git safe.directory` and author identity**: git gets both through
  `GIT_CONFIG_*` environment variables, never a written `.gitconfig`.
  `git_safe_dir_env` covers ownership: `pi` and the invoking user are
  different uids sharing the same live path, which trips git's "detected
  dubious ownership" guard. `git_author_identity_env` covers identity:
  every sandboxed process's payload runs with `HOME=/var/lib/pi` (see
  "Sandbox `HOME` and the Go toolchain env" above), so the invoking
  user's global config is invisible there and a commit would abort with
  "Author identity unknown" — the invoking repository's effective
  `user.name`/`user.email` are resolved host-side and forwarded. Both
  export `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_*`/`GIT_CONFIG_VALUE_*` pairs
  (appended in that order, so caller-supplied `GIT_CONFIG_*` state is
  never clobbered and the identity entries win), tracked in
  `GIT_SAFE_DIR_ENV_VARS` and threaded through the same `sudo
  --preserve-env` list as everything else. A missing identity is a hard,
  early error in `start-agent.sh`/`shell.sh`, not a deferred commit
  failure — EXCEPT for a DM run, where both scripts pass `--optional`
  and a missing identity only warns (see "Launcher" above).

## Credentials

No secrets live in the repo or the Nix store. Two mechanisms, usable
together:

- Static API keys / third-party secrets: `start-agent.sh --secret
  NAME=VALUE` (repeatable) or `PI_SANDBOX__SECRET__<NAME>` host env vars
  — see "Launcher" above for how they reach the sandboxed process without
  ever appearing in argv. Both spellings land in the sandbox under the
  bare `<NAME>`, and each name is allow-listed into that launch's
  generated profile (`environment.allow_vars`) so nono's own environment
  filter doesn't strip it — names only, never values.
- OAuth: there is no separate login flow or flake app. Run
  `start-agent.sh` (or the `start-agent` host wrapper in `nix/scripts`) normally and trigger
  `pi`'s own `/login` command
  inside that session; `auth.json` is written straight into that
  persona's persistent `PI_CODING_AGENT_DIR/auth.json`, which persists
  across
  every future launch of that persona (and every `--name`) since that
  directory is never deleted (see "Fixed agent dir" above). An older,
  now-unused `/var/lib/pi/login`/`/var/lib/pi/auth` cross-session OAuth
  store from a previous design is no longer written to or read from
  anywhere in this stack and can be deleted.

  Sharing one login across personas: `/var/lib/pi/.pi/auth.json`
  is the ONE shared OAuth store, and a persona whose `runtime.json` sets
  `"auth": "shared"` (the default, and `dm`'s setting today) points at it.
  A persona with `"auth": "local"` (`work` today) keeps its own
  `agent-<persona>/auth.json` exactly as it always has (pi writes it in
  place), so an existing work login is untouched. For a shared-auth
  persona, `seed_shared_auth_link` in the launcher makes
  `agent-<persona>/auth.json` a symlink to that shared file, creating the file
  first if it doesn't exist (pi-owned, mode 0600, holding an empty JSON
  object so the first read is valid JSON). If that `auth.json`
  already exists in any form — notably a real file from a login done
  before the shared store was introduced — it is left alone and no
  symlink is created: a pre-existing credential always wins, and nothing is
  ever merged, rewritten, deleted or logged.

  The stack never touches an existing work installation: its `agent/` tree
  keeps its state, and the ONE symlink `agent-migrate-persona-state`
  (`nix/scripts`) creates — `/var/lib/pi/.pi/agent-work -> agent` — is what
  makes the standard name reach it, created by hand before that
  installation's first launch of this version (see [README.md](README.md)).
  There is deliberately no legacy-path alias and no migration code in this
  stack.

## Configuration bundling

Each persona's `agent/` tree is a 1:1 mirror of its own
`PI_CODING_AGENT_DIR` — `personas/work/agent/` mirrors `~/.pi/agent/`
(`settings.json`, `AGENTS.md`, `agents/*`, each extension's
`config.json`), and `personas/dm/agent/` mirrors the same tree
for the DM persona (minus `agents/` and
`subagents-worktrees.json`, which that persona does not use). See
[personas/work/agent/README.md](personas/work/agent/README.md) and
[personas/dm/agent/README.md](personas/dm/agent/README.md)
for the file-by-file breakdown. Every launch of `start-agent.sh`
layers the PERSONA's `agent/` directory (via a tar-pipe copy, so it never
needs to be `pi`-readable in place) onto that persona's
`PI_CODING_AGENT_DIR`, on
top of the `pi-extra-extensions`/`pi-extra-skills` build outputs already
copied there and of the optional `personas/shared/agent/` layer beneath it
— the SAME bundle for every persona, since the persona
difference is configuration-layer only (do not build reduced bundles).
What every persona shares -- the nono base, the web-search config and the
shared agent config files --
lives beside the persona directories in `personas/shared/`.
**Config only, never a secret** — edit the SOURCE under
`personas/<persona>/agent/`, never a deployed copy.

`personas/work/agent/extensions/nono-sandbox/index.ts`,
`personas/work/agent/skills/nono-sandbox/SKILL.md` (and their identical
`personas/dm/agent/` copies — the denial UX is persona-independent, so the
DM tree ships the same files byte-for-byte) detect a nono sandbox denial
(`NONO_CAP_FILE`, tool-result error patterns) and tell the agent to ask
the user to relaunch with `start-agent.sh --add <path> --name
<same-session-name>` then `pi --resume` — never to run `nono run --allow`
or draft its own profile, since the untrusted `pi` user has no business
applying its own sandbox policy.

### Model configuration: `settings.json`, `models.json`, the failover router

`settings.json`'s `defaultProvider`/`defaultModel` select
`codex-failover/auto` for the work persona (the DM persona keeps
`ollama-cloud/glm-5.3-flash`), and `enabledModels` scopes startup
selection plus `/model` cycling — patterns are `provider/id`, resolved
against the available catalogue at startup.

`models.json` is the agent dir's own catalogue layer over the built-in
providers: `personas/shared/agent/models.json` adds the `bbd-local` provider
(llama.cpp on `big-boi-desktop.lan:8010`), whose `apiKey` is
`$LLAMA_API_KEY` environment interpolation rather than a value. It is the
one copy both personas receive — the launcher's `layer_agent_config_trees`
copies it out of the shared layer before the persona's own tree, so a
persona that needs a different catalogue overrides it by carrying a
`models.json` of its own. Pi re-reads it when `/model` is opened.

A dispatch that needs a different model from its template gets it written
into its own agent file, never passed at dispatch time: `IMPLEMENT` and
its per-dispatch copies carry `locked: true`, and Pi ignores a
dispatch-time model override for a locked agent, so `subagent`'s own
`model` parameter changes nothing there. `agent-plan-create --model <id>`
is the supported route. It validates `<id>` against its allow-list
(`ollama-cloud/deepseek-v4.1-flash`, `bbd-local/qwen3.5-35b-a3b`) before
allocating a slot, then rewrites only `.model` in
`${agents_dir}/IMPLEMENT-<n>.md`, keeping the lock and the permission
rules, and leaves the base `IMPLEMENT.md` alone. `bbd-local` is
deliberately outside `enabledModels` (it is not part of `/model`
cycling), so pinning a dispatch to `bbd-local/qwen3.5-35b-a3b` is how that
model gets used at all. The script's list is the source of truth for what
is pinnable; see nix/scripts IMPLEMENTERS.md's "Agent dispatch scripts"
section for the validation and cleanup rules.

`personas/work/agent/extensions/codex-failover-router/index.ts` is a LOCAL Pi
extension (auto-discovered at `extensions/<name>/index.ts`, so no
settings entry is involved) that registers exactly one VIRTUAL model,
`codex-failover/auto`. It is routing logic, not a provider, so it never
appears in `models.json`. The properties that make it correct:

- **Router state** (`{ fallbackUntil }`, epoch seconds) rides the
  session branch through the value `route()` returns, so it survives
  compaction and follows forks and resumes. A returned state object is
  stored before the request is sent, which is why only a real transition
  (open the window, clear it) returns a new one.
- **Zero primary contact while a window is open** — the open-window
  check runs before any sticky/`previous` handling, so continuation and
  tool-follow-up requests inside a window also go to the fallback.
- **One failed probe per window** — an expired window is not retried on
  a timer. The next user turn routes to the primary and returns cleared
  state; if that fails, the following `retry` carries the failed
  assistant message, whose `errorMessage` is parsed for the window
  length (5 hours when it states none), and the request is answered on
  the fallback.
- **Credential degradation** — `ctx.modelRegistry.find()` returns a
  catalogue entry whether or not its provider has credentials, so both
  candidates are gated on `hasConfiguredAuth()`, and a side without
  credentials simply stops being a candidate (fallback-only or
  primary-only operation).
- **Per-request lookups** — the physical models are resolved inside
  `route()`, never at registration: the `ollama-cloud` provider is
  contributed by the `pi-ollama-cloud` extension in the shared bundle
  and its load order relative to this extension is not guaranteed.

Nothing in either file holds a credential: the Codex side is Pi's own
`auth.json` OAuth, the Ollama Cloud side its API key, and `bbd-local`
resolves `$LLAMA_API_KEY` from the sandbox environment at request time
(see "Credentials" above).

### Message inbox (`message-inbox`)

`personas/work/agent/extensions/message-inbox/` is the receiving half of the
host→agent handoff described in [README.md](README.md)'s "Message inbox"
section: the fixed directory `/tmp/pi-agent-messages`, one file per
message, filename as header, UTF-8 contents as body. It is discovered
automatically (`extensions/<name>/index.ts`, no settings entry) and is
wired into the WORK tree only — `personas/dm/agent/` does not carry it, so
a DM session never watches or consumes host messages.

Two files, split by testability rather than by taste:

- `inbox.mjs` — all of the logic, as plain JavaScript with no imports
  beyond `node:fs`/`node:path`, so the `message-inbox` fixture check can
  drive it with `node --test` and no TypeScript toolchain.
- `index.ts` — the Pi wiring only: create an inbox on `session_start`,
  forward each message to `pi.sendMessage(message, DELIVERY)`, route
  error reports to `ctx.ui.notify` (or stderr without a UI), and stop
  the inbox on `session_shutdown`.

Properties that make it correct:

- **The directory is validated, never trusted, and the expectation is
  pinned.** Owner must be the session's own uid, group the `pi` group
  (`INBOX_GID`, gid 10001 on both platforms — `users.groups.pi` in
  nix/mono-flake, deliberately NOT the process's egid, which on macOS is
  typically `wheel`), and the entry must not be a symlink. Permissions are
  compared on the `0770` bits only: owner and group `rwx`, nothing for
  others. Setgid is requested on creation (`INBOX_MODE` is `2770`) so entries
  producers create stay group `pi`, but it is never required — several
  platforms and filesystems do not keep it, and the boundary does not depend
  on it.
- **A missing directory is created with the pinned group and mode
  explicitly.** `mkdirSync`'s mode is masked by the umask and its group comes
  from the process, so creation is followed by a group change when the gid is
  not already `pi` and an unconditional `chmodSync` — otherwise a `0022` umask
  would silently drop group write, and a macOS session would hand the
  directory to its own primary group. If the process is not allowed to set
  the `pi` group, the failure is reported instead of accepting the wrong
  directory.
- **Only an empty directory the session owns is taken over.** A directory
  that exists but fails validation is corrected (`chown` to the pinned gid,
  `chmod` back to `2770`) and announced with a warning when — and only when —
  the session owns it and it is empty, so nothing another writer planted is
  adopted with it. A directory owned by another uid, or one with anything in
  it, is reported and NOT repaired, and no watcher is started over it;
  repairing it would mean writing into a directory whose ownership the
  session does not control.
- **Only non-hidden regular files are messages.** Entries come from
  `readdir` with `withFileTypes`, so hidden temporary files
  (`.<name>`, the producers' in-progress state), directories, FIFOs and
  symlinks are all skipped without ever being opened; nothing is read
  through a symlink, and nothing outside the directory is touched.
- **Publication is atomic by protocol, and reads are stability-checked
  anyway.** Producers write a hidden file and `rename` it to a unique
  non-hidden header, so an observed non-hidden file is complete. As
  defense against a non-conforming producer, every read is bracketed by
  `lstat` and abandoned (`ino`/`size`/`mtimeMs` unchanged across the
  read) if anything moved, leaving the file to the next event instead of
  delivering a torn body.
- **One delivery per header.** A header this session has already handed
  to Pi — or given up on — is never handed over again, so a burst of
  watch events cannot duplicate a message.
- **Removal only after delivery.** The file is unlinked after
  `pi.sendMessage` returned; a rejected send leaves it in place (so the
  next session can still try) and reports the failure once, and a
  delivered-but-unremovable file is reported while still counting as
  handled for this session.
- **Deliveries are custom messages.** `customType: "message-inbox"`,
  `display: true`, and content that states the message was written by a
  `pi`-group producer and is NOT from the human operator, so nothing can
  be mistaken for authenticated user input. `sendUserMessage` is
  deliberately unused.
- **Delivery options are `{ triggerTurn: true, deliverAs: "steer" }`.**
  Together they start a run when the session is idle and queue the
  message behind the current turn's tool calls when it is busy.

Limits it does not attempt to hide (also in README.md): delivery is
best-effort, not a queue. Events missed while no session runs are not
replayed on the next start beyond the initial scan of whatever is
present, there is no session routing, and two sessions watching the same
directory can both receive (and race to remove) the same file.

## Permission model (Pi-level)

`@gotgenes/pi-permission-system`
(`personas/work/agent/extensions/pi-permission-system/config.json`, and the DM
tree's own copy under `personas/dm/agent/`) provides
pattern-based allow/ask/deny rules for `edit`/`write`/`read`/`bash`. This
is a guardrail on top of the real boundary described above, not a
substitute for it — see "Threat model" above.

Rules are last-match-wins within a surface (see the extension's own
`docs/configuration.md`), which is why every exception in the `bash`
block sits AFTER the broad rule it overrides — e.g. the exact
`"git status": "allow"` on the work/planning persona follows the
`"git *": "deny"` catch-all. That one grant exists because the planning
(and dispatching) session must check whether the tree is clean before
calling `agent-stage`, which refuses a dirty tree with a generic error;
`git` is otherwise denied outright there, so the check was
unreachable-by-design until a failed stage reported it. It is
DELIBERATELY the exact string `git status` and nothing more: no flags, no
subcommand variants, so `git status --short` still falls through to the
`git *` deny. Like everything under `config/`, it reaches the sandbox
only through the launcher's per-launch seeding, i.e. the change takes
effect at the NEXT session launch — a running session keeps the config it
was started with.

The DM copy starts from the work copy and differs only where the persona
does: its Nix-tooling bash allows (`statix`, `nixfmt`), the `nixos-managing`
skill allow and the planning persona's `git status` exception are pruned
(that persona neither evaluates Nix/Helm charts nor dispatches plan
implementations, so it has no tree to preflight), and its `path_write`
agent-dir entries point at `/var/lib/pi/.pi/agent-dm/...` so a DM session
can never be granted writes into the work persona's agent tree. Keep any
other rule change in sync between the two unless the difference is itself
persona-specific.

## Extensions build (`extra-extensions.nix`)

`extra-extensions.nix` builds `pi-extra-extensions` from
`extensions/package.json` + `package-lock.json` (npm, resolved through
`buildNpmPackage`'s fixed-output npm cache) and
`extensions/git-extensions.nix` (pinned `fetchFromGitHub`); see
[extensions/README.md](extensions/README.md) for the add-an-extension
workflow. Four post-processing steps happen at BUILD time and are easy to
miss:

- **Native binaries** — opt-in `autoPatchelf` per extension
  (`autoPatchExtensions`), Linux only; see the file's own header.
- **Runtime libraries** — `package.json` is the manifest for pi extensions, but
  a patched extension may import a plain npm package (picrophone's
  `acknowledgments.mjs` parses YAML). Such a dependency is named in
  `runtimeLibraryDeps`: it stays a declared, resolved dependency so the shared
  `node_modules` carries it, and it is filtered out of the flat `$out/<dir>/`
  copies AND out of `packagesListFragment`, so pi neither discovers it as an
  extension nor tries to load it as a package. The list is exported and pinned
  by the `extension-runtime-libraries` check, which also proves the bundle has
  the package in `node_modules` and no flat copy of it.
- **Source patches** — an npm-published extension's shipped TypeScript runs
  untranspiled (`package.json`'s `files` ships `src/` and nothing is built),
  so a small behavioural fix can only be applied by patching the RESOLVED
  package. Those patches live in `npmExtensions`' `installPhase`, AFTER
  `node_modules` is copied into `$out` — i.e. entirely post-cache, so neither
  `npmDepsHash` nor the lockfile changes when a patch is added or edited
  (only a real dependency change moves them). Each patch is paired with a
  `grep -Fq` assertion against the patched text in the same phase, so an
  extension version bump that rewrites the patched file fails the build
  loudly instead of silently dropping the patch — when bumping a patched
  extension, re-verify the `substituteInPlace` needle against the new
  source. Note the inserted TypeScript block in `installPhase` is indented
  two spaces deeper than its final position, because Nix strips the phase's
  own indentation from every line of the string.
- **Patch discovery** — the patches themselves are files under
  `extensions/patches/<extension>/`, and `extensions/patches/default.nix`
  discovers BOTH levels from the filesystem: the patch directories (by name)
  and each directory's `NN-<words>.sh` fragments (by name; the exactly-two-digit
  prefix is what makes lexicographic order the execution order). Nothing in
  `extra-extensions.nix` names a directory, a fragment or a module. Each
  directory is itself a module — a function `{ lib }` returning
  `{ install ? [ ]; passthru ? { }; }` — and a `<words>.mjs` module file derives
  its two names from its own file name: the shell variable
  `<EXTENSION>_<WORDS>` and the passthru export `<extension><Words>`. The
  assembly assigns every module variable before the directory's first fragment
  (so a fragment `cp`s its module from a variable and the store path stays a
  real build input), then the fragments, then the module's own `install` lines.
  A malformed module, a fragment name outside `NN-<words>.sh`, an unexpected
  regular file in a patch directory (a `*.yaml`/`*.yml` data file is the one
  exception: it is accepted and ignored, deriving neither a shell variable nor a
  passthru export), and a duplicate passthru export (a module re-declaring the
  name its own module file derives, for instance) are each an evaluation error,
  never a silent skip or override. The
  `extension-patch-discovery`, `extension-patch-validation` and
  `extension-patch-exports` checks pin all of that against fixture trees under
  `checks/fixtures/` and against the real tree; the phase's own build behaviour
  is covered by the aggregate building `pi-extra-extensions` itself.

Current patch: `@gotgenes/pi-subagents-worktrees`. Its `cleanupWorktree()`
stages a subagent worktree with `git add -A`, which respects `.gitignore`;
this repo gitignores `.agent/` (agent-validate's bookkeeping), so
`.agent/validated.json` never reached the committed branch — and
`agent-stage` reads that artifact FROM the branch, so its checks could never
pass. The patch force-adds `.agent/validated.json` right after `stageAll()`,
tolerating its absence (a no-changes worktree is removed without
committing, so it has no branch at all).

Further patches cover `picrophone`'s launch and its playback, see "Voice input
(`picrophone`, macOS only)" below. Their payloads are the
`picrophoneOpenDiagnostics`, `picrophoneVoiceLaunch`,
`picrophoneTtsDiagnostics` and `picrophoneTtsPlayback`
module texts written beside `mac.ts` as `open-diagnostics.mjs`,
`voice-launch.mjs`, `tts-diagnostics.mjs` and `tts-playback.mjs` — each a
committed `.mjs` file in `extensions/patches/picrophone/` rather than a string
in a `.nix` file, because a flake's git source carries exactly the tracked
files and their text is what the checks run. `mac.ts` itself only gets
one-line `substituteInPlace` edits, asserted the same way.

`picrophone`'s dependency tree also has one lockfile-level special case, but it
belongs to `package-lock.json`, not `installPhase`: 0.10.3 declares an
optional dependency on `picrophone-win32`, which was never published, so
regeneration cannot resolve it and drops it while `npm ci` refuses a lockfile
without it. The lockfile therefore carries a `{ version, optional: true }`
placeholder at `node_modules/picrophone/node_modules/picrophone-win32` (no
`resolved`/`integrity`, so the npm cache — and `npmDepsHash` — never include
it), and `scripts/update-pi-extensions.sh` re-adds it after every
regeneration. `picrophone-darwin` needs no such treatment: it is a normal
os-gated optional dependency, so it installs on Darwin and is skipped
elsewhere. This is deliberately picrophone-specific rather than a general
optional-dependency workaround; see
[extensions/README.md](extensions/README.md) "`picrophone` (voice) and its
win32 placeholder".

### Voice input (`picrophone`, macOS only)

`picrophone` is pinned like any other npm extension
(`extensions/package.json`, 0.10.3). Upstream resolves its helper app through
the `picrophone-darwin` optional dependency, which npm installs only on
macOS. Two packaging rules exist for it in `extra-extensions.nix`, both
name-keyed so a version bump needs no other change:

- `linuxOmittedExtensions` skips the flat `$out/<dir>/` copy on Linux, so
  `pi` never discovers `/voice` there (there is no Linux implementation). The
  dependency stays declared on every platform, which keeps ONE lockfile and
  ONE `npmDepsHash`: Linux builds resolve it into the shared `node_modules`
  and never surface it. Add a name here rather than making `package.json`
  platform-dependent.
- `trimImmuneDirs` excludes `picrophone-darwin` from the `.d.ts`/`.map` trim,
  because it ships a code-signed `Picrophone.app` and removing files from a
  signed bundle invalidates the signature — which is also what the macOS
  microphone/speech TCC grants are tied to.

Both lists are exported from `extra-extensions.nix` and pinned by the
`picrophone-platform-gating` check, since a Linux bundle cannot be built on
Darwin to prove the gating works.

**Executable modes** (`picrophone-darwin/bin/picrophone` and
`Picrophone.app/Contents/MacOS/Picrophone`): the build output is correct —
Nix normalizes both to `0555`, and `$out/node_modules` is deliberately
`chmod -R u+w`'d before the patchelf/trim steps, which never touches exec
bits. The mode is lost at DEPLOYMENT instead: the launcher's seeding copy
used `cp -r --no-preserve=mode`, and `--no-preserve=mode` creates each
destination file with the default `0666`/`0777` masked by the umask, so
`pi`'s `022` produced `0644` files (and `0755` directories) from `0555`
sources. A plain copy over an EXISTING destination also keeps whatever mode
that file already had, so once a bad seed happened, every later reseed left
the flattened mode in place. The extension then starts, sees both paths via
`binariesExist()` (`existsSync`), and fails at `execFile(BIN, ["version"])`
with `EACCES` → `picrophone: failed to read version; rebuild the binary.`
Seeding now goes through `start-agent.sh`'s `seed_bundle_as_pi`, which copies
with `cp -R --preserve=mode` (carrying the exec bits onto both new and
already-existing destination files) and then `chmod -R u+w` to restore owner
write on the read-only store copy, so the next launch can reseed it in place.
It `chmod -R u+w`'s the destination once BEFORE the copy as well, so a
destination left read-only by an interrupted earlier seed cannot block it.
Modes are not covered by a Mach-O code signature, so `Picrophone.app` stays
signed and its TCC grants stand. `extension-bundle-modes` pins the artifact
modes (Darwin only — `picrophone-darwin` is os-gated) and runs that same
function, extracted from the launcher, hermetically over a store-like source
over a destination that already lost the exec bit.

**Startup diagnostics.** A launch hands the app to the host helper, which runs
`/usr/bin/open` and answers with its outcome, and Picrophone.app calls back over
the socket afterwards, so a refusal or an app that never dials back left voice
mode on "starting…" with nothing said. `extra-extensions.nix`'s
`picrophoneOpenDiagnostics` — written beside `mac.ts` as `open-diagnostics.mjs`
— turns exactly one of those signals into a single `warn` notification: a failed
launch request (with its bounded reason), or nothing connecting within
`OPEN_CONNECT_TIMEOUT_MS` (30s).
That path also closes the socket server and unlinks the `.sock`, so a failed
launch leaves nothing behind to talk to. `connected()` and `stopped()` cancel
the timeout and silence every later event, so a normal `open` exit, a
`/voice` off, or a session shutdown never reads as a failure. The diagnostics
module is pure — mac.ts injects the clock — which is what makes it testable
without a process or a socket. The extension's own log
(`/tmp/picrophone-ext.log`) records STT message TYPES plus each tts child's
exit code and signal: transcripts and audio never reach it.

**Playback diagnostics and the host-helper playback.** A reply is spoken by `picrophone tts`, whose process runs on the HOST: the sandbox cannot reach macOS audio (`tts say`/`tts av` are silent as `pi` while audible as the invoking user), so `speak()` no longer spawns it. `extra-extensions.nix`'s
`picrophoneTtsPlayback` — written beside `mac.ts` as `tts-playback.mjs` — sends
one authenticated `{token, tts: {text, engine, voice}}` request to the same
helper socket the launch uses and keeps that connection open until the audio has
finished, so the helper's answer IS the playback's outcome. `mac.ts` drives the
returned handle exactly like the child it replaced (`stdin.end(text)`,
`close`/`error`, `kill`), which is what keeps `SpeakHandle.done` and barge-in
sequential: `done` resolves only when the host answered, and `kill()` closes the
socket, which the helper treats as a hang-up and answers by killing the
process group it started. There is deliberately no direct-spawn fallback; a
session without `--voice` reports the actionable warning instead. The text is
never in argv, never in the helper's environment, never in a log line and never
in an error.

A playback that produced no audio used to say nothing, because the old
in-sandbox child had its stderr discarded and every ending counted as a reply
that had played. `extra-extensions.nix`'s `picrophoneTtsDiagnostics` — written
beside `mac.ts` as `tts-diagnostics.mjs` — still turns exactly one such signal
into a single `warn`: the host's nonzero exit status, an unexpected signal, a
helper refusal or timeout, or the safety timer's own timeout, each quoting the
engine plus a bounded, scrubbed stderr tail (the helper hands back no synth
output at all, so in practice the tail is empty).
The sink travels through `SpeakOptions.warn` — `protocol.ts`
declares it, `tts/system.ts` and `tts/qwen.ts` pass it on, and `index.ts` is the
one place that owns a UI, so it answers with `ctx.ui.notify(…, "error")`.
`exited(0, …)` and `stopped()` (barge-in, `/voice` off, session shutdown) settle
the run without a word, and every later event on a settled run is inert, so one
playback can never produce two warnings. The text handed to the synth is never
logged: `redactSpokenText()` is built from it up front and replaces the whole
text, its whitespace-collapsed form and each of its lines with `[spoken text]`
before stderr is buffered, so the log file and the notification stay free of
it. Both modules are pure — mac.ts injects the sinks and the safety bound — which
is what makes them testable without a process.

**Wake phrases, the system voice, the thinking acknowledgment, and follow-up
speech.** Five more module payloads beside `mac.ts` (`wake-phrases.mjs`,
`voice-config.mjs`, `ack-timer.mjs`, `acknowledgments.mjs`,
`follow-up-window.mjs`) hold the decision logic `index.ts` is patched to call,
so each stays pure and runs under `node --test` in its own check:

- `wake-phrases.mjs` gates every final transcript. `detectWake(text, phrases,
  mode)` returns `{heard, phrase, rest}`, where `rest` is the speaker's own words
  after the phrase: `mode: "start"` is a fresh utterance (`^`-anchored, whole
  words only, punctuation-insensitive, so an ordinary sentence that merely
  mentions the phrase is not an utterance), while `mode: "anywhere"` is a
  transcript captured over our own playback, where the echo garbles whatever
  precedes the phrase. Phrases are normalized (lowercase, single spaces, no
  surrounding punctuation), de-duplicated, capped at four of 40 characters, and
  default to `["jarvis"]`. The bare control words deliberately sit BEFORE the
  gate in `index.ts`, so `stop`/`cancel`/`wait` and `mute`/`unmute` keep working
  without a wake phrase, and the gate only ever decides spoken input. `/wake`
  sets the phrases for the session (`wakeOverride`); otherwise `picrophone.json`'s
  `wake.phrases` are re-read per utterance, which is what makes a config edit
  apply without restarting voice mode.
- `voice-config.mjs` resolves `tts.system.voice`, `tts.system.rate` and the wake
  phrase list out of a parsed `picrophone.json`. It never trusts the schema: both
  sections are OPTIONAL, so a file written before they existed keeps working (the
  `version` field is not what gates them), and an unusable value falls back
  instead of failing a session. The voice is `DEFAULT_TTS_VOICE`
  (`com.apple.voice.compact.en-GB.Daniel`, the compact en-GB voice installed on
  the host) whenever the file names none — a missing field, a blank string and a
  non-string all resolve to it rather than to whatever the engine would pick —
  and a configured `tts.system.voice` always wins, which is the only override
  path (there is deliberately no `/voice` picker). The rate is a FACTOR of the engine's own default
  speaking rate, never a rate in any engine's units: default `1.3`, accepted in
  `0.5`–`2.0`, the same window the host helper enforces, which
  `picrophone-voice-settings` cross-checks in both languages. Only `av` and `say`
  have a rate at all, so `describeVoiceSettings(settings, engine)` names the
  engines a rate does not reach instead of letting a `qwen` or `auto` session read
  as paced.
- `ack-timer.mjs` replaces upstream's looping hum with ONE spoken acknowledgment
  per thinking turn: `createAcknowledgment({phrases, delayMs, random,
  acknowledge})` schedules at 2s, fires only if nothing has spoken yet, and
  settles once, so a reply that speaks first, a turn that ends, a barge-in and
  `/voice` off all cancel it silently. `notice(phrases)` swaps the pool a
  PENDING acknowledgment draws from — a second message arriving inside the two
  seconds changes what is being acknowledged without restarting the timer — and
  is inert once the acknowledgment settled, so a late message never starts a
  second one. `index.ts` starts it from `agent_start`, cancels it from
  `enqueueSpeak`/`drainSpeak`, `handleStop`, `stopVoice` and `agent_end`, and
  speaks the phrase through the ordinary reply queue — which is what serializes
  it against the reply and lets a barge-in kill it like any other playback. No
  `cues.hum()` call is left in `index.ts` (the provider API stays, unused,
  upstream's own).
- `acknowledgments.mjs` is which phrases that acknowledgment may say, loaded
  from YAML. `acknowledgments.yaml` ships in `extensions/patches/picrophone/`
  and the patch installs it beside the module in the bundle (the only payload
  that is data rather than code — `patches/default.nix` accepts and ignores
  `*.yaml`/`*.yml`, so nothing installs one implicitly and no shell variable is
  derived from it). A persona's own `PI_CODING_AGENT_DIR/acknowledgments.yaml`
  is layered over it: a section it states replaces that section, one it omits is
  inherited, and the file is never created or rewritten. Rules are ordered and
  the first match wins: `message_type` is the message's role for a user message
  and a custom message's own `customType` (`message-inbox`), and an optional
  `contains` is a case-insensitive substring of the text. With no rule matching,
  a text whose last non-whitespace character is `?` takes the `question` pool
  and everything else the `period` pool. `describeMessage()` reads an inbox
  message's `details.body`, never the generated envelope around it, and returns
  null for anything that is not an incoming message, so an assistant message can
  never retarget a pool. `createAcknowledgments().resolve(message)` re-reads both
  files on every call, which is what makes an edit apply without a restart, and
  returns `{phrases, problem}`: validation is strict enough to reject an unknown
  key or an empty pool by name, and the problem string carries the file and the
  YAML error's first line only — never the incoming message and never a phrase.
  `index.ts` reports a changed problem once and falls back to the shipped pools,
  and to `ACK_PHRASES` when the shipped file is unusable too. The retarget is
the PRIMARY path, not a defensive extra: pi's agent loop emits `agent_start`
BEFORE the starting message's `message_start`, so the pool `start()` resolves
is the previous turn's and the message that starts the turn retargets it a
moment later — the acknowledgment has not fired (2 s) by then. A steered message
is picked up mid-turn and retargets the same way when a turn is still under two
seconds old, and `lastResort` keeps the pool non-empty so the timer is always
schedulable.
- `follow-up-window.mjs` is when the wake gate lets ordinary speech through.
  Answering a reply back is the common next utterance, so for
  `FOLLOW_UP_WINDOW_MS` (60s) after a reply's playback finished an utterance
  needs no wake phrase. `createFollowUpWindow({windowMs, ...})` exposes
  `arm`/`close`/`isOpen` only — it knows nothing about replies, which is what
  keeps the policy in one place: `index.ts` arms it from the two points where a
  reply's playback finishes with the turn handed back (`drainSpeak`'s
  empty-queue transition off `speaking`, and `agent_end`'s nothing-queued
  branch), and both arm points are guarded by `replySpoken`, set only when
  `enqueueSpeak` queues an item as a `"reply"`. The acknowledgment is queued as
  `"acknowledgment"`, so a turn that only acknowledged never opens the window.
  Every arm restarts the minute (one timer, never stacked) and a generation
  counter makes an expiry that outlived its window inert, so a stale timer can
  neither close nor report the window that replaced it. `agent_start`
  (a new turn, including the one a follow-up starts), `handleStop` (a barge-in)
  and `stopVoice` (voice off or session shutdown) close it. The gate itself only
  changed shape: a transcript with no wake phrase is delivered verbatim when
  `isOpen()`, and ignored as before otherwise, so `stop`/`mute` (decided above
  the gate), the muted/echo branch that needs a wake phrase anywhere, and mute
  as a whole are untouched. The post-playback echo tail still applies, so the
  first ~0.7s of the minute are echo-suppressed rather than follow-up-ready.

The voice and the rate travel exactly like the text: `SpeakOptions.rate` ->
`system.ts` -> `speak()` -> `requestTtsPlayback({..., rate})` -> the helper's
`tts` request, which validates the factor against `ttsRateMin`/`ttsRateMax`
(`0.5`–`2.0`) and hands it to `nativeRate(engine, factor)` — the one place the
factor becomes the units an engine actually takes. `av` takes an absolute
`AVSpeechUtterance` rate: the factor times `avDefaultRate` (`0.5`), rounded to
three decimals and clamped to the `0`–`1` macOS accepts, so the default `1.3`
reaches the binary as `--rate 0.65`. `say` takes whole words per minute: the
factor times `sayDefaultWPM` (`175`), so `1.3` arrives as `--rate 228`. `qwen`
has no rate control, and an `auto` or unpinned engine may resolve to one that has
none, so those requests carry no `--rate` at all and the helper logs that the rate
was left at the engine's default — a playback never reads as paced when it is
not. `--voice` and `--rate` are the binary's own options, so nothing here writes
a macOS-wide voice setting: the resolved voice (a configured `tts.system.voice`,
or `DEFAULT_TTS_VOICE` when the file names none) is one flag on this session's
own synth. Auditioning is a host-side command in README.md
rather than a hardcoded choice, because which voice is best is not a decision
this stack should pretend to make; the default is the compact en-GB `Daniel`
voice installed on the host.

**The one socket grant.** `pi` binds the socket the app connects to
(`tmpdir()/picrophone/stt-<pid>-<time>.sock`), and Seatbelt treats a pathname
AF_UNIX `bind(2)` as a NETWORK operation: `/tmp` being read-write says nothing
about it, and the extension logged `listen EPERM` binding that path while the
same bind succeeded as `pi` outside nono. So the shared base carries

```json
"filesystem": {
  "unix_socket_dir_bind": [
    { "path": "/tmp/picrophone", "when": "macos" }
  ]
}
```

Four properties make that the narrowest form that can work, and the
`work-profile`/`dm-profile`/`profile-inheritance`/`picrophone-socket-dir`
checks pin them:

- `unix_socket_dir_bind`, not `unix_socket` — the filename is generated at
  runtime (`stt-<pid>-<time>.sock`), so no exact path can be named in advance.
- `_dir_bind`, not `_subtree_bind` — sockets live DIRECTLY in the directory;
  the recursive variant would also grant anything an attacker could create in
  a subdirectory.
- `when: macos` — picrophone has no Linux implementation, and the Linux
  profile stays exactly as it was.
- both personas — the extension bundle is shared, so whichever persona runs
  can reach `/voice`. The grant therefore lives ONCE, in the shared base, and
  neither persona file may re-declare it (`profile-inheritance` refuses that:
  re-declaring a key replaces the base's, which is how a second, wider entry
  would get in).

It implies read-write on that one directory, which both profiles already had
for all of `/tmp`; it grants no new path reach, and it is not a
TCC/LaunchServices grant.

**Directory preparation.** Because `/tmp` is world-writable, `start-agent.sh`
creates `/tmp/picrophone` (macOS only, both personas) as `pi`-owned mode
`0700` before nono starts — a directory another user created first would let
them connect to the socket the extension binds. A foreign-owned directory is
reported and left alone rather than chmod'd: `pi` then cannot bind in it,
which fails closed, and removing it is a human decision. The launcher's
`PICROPHONE_SOCKET_DIR` and the profiles' grant path must stay equal, which
`picrophone-socket-dir` cross-checks.

**The invoking user's two ACL entries.** `0700` excludes the one client that
has to connect: Picrophone.app runs outside the sandbox in the invoking user's
GUI session, so `connect(2)` on a `pi`-owned `0700` directory fails `EACCES`
for a non-owner. When (and only when) the launch carries
`--voice`, `prepare_picrophone_socket_dir` therefore makes the
directory carry exactly two ACL entries for the invoking user:

- `user:<invoker> allow search` — traversal.
- `user:<invoker> allow write,file_inherit,only_inherit` — an inherited `write`
  ACE on the children `pi` creates there, and nothing on the directory itself.
  The app needs `write` on the socket to connect; a `search` entry alone was
  measured to still fail `EACCES` on the host.

Both go through `sudo -u pi /bin/chmod` — `pi` owns the directory, so it is the
only identity that can rewrite its ACL without root — and inspection uses
`sudo -u pi /bin/ls -lde`, whose ` N: <principal> allow|deny <perms>` lines are
the format the launcher parses. Absolute `/bin` paths deliberately: the GNU
variants on PATH have no `-a`/`+a` and no ACL view.

Properties the launcher enforces, and `picrophone-socket-acl` pins:

- **Idempotent, never cumulative.** If the invoking user's entries already
  normalize to exactly those two, nothing is run at all. Otherwise every
  entry for that user is deleted (by descending index) and the two are
  re-added, so a repeat launch cannot duplicate entries and a stale, wider
  grant of that user's cannot survive. Other principals' entries are never
  touched.
- **Fails closed on anything else.** An `allow` entry for any principal other
  than `pi` and the invoking user that grants traversal (`list`/`search`/
  `execute`), a write-ish permission, or inheritance into children makes the
  launcher refuse to modify the directory. A file-inherit entry applies to
  future children generally, which is only acceptable because the directory is
  dedicated to this one socket. A directory that is not `pi`-owned, or a
  symlink at that path, is refused too (checked before anything is touched).
  Deny entries grant nothing and are preserved.
- **Persistence beats tidiness.** A voice launch that cannot prepare the
  directory exits non-zero instead of starting `/voice` on an unreachable
  socket; a launch *without* `--voice` only warns and continues, and never
  touches the ACLs — so neither a non-voice session nor any shutdown path
  (the launcher's `trap`, the detached wrapper, `nix run .#stop`) removes
  entries a concurrent voice session depends on. Nothing at shutdown knows
  `PICROPHONE_SOCKET_DIR` at all: only `prepare_picrophone_socket_dir` applies
  the grant, and `lib-common.sh`/`stop.sh`/`shell.sh` never mention the path.
- **One trusted host user.** The socket is unauthenticated, so the invoking
  user is as trusted as `pi` for it. That is why the directory stays
  dedicated, `pi`-owned and `0700` rather than being widened, and why the
  entries are exactly two.

**The host helper launches the app; the sandbox cannot.** A sandboxed `pi`
has no GUI session and no LaunchServices access at all — both profiles
carry no `allow_launch_services`, and the launcher passes nono no
`--allow-launch-services`, so `open_urls` brokering stays the only way an
open or URL leaves the sandbox. Picrophone's app is started by
`voice-launch-helper` instead (a sibling of `approval-helper`: stdlib-only
Go, `buildGoModule`, `vendorHash = null`, `go test ./...` in its package
build). `start-agent.sh`'s `--voice` (macOS only, foreground only — refused
on any other OS and together with `--detached`, since the helper dies with
the launcher) is the only way it starts:

- **Socket, token, grant.** The helper binds a Unix socket in a fresh
  `0700` directory under `/tmp` and keeps both owner-only (`0600` socket),
  then adds exactly two macOS ACL entries — `user:pi allow search` on the
  directory and `user:pi allow write` (what `connect(2)` checks) on the
  socket — with `/bin/chmod`, and re-reads them with `/bin/ls -lde` before
  it announces anything. Both commands are absolute-path, never a PATH
  lookup. The ACL step runs after `bind(2)` and *before* the info file is
  written, so the launcher's "info file exists" gate also means "access is
  in place", and any chmod failure or entry that did not take aborts
  startup. It then writes `{socket, token}` to a `0600` info file
  (`O_EXCL`, so a file already at that path is never written into), and
  never prints the token. The launcher reads that file, exports
  `PI_VOICE_LAUNCH_SOCKET`/`PI_VOICE_LAUNCH_TOKEN` (environment only — the
  `PI_*` `allow_vars` pattern carries them, and they never reach argv or a
  log), and passes `gen-profile.sh --unix-socket <path>` so the generated
  profile adds that one path to `filesystem.unix_socket`. This is why the
  helper starts BEFORE the profile is generated, and why `gen-profile.sh`
  grew `--unix-socket` rather than the base profiles growing a range.
- **Teardown.** The launcher's `EXIT` trap kills the helper and removes its
  info file, the same trap that covers every startup failure between the
  helper's start and the `nono run`; the helper itself removes its socket
  and directory on every exit path, including a startup failure.
- **Request.** One newline-terminated JSON object per connection, carrying
  exactly one of `argv` (a launch) or `tts` (a playback). The helper compares
  the token in constant time, refuses a request that carries both or neither,
  and refuses any other field. A launch is bounded to 4096 bytes and accepts
  only picrophone's own `stt` option list — `--socket`, `--silence-ms`
  (1..60000), `--locale`, `--on-device`, `--engine apple|whisper`, `--model`
  — each value validated and every other token refused; it then requires the
  `--socket` value to be a direct child of `/tmp/picrophone` named
  `stt-<pid>-<time>.sock`, a real socket (not a symlink, not reached through
  one) owned by the `pi` account, and runs the fixed `/usr/bin/open` with an
  argv it builds itself. The app is
  `--app` from the launcher — the read-only `pi-extra-extensions`
  `Picrophone.app` bundle, refused unless it is inside `/nix/store`, named
  `Picrophone.app` and not group/other-writable — never anything from a
  request. No shell is involved anywhere.
- **The playback request.** `{"token": ..., "tts": {"text", "engine", "voice", "rate"}}`,
  whose line is bounded to 32 KiB of text. The engine is `auto`, `av`, `say`,
  `qwen` or absent; the voice is a bounded voice-identifier pattern or absent;
  the rate is a JSON number in `0.5`–`2.0` or absent (`ttsRateMin`/`ttsRateMax`,
  the same factor window the extension normalizes into, which `nativeRate` then
  turns into the engine's own units); the text must be non-blank, valid UTF-8,
  NUL-free and inside the bound. The
  child is the `picrophone` CLI in the same validated `--app` directory (never
  a request-supplied path), run with the fixed argv `tts [--engine <e>]
  [--voice <v>] [--rate <r>]` — the last in that engine's own units, and absent
  for an engine that has no rate — and the text on its **stdin** — never in argv,
  the environment, a file or a log. Its stdout and stderr are discarded rather
  than quoted, because an engine may echo the text; a failure is reported as
  the status or signal alone. The connection stays open until the audio has
  finished, so `{"ok":true}` means played. The child runs in its own process
  group, and a client hang-up, an explicit stop, the request's own bound
  (40s..3min, scaled by the text) or a helper shutdown each cancel it: SIGTERM
  to the group, SIGKILL after `ttsStopGrace`, so a synth the binary forked
  cannot outlive its playback. A shutdown also waits for the requests it
  cancelled before the helper exits.
- **What it does not authenticate.** The token authenticates a request, not
  a process: anything else running as `pi` reads the same environment and
  could speak for the session. The trust boundary is `pi`-as-session, the
  same one picrophone's own unauthenticated callback socket rests on.
- **No fallback.** `mac.ts`'s `open` child is replaced by
  `requestVoiceLaunch` (`voice-launch.mjs`, also shipped from
  `extra-extensions.nix`), which reports the actionable
  "relaunch with `--voice`" warning when the socket or token is absent. A
  `nix run .#shell` session never carries voice, so that is what `/voice`
  reports there.

The helper app therefore runs OUTSIDE the nono profile, started by the
helper as the invoking user: its microphone access, its WhisperKit model
cache (`~/Library/Caches/picrophone`) and its side of the socket sit outside
this stack's grants — which is also what makes TCC prompts reachable at all.
Whether the sandbox can reach the helper's socket (the two per-user ACL
entries plus nono's exact `filesystem.unix_socket` connect grant for a `/tmp`
path) is UNVERIFIED on hardware, and so is whether this bind grant is what
the original EPERM needed (`nono why --unix-socket <path> --socket-op bind`
reports macOS socket binds as unrestricted under nono 0.82.0's default
policy, so the grant may be intent-encoding plus implied filesystem access
rather than the operative fix) — see README.md's "Voice input" section for
the failure points and the manual validation checklist. Do not add TCC/
LaunchServices/socket grants on speculation: if the trial needs one, add the
narrowest grant to `personas/work/profile.base.json` (or `gen-profile.sh` for a
per-launch path) and record the evidence there.

## Making changes

- **Adding a persona**: create `personas/<name>/` with `profile.base.json`
  and `agent/`, and optionally `runtime.json` (see
  [personas/README.md](personas/README.md)). That is the whole change:
  discovery picks it up, `--profile <name>` launches it through the same
  settings mechanism as `work` and `dm`, and it gets the standard
  `/var/lib/pi/.pi/agent-<name>` agent dir. Anything its `runtime.json` does
  not set resolves to the minimal defaults (git identity optional, Go off,
  mediated nix off, shared auth); pin the result in
  `checks/nix/persona-discovery.nix` and, if it is meant to ship, in
  `persona-launch-mapping` and (for a launch.json of its own) in
  `persona-launch-config` and `persona-launch-apply`.
- **Changing what EVERY persona gets**: edit
  `personas/shared/common.base.json`.
  That file is the shared `pi-sandbox-common` base both persona files extend
  by name, so a grant there widens both at once and persona-specific reach
  never belongs in it — `profile-inheritance` pins that it carries no
  `filesystem.unix_socket`, no `open_port`, no mediated `nix`, no approval
  webhook, no `@git` scratch `HOME` and no persona-only host, and that the
  DM persona's resolved profile stays a subset of work's on every
  security-relevant axis. When you touch it, resolve BOTH personas the way
  a launch does (see "How nono resolves the shared base" above) before
  believing the result: `nono profile show` on a bare repo file cannot see
  the base at all.
- **Changing the work profile**: edit `personas/work/profile.base.json`
  directly (static content) or
  `scripts/gen-profile.sh` (per-launch composition logic).
- **Changing the DM profile**: edit `personas/dm/profile.base.json` (static
  content) and/or `personas/dm/runtime.json` (its launcher settings). The
  `dm-profile` check pins the reductions that must survive
  (no daemon socket, no mediated `nix`, six deny-only commands, PF2 egress, no
  `open_port`, no `GO*` env) — extend it, don't relax it, if a real
  requirement changes. Note what is deliberately NOT a DM/work
  difference: the `HELM_*` `set_vars` block and the shared
  `environment.allow_vars` list (see "Helm config/cache and
  chart repositories" and "Environment variable filtering" above), because
  they fix a property of the sandbox's `HOME` and of nono's own filtering
  rather than anything persona-specific.
- **Adding a permanent egress domain**: add it to the persona file whose
  `network.allow_domain` should grow — `personas/work/profile.base.json` for
  coding reach,
  `personas/dm/profile.base.json` for the PF2 persona — and to
  `personas/shared/common.base.json` only when
  BOTH personas legitimately need it (the model/search providers, the
  chart-repository hosts and the LAN hosts are the sets that belong there,
  because they exist for tooling or for the shared model config rather than
  for one persona's work). For
  a one-off exception, let the approval
  helper prompt instead (see README.md's "Approvals" section) — grants
  from a prompt are session-scoped only.
- **Adding a helm chart repository**: nothing to wire up in this stack.
  Commit the `Chart.lock` that references it and the next launch seeds its
  `repositories.yaml` entry (see "Helm config/cache and chart
  repositories" above) — but DO add its host(s) to
  `personas/shared/common.base.json`'s
  `network.allow_domain`, or every dependency build prompts for approval
  and fails closed when nobody answers. `oci://` and `file://`
  dependencies need no `repositories.yaml` entry at all; an `oci://`
  registry still needs its host allow-listed.
- **Changing agent config**: edit the source under
  `personas/<persona>/agent/` (see
  [personas/work/agent/README.md](personas/work/agent/README.md)) — never a
  deployed copy. A file that is identical for every persona belongs in
  `personas/shared/agent/` instead, which layers in first. Never add a
  secret here.
- **Changing models or providers**: `personas/work/agent/settings.json`
  (default model, `enabledModels` cycling) and
  `personas/shared/agent/models.json` (custom providers, the one copy both
  personas get — a persona-specific catalogue would be a `models.json` in
  its own agent tree, overriding the shared one), plus the DM persona's
  `personas/dm/agent/settings.json`; the
  automatic Codex→Ollama-Cloud fallback lives in
  `personas/work/agent/extensions/codex-failover-router/index.ts` (see "Model
  configuration" above).
- **Updating pinned extensions**: `nix run .#update-pi-extensions`
  (`scripts/update-pi-extensions.sh`) regenerates
  `extensions/package-lock.json`/`git-extensions.nix`; see
  [extensions/README.md](extensions/README.md). It also re-adds the
  picrophone-win32 placeholder the regeneration drops (see "Voice input
  (`picrophone`, macOS only)" above). It REWRITES the files in the stack it is
  run from, so run it from a writable checkout of the stack you mean to update;
  it is outside the launch path and does not follow a renamed stack directory
  (see "The selected stack instance" above).
- **Voice input**: bump `picrophone` in `extensions/package.json` and run the
  same update tooling. macOS-only; Linux discovery is gated by
  `linuxOmittedExtensions` and the signed app bundle is protected by
  `trimImmuneDirs`, both in `extra-extensions.nix` (see "Voice input
  (`picrophone`, macOS only)" above). Its two binaries' exec bits are carried
  into the agent dir by `start-agent.sh`'s `seed_bundle_as_pi`.
- **Patching an extension's source**: add an `NN-<words>.sh` fragment (the
  `substituteInPlace` + `grep -Fq` assertion pair, one concern per fragment)
  under `extensions/patches/<extension>/`, and a `<words>.mjs` file for any
  multi-line payload it writes beside the upstream source — that file name is
  also the `$<EXTENSION>_<WORDS>` variable the fragment copies from and the
  `<extension><Words>` passthru export the flake checks read, so neither name
  is written by hand (see "Extensions build" above and
  [extensions/README.md](extensions/README.md)'s "Build-time patches"). A
  directory without `default.nix` is a malformed module, so a NEW extension to
  patch also needs one; an existing one does not change. No `npmDepsHash` or
  lockfile regeneration is involved, and no list is edited: the `NN-` prefix is
  the fragment's only position and the whole tree is discovered.
- **Updating pinned skills**: edit `extra-skills.nix` (sources/`enable`
  list) — see README.md's "Agent skills" section.
- **Adding, splitting or renaming a check**: add (or extend) a module under
  `checks/nix/`, one subject per file and each file under 500 lines, returning
  an attrset of check name -> derivation. Discovery is automatic and a
  duplicated name is a hard evaluation error, so nothing in `flake.nix` needs
  editing. A JavaScript test program the check runs goes in
  `checks/javascript/` and is `cp`ed into the build by the check; only the
  payload it tests stays a committed `.mjs` file under
  `extensions/patches/<extension>/`, exported through the bundle's passthru.
- **The `IMPLEMENT` agent definition and worktrees**: `personas/work/agent/
  agents/IMPLEMENT.md` is the base template for the implementation
  subagent. `personas/work/agent/subagents-worktrees.json` opts `IMPLEMENT` and
  its per-dispatch `IMPLEMENT-1`..`IMPLEMENT-10` slot copies into isolated
  git worktrees via `@gotgenes/pi-subagents-worktrees`; this slot count
  must stay in sync with `MAX_SLOTS` in
  `nix/scripts/scripts/agent/agent-plan-create/run.sh`. Per-dispatch model
  selection is `agent-plan-create --model <id>`, which pins `.model` in the
  copy and leaves the template's model and lock alone (see "Model
  configuration" above). See `personas/work/agent/AGENTS.md`'s "Worktrees"
  section for how dispatch/validate/stage fits together.

## Composing long tool arguments (`agent-plan-create` and
`agent-command-suggest`)

`agent-plan-create` takes long, multi-paragraph prose (`--context`,
`--steps`, `--out-of-scope`, and optionally `--research`, `--notes`,
`--style-guide`). Passing that inline is where dispatch most often
breaks: a single unguarded `(`/`)` or apostrophe inside plan prose ends
the shell word early and bash fails with `unexpected EOF while looking
for matching ...` before the script runs at all, and embedded newlines
are fragile even when the quoting survives. Quoting the whole value as
one inline `"..."` argument works only if nothing inside it needs
escaping.

The same failure class hits every long single-argument tool call the
agent makes, not just plan dispatch. The second named case is
`agent-command-suggest --body`, whose value is a whole script and
routinely contains quotes, backslashes and backticks: a body carrying an
embedded quote died at bash parse time, before anything ran. Compose all
such arguments the same way, and read this section before the first one
rather than after it breaks.

The pattern that works — proven across several full multi-paragraph
dispatches in this repo — is heredoc-to-variable, one heredoc block per
argument, then each variable double-quoted at use:

```bash
read -r -d '' CTX <<'EOF'
Document a discovered shell-ergonomics pattern for dispatch workflows.
When agents invoke agent-plan-create with long --context/--steps prose,
inline quoting breaks easily; newlines are fragile too.
EOF

read -r -d '' STEPS <<'EOF'
1. Read nix/agentic-ai-stack/IMPLEMENTERS.md to find the section(s)
   covering the planning/dispatch workflow.
2. Add a documented pattern entry there (behaviour notes included).
3. Keep the addition prose-style and structure consistent.
EOF

read -r -d '' OUT <<'EOF'
No changes to personas/work/agent/AGENTS.md, no script changes, no new docs
files, no code changes of any kind.
EOF

agent-plan-create \
  --paths nix/agentic-ai-stack/IMPLEMENTERS.md \
  --context "$CTX" \
  --steps "$STEPS" \
  --out-of-scope "$OUT"
```

What each piece is doing, and why it matters:

- **`<<'EOF'` (quoted delimiter)** makes the heredoc body fully literal:
  no `$VAR` expansion, no command substitution, no backslash processing.
  Plan prose routinely contains `$`, backticks and `$(...)`; an unquoted
  `<<EOF` would try to expand those before `read` ever sees them.
- **`read -r -d '' VAR`** slurps the ENTIRE heredoc into the variable:
  `-d ''` sets the delimiter to the empty string, i.e. read to EOF, so
  newlines are kept verbatim instead of stopping at the first line. `-r`
  stops `read` interpreting backslashes, so a literal `\` or `\n` in
  plan prose survives exactly as typed.
- **`"$VAR"` at use** is what keeps the embedded newlines as ONE
  argument. An unquoted `$VAR` would word-split on the newlines and glob
  the result — the plan file would arrive truncated or mangled.
- **`read -r -d '' VAR` exits 1 by design** once it hits EOF (it reports
  the missing delimiter rather than a clean success), so this idiom is
  incompatible with `set -e` at the top of a dispatch script unless the
  call is guarded: `read -r -d '' CTX <<'EOF' || true`.

Per-argument heredoc blocks (rather than one giant block split apart)
keep each plan section readable and independently copy-pasteable, which
is what makes revising one section of a plan cheap. Short, single-
paragraph values (`--out-of-scope 'No code changes.'`) are fine inline;
the heredoc discipline is for the multi-paragraph ones.

The script itself is unchanged by all of this — this is purely how to
invoke it from bash without the shell eating the plan.

## Checks (`checks.<system>.agent-validate`)

`agent-validate` preflights every affected flake for
`checks.<system>.agent-validate` and builds exactly that aggregate
(`nix build <local-flake-dir>#checks.<system>.agent-validate`); without
the attribute it refuses to validate any path at or below this flake's
root (exit 24) before running a single check. That ATTRIBUTE name is
fixed by the contract and must stay `agent-validate`.

The derivation the attribute points at is deliberately named
`aggregate-check` (see `flake.nix`'s `aggregateCheck`), **not**
`agent-validate`/`agent-validate-checks`, so it is never confused with
the `agent-validate` SCRIPT package from the `nix/scripts` flake (also
wired into `devShells.default` here). They are unrelated things: one is
this flake's aggregate check derivation, the other is the validator
binary that preflights and builds it. Naming the derivation
`agent-validate` in this flake is what to avoid.

`nix build .#checks.<system>.agent-validate` builds `aggregate-check`, an
empty-output marker whose `buildInputs` are every derivation in
`packages.<system>` (the `nono`/`pi-coding-agent` aliases and the opt-in
`pi-extra-extensions`/`pi-extra-skills` bundles included), every app derivation
in `flake.nix`'s private `stackApps` (the public `apps.<system>` entries are
derived from those in `apps`, because `nix flake check` rejects an app carrying
anything but `type`/`program`), and every check from the modules described
next. A failure anywhere in the flake therefore fails the aggregate.

### Check layout and discovery

`flake.nix` holds the wiring only: `inputs`, the per-system `packages`,
`apps`, `devShells.default`, and the aggregate. Every check lives in its own
file under `checks/nix/`, one module per subject, and every JavaScript test
program those checks run lives under `checks/javascript/` as a standalone
`.mjs` file rather than an indented string in the flake.

- **Module contract.** Each `checks/nix/*.nix` file is a function of exactly
  `{ pkgs, pkgsUnstable, self, system }` returning an attrset of check name ->
  derivation. That argument set is the module's whole dependency surface: no
  module reaches into the flake's lexical scope, and anything else it needs
  (a package, the launcher script, `personas/shared/common.base.json`) it either
  receives as an argument or references with its own relative path.
- **Discovery.** `flake.nix` reads the directory with `builtins.readDir` and
  keeps the regular `.nix` files, sorted with `builtins.lessThan`, so merge
  order never depends on filesystem order. Nothing names a module anywhere
  else; adding a check means adding a file here and nowhere else.
- **Duplicate names are fatal.** The merge `throw`s if two modules produce the
  same check name, so a copy-pasted module cannot silently shadow a real
  check. Keep check names globally unique across `checks/nix/`.
- **Laziness is unchanged.** Each module still returns plain attrsets of
  thunks, and `aggregate-check` still consumes `builtins.attrValues
  fixtureChecks`; packages and apps never depend on `checks`, and no check
  depends on `aggregate-check`, so there is no cycle and nothing is built that
  the aggregate would not have built before.

Current modules:

| File | Checks |
| --- | --- |
| `package-checks.nix` | `approval-helper-tests`, `voice-launch-helper-tests` |
| `profile-checks.nix` | `gen-profile-self-test`, `work-profile`, `dm-profile` |
| `profile-inheritance.nix` | `profile-inheritance` |
| `persona-discovery.nix` | `persona-discovery` |
| `persona-launch-config.nix` | `persona-launch-config` |
| `persona-launch-apply.nix` | `persona-launch-apply` |
| `persona-launch-mapping.nix` | `persona-launch-mapping` |
| `helm-repositories.nix` | `helm-repositories` |
| `message-inbox.nix` | `message-inbox` |
| `share-cleanup.nix` | `share-cleanup` |
| `picrophone-socket-checks.nix` | `picrophone-socket-dir`, `picrophone-socket-acl` |
| `launcher-checks.nix` | `voice-flag`, `auth-seeding` |
| `helpers.nix` | `helpers` |
| `extension-checks.nix` | `picrophone-lockfile`, `picrophone-platform-gating`, `extension-runtime-libraries`, `extension-bundle-modes` |
| `extension-patch-checks.nix` | `extension-patch-discovery`, `extension-patch-validation`, `extension-patch-exports` |
| `picrophone-host-checks.nix` | `picrophone-open-diagnostics`, `picrophone-tts-diagnostics`, `picrophone-tts-playback`, `picrophone-voice-launch` |
| `picrophone-voice-checks.nix` | `picrophone-wake-phrases`, `picrophone-ack-timer`, `picrophone-acknowledgments`, `picrophone-voice-settings`, `picrophone-follow-up-window` |
| `git-identity-warning.nix` | `git-identity-warning` |
| `stack-instance.nix` | `stack-instance-launch`, `stack-instance-detached`, `stack-instance-source` |
| `app-definitions.nix` | `app-definitions` |

`checks/nix/` modules that assert something about a stack SCRIPT's text assemble
it at eval time (`self.inputs.scripts.lib.assembleScript { ... customLibraryDir
= ../../scripts/libs; }`) instead of reading the checkout copy: the `#include`
directives are only resolved there, so a content assertion against the
unassembled file would either miss the library it is about or match nothing at
all. Assembling in the check, rather than consuming the built app, keeps the
check's own `PATH` -- and so `launcher-checks`'s `uname` shims -- in charge.

`checks/javascript/` holds the test programs a `node --test` fixture copies
into its build directory: `open-diagnostics.test.mjs`, `voice-launch.test.mjs`,
`wake-phrases.test.mjs`, `ack-timer.test.mjs`, `acknowledgments.test.mjs`,
`follow-up-window.test.mjs`, `voice-config.test.mjs`, `tts-diagnostics.test.mjs`
and `tts-playback.test.mjs`. Each imports the payload module by its bare name
(`./open-diagnostics.mjs`), which is what the build directory holds; the
fixture `cp`s the test in and leaves the payload to be written from the
bundle, from the passthru export it pins. `acknowledgments.test.mjs` is the one
test whose payload imports a package: its fixture also copies the shipped
`acknowledgments.yaml` (which the module's default path resolves to) and the
bundle's own `node_modules/yaml` into the build directory, so the parser it runs
is the one the built extension resolves rather than a stand-in. `tests/` still holds
the two harnesses that predate this layout: `message-inbox.test.mjs` (plain
`.mjs`, run as-is) and `share-cleanup.test.sh`, whose `share-cleanup` fixture
reproduces the repository layout it derives its own root from (the harness, the
source-side `lib-common.sh` aggregator and `scripts/libs/` beside it).

`checks/fixtures/` holds fixture TREES a check imports at EVAL time, which no
derivation can create for it: today the patch trees the `extension-patch-*`
checks run `extensions/patches/default.nix` against (a discoverable one, and the
malformed ones that must fail evaluation). A fixture tree is source like any
other, so it is committed and formatted like the rest; nothing else reads it.

Fixtures:

- `approval-helper-tests` — `packages.<system>.approval-helper` itself.
  That package build now runs `go test ./...` (`doCheck` + an explicit
  `checkPhase` with the normal pre/post hooks), so the existing
  `approval-helper/main_test.go` coverage of `decide()`, the deny cache,
  prompt dedupe/timeout handling and prompter selection runs as part of
  the package. The stdlib-only module needs no network for this. The
  named check exists so the aggregate cannot silently lose that coverage
  if the package is ever removed from `packages`.
- `gen-profile-self-test` — runs the existing
  `scripts/gen-profile.sh --self-test` hermetically: writable
  `HOME`/`TMPDIR` inside the build sandbox, and the self-test supplies
  its own fake closure command (`GEN_PROFILE_CLOSURE_CMD`), so neither
  `nix` nor `nono` is invoked. `$out` is only touched once the self-test
  succeeded. Do not rewrite the self-test to fit this check. It also pins
  that `extends` passes through untouched — a scalar `"default"` stays a
  scalar, an array `["pi-sandbox-common"]` is neither resolved nor
  rewritten (see "`gen-profile.sh` composition" above).
- `work-profile` — runs `scripts/gen-profile.sh` against the REAL
  `personas/work/profile.base.json` in its `--os darwin` (no closure lookup)
  mode,
  puts `personas/shared/common.base.json` beside the result as
  `pi-sandbox-common.json` the way a launch does, and then asserts on
  `nono profile show --json`'s RESOLVED output — the profile nono actually
  enforces, so an inheritance mistake (or a nono release that changes merge
  semantics) fails here rather than at a launch. Generated-profile mode is
  host-independent and cheap; the Linux closure-merge path is already
  covered by the self-test above. Asserted with `jq`, against the values the
  pre-split single-file profile resolved to:
  - `extends` on the generated file is still `["pi-sandbox-common"]`, and the
    resolved group set is the base's plus `git_config`, with nothing
    `default` provides lost;
  - the shared shape arrives intact: `signal_mode == isolated`,
    `capability_elevation == false`, `workdir.access == readwrite`, no
    `filesystem.deny` entry, and the read-write grants are exactly `/tmp`
    plus this launch's workdir;
  - `filesystem.unix_socket` is still exactly the daemon socket,
    `filesystem.unix_socket_dir_bind` is exactly the one macOS-gated
    `/tmp/picrophone` direct-child entry, and no
    `unix_socket_dir`/`unix_socket_subtree*` range is granted (see "Voice
    input (`picrophone`, macOS only)" above);
  - the resolved `allow_domain`, `open_port` (6443), `rollback` exclusions
    and `open_urls` are unchanged (sorted comparisons, since array merge
    order is base-then-child);
  - `command_policies.commands` is exactly the six deny-only system
    commands plus the mediated `nix`, the six are still session `deny`, the
    mediated `nix` sandbox `HOME` is exactly `/tmp/pi-nix-home`,
    `@git:toplevel` is still in that sandbox's `fs_read` **and** `fs_write`
    and `@git:common-dir` still in its `fs_read` (both must stay literal
    strings for nono to expand), no `fs_read`/`fs_write` entry grants
    `/var/lib/pi` or any descendant, and the `nix` invocation allow list
    still has the exact prefix `["--version"]` (see "Nix daemon access"
    above);
  - the `__APPROVAL_WEBHOOK_URL__` placeholder is fully substituted (the
    dialog URL equals the URL the check passed in) and approvals still
    default to the `dialog` backend; the shared base carries none of that
    (no `approval_backends`, no `set_vars.HOME`, no `filesystem.unix_socket`,
    no `open_port`, only the six deny-only commands);
  - the shared base's `environment.allow_vars` is exactly the shared list and
    the generated profile's own is exactly the work additions (no name in
    both — nono appends and dedupes, so a re-declaration would silently
    drift); the four `HELM_*` `set_vars` equal `lib-common.sh`'s constants.

  It runs `nono` (from the flake's own `pkgsUnstable.nono`, against a
  throwaway `HOME`/`TMPDIR`, no network), so it is a real resolution, not a
  JSON comparison. It never invokes `sudo`, `agent-validate`, or any host
  launcher.
- `dm-profile` — the same treatment for `personas/dm/profile.base.json` (real
  profile, `--os darwin`, the shared base installed beside it, assertions on
  the RESOLVED output). This is the profile whose
  whole point is having LESS access, so its assertions pin the
  reductions WHERE THEY WOULD LEAK — on the resolved profile, so a grant
  added to the shared base cannot silently widen this persona: no
  `filesystem.unix_socket` (connect) grant, and
  `filesystem.unix_socket_dir_bind` is exactly the one macOS-gated
  `/tmp/picrophone` direct-child entry with no wider socket range — the
  security property is "no Nix daemon access, no socket reach beyond
  `/tmp/picrophone`'s direct children", not "no socket grants at all",
  because the shared extension bundle needs picrophone's voice socket;
  the mediated
  `nix` command policy is absent entirely; `command_policies.commands`
  is exactly the six deny-only system commands, each `from.session ==
  "deny"`; the resolved group set is the base's minus `git_config`;
  the resolved `allow_domain` is pinned exactly (the PF2 sites plus the
  shared base's hosts) and excludes `github.com`,
  `proxy.golang.org`, `nix-community.cachix.org`; `network.open_port`
  is empty; the resolved shape matches work's (`security`, `workdir`,
  `rollback`) and its read-write grants are `/tmp` plus this launch's
  workdir; `personas/dm/profile.base.json` itself declares no `environment`
  and the
  shared base's list carries no `GO*` entry;
  the `__APPROVAL_WEBHOOK_URL__` placeholder is fully substituted
  (the dialog URL equals the URL the check passed in), and the
  persona-independent `HELM_*` `set_vars` reach the resolved profile (their
  values are only required to be under `/tmp` — `work-profile` owns the
  exact-value
  comparison against `lib-common.sh`). It can NOT assert
  anything about `personas/dm/agent/`, which the launcher (not
  `gen-profile.sh`) lays down. Like `work-profile`, it never invokes
  `sudo`, `agent-validate`, or any host launcher.
- `profile-inheritance` — the wiring and the persona differential the two
  resolved-profile checks cannot see. It pins: one name in three files
  (`start-agent.sh` and `shell.sh` both take
  `COMMON_PROFILE_NAME=pi-sandbox-common` and the shared base's path
  `personas/shared/common.base.json` from the personas library, exactly
  once each; both persona files extend exactly
  `["pi-sandbox-common"]`; the shared base still extends nono's built-in
  `default`); that the shared base is persona-NEUTRAL (no socket connect
  grant, no `open_port`, no approval webhook, no `set_vars.HOME`, and none of
  `github.com`/`proxy.golang.org`/`nix-community.cachix.org`/`aonprd.com`/
  `paizo.com`), and that neither persona file re-declares
  `unix_socket_dir_bind`; that BOTH platforms' `when` predicates
  (`user_caches_macos`, `user_caches_linux`, `linux_sysfs_read`, the
  macOS-only picrophone bind) live in the base, since a build host can only
  resolve its own; that both launch paths install the base beside the launch
  profile (foreground `write_as_pi`, the `--detached` supervisor's `cp`, and
  `shell.sh`'s absent-only fallback); that `nono profile guide` still
  documents the one rule no resolved JSON exposes (child `allow_vars`
  appended to the base's and deduplicated, `set_vars` merged as a map) — this
  one fails loudly on a nono bump, so re-verify before relaxing it; and that
  the DM persona's resolved profile is a SUBSET of work's on every
  security-relevant axis (its own `allow_domain` additions are exactly the
  three PF2 sites, its `open_urls` origins are work's, its command policies
  are work's minus `nix`, no socket/port grant work lacks, no `git_config`,
  identical `security`/`workdir`/`rollback`). It resolves BOTH personas
  through `gen-profile.sh` with the base installed beside each, and runs
  `nono`; no `sudo`, npm, network or host launcher.
- `persona-discovery` — the hierarchy itself, driven against a fixture tree
  rooted at a stack instance's `personas/` — a tree laid out under a directory
  name of the check's own choosing: both
  existing personas are discovered, and their agent dirs are DERIVED from the
  names like every other persona's (`agent-work` and `agent-dm`), so nothing
  about a persona's layout depends on which name it is; the profile file, the
  config tree and the runtime settings file are derived the same way; the
  reserved `shared`, an unknown name and every malformed/unsafe name
  (`..`, `-rf`, `Alpha`, spaces) are refused before a path is derived from
  them; and a persona directory that is a symlink, carries a symlinked
  profile or config tree, or lacks an entry fails discovery outright rather
  than disappearing from it. The shared agent layer has its own cases: absent
  is harmless, a real directory is accepted, and a symlinked or non-directory
  `personas/shared/agent` is refused by the launch gate with a message naming
  it. The runtime settings get their own coverage: the
  absent file yields the documented minimal defaults (and is valid), every
  field resolves on its own and together, a partial file keeps the defaults
  for what it omits, and a symlinked, non-regular, non-JSON, non-object,
  unknown-field or out-of-range settings file is refused with a message naming
  the persona and its settings file. It also pins that a new persona is
  LAUNCHABLE on those defaults (no allow-list), that the launcher and
  `shell.sh` have no per-persona `case` list, hardcoded persona path or
  persona-name branch left, that the detached supervisor and the shell share
  the same settings mechanism (Go exports, mediated-nix scratch `HOME`, one
  `seed_shared_auth_link` call site gated on the auth setting) and that both
  gen-profile call sites hand over the shared base for the inherited
  command-policy case; that the shipped personas' permission rules name
  exactly the agent dir `agent_dir_for` derives (the `/var` spelling and its
  `/private` realpath) with no legacy path behind; that the launcher never
  deletes a persona's agent dir; and that the one pre-hierarchy alias
  (`agent-work -> agent`, created outside this stack by
  `agent-migrate-persona-state`) stays safe -- the nono grant is the shared
  `.pi` parent, never a persona's own dir, and no script names the legacy path.
- `persona-launch-config` — the launch settings SCHEMA
  (`personas/<name>/launch.json`): the shipped work and dm settings validate
  through the personas library's `persona_launch_problem`, and their launch
  contract is pinned exactly (work's monorepo and kubeconfig adds, both naming
  the `${PI_SANDBOX__KUBECONFIG_DIR}` placeholder so the grant and the
  KUBECONFIG path share one directory, the GITHUB_TOKEN/EXA_API_KEY keepass
  retrievals and the LLAMA_API_KEY cat reading; dm's campaign workdir with
  `create: true`, its only-if-configured `EXA_API_KEY`/`LLAMA_API_KEY` secrets,
  no kubeconfig delivery and no kubeconfig-dir placeholder).
  `launch_config_expand` is also driven directly: the kubeconfig-dir
  placeholder resolves to the override when it is set, and to the same
  `$HOME/.config/pi-sandbox/kubeconfigs` fallback `gen-kubeconfig.sh`'s own
  `OUT_DIR` line carries, whether the variable is unset or empty; it survives a
  path with spaces and coexists with the other two placeholders, while an
  unsupported placeholder next to a supported one is still refused. A refusal battery drives the same validator
  over every malformed shape and wrong type/value (unknown fields, non-array
  or non-string flags, a newline in a flag, non-array or non-object secrets, a
  bad environment NAME, a source that is neither `keepass` nor `cat`,
  missing/wrong-typed `args`, an unknown secret field, duplicate secret names,
  every `workdir` misshape, non-JSON, a symlinked settings file, a settings
  directory), and a valid complete configuration passes.
- `persona-launch-apply` — what the launcher DOES with a valid launch settings
  file, end to end through the real launcher's `--dry-run` against a COPY of
  the stack tree, with the two permitted executables replaced by store-path
  stubs (jq is the real one): a work-shaped persona's default flags arrive
  expanded and in configuration order, its `--name` default names the session,
  and its three secrets are retrieved with the configured arguments; a
  dm-shaped persona's campaign folder is created and used as the workdir, with
  no work-only secret; a third persona gets only its own; a persona whose
  flags name `${PI_SANDBOX__KUBECONFIG_DIR}` live-shares the variable's
  directory when it is set (spaces included) and the default
  `$HOME/.config/pi-sandbox/kubeconfigs` when it is unset or empty; a persona
  with no file gets no defaults; a caller `--workdir` overrides (and never
  creates) the configured one, a caller `--secret` skips that NAME's retrieval, a caller
  `--name` replaces the configured default and repeatables stay config-first; a
  file breaking any rule aborts before a retrieval or a directory creation and
  names the rule (schema, `--profile`/`--workdir`/unknown flags, an
  unsupported placeholder, a relative or `..` workdir); a failed or empty
  retrieval aborts naming the secret; each retrieval's helper stderr is kept
  (mode 0600, never holding the value, never printed, still there afterwards);
  no retrieved value reaches the output or a stub's argument record; a keepass
  helper outside the Nix store is refused and never runs; and the shipped
  library keeps its fixed `/tmp` literal while only the harness variant is
  redirected, plus one scenario that retrieves through the REAL packaged
  coreutils `cat` — whose `bin/cat` is a symlink to the multi-call binary — on a
  non-secret fixture, so a launcher that resolves that symlink fails here
  instead of only on a live launch. That one text replacement (`LAUNCH_SECRET_STDERR_DIR`) is the
  single build-time rewrite the check applies, because a build sandbox cannot
  write `/tmp`.
- `persona-launch-mapping` — `--profile` resolution end to end through the
  real launcher's `--dry-run`, against a COPY of the stack tree so a
  synthetic persona can exist: `work` and `dm` resolve to their own profile
  file, config tree, agent dir (the standard `agent-<persona>` location),
  installed `pi-sandbox-common.json` and their shipped runtime settings; a
  synthetic persona with no settings file resolves to `agent-<name>` and the
  minimal defaults; its own `runtime.json` then changes exactly what it names;
  unusable settings are refused before any grant, naming the persona and the
  file; an unknown name is refused with the list of what WAS discovered; and a
  malformed persona directory fails even a `work` launch.
- `persona-shared-layer` — the shared agent layer's layering contract,
  through `layer_agent_config_trees` (`scripts/libs/launcher-prepare/lib.sh`)
  sourced with a `sudo` shim: a shared-only file reaches three different
  personas' agent dirs (work, dm and a synthetic third), a file both trees
  carry ends up with the persona's bytes while a persona without one keeps
  the shared copy, existing state neither tree carries (session history, an
  existing `auth.json` and its mode) is untouched, a second run leaves the
  agent dir byte-identical and modifies neither source tree, an absent shared
  tree copies nothing and still layers the persona's own files, and a shared
  path that is a regular file is skipped the same way, and a read-only
  (store-like) source tree still lands over a read-only shared layer, leaving
  the agent dir owner-writable. It also pins that the
  guard is in the function, that both copies restore owner write (`chmod -R
  u+w`, as the bundle seeding does, because a store source is read-only), that
  the launcher derives the path rather than
  hardcoding it, that it has exactly one call site, and that the call site
  sits after the bundle seeding and before the shared-auth link.
- `persona-shared-models` — the model catalogue's single home:
  `personas/shared/agent/models.json` still declares the `bbd-local` provider
  work and dm shipped (name, base URL, API, `$LLAMA_API_KEY` interpolation,
  model id) and is the ONLY `models.json` anywhere under `personas/`, and
  layering the real shared and persona trees for both personas yields that
  file byte-for-byte in each agent dir.
- `auth-seeding` — `scripts/libs/launcher-prepare/lib.sh`'s
  `seed_shared_auth_link`, sourced with a `sudo` shim and `FIXED_PI_HOME`
  pointed at the build directory. Covered: a fresh persona creates the shared
  store (mode 0600, an empty JSON object) and links `auth.json` to it; a
  second persona reuses an existing store without rewriting it; an existing
  real `auth.json` (an earlier login) is never read, merged, replaced by a
  link or chmod'd; an existing link is left pointing where it pointed; and the
  launcher calls the function exactly once, inside the `auth: shared` branch.
  No `sudo`, `nono` or host launcher is involved.
- `helm-repositories` — `scripts/lib-common.sh`'s
  `helm_repositories_yaml`, run hermetically against a fixture chart tree
  built inside the check, with the derived `repositories.yaml` pinned
  byte-for-byte by `diff`: first-seen ordering over a path-sorted
  `Chart.lock` scan, dedupe of a same-URL trailing-slash variant,
  `oci://`/`file://` dependencies skipped, URL-derived repo names, and an
  empty document for a tree with no `Chart.lock`. `helm_seed_repositories`
  (the half that writes, as `pi`) is deliberately NOT exercised — nothing
  here touches `sudo`, a network, host state, or the helm binary.
- `git-identity-warning` — `scripts/libs/git-env/lib.sh`'s
  `git_author_identity_env`, driven against a stub `git` that is the check's
  only one and logs every invocation. The `--optional` warning carries
  `git commit` as literal text, and the helper makes no git call beyond its
  two read-only `user.name`/`user.email` lookups, so formatting that warning
  can never run a commit against the launcher's own working directory.
  Required mode still aborts, naming the commands to run, and a resolvable
  identity is still forwarded as the two `GIT_CONFIG_*` pairs, each exported
  name tracked in `GIT_SAFE_DIR_ENV_VARS`. No `sudo`, `nono`, network or
  host launcher.
- `message-inbox` — the inbox extension (see "Message inbox" above).
  `inbox.mjs` and `tests/message-inbox.test.mjs` are copied into the build
  and run under `node --test` against real temporary directories, with the
  watcher injected so no case depends on the filesystem delivering events:
  directory validation (uid, gid, the mode bits, symlink and non-directory
  refusal), owner/group access surviving a `077` umask with nothing granted
  to others (the setgid bit is asserted only where the build filesystem
  stores it — the Nix build volume silently drops it),
  hidden/symlink/non-regular entries ignored and left in place, one delivery
  per header, removal only after a successful send, a rejected send keeping
  the file and reporting once, an unremovable file reported (skipped when the
  build runs as root), a watch event reaching delivery, `stop()` closing the
  watcher and ending deliveries, and one end-to-end publication through the
  real `fs.watch` (hidden tempfile then `rename`), which skips where the
  filesystem delivers no watch events at all.
  It then asserts `index.ts` still imports that payload, watches
  `INBOX_DIRECTORY`, delivers with `DELIVERY`, stops on `session_shutdown` and
  never uses `sendUserMessage`.

- `picrophone-socket-dir` — the launcher half of the voice-socket grant. It
  reads `PICROPHONE_SOCKET_DIR` out of the build-time assembled
  `start-agent.sh` (the checkout copy's `#include` lines resolved, so the
  library that defines it is inlined) and asserts
  the shared base grants `filesystem.unix_socket_dir_bind` on exactly that
  path, macOS-gated, and that neither persona file re-declares it (the
  launcher's directory and the sandbox's grant drifting
  apart would silently leave the bind undone). It then runs the launcher's own
  `prepare_picrophone_socket_dir` (extracted from `start-agent.sh`, `sudo -u
  pi` reduced to the command itself) and asserts: an absent directory is
  created mode `0700`; a pre-existing `0755` directory is tightened to `0700`;
  a live socket's stand-in inside it survives; and that the function still
  checks `pi` ownership before chmod'ing (a foreign-owned `/tmp` directory
  would let its owner reach the socket). It also requires the call site to
  still be gated on `Darwin`, since picrophone has no Linux implementation.
  No `sudo`, `nono`, npm, network or host launcher.
- `picrophone-socket-acl` — the invoking-user half of the same preparation
  (see "Voice input (`picrophone`, macOS only)" above). macOS's ACL engine is
  unavailable to the build, so the launcher's two ACL primitives are replaced
  with a simulated entry list (`/bin/ls -lde` output) and a recorder that
  replays `+a`/`-a#` against it; every function of the preparation path is
  EXTRACTED from the assembled `start-agent.sh` by name and the real decision
  logic runs.
  Covered: a voice launch grants exactly the two entries and leaves other
  principals' entries alone; a repeat launch issues no chmod at all; a stale,
  wider entry for the invoking user is replaced rather than kept; a launch
  without `--voice` adds, removes and chmods nothing (on a
  granted and on a fresh directory); an `everyone`/group entry that grants
  traversal, write or inheritance is refused untouched (hard failure for a
  voice launch, warning-and-continue otherwise); a deny entry is not a
  conflict and survives; a foreign-owned directory and a symlink are refused;
  and persistence — the grant has exactly one call site, and
  `lib-common.sh`/`stop.sh`/`shell.sh` never mention `PICROPHONE_SOCKET_DIR`,
  so no shutdown path can drop the entries. Source-level assertions keep
  `/bin/ls -lde`, `/bin/chmod` and the `sudo -u pi` owner requirement. No
  `sudo`, `nono`, `chmod`, `ls` or host launcher is ever executed.
- `voice-flag` — pins the launcher's `--voice` opt-in and the removal of
  nono's LaunchServices opt-in (see "Voice input (`picrophone`, macOS only)"
  above). It invokes the REAL launcher with `--dry-run` (no
  sudo, no nono, no helper) against a stub monorepo root, stub `PI_STACK_*_BIN`
  paths and a throwaway git repo, and shims `uname` so BOTH platform branches
  are covered on either build host. The launcher it runs is the BUILD-TIME
  assembled text (`scripts.lib.assembleScript` over `scripts/libs/`, assembled
  in the check rather than through the built app, so the check's own `uname`
  shims stay ahead of the app's pinned `PATH`): the default launch reports
  puts no `--allow-launch-services` on the resolved nono command line, `--voice`
  reports the host-side helper and still puts nothing on that line, a
  non-Darwin host refuses `--voice` with a macOS-only error before any grant
  work, and `--voice --detached` is refused. It also greps the launcher, the
  shell and the shared library for any trace of `--allow-launch-services`/
  `launch_services_flag`, greps the shell and the shared libraries for the
  same, greps all three profile files for
  `allow_launch_services`, and pins the launch wiring at the source level:
  the helper block sits inside the foreground branch, starts with
  `--info-file`/`--parent-pid`, is handed the
  `pi-extra-extensions` `Picrophone.app`, exports
  `PI_VOICE_LAUNCH_SOCKET`/`PI_VOICE_LAUNCH_TOKEN` rather than putting a
  token on a command line, passes `--unix-socket <that socket>` to
  `gen-profile.sh`, and runs before the profile is generated. No sudo, `nono`,
  network or host launcher.
- `voice-launch-helper-tests` — `packages.<system>.voice-launch-helper`
  itself, whose package build runs `go test ./...`. Covered: picrophone's
  `stt` argv is the only accepted one (unknown tokens, a client-supplied
  executable or app, duplicates, out-of-range `--silence-ms`, non-locale
  `--locale`, path-shaped `--model` all refused); the app bundle must be the
  named bundle inside the store root, symlink-free and not group/other-
  writable; the requested stt socket must be a direct child of the stt
  directory, named `stt-<pid>-<time>.sock`, a real socket owned by the pi
  account and not reached through a symlink (a plain file, a directory, an
  absent path, a subdirectory, a traversal and another directory are all
  refused); and through `handle()`, a bad token, an unknown JSON field, a
  missing newline and an oversized request are each refused without
  launching, while a good one launches the configured app with `open`'s
  `-n <app> --args` prefix. Two concurrent sessions are shown to share
  neither token nor socket directory. `open` is pinned to `/usr/bin/open`
  and never runs in the tests (the launch is a seam).

  The IPC access is covered the same way: the two rules are exactly
  `/bin/chmod +a 'user:<account> allow search' <dir>` and
  `/bin/chmod +a 'user:<account> allow write' <socket>` (never a PATH
  lookup), the directory is `0700` and the socket `0600`, `applyIPCAccess`
  runs both chmods, then re-reads both entries with `/bin/ls -lde` and stops
  on a chmod failure, a failed listing or an entry that did not take, and a
  real-filesystem test (Darwin only) applies the entries and reads them back.
  End to end, `run` publishes an owner-only socket and `0600` info file and
  puts the token in neither stdout nor stderr, removes its socket directory
  on shutdown, writes no info file at all when the ACL step fails, and
  refuses an info-file path that already exists.

  The playback half is covered the same way, with the process itself a seam:
  a request's text, engine, voice and rate are validated against the allow lists (a
  blank, NUL-carrying, non-UTF-8 or oversized text, an engine outside
  `auto|av|say|qwen`, a path-shaped voice, a rate factor outside `0.5`–`2.0` and a
  request carrying both a launch
  and a playback all refused, and a refused request runs nothing); the argv the
  helper builds is the fixed `tts` line, carries `--rate` only when the request
  named a factor and the named engine has a scale for it, in that engine's own
  units (`0.65` for `av` and `228` for `say` at the default factor, `1` at the top
  of the `av` window), and never carries the text; the
  `picrophone` binary beside `--app` must be a regular, executable,
  symlink-free, not-group/other-writable file inside the store root (absent,
  relative, outside the store, a directory, non-executable and group-writable
  all refused, and `run` refuses to start without it); the playback's bound is
  floored at 40s, scaled by the text and capped at 3min; and over a real socket
  pair the answer arrives only after the playback finished, with the text in
  neither it nor the log. A client hang-up, the timeout and a helper shutdown
  each cancel the playback's context (with the cause the refusal names), and a
  nonzero status is reported as the fixed binary's own status. `runTTS` itself
  is not executed: the pinned binary never runs in a check.
- `picrophone-voice-launch` — picrophone's launch request: the
  `picrophoneVoiceLaunch` text `extra-extensions.nix` writes beside `mac.ts`
  as `voice-launch.mjs`, run under `node --test` against a fake clock and a
  fake socket. Covered: no helper configured reports the actionable
  `--voice` warning and connects nowhere; exactly one newline-terminated
  `{token, argv}` request travels, naming no executable and no app; an
  accepted answer reports status 0 and leaves the caller waiting for the app
  to dial back; a refusal quotes its bounded reason; a socket error, a bare
  close and the timeout each warn once; an oversized or unparseable answer is
  refused; a transport that cannot be created is reported rather than thrown;
  and nothing after the first outcome reports a second one. It then asserts
  the built bundle carries that exact text and that `mac.ts` imports it, calls
  `requestVoiceLaunch({ argv: args.slice(3), log })`, keeps
  `launch.track(child)`, no longer spawns `open` itself, and never sends the
  app bundle. No process, socket, npm or host launcher.
- `picrophone-tts-playback` — picrophone's spoken reply, which the HOST helper
  produces: the `picrophoneTtsPlayback` text `extra-extensions.nix` writes
  beside `mac.ts` as `tts-playback.mjs`, run under `node --test` against a fake
  clock and a fake socket. Covered: no helper configured reports the actionable
  `--voice` warning and connects nowhere; exactly one newline-terminated
  `{token, tts}` request travels, carrying the text, the engine, the voice and
  the rate and naming no executable and no app; an unset engine, voice and rate
  are left out;
  a partial answer settles nothing and an accepted one reports status 0 only
  once the playback finished; a refusal quotes its bounded reason; an oversized
  or unparseable answer is refused; a socket error, a bare close and a transport
  that cannot be created are each reported; `kill()` releases the socket, settles
  once and is not a failure; and nothing after the first outcome reports a
  second one. Every case also asserts the spoken text reaches neither a log nor
  an error. It then asserts the built bundle carries that exact text, that
  `mac.ts` imports it and builds its playback handle with
  `requestTtsPlayback(`, that `speak()` no longer builds a `tts` command line or
  spawns the synth in the sandbox, and that neither `mac.ts` nor the module logs
  the text.
  No process, socket, npm or host launcher.
- `picrophone-wake-phrases` — picrophone's wake-phrase gate: the
  `picrophoneWakePhrases` text run under `node --test` (the default phrase, a
  fresh utterance that opens with it and keeps what follows, a sentence that
  merely mentions it, the echo mode's anywhere match, every configured phrase
  tried earliest-first, normalization/caps, `/wake` parsing, and unusable
  transcripts). It then asserts the built `index.ts` gates finals through
  `detectWake(…, "start")` and `detectWake(…, "anywhere")`, delivers `wake.rest`,
  plays the bare-phrase earcon, registers `/wake`, and — by line order — still
  decides the bare stop and mute words BEFORE the gate.
- `picrophone-ack-timer` — the `picrophoneAckTimer` text under `node --test` on a
  fake clock: two seconds, exactly one acknowledgment, the fired-once rule, the
  bounded random pick, and cancellation before and after firing. Then asserts
  `index.ts` starts it in `agent_start`, cancels it from the reply queue, the end
  of the turn, an interruption and `/voice` off, and carries no `cues?.hum()`,
  `stopHum` or `humming` at all.
- `picrophone-follow-up-window` — the `picrophoneFollowUpWindow` text under
  `node --test` on a fake clock: a session starts closed, a reply opens it for
  exactly one minute (the last millisecond inside, the next one outside), each
  completed reply restarts the minute without stacking timers, a barge-in and
  voice off close it and drop the pending expiry, closing a window that was
  never open is silent, a superseded or after-close expiry callback is ignored,
  and a configured or unusable window length resolves as stated. Then asserts
  the built `index.ts`: the import and the one `createFollowUpWindow` call, the
  `replySpoken` guard on both arm points and exactly two `openFollowUp()` call
  sites, exactly three `followUp.close(` call sites, the acknowledgment queued
  as `"acknowledgment"` so it never arms the window, and — by line order — that
  the window is consulted once, after the wake gate and after the bare stop and
  mute words.
- `picrophone-voice-settings` — the `picrophoneVoiceConfig` text under
  `node --test`: a file written before `tts.system`/`wake` keeps working, nothing
  at all resolves to the defaults, `1.3` is the default factor and inside the
  window, a
  configured voice and rate are honored, an unusable rate falls back, an
  unusable voice falls back to `DEFAULT_TTS_VOICE` rather than to the engine's
  own pick, an explicit voice always wins over that default, a
  configured wake list wins over the default, and the notice names the engines a
  rate does not reach. Then asserts the built `index.ts`
  carries the optional schema sections, the seeded defaults (including the
  default voice) and the
  `systemSpeak()` wiring; that `protocol.ts`/`system.ts`/`mac.ts` pass the rate
  out to the helper with no local command line left; and that the extension's
  rate window and the helper's `ttsRateMin`/`ttsRateMax` still agree, that
  `avDefaultRate`/`sayDefaultWPM` are still the engines' own defaults, and that
  `nativeRate` is what the helper's `--rate` goes through — a factor never
  travels as a rate. The default voice id is also checked against the helper's
  own `ttsVoicePattern` (`^[A-Za-z0-9 ._:-]{1,64}$`), so a default the helper would
  refuse cannot be introduced here.
- `picrophone-open-diagnostics` — picrophone's launch diagnostics: the
  `picrophoneOpenDiagnostics` text `extra-extensions.nix` writes beside
  `mac.ts`, run under `node --test` against a fake clock and a fake child.
  Covered: a spawn error, a non-zero exit quoting its bounded stderr tail, a
  kill signal, a socket that cannot be created, the 30s connect timeout, a
  normal `open` exit, a connection, and a stop before/after launch — with
  exactly one warning and exactly one cleanup in the failure cases and none
  in the success/stop ones. Also the stderr buffer (tail kept, bounded,
  flattened) and the type-only message naming. It then asserts the built
  bundle carries that exact text and that `mac.ts` wires it: the import, one
  `createOpenLaunch` call handed the warn sink and `cleanup`, every
  `track`/`connected`/`stopped`/`spawnFailed`/`exited`/`listenFailed` call
  site, and no whole-message logging. No process, socket, npm or host
  launcher.
- `picrophone-tts-diagnostics` — picrophone's playback diagnostics: the
  `picrophoneTtsDiagnostics` text `extra-extensions.nix` writes beside `mac.ts`
  as `tts-diagnostics.mjs`, run under `node --test` against a fake child.
  Covered: a normal exit reporting nothing (with or without stderr), a nonzero
  exit quoting the engine, the status and the redacted stderr tail, a nonzero
  exit without stderr, an unspecified engine reported as `auto`, a spawn
  failure carrying its reason, a signal nobody sent, a close without a status,
  an intentional stop staying silent, the timeout reporting once with the
  SIGKILL it triggers silent, a custom bound quoted as such, one playback never
  reporting twice, and the stderr buffer (tail kept, bounded, flattened). Also
  the scrubber: the spoken text and each of its lines become `[spoken text]`,
  unrelated text survives, and a two-letter text — a common word rather than a
  needle — is left alone. It then asserts the built bundle carries that exact
  text and that `mac.ts` wires it: one `createTtsRun` call is
  handed the warn sink, the timeout and the scrubber, every
  `track`/`exited`/`spawnFailed`/`timedOut`/`stopped` call site, the timeout
  reporting before its SIGKILL, `kill()` marking the run stopped, no logging of
  the spoken text, no file writes from the module, and no in-sandbox tts spawn
  left in `speak()`. Finally it follows the
  sink out to the UI: `SpeakOptions.warn` in `protocol.ts`, both TTS providers
  passing `opts.warn` on, and both `speak()` calls in `index.ts` handed
  `ctx.ui.notify`. No process, socket, npm or host launcher.
- `picrophone-lockfile` — pins the `picrophone` lockfile special case (see
  [extensions/README.md](extensions/README.md)). Against the REAL
  `extensions/package.json` and `extensions/package-lock.json` it asserts:
  the manifest declares `picrophone`, the root lock dependency and the
  resolved package entry agree with it, the
  `node_modules/picrophone/node_modules/picrophone-win32` placeholder exists
  with that same version and `optional: true` and carries no
  `resolved`/`integrity` (nothing to fetch, and the npm cache — hence
  `npmDepsHash` — never sees it), and `picrophone-darwin` is an os-gated
  (`darwin`) optional dependency. It also greps
  `scripts/update-pi-extensions.sh` for that placeholder key, because
  regeneration drops the entry and only that script puts it back — the only
  way to pin the regeneration path without npm and the registry in the build
  sandbox. Pure shell/`jq`/`grep`: no npm, `nix`, `nono`, network or host
  launcher.
- `picrophone-platform-gating` — `assert`s at EVAL time that
  `extra-extensions.nix` still lists `picrophone` in `linuxOmittedExtensions`
  and `picrophone-darwin` in `trimImmuneDirs` (both lists are exported from
  that file for this), so either gate cannot be dropped without failing the
  aggregate. A Linux bundle cannot be built on Darwin, so this asserts the
  inputs rather than the assembled output. The derivation itself is an empty
  marker.
- `extension-bundle-modes` — pins the exec bits on `picrophone-darwin`'s
  helper and `Picrophone.app/Contents/MacOS/Picrophone` (see "Voice input
  (`picrophone`, macOS only)" above). Two halves: (a) on Darwin only, both
  paths exist in the built `pi-extra-extensions` bundle and are executable
  (`picrophone-darwin` is an os-gated optional dependency, so a Linux bundle
  has neither path); (b) on every platform, the launcher's own
  `seed_bundle_as_pi` is EXTRACTED from the assembled `start-agent.sh` (`awk` over the
  function, plus a `sudo` shim that drops `-u pi`) and run hermetically
  against a store-like source (`0555` binaries, `0444` data, read-only
  directories) over a destination that already carries a `0644` binary from
  an earlier `--no-preserve=mode` seed. It asserts the contents are replaced,
  both files come back executable OWNER-WRITABLE (so the next launch can
  reseed in place), a second run is idempotent, and the source's modes are
  never rewritten. It also requires the two
  `seed_bundle_as_pi "..."` call sites in `start-agent.sh`, and that neither
  the launcher nor the extracted function reintroduces `--no-preserve=mode`.
  No `sudo`, `nono`, npm or network.
- `extension-patch-discovery` — `extensions/patches/default.nix`'s discovery,
  asserted at EVAL time against a fixture tree (`checks/fixtures/
  patches-discovery/`, two extension directories): the directories come back in
  name order, a fragment added to either one runs by its `NN-` prefix with no
  list edited, the module's own `install` lines run after them, and each
  `*.mjs` yields the `$<EXTENSION>_<WORDS>` assignment (carrying the module's
  own store path) plus the `<extension><Words>` passthru export, alongside any
  export the module declares itself. The derivation is an empty marker.
- `extension-patch-validation` — the same discovery, over three malformed
  fixture trees, has to REJECT rather than degrade: a module re-declaring the
  passthru export its own `*.mjs` derives, a `default.nix` that is a bare
  attrset instead of the `{ lib }: { ... }` function, and a fragment without
  the `NN-<words>.sh` shape. Each is checked with `builtins.tryEval` around a
  `deepSeq` of the discovered phase, so a silent skip or override fails this
  check. Empty marker derivation.
- `extension-patch-exports` — the REAL tree, as the bundle consumes it: the two
  patch directories in their previous order
  (`pi-subagents-worktrees`, then `picrophone`), the 14 phase lines in exactly
  the order before discovery (the worktrees fragment, then picrophone's eight
  module-variable assignments, then its five fragments, matched by one
  distinctive marker per line), and the complete module-export surface: the
  aggregator's own `passthru` set is exactly the eight `picrophone*` names, and
  the built `pi-extra-extensions` carries every one of them as a string (its
  derivation attributes make an exhaustive enumeration of the attrset
  meaningless, so the bundle side is checked by name). The phase's build
  behaviour is the aggregate building `pi-extra-extensions`; this check pins the
  composition. Empty marker derivation.
- `share-cleanup` — the standalone `tests/share-cleanup.test.sh` harness over
  `scripts/libs/share/lib.sh`'s macOS live-share ACL traversal (reached through
  `share_grant`/`share_release`, which `lib-common.sh` re-exports). The build
  lays the harness, that aggregator and `scripts/libs/` out in the
  `<stack>/{tests,scripts}` tree the harness derives the libraries from — its own
  location, so nothing here names a directory — then runs it with `bash`. Its
  stub binaries are written with
  `#!/usr/bin/env bash`, which a sandboxed Linux build has no `/usr/bin/env`
  for, so the check repoints each shebang at its own `bash` on the way in; the
  harness is invoked through `bash` either way. Everything else it pins — one
  tree walk per ACL operation, the exact ACEs, batched `chmod`, symlinks and
  non-directories untouched, `share_release` walking once for both principals
  — runs with `sudo`, `chmod`, `find` and `uname` replaced, so no host state,
  no NFSv4 ACLs and no `nono` are touched.
- `stack-instance-launch` — which source tree a launch resolves, with two other
  copies of this stack under a stand-in `$PERSONAL_MONOREPO_LOCATION/nix` — the
  name this stack used to hard-code, and a second name — each carrying a persona
  of its own, plus a READ-ONLY copy of the selected tree standing in for the
  store copy a flake reference builds the apps from. From a working directory
  outside every copy it drives the real launcher's `--dry-run`: the reported
  `stack source:` and the profile file, agent config tree and persona list all
  come from the SELECTED copy; neither other copy's persona appears and nothing
  under them is written (`find -newer`); `shell.sh --dry-run` resolves its shared
  nono base from the same tree; and the launcher's `gen-profile.sh` and both
  `build_stack_bundle` call sites are `$STACK_DIR`-relative with no repository
  directory named anywhere. No `sudo`, `nono`, npm or network.
- `stack-instance-detached` — the generated `--detached` wrapper and supervisor
  (`scripts/libs/launcher-detached/lib.sh`) against a READ-ONLY stack instance
  under a name the repository does not use, with another copy in the monorepo:
  the wrapper carries `PI_STACK_INSTANCE` and sources `lib-common.sh` from the
  instance, the supervisor generates the profile with that instance's
  `gen-profile.sh`, neither generated half names a repository stack directory,
  and re-sourcing the aggregator from the wrapper's OWN `export` lines lands on
  the same `PERSONAS_DIR`. No `sudo`.
- `stack-instance-source` — the source-side half: the aggregator and its
  libraries laid out in a fixture tree of this check's own naming (as
  `tests/share-cleanup.test.sh` does), with a persona-carrying copy in the place
  a repository search would look. A plain `. lib-common.sh`, with no
  `PI_STACK_INSTANCE` in the environment, has to resolve `STACK_DIR`,
  `PERSONAS_DIR` and the discovered personas from THAT tree. No `sudo`.
- `stack-bundle-reference` — the bundle references (see "Bundle builds" above).
  A store copy of this repository is a Git work tree with the selected instance
  inside it, READ-ONLY and under a name of its own; a `nix` stub answers both
  reference forms as the host reproduced them — a SCHEMELESS path with the source
  tree, a `path:` reference with the package output — and records every reference
  it is asked for. The launcher's OWN `stack_flake_ref`, `build_stack_bundle` and
  `seed_bundle_as_pi`, EXTRACTED from the assembled `start-agent.sh` (`awk` over
  each function, with a `sudo` shim that drops `-u pi`), are driven for real: each
  bundle has to resolve to its package output, every recorded reference has to
  carry the `path:` scheme and the SELECTED instance, and seeding those outputs
  puts `Picrophone.app`'s binary and a skill's `SKILL.md` in the agent dir. The
  source-tree answer is then REFUSED (non-zero, naming the output and the missing
  `node_modules/`) instead of being seeded. No `sudo`, `nono`, `nix`, npm or
  network.
- `app-definitions` — the public `apps.<system>` surface `nix flake check`
  validates: every entry is exactly `{ type = "app"; program = ...; }` (an
  attached derivation is what makes the check reject every app), the app names
  are exactly the ones this stack ships, each runs its pinned command, and every
  app derivation BUILDS (its `program` path is a build input of the check, so it
  has to exist and be executable). Empty marker derivation; no `sudo`, npm or
  network.

Keep new fixtures in a `checks/nix/` module, not in `packages`/`apps`: packages
and apps must stay lazy and must never depend on `checks`, while
`aggregate-check` depends only on packages, apps, and the discovered check
modules — no self-reference, no cycle. A check name may come from exactly one
module; the merge throws on a duplicate. The individual fixtures stay exposed
for debugging (`nix build .#checks.<system>.gen-profile-self-test`, etc.).

## Improvements (not built)

- **Mediated tools with their own credentials**: `kubectl`, `gh`,
  `agent-validate` with per-plan domains via nono's `command_policies`,
  using per-provider credential routing instead of broad ambient access.
- **Phantom-token credentials**: an OAuth capture provider for `pi`'s
  login and credential routes for static API keys, instead of handing
  `pi` the real token/key value directly.
- **Rollback snapshots** (`--rollback`), primarily useful for a future
  debug profile.
- **Signed instruction files/skills** via Sigstore trust.
- **A curated `deny_domain` list** — hosts that can never be approved,
  regardless of user action. Sources for such a list are undecided; start
  hand-curated and auditable rather than importing a third-party
  blocklist wholesale.
- **A debug profile**: restricts only critical files/secrets and any
  ability to update or rebuild the system, rather than the much narrower
  work profile's allow-list model — read-only exposure of the user's home
  (via ACLs) and system state access via group membership (e.g.
  `systemd-journal`). Edits to system config would still go through a
  mono-flake copy + `agent-stage` + the user running `update`, same as
  the work profile.
- **Output-directory exec gate** (build results readable but not
  executable): not achievable on Linux today, because read implies exec
  there (see "Exec ceiling (Linux)" above). Revisit only if nono
  separates read and exec grants in a future version.
- **Resource limits** (cgroups), Linux-only.
- **DNS exfiltration mitigation**: DNS resolves inside the sandbox even
  for hosts that haven't been network-approved — an open exfiltration
  channel that Landlock does not close by itself.
- **`unlink_protection` vs. worktree cleanup/`agent-stage`**: this group
  is kept in the work profile, but its interaction with git worktree
  teardown and `agent-stage`'s own operations has not been verified end
  to end — confirm before relying on it under load.

**Not planned at all**: per-endpoint L7 network rules (deeper than
host-level allow/approve).
