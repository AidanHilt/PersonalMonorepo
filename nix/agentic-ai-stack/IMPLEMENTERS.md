# nix/agentic-ai-stack — Implementers

A Nix-built sandbox for running the Pi coding agent against real projects,
isolated by [nono](https://github.com/nolabs-ai/nono) (Landlock on Linux,
Seatbelt on macOS) and a dedicated, untrusted `pi` user — not a container
boundary. See the [root IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the
repo-wide convention and [README.md](README.md) for the usage guide; this file
is architecture and design.

## Goal

- A hard, OS-level isolation boundary around the agent (filesystem and
  network), not just app-level permission prompts.
- Reproducible, declarative deployment via Nix — no manual host setup, no
  config drift.
- Multi-provider frontier model access, no local model serving.
- No secrets ever committed to the repo or baked into the Nix store.

Supported on both macOS and Linux (NixOS).

## Threat model

**In scope:** a prompt-injection or misbehaving-agent scenario where `pi` is
induced to run destructive commands, exfiltrate data, or reach systems/hosts it
shouldn't; accidental credential leakage (into git, into the Nix store, into
logs).

**Explicitly out of scope / accepted risk:** a fully malicious, targeted attack
against the host OS itself (not a hard security boundary against a determined
attacker with local code execution already on the host).
Availability/performance guarantees. A low-bandwidth DNS exfiltration channel
and fixed-output-derivation Nix fetches that bypass the sandbox's
network-approval path entirely (see "Improvements (not built)" below).

**Key architectural principle:** `pi`'s own permission system (ask/allow/deny
prompts, `personas/work/agent/extensions/pi-permission-system/config.json`) is a
*habit-forming guardrail*, not the security boundary. The actual boundary is
two independent layers:

1. **nono** enforces filesystem and network limits at the OS level (Landlock on
   Linux, Seatbelt on macOS) before `pi` even starts, driven by a flake-owned
   JSON profile (`personas/shared/common.base.json` plus the persona's own
   `personas/<persona>/profile.base.json`) that is the **ceiling** on what the
   sandboxed process can ever do. nono's own capability-expansion path
   (seccomp-notify, Linux-only) is disabled and never used: Seatbelt profiles
   can't be updated live, so relying on a Linux-only mechanism would create a
   platform asymmetry. Escalating beyond a running session's grants means
   relaunching with an added `--add <path>` and `pi --resume` — uniform across
   platforms.
2. **The untrusted `pi` user** is a dedicated, non-`trusted-users` system
   account (`nix/mono-flake` provisions it, with home/state under
   `/var/lib/pi`) that `pi` always runs as, via a narrow NOPASSWD+SETENV sudo
   rule. This is what prevents trusted-user-style abuse of the Nix daemon access
   the sandbox grants (see "Nix daemon access" below), and the reason
   `pi-permission-system`'s own prompts can stay a guardrail rather than a
   boundary.

`pi`'s own tool-call permission floor (`pi-permission-system`) constrains only
`pi`'s own calls within the nono ceiling; subprocesses it spawns get the full
nono ceiling, so a deterministic tool spawned as a subprocess may end up wider
than the `pi` tool itself.

## Personas: the hierarchy and the shared base

Each persona has its own flake-owned static profile, agent config tree, agent
dir and runtime settings, plus ONE shared base all of them extend. Each persona
is one directory under `personas/`; the shared base and the shared web-search
config live in the reserved `personas/shared/`. The runtime is shared too (one
`pi`/`nono` build, one `pi-extra-extensions`/`pi-extra-skills` bundle, one
optional shared `auth.json` store) — the difference is entirely
configuration-layer. Two personas ship today (`work`, the coding persona, and
`dm`, the Pathfinder 2e planning assistant); the launcher treats them exactly
like any persona added tomorrow.

- `personas/shared/common.base.json` — the shared base: groups
  (`node_runtime`, `user_caches_{macos,linux}` and `linux_sysfs_read`
  platform-gated, `unlink_protection`); `security` (`signal_mode = isolated`,
  `capability_elevation = false`); `workdir` read-write; `filesystem` (`/tmp`
  read-write, no `deny` list, and the macOS-gated
  `filesystem.unix_socket_dir_bind` on `/tmp/picrophone` — see "Voice input"
  below); the shared `network.allow_domain` hosts (model/search providers, the
  helm chart repositories, the LAN hosts); `rollback` exclusions; the shared
  `environment.allow_vars` list and the persona-independent `HELM_*`
  `set_vars`; and the six deny-only system command policies. Extends nono's
  built-in `default`. It is persona-NEUTRAL by contract: a grant added here
  widens BOTH personas, so persona-specific reach never belongs in it
  (`profile-inheritance` pins that it carries no `filesystem.unix_socket`, no
  `open_port`, no mediated `nix`, no approval webhook, no `@git` scratch
  `HOME`, and no persona-only egress host). Linux is allow-list only:
  `filesystem.deny` is never used, since Landlock refuses to start with
  deny-inside-allow — macOS (Seatbelt) has no such restriction but the profile
  stays allow-list-shaped on both for consistency. There is deliberately NO
  `allow_launch_services`.
- `personas/work/profile.base.json` — `extends: ["pi-sandbox-common"]` plus only
  its own reach: `groups.include: git_config`, the Nix daemon socket
  (`/nix/var/nix/daemon-socket/socket`) in `filesystem.unix_socket`, the
  mediated `nix` command policy, `network.open_port: [6443]`, its own
  `network.allow_domain` entries (GitHub, the Go proxy, the Nix cache),
  `open_urls` (`auth.openai.com`, `github.com`, plus `allow_localhost`), the
  `GOCACHE`/`GOPATH`/`PI_SANDBOX__SECRET__*` `allow_vars` additions, and
  `network.approval_backends`/`approval_defaults` pointing at a `webhook`
  backend whose URL is the literal placeholder token
  `__APPROVAL_WEBHOOK_URL__` (filled in at launch time by
  `scripts/gen-profile.sh` once the approval helper is running).
- `personas/dm/profile.base.json` — `extends: ["pi-sandbox-common"]` plus the
  PF2 reference sites (`aonprd.com`, `2e.aonprd.com`, `paizo.com`), its
  narrower `open_urls` (just `https://auth.openai.com`, plus
  `allow_localhost`), and the same approval webhook placeholder. Its
  reductions are what the file does NOT add, and they are the point (pinned by
  `dm-profile`):
  - **no `filesystem.unix_socket` at all** (no Nix daemon socket) and **no
    mediated `nix` command policy** — there is nothing for one to talk to, and
    that persona has no business evaluating flakes. The one socket grant it
    carries is the shared base's macOS-only
    `filesystem.unix_socket_dir_bind` on `/tmp/picrophone`: both personas
    share one extension bundle, so both need picrophone's voice socket
    bindable; it is direct-children-only and adds no reach beyond `/tmp`, which
    both profiles already grant read-write;
  - `command_policies.commands` resolves to exactly the six deny-only system
    commands (`update`, `nixos-rebuild`, `darwin-rebuild`, `home-manager`,
    `nix-env`, `nix-channel`), all `{"from": {"session": "deny"}}`, declared in
    the file itself as a verbatim repeat of the shared base's block. Those
    entries are what nono calls LEGACY BLOCKED commands: they deny direct exec
    of those binaries and activate command mediation for the resolved profile
    while adding no per-command sandbox of their own. The repeat is not policy
    — a deny declared locally resolves identically to the same deny inherited
    (`dm-profile` pins it against the base's block) — it is a LICENCE: nono
    validates a profile DOCUMENT before it resolves `extends`, so
    `command_policies.executable_dirs` is only accepted in a file that declares
    a commands object of its own (see "Exec gate under command mediation"
    below);
  - `groups.include` adds nothing, so `git_config` is absent (a campaign folder
    is not a git repository) while the base's groups stay;
  - `network.allow_domain` adds only the PF2 sites, with **no `open_port`** (no
    Kubernetes API grant);
  - `open_urls.allow_origins` is just `https://auth.openai.com`;
  - `environment` is absent, so the base's allow-list comes through unchanged.
    That list keeps `PI_*`, which is what lets `start-agent.sh`'s exported
    `PI_CODING_AGENT_DIR` reach the payload — without it the DM session would
    silently fall back to the WORK agent dir. It carries no
    `GOCACHE`/`GOPATH` (no Go toolchain in either persona's base; the work file
    adds them) and no `PI_SANDBOX__SECRET__*` leftover (work-only; secret names
    are allow-listed dynamically anyway).

### How nono resolves the shared base

`extends` resolves by NAME only — a built-in profile, a package profile,
`<name>.json` in the user profile directory, or, for a profile given by file
path, a sibling `<name>.json` in that profile's OWN directory. Paths (relative
or absolute) are rejected outright (`invalid base profile name`), and profile
names allow alphanumerics and hyphens only — which is why the repo file is
`common.base.json` while the name both personas extend is `pi-sandbox-common`.

The file `nono run --profile` actually reads is the GENERATED launch profile
under `$SESSIONS_ROOT/<name>-<timestamp>/`, so `start-agent.sh` installs
`personas/shared/common.base.json` beside it as `pi-sandbox-common.json` on
every launch (foreground via `write_as_pi`, the `--detached` supervisor by a
plain `cp`, since that already runs as `pi`), and `shell.sh` installs it beside
its own `shell-profile.json` copy when the run has none. Validating a persona
profile on its own therefore means putting `common.base.json` beside it under
that name first; `nono profile show` on the bare repo file fails with "base
profile 'pi-sandbox-common' not found".

What the split relies on from nono, and what the checks pin: array fields
(`filesystem.*`, `allow_domain`, `open_port`, `rollback.*`, `groups.include`,
`environment.allow_vars`) append and dedupe (so resolved order is
base-then-child, which is why the checks compare sorted sets);
`command_policies.commands` and `environment.set_vars` merge per entry;
scalars are child-wins; and `open_urls` REPLACES wholesale when the child
provides it — which is why both personas keep their own `open_urls`, and why
the webhook URL placeholder lives in the persona file rather than the shared
base: `gen-profile.sh` substitutes tokens only in the launch-time copy it
writes, and no other file nono reads for a session may carry one. The one rule
no resolved JSON exposes is the `allow_vars` append (`nono profile show --json`
omits `environment` entirely), so `profile-inheritance` asserts the rule is
still documented in `nono profile guide`.

Inheritance never comes to the rescue of a malformed CHILD document: a field
that is only valid beside a non-empty `command_policies.commands` object has to
sit beside one IN THAT FILE, and an inherited `commands` object cannot satisfy
it. That is why `personas/dm/profile.base.json` repeats the six deny-only
commands instead of receiving them by inheritance alone, and why
`gen-profile.sh` refuses (composition step 7) to emit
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

**The shared agent layer (`personas/shared/agent/`).** Optional, and the only
part of `personas/shared/` that lands in an agent dir: the launcher layers it
into `$AGENT_DIR` BEFORE `personas/<persona>/agent/`, so a file both trees
carry ends up with the persona's bytes. It holds files whose content is
identical for every persona (the `bbd-local` model catalogue today); a persona
that needs a different value ships that same relative path in its own tree
instead of a second copy here. Absent is normal and harmless (nothing is
copied); present but not a real directory (a symlink, a regular file) is a hard
error from `persona_require_launchable` (`persona_shared_agent_problem`),
because the layer is copied into a pi-owned directory and must not be a link
out of the checkout, matching the rule for `personas/<persona>/agent/` itself.

Nothing outside `scripts/libs/personas/lib.sh` names any of those: the launcher
resolves `--profile <name>` by listing `personas/` and deriving the profile
file, config tree and settings file from the name, and `agent_dir_for` derives
the agent dir the same way. There is no per-persona `case` block and no
per-persona path constant in any script (`persona-discovery` pins both).

**What makes a directory a persona.** The name matches `^[a-z][a-z0-9-]*$`, and
it holds `profile.base.json` and `agent/`. That pattern is the containment rule:
it admits no `/`, no `..`, no leading `-` and no `.` prefix, so a path derived
from a validated name cannot leave `PERSONAS_DIR`. The persona directory, its
profile file and its agent directory must each be a real entry rather than a
symlink, so a link pointing outside the checkout is refused instead of
followed. A top-level FILE (the directory's own `README.md`) and a `.*` scratch
directory are not personas; every other entry that fails those rules is a HARD
error naming it. `persona_require_launchable` enumerates the whole tree before
resolving anything, so that error fails EVERY launch, not just one aimed at the
broken directory.

**Every valid persona launches.** There is no allow-list and no persona name is
a behaviour switch: `work`, `dm` and a persona added tomorrow go through the
same `persona_require_launchable` gate and the same settings mechanism. The gate
is discovery plus the persona's own `runtime.json` — an unknown name is refused
with the list of what WAS discovered, and an unusable settings file is refused
with a message naming the persona, the file and the offending field, always
before any directory, credential or grant is touched.

**Runtime settings (`personas/<name>/runtime.json`).** The whole per-persona
behaviour surface, and deliberately small: `gitIdentity` (`required` |
`optional`), `go` (boolean), `mediatedNix` (boolean) and `auth` (`shared` |
`local`). Every field is optional and an absent file is the same as an empty
object; both mean the minimal defaults — `gitIdentity: optional`, `go: false`,
`mediatedNix: false`, `auth: shared`. The file only decides what the launcher
PREPARES for the payload (git-identity lookup strictness, Go cache/module
directories and env, the mediated `nix` scratch `HOME`, and whether `auth.json`
is linked to the shared store); it can never grant a nono permission, because
those live in the persona's `profile.base.json` alone. A symlink, a non-regular
file, invalid JSON, a non-object, an unknown field or a wrong type/value is a
hard error, never a silent fallback to the defaults. `work` sets all four
(`required`/`true`/`true`/`local`), `dm` sets `optional`/`false`/`false`/
`shared`.

**Launch settings (`personas/<name>/launch.json`).** The per-persona defaults
the launcher applies to every launch of that persona: default `start-agent.sh`
flags (argv tokens, with `${HOME}`, `${PERSONAL_MONOREPO_LOCATION}` and
`${PI_SANDBOX__KUBECONFIG_DIR}` the only expanded placeholders — the last
carries gen-kubeconfig's own
`${PI_SANDBOX__KUBECONFIG_DIR:-$HOME/.config/pi-sandbox/kubeconfigs}`
fallback, so a relocated kubeconfig directory needs one setting, not two), an
optional default workdir, and the persona's secret retrieval definitions — each
a validated environment-variable NAME, a selector for exactly the KeePass
retrieval helper or `cat`, and an explicit argument list; retrievals run on the
HOST and their values reach the session as `PI_SANDBOX__SECRET__<NAME>`
environment variables, never argv. The launcher's `persona-launch` library is
the only consumer, and it applies the file the same way for a direct
`nix run .#start-agent` and for the thin `nix/scripts` wrapper. Validation lives
in the personas library (`persona_launch_problem`) — the ONE copy of that
schema — so the launcher and `persona-launch-config` cannot drift apart;
`secrets` and `workdir` are validated INDEPENDENTLY, so well-formed secrets
cannot carry a broken workdir past the check. The two executables a file may
name are pinned by `flake.nix`'s prelude to store paths (`cat` from coreutils,
the keepass helper from this flake's `scripts` input), and a keepass helper
outside the store is refused. `cat` runs through the pinned path AS WRITTEN:
coreutils ships one multi-call binary plus a `cat` symlink to it and picks the
applet from argv[0], so resolving that symlink would run the package binary,
which is no applet at all. See `personas/README.md` for the schema and caller
precedence (explicit caller secrets win per NAME; a caller `--workdir`
overrides a configured default, and a configured campaign workdir is created
only for the default).

**Agent dir mapping.** The persistent agent dir is derived uniformly as
`/var/lib/pi/.pi/agent-<persona>` — `agent-work`, `agent-dm`,
`agent-<name>` for anything new. `agent_dir_for` only ever names the standard
path: it has no legacy alias and this stack carries no migration code. A host
that installed the stack before the hierarchy existed holds its work state at
`agent/`, and reaches it through the ONE symlink
`agent-migrate-persona-state` (`nix/scripts`, a host-side command outside this
stack) creates — `/var/lib/pi/.pi/agent-work -> agent` — as documented in
[README.md](README.md). Nothing in this stack moves, copies or merges state,
and `auth.json` is neither read nor modified by that link.

## `gen-profile.sh` composition

`scripts/gen-profile.sh` composes a launch-ready profile from a base profile
plus per-launch filesystem grants, environment variable NAMES to allow-list
(`--allow-var`), per-launch exec directories for multi-call tools
(`--exec-dir`) and per-launch Unix socket paths to grant connect access to
(`--unix-socket`). It never calls `nono` itself — it only produces the JSON
`nono run --profile <out>` is later given. `--self-test` exercises its
dedupe/substitution logic against fixture data with no dependency on
`nix`/`nono` (`GEN_PROFILE_CLOSURE_CMD` overrides the closure lookup).

`extends` is copied through untouched: the script composes grants onto ONE
profile file and never resolves, merges or renames the inheritance chain, so
the persona file's `pi-sandbox-common` entry reaches `nono run` verbatim
(`--self-test` pins that pass-through). The cost is a layout constraint, not a
logic one: the named base has to sit beside `--out` by the time nono reads the
output (see "How nono resolves the shared base" above). The same split is why a
composed field may have to be judged against the document ALONE.

**Composition steps:**

1. Substitutes `__APPROVAL_WEBHOOK_URL__` everywhere it appears in the base
   profile with the actual per-launch webhook URL.
2. On Linux, computes the Nix closure (`nix-store -qR`) of
   `/run/current-system/sw` (the host's system profile, so grants track
   `update`; always implicit) plus, for every `--read` path itself under
   `/nix/store`, that path's own closure — falling back to granting just that
   path if the closure lookup fails. `--read` paths OUTSIDE `/nix/store` are
   never closure-expanded, just granted as-is. Everything merges, in order,
   with an **order-preserving dedupe** (`awk '!seen[$0]++'`, never `sort -u`,
   which would destroy closure ordering) into `filesystem.read` (read-only,
   never `filesystem.allow`, and never nono's `nix_runtime` group, which spikes
   confirmed grants the whole Nix store).
3. On macOS, skips the closure merge entirely and grants every `--read` path
   exactly as given, rather than guessing at a workable Seatbelt closure
   substitute.
4. Adds read-write grants (`filesystem.allow`) for `--workdir`, `--state-dir`
   (this session's own transient scratch space under
   `$SESSIONS_ROOT/<name>/state/`, NOT `PI_CODING_AGENT_DIR` — the fixed agent
   dir is granted separately, see "Fixed agent dir" below), every `--add`, and
   every `--clone`.
5. Every `--read` path NOT under `/nix/store` is also appended to the `fs_read`
   array of every `command_policies.commands[].from.session.sandbox` that
   already has one. Never creates an `fs_read` array, or a `command_policies`
   block, where one doesn't already exist. The append is additive and
   order-preserving, so the `nix` policy's dynamic
   `@git:toplevel`/`@git:common-dir` tokens stay exactly where the base profile
   put them — they are nono-expanded tokens, not paths on disk.
6. Appends every `--allow-var NAME` to the top-level `environment.allow_vars`,
   after whatever the base profile already lists. These are environment
   variable NAMES only (never values) — the names `start-agent.sh` exports
   secrets under, handed over so nono's own `allow_vars` filter does not strip a
   bare, dynamically named variable. Skipped entirely when no names are given.
7. Appends every `--exec-dir` path to the top-level
   `command_policies.executable_dirs` array, keeping any entries the base
   profile already lists (in order) ahead of the new ones and passing the merged
   list through the same order-preserving dedupe as step 2. Nothing is written
   when no `--exec-dir` is given. When one IS given, the document it is written
   into must declare a non-empty `command_policies.commands` object: nono
   validates that document before it resolves `extends` and rejects
   `executable_dirs` on one with no commands ("invalid
   command_policies: inactive_non_empty"), so an inherited deny-only `commands`
   object cannot license the field. A persona profile that declares commands of
   its own (work's mediated `nix` policy, DM's verbatim repeat of the six
   deny-only entries) is licensed as written; for one that inherits them,
   `--common-profile <the shared base it extends>` makes this step repeat that
   base's `command_policies.commands` into the generated document verbatim,
   which is the same resolution and grants nothing. Without either, the step
   FAILS instead of dropping the entries, so a newly added persona can never
   silently lose its exec dirs. These are multi-call tools' libexec directories
   (`git`'s `libexec/git-core`), which nono's tool sandbox denies for exec
   unless they are listed there.
8. Appends every `--unix-socket` path to the top-level `filesystem.unix_socket`
   array (the CONNECT grant) after any entries the base profile already lists,
   through the same order-preserving dedupe, so a per-launch socket can be
   granted as exactly one path instead of a directory range. Nothing is written
   when no `--unix-socket` is given.
9. Validates the result with `jq empty` and writes it atomically (a temp file in
   `--out`'s own directory, then `mv -f` over the final path).

**Exec ceiling (Linux)**: the nono read-grant list *is* the exec ceiling — read
implies exec, there is no "read-only but not executable" state. The profile's
store grants are the closure of the host's system profile, recomputed at each
launch so grants track `update`, plus this stack's own tools (`pi`,
`agent-validate`/`agent-plan-create` if present). That is defence in depth, not
a hard guarantee: interpreters already present in the baseline closure can still
run agent-written scripts.

**Exec gate under command mediation
(`command_policies.executable_dirs`)**: EVERY launch profile resolves with
`command_policies.commands` present — the shared base carries the six deny-only
system commands — so nono's tool sandbox is always active for this stack. That
gate builds the session's EXECUTE grant from every trusted directory on `PATH`
(see nono's [Tool Sandbox](https://nono.sh/docs/cli/features/tool-sandbox)
docs): a binary living outside `PATH` is denied unless it is reachable through
`PATH`, added to `command_policies.executable_dirs`, or modeled as a
command-policy hop of its own. Read grants do NOT satisfy it: `nono why --self`
reports both paths as read-allowed while exec is still refused. Multi-call tools
break on this because they re-exec their own helpers by ABSOLUTE path:
`git worktree add` re-runs `<git-pkg>/libexec/git-core/git` and fails with
`fatal: cannot exec reset: Permission denied`, which blocks every
worktree-isolated `IMPLEMENT` dispatch (`gawk`'s `libexec/awk` is the same class
of issue but currently blocks nothing). So `start-agent.sh` resolves `git` at
every launch, takes its package root (`dirname` twice of the resolved `bin/git`)
and passes `<pkg>/libexec/git-core` to `gen-profile.sh --exec-dir`, which merges
it into the generated profile's top-level
`command_policies.executable_dirs` (composition step 7). It must be recomputed
per launch, because those store paths churn on `update`, and it is only added
when the directory actually exists, so a missing/relocated `git` degrades to no
exec-dir entry rather than a broken launch. The mechanism generalizes to any
other multi-call tool that needs it; nothing else is granted this way today.

Because nono validates each profile document before resolving `extends`, a
document whose `command_policies` carries any field other than a non-empty
`commands` is rejected outright (`invalid command_policies:
inactive_non_empty`). The work persona's file carries the mediated `nix` policy
and the DM persona's repeats the six deny-only commands, so each satisfies the
rule on its own; a persona file that declares no commands — the normal shape for
a new, minimal persona — is handled by `gen-profile.sh --common-profile`
(composition step 7). So every persona's launch profile, and the shell profile
`shell.sh` derives from `profile.json` by rewriting only the webhook URL, carries
the launcher's `--exec-dir` entry and passes `nono profile validate`, without
any persona hand-copying a policy it only inherits.

**Nix daemon access** (work profile only — the DM profile has no daemon socket
and no mediated `nix` command at all): the daemon socket plus read access on the
store paths actually needed. `nix` is mediated via `command_policies`'
`invocation_policy`: allows `build`, `eval`, `develop`, `flake check`,
`flake show`, and `--version`; denies `profile`, `copy`, `--option`,
`--extra-substituters`, `--accept-flake-config`, and denies system-rebuild
commands entirely (`update`, `nixos-rebuild`, `darwin-rebuild`, `home-manager`,
`nix profile`, `nix-env`). The untrusted `pi` user is what prevents
trusted-user-style abuse of these allowances. `--version` is allowed because
`agent-validate` records `nix --version` in `.agent/validated.json`; it reports
a version string and reads nothing, so it sits at the same trust level as the
other read-only subcommands (and its allow rule is the exact prefix
`["--version"]`, not a general escape hatch).

**The mediated `nix` sandbox starts from a minimal baseline, not from this
session.** A nono COMMAND sandbox inherits none of the session's CWD access,
broad profile groups, or filesystem grants — only what its own policy block
lists. With the payload `HOME` at `/var/lib/pi` and implementation worktrees
under `/tmp`, a `nix` process in that minimal sandbox could neither stat `$HOME`
nor `getcwd()`. Three pieces fix that without widening the trust boundary:

- **A dedicated scratch `HOME`.**
  `command_policies.commands.nix.from.session.sandbox.environment.
  set_vars.HOME` is `/tmp/pi-nix-home` (`scripts/lib-common.sh`'s
  `NIX_COMMAND_HOME`) — a THIRD home, distinct from `PI_USER_HOME` (the
  payload's real home) and from the invoking user's inherited `HOME` (which nono
  itself keeps). `set_vars` values are static and injected after `allow_vars`
  filtering, so this is the value the real mediated `nix` process sees. The
  scratch dir is `sudo -u pi mkdir -p`'d by `start-agent.sh` alongside its other
  pi-owned directories (and again by `shell.sh`, so a shell session survives a
  `/tmp` sweep between launch and shell), and is the one exact `fs_write` grant
  the policy carries for it. Deliberately NOT exported to `pi`, to `shell.sh`'s
  bash, or to the `--detached` supervisor: only the mediated `nix` process's
  `HOME` is redirected, so the flake evaluator never gets read access to pi's
  real home (auth state, agent config). Both creations are gated on the
  persona's `mediatedNix` runtime setting.
- **Dynamic worktree grants.** `fs_read` and `fs_write` include `@git:toplevel`
  (the current checkout root — the linked implementation worktree when
  applicable), which is what makes `getcwd()` and flake archiving work inside a
  worktree; `fs_read` additionally includes `@git:common-dir`, so the main
  repository's Git metadata is readable when `nix` archives a linked worktree.
  These must stay LITERAL strings in the JSON — nono expands them at
  mediated-command launch, the same way it expands `$WORKDIR`. `/tmp` wholesale
  and any part of `/var/lib/pi` are deliberately NOT granted.
- **The pre-existing grants.** `/nix/store`, `/nix/var/nix`, `$WORKDIR`, and the
  daemon socket bind are unchanged.

**Environment variable filtering**: `common.base.json`'s top-level
`environment.allow_vars` — shared by both personas — allow-lists `PATH`,
`HOME`, `USER`, `TERM`, `LANG`, `LC_*`, `TZ`, `PI_*`;
`GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_*`/`GIT_CONFIG_VALUE_*` and
`SSL_CERT_FILE`/`NIX_SSL_CERT_FILE`/`NODE_EXTRA_CA_CERTS` are there too, for
`safe.directory` registration plus forwarded git author identity, and CA trust
respectively. `work.base.json` adds only `GOCACHE`/`GOPATH` and the
`PI_SANDBOX__SECRET__*` leftover, and its `nix` command policy keeps a nested
`sandbox.environment` of its own.

Those entries are all STATIC, and the secret-related one only matches the
`PI_SANDBOX__SECRET__*` host-env spelling — which never reaches the payload,
because the launcher strips that prefix and exports each secret under its BARE
name (see "Secrets handoff" below). So the secret NAMES in play are only known
at launch time and are allow-listed dynamically: `start-agent.sh` passes one
`gen-profile.sh --allow-var NAME` per distinct secret (from `--secret
NAME=VALUE` and `PI_SANDBOX__SECRET__<NAME>` alike), and composition step 6
appends them to the generated profile's own top-level
`environment.allow_vars`. Without that handoff nono would filter e.g. a bare
`GITHUB_TOKEN` out before the payload `pi` ever started. Values are never
involved: only names are passed, and only names land in the profile.

`allow_vars` only filters what is INHERITED; the `nix` sandbox's `HOME` is
overwritten afterwards by `set_vars`, which is why `HOME` still appears in that
block's own `allow_vars`. `set_vars` is also how the payload gets the `HELM_*`
config/cache locations, which is why those appear in no `allow_vars` list.

The DM persona declares no `environment` block at all, so it resolves to exactly
the base's list: no `GOCACHE`/`GOPATH` and no `PI_SANDBOX__SECRET__*` leftover.
It DOES get `PI_*`, which is load-bearing rather than cosmetic (see "Personas"
above). It also has no `nix` command policy, so there is no nested
`sandbox.environment` to keep in sync.

## Launcher and approval helper

### Approval helper (`approval-helper/`)

A stdlib-only Go module (`vendorHash = null`). Runs OUTSIDE the sandbox, on
loopback only, and implements nono's unsigned webhook v1 approval protocol:

- Listens on `127.0.0.1:<os-assigned port>`; the bearer token lives in the URL
  path (`/<token>`). A request to any other path gets a bare 404 with **no log
  line at all** — logging even an access line would risk leaking the token into
  a log file. Startup prints one JSON line `{port, token, url}` to stdout once
  listening (and optionally to `--info-file`, mode `0600`) — that's how
  `start-agent.sh` reads the webhook URL back.
- `server.go`'s `decide()` applies, in order: a per-HOST `granted_session`
  cache (kept for the helper's whole process lifetime), a per-`host:port` deny
  cache (`--deny-cache-secs`, default 30s), then in-flight prompt dedupe
  (concurrent requests for the same `host:port` share one prompt), before
  falling back to `prompt.go`'s `prompter` interface. A UI error or `--timeout`
  (default 55s) expiry is always mapped to `denied` — fail closed, never a
  grant — and logged with the reason.
- UI selection (`--ui auto|osascript|kdialog|tmux|deny-all`): `auto` tries
  `osascript` on Darwin; on Linux, tries `kdialog` only if
  `DISPLAY`/`WAYLAND_DISPLAY` is set AND neither `SSH_CONNECTION` nor `SSH_TTY`
  is set; then tries `tmux` only if `$TMUX` is already non-empty (both as the
  Linux fallback and as Darwin's own fallback when `osascript` isn't found). If
  nothing matches, `selectPrompter` returns an error with an actionable message
  rather than silently denying every approval — a misconfigured host (most
  commonly SSH with no tmux) fails loudly at helper startup.
- `--parent-pid PID`: polls (every 1s, via `kill(PID, 0)`) and shuts down once
  that PID is gone. In `--detached` mode this points at the
  invoking-user-owned `wrapper.sh` process, not any `pi`-owned process — a
  liveness check only works when both processes share the same user.
- **Timeout alignment**: the helper's own prompt timeout (55s) is kept below the
  `network.approval_backends.dialog.timeout_secs` the nono profiles set for the
  webhook backend (60s), so the helper's own timeout always fires first and gets
  logged with a reason, rather than nono's own timeout winning the race
  silently.

### Launcher (`scripts/start-agent.sh`)

Flags: `--profile work|dm` (which persona; default `work`), `--workdir PATH`
(replaces the invoking shell's `$PWD` as the session's live-shared workdir —
same `share_path_check` gate; overrides a workdir the persona's launch settings
configure, is used only when given, and is never created), `--audit` (->
`nono --audit-integrity`), `--detached` (-> `nono run --detached`), `--voice`
(macOS only, foreground only -> starts the host-side `voice-launch-helper` and
grants the generated profile connect access to exactly its socket; default OFF,
refused on any other OS and together with `--detached`), `--add`/`--clone`
(real host paths, live-shared), `--secret`/`PI_SANDBOX__SECRET__<NAME>`,
`--name` (nono's own session name), `--resume` (pi's own flag, forwarded after
`--`), `--dry-run` (prints the resolved command INCLUDING the per-persona base
profile, config tree, agent dir, launch settings and workdir, and the personas
it discovered, secrets redacted by name only, performs no directory
creation/sudo/nono calls).

**Before the flag loop runs**, the launcher reads the caller's own `--profile`
and applies that persona's launch settings (`scripts/libs/persona-launch`): the
settings file is validated (the personas library's `persona_launch_problem`),
its `flags` become the argument list `parse_args` parses AHEAD of the caller's
(so a caller flag wins), and its workdir is validated but neither created nor
resolved yet. After the loop, the configured workdir default is created (only
when the caller gave no `--workdir` and the file asks for creation) and the
configured secrets are retrieved into `PI_SANDBOX__SECRET__<NAME>` for the
namespace scan below. That is what makes a direct `nix run .#start-agent` and
the thin `nix/scripts` wrapper identical.

**Per-persona wiring**: `PROFILE_FLAG` is resolved by DISCOVERY, not by a `case`
block: `scripts/libs/personas/lib.sh` derives the base nono profile, the agent
config tree and the settings file, and — through `scripts/lib-common.sh`'s
`agent_dir_for` — the agent dir from the persona name alone.
`persona_require_launchable` gates the launch on discovery plus a usable
settings file; there is no allow-list, so every valid persona launches. Every
launch additionally installs `personas/shared/common.base.json` beside the
generated launch profile as `pi-sandbox-common.json`. Everything else that
differs between personas is a runtime setting, so there are no other hardcoded
persona paths and no persona-name branches in the launcher:

- the seeding destination (`$AGENT_DIR`); the seeding invariants are unchanged —
  never delete the agent dir, only add/overwrite specific paths, `sudo -u pi` for
  every write under `/var/lib/pi`, tar-pipe copies for the config trees — the
  extension/skills bundles go through the launcher's own `seed_bundle_as_pi`
  instead, which keeps the store's file modes;
- **`go`**: with the setting off, no `GOCACHE`/`GOPATH` export/creation, no
  `--add` grant or `PRESERVE_LIST` entry for them, and no Go env lines in the
  `--detached` supervisor heredoc (the two modes stay consistent: the Go exports
  are written into the heredoc from a precomputed string that is empty when the
  setting is off, the same trick `NONO_RUN_EXTRA_FLAGS` uses). NOT a setting,
  deliberately: picrophone's socket directory is prepared on macOS for EVERY
  persona, because they all share one extension bundle;
- **`mediatedNix`**: with the setting off, no `NIX_COMMAND_HOME`
  (`/tmp/pi-nix-home`) creation, in the launcher and in `shell.sh` alike. The
  mediated command policy itself comes from the persona's own profile file;
- **`gitIdentity`**: `git_author_identity_env` runs for every persona, with
  `--optional` when the setting is `optional`, so a campaign folder with no
  `user.name`/`user.email` warns instead of aborting the launch. `git_safe_dir_env`
  always runs — it is env-only and harmless without a repo;
- **`auth`**: after seeding, a `shared` persona gets `$AGENT_DIR/auth.json` as a
  symlink to the one shared store `/var/lib/pi/.pi/auth.json` (created
  pi-owned, mode 0600, if absent). An `auth.json` that already exists in that
  agent dir in any form — notably a real file from an earlier login — is left
  untouched, and nothing is ever merged, rewritten, deleted or logged. A `local`
  persona keeps its own credentials and its agent dir is not touched at all.

**Read-as-invoking-user / write-as-`pi` split**: every write under
`/var/lib/pi` (the profile's agent dir and the launcher's own per-session `/tmp`
bookkeeping, as opposed to the live-shared workdir/`--add`/`--clone` paths) goes
through a narrow `sudo -u pi <cmd>` invocation (`mkdir`, `tee`, `tar -xf`,
`ln -s`, `chmod`, `cp` from a world-readable Nix store path); every read of the
invoking user's own files (`personas/<persona>/agent/` in particular) runs as
the invoking user. The `tar_copy_to_pi`/`write_as_pi` helpers stream bytes
through a pipe rather than granting either user direct filesystem access into
the other's trust domain — this is what lets the launcher work without the
invoking user needing traversal rights into pi-owned directories.

**Fixed agent dir (one per persona)**: every `start-agent.sh`/`shell.sh` session
of a given persona, whatever its `--name`, shares that persona's
`PI_CODING_AGENT_DIR` — `/var/lib/pi/.pi/agent-<persona>/`, all resolved through
`agent_dir_for`, which derives the name uniformly and special-cases nothing;
`FIXED_PI_HOME` (in `scripts/libs/agent-dirs/lib.sh`) is their shared parent.
Because the nono grant is `$FIXED_PI_HOME` — the parent, never a persona's own
agent dir — a migrated `agent-work` symlink and the `agent/` directory it
resolves to are both inside that one grant, and the shipped permission rules
name the standard spelling and its `/private` realpath (`persona-discovery`
pins all of that). `PI_CODING_AGENT_DIR` is still `export`ed explicitly by every
script that launches `pi` or a shell inside the sandbox (`start-agent.sh`,
`shell.sh`, the detached supervisor), rather than relying on `pi`'s own
`$HOME`-relative default, since `sudo -u pi` is not guaranteed to reset `$HOME`
the way a full login shell would. NEITHER that directory nor its sibling
`/var/lib/pi/.pi/web-search.json` (`FIXED_WEB_SEARCH_FILE`, shared by every
persona; its location is an inference from pi's own default, since `pi`'s source
isn't vendored in this checkout) is EVER deleted by any script in this stack;
every launch only adds/overwrites specific paths inside it. Both are granted to
the sandbox via the one `--add "$FIXED_PI_HOME"` passed to `gen-profile.sh`,
folded into `EXTRA_GEN_ARGS`, which both the foreground and `--detached` code
paths use.

```
/var/lib/pi/.pi/                 <- FIXED_PI_HOME (granted whole, rw)
  agent-work/                    <- work PI_CODING_AGENT_DIR (agent_dir_for work)
    extensions/, skills/         <- pi-extra-extensions/pi-extra-skills output
    settings.json, AGENTS.md, agents/*,
    extensions/pi-permission-system/, models.json
                                 <- personas/shared/agent/ laid down first, then
                                    personas/work/agent/ over it (never
                                    destructively)
    auth.json                    <- pi's own OAuth file for the work persona
  agent-dm/                      <- DM PI_CODING_AGENT_DIR (agent_dir_for dm)
    ...                          <- the SAME runtime bundle, the SAME shared
                                    layer, then personas/dm/agent/ on top
    auth.json                    <- SYMLINK to ../auth.json
  auth.json                      <- the shared OAuth store (DM today)
  go/                            <- GOPATH where the runtime settings enable Go
  web-search.json                <- personas/shared/web-search.json (every persona)
```

**Per-session state layout** (`$SESSIONS_ROOT/<name>-<timestamp>/`,
`SESSIONS_ROOT` defaulting to `/tmp/pi-sessions`, overridable via
`PI_STACK_SESSIONS_ROOT`; `<name>` defaulting to `"pi"`). Everything here is
TRANSIENT bookkeeping for this one launch, not relied on to survive a reboot or
a `/tmp` cleaner sweep (a live nono session is always independently discoverable
via `nono ps` against the shared nono state dir, never by this directory
existing):

```
state/sessions/       <- the gen-profile.sh --state-dir grant (scratch space for
                         this run; NOT where auth.json lives)
shared-paths          <- one realpath per line (workdir first, then every
                         --add/--clone extra)
workdir-path          <- the single realpath of this run's live-shared workdir
profile-flag          <- the profile this run was launched with (absent = work)
profile.json          <- the gen-profile.sh output passed to nono run --profile
supervisor.sh, supervisor.log, approval-helper-info.json
                      <- --detached mode only
```

**Idempotent seeding / `--resume`**: every launch re-syncs
`agent/{extensions,skills}/` (under that persona's own agent dir; through
`seed_bundle_as_pi`, which also restores the store's file modes), then layers
`personas/shared/agent/` (when present) and `personas/<persona>/agent/` over it
through one `layer_agent_config_trees` call — which, like the bundle seeding,
restores owner write on every layer it copies, because a stack source tree in
the Nix store is read-only and the next layer, and `pi` itself, must still be
able to write there — plus `personas/shared/web-search.json`, but NEVER deletes
that directory first. Since this is the same directory for every `--name` of a
persona, anything `pi` itself writes there (its own session history included)
survives across EVERY launch of that profile, whatever `--name` is given —
that's what makes `--resume` meaningful. `--name` only selects the transient
per-session bookkeeping above and which workdir/`--add`/`--clone` paths get
re-shared/merged for that name root. The work persona's agent dir is never
touched by a DM launch (and vice versa): the two personas are separate config
trees in separate directories, sharing only the runtime bundle and the OAuth
store.

**Live file sharing**: the workdir and every `--add`/`--clone` extra are shared
LIVE and read-write at their real host path via `scripts/lib-common.sh`'s
`share_grant` (see "Live-share ACLs" below). `--clone` is treated as `--add`
once the host-side clone/fetch is done — both get the identical read-write
grant.

**Secrets handoff**: `--secret NAME=VALUE` / `PI_SANDBOX__SECRET__<NAME>` are
`export`ed as real environment variables on the launcher process itself (never
appended to any command's argv), then threaded through
`sudo --preserve-env=<comma-separated names>` — the `sudo` invocation's own argv
only ever lists variable NAMES, never values, so a `ps` of the launcher process
cannot recover a secret value. This relies on the NOPASSWD+SETENV sudo rule in
`nix/mono-flake`'s `_pi-user-linux.nix`/`_pi-user-darwin.nix`. The
`PI_SANDBOX__SECRET__` prefix is stripped before exporting, so both spellings
end up as the same BARE variable name inside the session (`--secret
GITHUB_TOKEN=...` wins over `PI_SANDBOX__SECRET__GITHUB_TOKEN=...`, and a
duplicate name is only exported/allow-listed once). `--secret NAME` is validated
against `^[A-Za-z_][A-Za-z0-9_]*$` at argument-parse time, before any grant or
per-run state exists, rather than failing later at `export`. The same deduped
NAME list is turned into `gen-profile.sh --allow-var NAME` arguments, added to
the shared `EXTRA_GEN_ARGS` array that BOTH the foreground invocation and the
`--detached` supervisor's generated `GEN_ARGS_QUOTED` use. `--dry-run` prints the
resulting allow-list alongside the redacted secret names.

**Detached mode** splits the lifecycle across three pieces, so the approval
helper can run as the invoking user (required for its tmux fallback to reach a
real terminal) while the agent session itself runs as `pi`: a pi-owned
`supervisor.sh` takes the helper's webhook URL, generates the profile, runs
`nono run --detached`, then polls `nono ps` every 5s until the session is gone;
an invoking-user `wrapper.sh` (in a scratch directory under
`$XDG_RUNTIME_DIR`/`$TMPDIR`/`/tmp`) starts the helper, waits for its info file,
runs `sudo -u pi -- supervisor.sh <webhook-url>`, then kills the helper and
removes its scratch directory (which holds the bearer token); and the launcher
itself starts the wrapper (`setsid`, backgrounded, disowned), blocks briefly to
confirm the helper came up, and prints both log locations.

**CA trust-store handling**: the sandbox has no default CA trust store reachable
inside it. `start-agent.sh` calls `lib-common.sh`'s `resolve_ca_bundle` to find a
host CA bundle (`$PI_STACK_CA_BUNDLE` override, then `$NIX_SSL_CERT_FILE`/
`$SSL_CERT_FILE`, then the usual system paths), grant its PARENT DIRECTORY (not
the bundle file itself) via `--read`, and export
`SSL_CERT_FILE`/`NIX_SSL_CERT_FILE`/`NODE_EXTRA_CA_CERTS` set to the resolved
bundle path, threaded through `sudo -u pi --preserve-env`.

**Sandbox `HOME` and the Go toolchain env**: every SANDBOXED process (`pi` in
`start-agent.sh`, `bash -i` in `shell.sh`, and the `pi` process the `--detached`
branch's `supervisor.sh` launches) runs with `HOME=/var/lib/pi` — the `pi` user's
real, pi-owned home (`scripts/lib-common.sh`'s `PI_USER_HOME`, as declared by
nix/mono-flake's `_pi-user.nix`; distinct from `FIXED_PI_HOME` =
`$PI_USER_HOME/.pi`). `sudo -u pi` does not reset `$HOME` the way a full login
shell would, so the sandbox would otherwise inherit the INVOKING user's home, a
directory `pi` cannot read — which also makes Nix warn about a home directory
the `pi` user doesn't own.

That `HOME` goes on the PAYLOAD, never on nono: nono itself keeps inheriting the
invoking user's `$HOME`; `HOME="$PI_USER_HOME"` is assigned only to the payload
nono launches — the inner `sh -c 'export HOME="$PI_USER_HOME"; exec "$@"'`
wrapper appended after `nono run … --` in `start-agent.sh`'s foreground launch,
`shell.sh`'s launch, and the generated `--detached` `supervisor.sh`. The OUTER
`sh -c` wrapper that pins `PATH` on the `sudo -u pi` launch and the `--detached`
supervisor's own environment do NOT export `HOME` at all, and `HOME` is never
added to `PRESERVE_LIST`. Why: nono **always** protects BOTH its legacy
`$HOME/.nono` root AND its current `$XDG_STATE_HOME/nono` root. Exporting
`HOME=/var/lib/pi` before nono starts would also create the legacy protected root
`/var/lib/pi/.nono` (`/private/var/lib/pi/.nono` on macOS), which overlaps
`system_read_macos`' `/private/var` grant — and nono refuses to initialize at all
rather than run with a protected root inside an allowed one.
`allow_parent_of_protected` is NOT an acceptable fix because it is a macOS-only
knob; the launcher stays correct on both platforms. On Linux the same split is
correct-and-harmless rather than load-bearing.

The invoking user's own `$HOME` stays strictly host-side and unchanged: the
launcher process itself, `--clone`'s cache
(`$HOME/.cache/pi-sandbox/clones`), `share_path_check`'s "refusing to share your
entire `$HOME`" guard, the git author-identity lookup behind
`git_author_identity_env`, git credentials and ACL handling all still resolve
against it, never against `$PI_USER_HOME`.

The flip side of a correct payload `HOME` is that the sandbox no longer sees the
invoking user's global git config, so a `git commit` inside a shared worktree
would fail with "Author identity unknown". Rather than writing a gitconfig or
minting a separate agent identity, the invoking repository's EFFECTIVE
`user.name`/`user.email` are resolved host-side (`git -C <workdir> config --get
...`, run as the invoking user before `sudo`/nono, so repo-local config wins over
the user's global config) and forwarded into the sandbox payload as
`GIT_CONFIG_KEY_i=user.name` / `GIT_CONFIG_VALUE_i=<value>` pairs by
`git_author_identity_env`, appended after the `safe.directory` entries of the
same mechanism and threaded through the same `PRESERVE_LIST`/`sudo
--preserve-env` path (foreground, `--detached` and `shell.sh` alike). If either
value is missing, the launcher fails early with an actionable error (naming the
`git -C ... config` commands to fix it) instead of letting a later commit fail
inside the sandbox — except where the persona's `gitIdentity` is `optional`,
which warns instead. Nothing beyond `user.name`/`user.email` is forwarded, and no
gitconfig (either user's) is ever written.

`start-agent.sh` additionally pins `GOCACHE`/`GOPATH` explicitly for a persona
whose `runtime.json` sets `go: true` — `work` today, and nothing else. Without
it a launch neither creates those directories, exports these variables,
preserves them, nor `--add`s the cache path, and a persona without Go has no
`GO*` entry in its profile's `allow_vars`. This is for determinism rather than
because `$HOME` is wrong: Go's own defaults would land under the pi-owned home
and be readable, but pinning them means a future `HOME` change can never silently
relocate the build cache or module cache out from under an existing grant.
`GOCACHE=/var/lib/pi/Library/Caches` (a dedicated path, NOT under
`$FIXED_PI_HOME`, so it needs its own `--add` folded into `EXTRA_GEN_ARGS`) and
`GOPATH=$FIXED_PI_HOME/go` (already covered by that grant). Both directories are
created (`sudo -u pi mkdir -p`) alongside the agent dir's own seeding step; both
vars are exported and added to `PRESERVE_LIST` in the foreground launch path
(mirroring `SSL_CERT_FILE` et al.), and exported inside the `--detached` branch's
`supervisor.sh` heredoc, so both code paths behave identically. Unlike `HOME`,
`GOCACHE`/`GOPATH` stay exported in the supervisor's own environment (and are
preserved to the payload): they only steer Go's cache paths, they say nothing
about nono's protected roots. The mediated `nix` command's THIRD home
(`NIX_COMMAND_HOME`) is described under "Nix daemon access" above.

## Helm config/cache and chart repositories (`HELM_*`)

The plan/dispatch/validate workflow runs `helm dependency build` before
`helm lint` for every chart that declares dependencies and has a `Chart.lock`
(see `nix/scripts`' `agent-plan-classify`). Inside the sandbox that fails for
two independent environment reasons, neither about the chart: helm derives its
config/cache locations from `$HOME` (`$HOME/Library/Preferences/helm`,
`$HOME/Library/Caches/helm`, `$HOME/Library/helm` on macOS; `$HOME/.config/helm`
and friends on Linux) and insists on writing `repositories.yaml`/
`repositories.lock` and its chart index cache; and a fresh session has no
`repositories.yaml` at all, so helm has no definition for the `http(s)://`
repository a `Chart.lock` names and fails with `Error: no repository definition
for https://bjw-s-labs.github.io/helm-charts/`.

Both are fixed flake-side, on every launch, without touching the host:

- **`environment.set_vars` in the shared base profile** pins `HELM_CONFIG_HOME`
  (`/tmp/pi-helm/config`), `HELM_CACHE_HOME` (`/tmp/pi-helm/cache`),
  `HELM_DATA_HOME` (`/tmp/pi-helm/data`) and `HELM_REPOSITORY_CONFIG`
  (`/tmp/pi-helm/config/repositories.yaml`); `set_vars` merges as a map, so both
  personas resolve with all four. These are static values injected into the
  payload *after* nono's `allow_vars` filtering, which is why no `HELM_*` entry
  appears in `environment.allow_vars` and why nothing here is exported or
  `--preserve-env`'d by the launcher (the opposite of `GOCACHE`/`GOPATH`, which
  are inherited vars and need both). The root is a fixed, pi-owned scratch path
  under `/tmp` (already granted read-write by both profiles), shared across
  sessions on purpose so the chart index cache is reused. It is deliberately
  persona-INDEPENDENT: what it fixes is a property of the sandbox's `HOME`, not
  of a persona's tooling.
- **`scripts/lib-common.sh`'s `helm_seed_repositories`** creates those pi-owned
  directories and, only if `$HELM_REPOSITORY_CONFIG` does not exist yet, writes
  it from `helm_repositories_yaml`'s scan of `$HELM_CHARTS_DIR`
  (`kubernetes/helm-charts`): one entry per distinct `http(s)://` repository URL
  named by any `Chart.lock` under it, with the repo NAME derived from the URL —
  helm resolves a dependency by URL, not by name, so the name is only a stable
  label. `file://` dependencies (this repository's own `lib/` charts) and
  `oci://` ones are skipped deliberately: helm resolves both directly and
  neither has anything to look up in `repositories.yaml`. Idempotent and
  non-destructive: an existing file — including one an agent extended with
  `helm repo add` — is never rewritten. Called by `start-agent.sh` (next to its
  other `sudo -u pi` seeding) and again by `shell.sh`, so a `/tmp` sweep between
  launch and shell can't leave helm without its config — and with no DM skip,
  unlike `NIX_COMMAND_HOME`.
- **Egress**: the chart-repository hosts those dependencies live on
  (`bjw-s-labs.github.io`, `valkey.io`, `registry-1.docker.io`) are on both
  profiles' static `network.allow_domain`, so a dependency build needs no
  approval prompt. They are the only hosts in that list that exist for tooling
  rather than for a persona's own work.

A newly committed chart with an `http(s)://` dependency therefore needs no
profile edit: the next launch's scan covers it. Three checks pin the mechanism —
`work-profile` asserts the shared base's four `HELM_*` set_vars equal
`lib-common.sh`'s constants, `dm-profile` asserts they reach the resolved DM
profile, and the `helm-repositories` fixture pins the derivation itself.

## Single nono state dir

Every session this stack starts (every `start-agent.sh` run, and every
`shell.sh` `"<name>-shell"`) shares ONE nono `XDG_STATE_HOME`
(`scripts/lib-common.sh`'s `nono_state_dir`: `/var/lib/pi/nono-xdg-state` on
Linux, `/Users/Shared/pi-nono-state` on macOS by default — either overridable
via `PI_STACK_NONO_STATE_ROOT`; macOS can't live under `/var`, see that
function's own comment). A single `nono ps` against this one directory lists
every live session at once (see `ps.sh` below), and
`attach.sh`/`stop.sh`/`shell.sh` all resolve the exact same path.

**Wipe-before-launch / wipe-after-stop**: `start-agent.sh` wipes this shared
state dir before launching, but ONLY if `nono ps` against it shows NO other
session already live (`lib-common.sh`'s `nono_any_session_running`) — a live
sibling session's state must never be torn out from under it. `stop.sh` does the
same check AFTER a successful `nono stop` of its own session, wiping only if
nothing else is left live. Both wipes preserve `nono/audit`
(`lib-common.sh`'s `nono_state_wipe_preserving_audit`). nono's exact `nono ps`
"nothing running" output isn't documented in this checkout, so this
conservatively treats any non-empty `nono ps` output as "something's live".

## Auto-select (`attach`/`shell`/`stop` with no `<name>`)

`attach.sh`, `shell.sh`, and `stop.sh` all accept an OPTIONAL `<name>`. When
omitted, `lib-common.sh`'s `resolve_name_or_auto` lists live MAIN sessions
(`nono_list_live_main_sessions`: best-effort parsing of `nono ps`'s output, minus
any `"<name>-shell"` entries) and auto-selects when exactly one is live; zero or
several live sessions is a hard error listing the candidates. `shell.sh
--dry-run` always requires an explicit `<name>` (auto-select needs a live
`sudo -u pi nono ps` call, which `--dry-run` must never make). `stop.sh`
additionally folds in leftover `$SESSIONS_ROOT/<name>` bookkeeping directories
that have NO live session at all — the recovery path for a crashed/interrupted
launch — into the same "exactly one candidate" rule. `ps.sh` and
`update-pi-extensions.sh`/`gen-kubeconfig.sh` take no session name at all and
are unaffected.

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
  every persona path is derived from); `SESSIONS_ROOT=/tmp/pi-sessions`
  (overridable via `PI_STACK_SESSIONS_ROOT`). `PI_STACK_INSTANCE` is the stack
  INSTANCE these scripts were built from: every app wrapper in `flake.nix`
  exports it as `self.outPath` — a read-only store copy for a flake reference —
  and `lib-common.sh` derives it from its own location for a standalone harness.
  Nothing in this library names a directory in the repository, so the stack runs
  under any stack-directory name and from any working directory. `STACK_DIR` IS
  that instance, and every runtime resource resolves from it: `personas/`,
  `gen-profile.sh`, and the flake reference `stack_flake_ref` derives for the
  extension and skill bundle builds. Intentional repository-wide paths (the
  `helm-repos` library's
  `$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts` chart discovery),
  external persistent state (`/var/lib/pi`, `/tmp/pi-helm`) and host secret
  locations stay where they are.
- `personas` — the persona hierarchy: `PERSONAS_DIR`'s layout constants
  (`PERSONA_PROFILE_BASENAME`, `PERSONA_AGENT_SUBDIR`,
  `PERSONA_RUNTIME_BASENAME`, the reserved `PERSONA_SHARED_NAME`), the shared
  `COMMON_PROFILE`/`COMMON_PROFILE_NAME`/`CONFIG_WEB_SEARCH`/`SHARED_AGENT_DIR`,
  `DEFAULT_PERSONA`, the discovery API (`persona_name_is_valid`,
  `persona_problem`, `persona_discover`, `persona_dir_for`,
  `persona_profile_for`, `persona_config_dir_for`, `persona_runtime_file_for`),
  the shared agent layer's guard (`persona_shared_agent_problem`), the launch
  gate (`persona_require_launchable`), and the runtime settings API
  (`persona_runtime_problem`, `persona_runtime_field`,
  `persona_git_identity_required`, `persona_go_enabled`,
  `persona_mediated_nix_enabled`, `persona_auth_mode` and the
  `PERSONA_RUNTIME_*_DEFAULT` constants).
- `agent-dirs` — `PI_USER_HOME`, `NIX_COMMAND_HOME`, `FIXED_PI_HOME`/
  `FIXED_WEB_SEARCH_FILE`, and `agent_dir_for` (the single authority on
  per-persona agent dirs: `$FIXED_PI_HOME/agent-<persona>` for every persona,
  derived from the name with no special case and no legacy alias; anything not a
  discovered persona is a hard error rather than a silent fall-back to work).
- `session` — process and session handling: `stack_bin_path`/`resolve_stack_bin`/
  `resolve_stack_bin_applet` (a tool's path from the environment variable that
  pins it, else `command -v` on `PATH`; the second resolves symlinks, the third
  keeps them, because a multi-call package picks its applet from argv[0]),
  `validate_run_name` (anchors a run name to `^[A-Za-z0-9._-]+$`, rejecting path
  traversal), `require_run_dir`, `nono_state_dir`,
  `nono_state_wipe_preserving_audit`, `nono_any_session_running`,
  `nono_list_live_sessions`/`nono_list_live_main_sessions`,
  `resolve_name_or_auto`, `nono_session_running`, `resolve_ca_bundle`,
  `resolve_shell_env_grants` (resolves `/etc/profile`/`/etc/bashrc`-and-
  whatever-they-source grants to their real, symlink-free targets at launch
  time), plus the host-side helper startup every launch path shares
  (`helper_log_path`, `start_approval_helper`).
- `share` — the live-file-sharing primitives (`share_path_check`, `share_grant`,
  `share_release` and the macOS ACL helpers behind them).
- `session-bookkeeping` — `profile_flag_write`/`profile_flag_read` (records/reads
  `RUN_DIR/profile-flag`; `profile_flag_read` falls back to `work` when the file
  is absent) and `share_record_paths`/`share_read_paths`/`share_write_workdir_path`/
  `share_read_workdir_path`.
- `git-env` — `git_safe_dir_env`/`git_author_identity_env` and the
  `GIT_CONFIG_*` bookkeeping behind them.
- `helm-repos` — the `HELM_*` constants and
  `helm_seed_repositories`/`helm_repositories_yaml`.
- `pi-writes` — `write_as_pi`.
- `picrophone-socket` — `PICROPHONE_SOCKET_DIR` and the socket-directory ACL
  logic.
- `launcher-help`, `launcher-args`, `launcher-prepare`, `launcher-voice`,
  `launcher-detached` — the launcher's own cohesive blocks (`--help` text,
  argument handling, the bundle builds plus the `pi`-owned seeding
  (`layer_agent_config_trees`: the optional shared agent tree first, the
  persona's own over it) and `--dry-run` report, the voice helper launch, and
  the generated `--detached` supervisor/wrapper).
- `persona-launch` — applying a persona's launch settings: `launch_settings_argv`
  (validation through the personas library's `persona_launch_problem` plus the
  default argument list the launcher parses ahead of the caller's),
  `launch_workdir_default` and `launch_secrets_retrieve` (the two steps that run
  after parsing), and the `LAUNCH_*` constants.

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
site is not necessarily the one being built. Where the rest of this document
names `scripts/lib-common.sh`'s `<symbol>`, the definition lives in the
`scripts/libs/<subject>/lib.sh` listed above; the aggregator only re-exports it.

### The selected stack instance

Every app wrapper exports `PI_STACK_INSTANCE` (`flake.nix`'s `mkStackApp`): the
flake's own source tree, so exactly the stack directory the app was built from.
That value is what makes the stack runnable under any stack-directory name — a
copy installed as `nix/anything-else`, or one invoked through a `github:`/`path:`
flake reference. `lib-common.sh` derives the same value from its own location, so
a standalone harness (and `tests/share-cleanup.test.sh` in any layout) agrees
with it.

A launch reads stack-owned resources from that instance and from nothing else:
`personas/`, `gen-profile.sh`, `lib-common.sh` (the `--detached` wrapper sources
it), and the flake reference `stack_flake_ref` derives for the extension/skill
bundle builds. There is NO checkout lookup: nothing searches the repository for a
stack by directory name or by matching `flake.nix`, so a second stack beside this
one — under any name, even a byte-identical copy — is never read, and a READ-ONLY
store copy (which is what a flake reference builds the apps from) runs every
launch path unchanged. Nothing it reads is ever written, so immutability costs
nothing.

Resources deliberately repository-wide or host-wide stay as they are and are NOT
derived from the instance: the `helm-repos` library's
`$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts` chart discovery, the
persistent Pi state under `/var/lib/pi`, `/tmp/pi-helm`, and the host secret
locations.

The one tool that rewrites the stack's own source is `update-pi-extensions`
(`extensions/package-lock.json`, `extensions/git-extensions.nix`,
`extra-extensions.nix`). It is not part of the launch path, it keeps its own
checkout-relative behaviour, and it does NOT follow a renamed stack directory.

`--dry-run` reports the resolved tree on its `stack source:` line.
`stack-instance-launch`, `stack-instance-detached`, `stack-instance-source` and
`stack-bundle-reference` (`checks/nix/stack-instance.nix`) pin the resolution
against a monorepo that also holds two other copies of this stack — the name this
stack used to hard-code, and a second name, each with a persona of its own — with
a read-only instance, a working directory outside every copy, the generated
`--detached` wrapper, the source-side aggregator in a fixture tree, and the
bundle references themselves.

### Bundle builds

Both runtime bundles come from the selected instance through
`build_stack_bundle` (`scripts/libs/launcher-prepare/lib.sh`), which builds
`$(stack_flake_ref)#<bundle>` and then verifies the output before it is seeded:
`pi-extra-extensions` has to carry its hoisted `node_modules/`, `pi-extra-skills`
at least one `<skill>/SKILL.md`. Anything else is refused with an error naming
the reference and the missing entry — there is deliberately no fallback, because
a stack source tree in an agent dir would quietly replace a launch's extensions
and skills with repository files.

The `path:` scheme in `stack_flake_ref` is load-bearing. A store copy of this
monorepo is a Git work tree, and a SCHEMELESS `<instance>#<attr>` reference
inside one is resolved through that repository: it evaluates against the
instance's source tree and answers with it, so `pi-extra-extensions` resolves to
a directory with no `node_modules` — the reported failure was `--voice` being
handed such a tree as Picrophone.app's parent. `path:` states that the directory
IS the flake, so the attribute comes from it and the answer is the package
output. Both bundles get the same treatment, since one launcher line fed both.

### `scripts/ps.sh` (`nix run .#ps`)

A single `nono ps` call against the one shared nono state dir.

### `scripts/attach.sh [<name>]` / `scripts/stop.sh [<name>]`

`<name>` is optional on both; when given explicitly it is still validated via
`validate_run_name`. Both run `nono attach <name>` / `nono stop <name>` as `pi`,
against the single shared nono `XDG_STATE_HOME` — `attach.sh` deliberately does
NOT require a `$SESSIONS_ROOT/<name>` bookkeeping directory to exist first (that
directory is transient `/tmp` scratch — a live session must stay attachable even
if it's been cleaned up by the OS).

`stop.sh`, on a successful `nono stop`, first releases every live-shared path
recorded for this run (`share_release`, interactive sudo — skipped with a note if
`$SESSIONS_ROOT/<name>` doesn't exist), then — ONLY if no other session is live
anywhere, since the nono state dir is shared — wipes its contents except
`nono/audit`. This is also the documented recovery path for a
crashed/interrupted `start-agent.sh` launch whose own teardown never ran.
`stop.sh` refuses outright, before stopping or deleting anything, if a
`"<name>-shell"` session is still running. The approval helper's lifecycle is
NOT `stop.sh`'s job: it's owned by the launcher process (foreground) or the
invoking-user wrapper (detached).

### `scripts/shell.sh [<name>]` (`nix run .#shell [-- <name>]`)

Opens a separate, interactive `bash -i` inside its OWN nono session
(`"<name>-shell"`), sharing the single nono `XDG_STATE_HOME` with every other
session (so it's labelled alongside them in `nono ps`/`ps.sh`) and a
per-invocation COPY of that run's own `profile.json` — not a call into
`gen-profile.sh` — with only its webhook approval URL rewritten. This exists
because `nono attach` attaches to `pi`'s own TUI PTY and fails outright for a
foreground run ("Session <name> already has an active attached client").

`<name>` is optional, except under `--dry-run`, which always requires it
explicitly. Starts its own approval helper (as the invoking user), so it works
whether or not the run's own `pi` session is still alive. Refuses to start if a
`"<name>-shell"` session is already running — one shell per run. Requires the
target run to already have a `profile.json` under its `$SESSIONS_ROOT/<name>/`
bookkeeping dir. Re-shares the run's recorded workdir/`--add`/`--clone` paths for
the shell's lifetime and releases them on exit, but never while the run's own
main session is still live and also shares that path.

**Profile-following**: `shell.sh` reuses the run's own setup, so it reads that
run's `profile-flag` back, gates that persona through
`persona_require_launchable` exactly as a launch does, and resolves
`PI_CODING_AGENT_DIR` from it via `agent_dir_for` — a shell attached to a DM run
points at `/var/lib/pi/.pi/agent-dm/`, one attached to a work run at
`agent-work/`. The same persona drives the settings this script shares with the
launcher: it creates `NIX_COMMAND_HOME` only where `mediatedNix` is on, and it
runs `git_author_identity_env` with `--optional` unless `gitIdentity` is
`required`, so a campaign-folder shell only warns about a missing git identity
instead of refusing to start. A run with no `profile-flag` file falls back to
`work`. A shell session never carries voice: the voice launch helper is tied to
the launcher process that started it, so `/voice` inside a shell reports the
same "relaunch with `--voice`" warning a non-voice session does. `stop.sh` needs
no profile knowledge at all: nothing in its code path (stop, release shares,
wipe the shared nono state dir) touches an agent dir.

## Live-share ACLs

`scripts/lib-common.sh`'s `share_grant`/`share_release` share the invoking user's
workdir and every `--add`/`--clone` extra LIVE, read-write, at their real host
path — not a `pi`-owned copy and not an `agent-stage`-style sync-back:

- **Grant** (`share_grant`): POSIX ACLs on Linux (`setfacl -R -m u:pi:rwX`, plus
  default entries on directories for both `pi` and the invoking user);
  NFSv4-style ACLs on macOS (`chmod +a`, split into separate file/directory
  entries since macOS rejects inheritance flags on regular files, and the
  invoking user's own file entries omit `execute` so `access(2)`-based tools like
  pre-commit's `check-executables-have-shebangs` don't see every shared file as
  executable). Plus (`share_ensure_parent_traverse`) a bare traverse (`x`/`search`)
  grant on every parent directory up to (excluding) `/` — but only where `pi`
  can't already traverse it AND the invoking user owns it; a parent neither
  condition covers fails the whole grant loudly instead of ever escalating with
  `sudo`.
- **Checks** (`share_path_check`): every path is checked — refuses `/`, the
  invoking user's own `$HOME`, or a path not owned by the invoking user — for
  ALL paths up front, before granting any of them, so a late refusal never leaves
  a partial set of grants behind. A failure partway through a batch releases
  everything already granted in that same call.
- **Release** (`share_release`): normalizes ownership of anything `pi` left
  behind back to the invoking user (interactive `sudo` by default;
  `--noninteractive` for the detached-mode wrapper, which has no controlling
  terminal), then removes the ACL entries `share_grant` added — on the path
  itself, and on each parent UNLESS some other still-live run's own share still
  needs that parent, or the parent isn't owned by the invoking user. "Still live"
  is checked via `nono_session_running` against either run's main or shell
  session. Three call sites: `start-agent.sh`'s own foreground `EXIT` trap, the
  detached-mode wrapper once its supervisor returns (`--noninteractive`), and
  `stop.sh` (interactive, the recovery path for a crashed launch).
- **`git safe.directory` and author identity**: git gets both through
  `GIT_CONFIG_*` environment variables, never a written `.gitconfig`.
  `git_safe_dir_env` covers ownership: `pi` and the invoking user are different
  uids sharing the same live path, which trips git's "detected dubious ownership"
  guard. `git_author_identity_env` covers identity (see "Sandbox `HOME`" above).
  Both export `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_*`/`GIT_CONFIG_VALUE_*` pairs
  (appended in that order, so caller-supplied `GIT_CONFIG_*` state is never
  clobbered and the identity entries win), tracked in `GIT_SAFE_DIR_ENV_VARS` and
  threaded through the same `sudo --preserve-env` list as everything else. A
  missing identity is a hard, early error in `start-agent.sh`/`shell.sh`, not a
  deferred commit failure — EXCEPT for a DM run, where both scripts pass
  `--optional` and a missing identity only warns.

## Credentials

No secrets live in the repo or the Nix store. Two mechanisms, usable together:

- Static API keys / third-party secrets: `start-agent.sh --secret NAME=VALUE`
  (repeatable) or `PI_SANDBOX__SECRET__<NAME>` host env vars — see "Secrets
  handoff" above for how they reach the sandboxed process without ever appearing
  in argv. Both spellings land in the sandbox under the bare `<NAME>`, and each
  name is allow-listed into that launch's generated profile
  (`environment.allow_vars`) so nono's own environment filter doesn't strip it —
  names only, never values.
- OAuth: there is no separate login flow or flake app. Run `start-agent.sh` (or
  the `start-agent` host wrapper in `nix/scripts`) normally and trigger `pi`'s
  own `/login` command inside that session; `auth.json` is written straight into
  that persona's persistent `PI_CODING_AGENT_DIR/auth.json`, which persists
  across every future launch of that persona (and every `--name`) since that
  directory is never deleted.

  Sharing one login across personas: `/var/lib/pi/.pi/auth.json` is the ONE
  shared OAuth store, and a persona whose `runtime.json` sets `"auth": "shared"`
  (the default, and `dm`'s setting today) points at it. A persona with `"auth":
  "local"` (`work` today) keeps its own `agent-<persona>/auth.json` (pi writes it
  in place), so an existing work login is untouched. For a shared-auth persona,
  `seed_shared_auth_link` in the launcher makes `agent-<persona>/auth.json` a
  symlink to that shared file, creating the file first if it doesn't exist
  (pi-owned, mode 0600, holding an empty JSON object so the first read is valid
  JSON). If that `auth.json` already exists in any form — notably a real file
  from a login done before the shared store was introduced — it is left alone and
  no symlink is created: a pre-existing credential always wins, and nothing is
  ever merged, rewritten, deleted or logged.

## Configuration bundling

Each persona's `agent/` tree is a 1:1 mirror of its own `PI_CODING_AGENT_DIR` —
`personas/work/agent/` mirrors `~/.pi/agent/` (`settings.json`, `AGENTS.md`,
`agents/*`, each extension's `config.json`), and `personas/dm/agent/` mirrors the
same tree for the DM persona (minus `agents/` and `subagents-worktrees.json`,
which that persona does not use). See
[personas/work/agent/README.md](personas/work/agent/README.md) and
[personas/dm/agent/README.md](personas/dm/agent/README.md) for the file-by-file
breakdown. Every launch of `start-agent.sh` layers the PERSONA's `agent/`
directory (via a tar-pipe copy, so it never needs to be `pi`-readable in place)
onto that persona's `PI_CODING_AGENT_DIR`, on top of the
`pi-extra-extensions`/`pi-extra-skills` build outputs already copied there and of
the optional `personas/shared/agent/` layer beneath it — the SAME bundle for
every persona, since the persona difference is configuration-layer only (do not
build reduced bundles). What every persona shares — the nono base, the
web-search config and the shared agent config files — lives beside the persona
directories in `personas/shared/`. **Config only, never a secret** — edit the
SOURCE under `personas/<persona>/agent/`, never a deployed copy.

`personas/work/agent/extensions/nono-sandbox/index.ts`,
`personas/work/agent/skills/nono-sandbox/SKILL.md` (and their identical
`personas/dm/agent/` copies — the denial UX is persona-independent, so the DM
tree ships the same files byte-for-byte) detect a nono sandbox denial
(`NONO_CAP_FILE`, tool-result error patterns) and tell the agent to ask the user
to relaunch with `start-agent.sh --add <path> --name <same-session-name>` then
`pi --resume` — never to run `nono run --allow` or draft its own profile, since
the untrusted `pi` user has no business applying its own sandbox policy.

### Model configuration: `settings.json`, `models.json`, the failover router

`settings.json`'s `defaultProvider`/`defaultModel` select `codex-failover/auto`
for the work persona (the DM persona keeps `ollama-cloud/glm-5.3-flash`), and
`enabledModels` scopes startup selection plus `/model` cycling — patterns are
`provider/id`, resolved against the available catalogue at startup.

`models.json` is the agent dir's own catalogue layer over the built-in
providers: `personas/shared/agent/models.json` adds the `bbd-local` provider
(llama.cpp on `big-boi-desktop.lan:8010`), whose `apiKey` is `$LLAMA_API_KEY`
environment interpolation rather than a value. It is the one copy both personas
receive — `layer_agent_config_trees` copies it out of the shared layer before the
persona's own tree, so a persona that needs a different catalogue overrides it by
carrying a `models.json` of its own. Pi re-reads it when `/model` is opened.

A dispatch that needs a different model from its template gets it written into
its own agent file, never passed at dispatch time: `IMPLEMENT` and its
per-dispatch copies carry `locked: true`, and Pi ignores a dispatch-time model
override for a locked agent, so `subagent`'s own `model` parameter changes
nothing there. `agent-plan-create --model <id>` is the supported route. It
validates `<id>` against its allow-list (`ollama-cloud/deepseek-v4.1-flash`,
`bbd-local/qwen3.5-35b-a3b`) before allocating a slot, then rewrites only
`.model` in `${agents_dir}/IMPLEMENT-<n>.md`, keeping the lock and the
permission rules, and leaves the base `IMPLEMENT.md` alone. `bbd-local` is
deliberately outside `enabledModels` (it is not part of `/model` cycling), so
pinning a dispatch to `bbd-local/qwen3.5-35b-a3b` is how that model gets used at
all. The script's list is the source of truth for what is pinnable; see
nix/scripts IMPLEMENTERS.md's "Agent dispatch scripts" section.

`personas/work/agent/extensions/codex-failover-router/index.ts` is a LOCAL Pi
extension (auto-discovered at `extensions/<name>/index.ts`, so no settings entry
is involved) that registers exactly one VIRTUAL model, `codex-failover/auto`. It
is routing logic, not a provider, so it never appears in `models.json`. The
properties that make it correct:

- **Router state** (`{ fallbackUntil }`, epoch seconds) rides the session branch
  through the value `route()` returns, so it survives compaction and follows
  forks and resumes. A returned state object is stored before the request is
  sent, which is why only a real transition (open the window, clear it) returns a
  new one.
- **Zero primary contact while a window is open** — the open-window check runs
  before any sticky/`previous` handling, so continuation and tool-follow-up
  requests inside a window also go to the fallback.
- **One failed probe per window** — an expired window is not retried on a timer.
  The next user turn routes to the primary and returns cleared state; if that
  fails, the following `retry` carries the failed assistant message, whose
  `errorMessage` is parsed for the window length (5 hours when it states none),
  and the request is answered on the fallback.
- **Credential degradation** — `ctx.modelRegistry.find()` returns a catalogue
  entry whether or not its provider has credentials, so both candidates are gated
  on `hasConfiguredAuth()`, and a side without credentials simply stops being a
  candidate (fallback-only or primary-only operation).
- **Per-request lookups** — the physical models are resolved inside `route()`,
  never at registration: the `ollama-cloud` provider is contributed by the
  `pi-ollama-cloud` extension in the shared bundle and its load order relative to
  this extension is not guaranteed.

Nothing in either file holds a credential: the Codex side is Pi's own
`auth.json` OAuth, the Ollama Cloud side its API key, and `bbd-local` resolves
`$LLAMA_API_KEY` from the sandbox environment at request time.

### Message inbox (`message-inbox`)

`personas/work/agent/extensions/message-inbox/` is the receiving half of the
host→agent handoff described in [README.md](README.md)'s "Message inbox"
section: the fixed directory `/tmp/pi-agent-messages`, one file per message,
filename as header, UTF-8 contents as body. It is discovered automatically
(`extensions/<name>/index.ts`, no settings entry) and is wired into the WORK tree
only — `personas/dm/agent/` does not carry it, so a DM session never watches or
consumes host messages.

Two files, split by testability: `inbox.mjs` holds all of the logic, as plain
JavaScript with no imports beyond `node:fs`/`node:path`, so the `message-inbox`
fixture check can drive it with `node --test` and no TypeScript toolchain;
`index.ts` is the Pi wiring only (create an inbox on `session_start`, forward each
message to `pi.sendMessage(message, DELIVERY)`, route error reports to
`ctx.ui.notify` or stderr, stop the inbox on `session_shutdown`).

Properties that make it correct:

- **The directory is validated, never trusted.** Owner must be the session's own
  uid, group the `pi` group (`INBOX_GID`, gid 10001 on both platforms —
  `users.groups.pi` in nix/mono-flake, deliberately NOT the process's egid, which
  on macOS is typically `wheel`), and the entry must not be a symlink.
  Permissions are compared on the `0770` bits only: owner and group `rwx`,
  nothing for others. Setgid is requested on creation (`INBOX_MODE` is `2770`) so
  entries producers create stay group `pi`, but it is never required — several
  platforms and filesystems do not keep it, and the boundary does not depend on
  it.
- **A missing directory is created with the pinned group and mode explicitly.**
  `mkdirSync`'s mode is masked by the umask and its group comes from the process,
  so creation is followed by a group change when the gid is not already `pi` and
  an unconditional `chmodSync`. If the process is not allowed to set the `pi`
  group, the failure is reported instead of accepting the wrong directory.
- **Only an empty directory the session owns is taken over.** A directory that
  exists but fails validation is corrected (`chown` to the pinned gid, `chmod`
  back to `2770`) and announced when — and only when — the session owns it and it
  is empty, so nothing another writer planted is adopted with it. A directory
  owned by another uid, or one with anything in it, is reported and NOT repaired,
  and no watcher is started over it.
- **Only non-hidden regular files are messages.** Entries come from `readdir`
  with `withFileTypes`, so hidden temporary files (the producers' in-progress
  state), directories, FIFOs and symlinks are all skipped without ever being
  opened.
- **Publication is atomic by protocol, and reads are stability-checked anyway.**
  Producers write a hidden file and `rename` it to a unique non-hidden header, so
  an observed non-hidden file is complete; as defense against a non-conforming
  producer, every read is bracketed by `lstat` and abandoned (`ino`/`size`/
  `mtimeMs` unchanged across the read) if anything moved.
- **One delivery per header.** A header this session has already handed to Pi —
  or given up on — is never handed over again.
- **Removal only after delivery.** The file is unlinked after `pi.sendMessage`
  returned; a rejected send leaves it in place (so the next session can still
  try) and reports the failure once, and a delivered-but-unremovable file is
  reported while still counting as handled for this session.
- **Deliveries are custom messages.** `customType: "message-inbox"`,
  `display: true`, and content that states the message was written by a
  `pi`-group producer and is NOT from the human operator, so nothing can be
  mistaken for authenticated user input. `sendUserMessage` is deliberately
  unused.
- **Delivery options are `{ triggerTurn: true, deliverAs: "steer" }`.** Together
  they start a run when the session is idle and queue the message behind the
  current turn's tool calls when it is busy.

Limits it does not attempt to hide (also in README.md): delivery is best-effort,
not a queue. Events missed while no session runs are not replayed on the next
start beyond the initial scan of whatever is present, there is no session
routing, and two sessions watching the same directory can both receive (and race
to remove) the same file.

## Permission model (Pi-level)

`@gotgenes/pi-permission-system`
(`personas/work/agent/extensions/pi-permission-system/config.json`, and the DM
tree's own copy under `personas/dm/agent/`) provides pattern-based
allow/ask/deny rules for `edit`/`write`/`read`/`bash`. This is a guardrail on top
of the real boundary described above, not a substitute for it.

Rules are last-match-wins within a surface (see the extension's own
`docs/configuration.md`), which is why every exception in the `bash` block sits
AFTER the broad rule it overrides — e.g. the exact `"git status": "allow"` on the
work/planning persona follows the `"git *": "deny"` catch-all. That one grant
exists because the planning (and dispatching) session must check whether the tree
is clean before calling `agent-stage`, which refuses a dirty tree with a generic
error. It is DELIBERATELY the exact string `git status` and nothing more: no
flags, no subcommand variants, so `git status --short` still falls through to the
`git *` deny. Like everything under `config/`, it reaches the sandbox only
through the launcher's per-launch seeding, i.e. a change takes effect at the NEXT
session launch — a running session keeps the config it was started with.

The DM copy starts from the work copy and differs only where the persona does:
its Nix-tooling bash allows (`statix`, `nixfmt`), the `nixos-managing` skill
allow and the planning persona's `git status` exception are pruned (that persona
neither evaluates Nix/Helm charts nor dispatches plan implementations, so it has
no tree to preflight), and its `path_write` agent-dir entries point at
`/var/lib/pi/.pi/agent-dm/...` so a DM session can never be granted writes into
the work persona's agent tree. Keep any other rule change in sync between the two
unless the difference is itself persona-specific.

## Extensions build (`extra-extensions.nix`)

`extra-extensions.nix` builds `pi-extra-extensions` from
`extensions/package.json` + `package-lock.json` (npm, resolved through
`buildNpmPackage`'s fixed-output npm cache) and `extensions/git-extensions.nix`
(pinned `fetchFromGitHub`); see [extensions/README.md](extensions/README.md) for
the add-an-extension workflow. Four post-processing steps happen at BUILD time
and are easy to miss:

- **Native binaries** — opt-in `autoPatchelf` per extension
  (`autoPatchExtensions`), Linux only.
- **Runtime libraries** — `package.json` is the manifest for pi extensions, but a
  patched extension may import a plain npm package (picrophone's
  `acknowledgments.mjs` parses YAML). Such a dependency is named in
  `runtimeLibraryDeps`: it stays a declared, resolved dependency so the shared
  `node_modules` carries it, and it is filtered out of the flat `$out/<dir>/`
  copies AND out of `packagesListFragment`, so pi neither discovers it as an
  extension nor tries to load it as a package. The list is exported and pinned by
  the `extension-runtime-libraries` check.
- **Source patches** — an npm-published extension's shipped TypeScript runs
  untranspiled (`package.json`'s `files` ships `src/` and nothing is built), so a
  small behavioural fix can only be applied by patching the RESOLVED package.
  Those patches live in `npmExtensions`' `installPhase`, AFTER `node_modules` is
  copied into `$out` — i.e. entirely post-cache, so neither `npmDepsHash` nor the
  lockfile changes when a patch is added or edited (only a real dependency change
  moves them). Each patch is paired with a `grep -Fq` assertion against the
  patched text in the same phase, so an extension version bump that rewrites the
  patched file fails the build loudly instead of silently dropping the patch.
  Note the inserted TypeScript block in `installPhase` is indented two spaces
  deeper than its final position, because Nix strips the phase's own indentation
  from every line of the string.
- **Patch discovery** — the patches themselves are files under
  `extensions/patches/<extension>/`, and `extensions/patches/default.nix`
  discovers BOTH levels from the filesystem: the patch directories (by name) and
  each directory's `NN-<words>.sh` fragments (by name; the exactly-two-digit
  prefix is what makes lexicographic order the execution order). Nothing in
  `extra-extensions.nix` names a directory, a fragment or a module. Each
  directory is itself a module — a function `{ lib }` returning
  `{ install ? [ ]; passthru ? { }; }` — and a `<words>.mjs` module file derives
  its two names from its own file name: the shell variable `<EXTENSION>_<WORDS>`
  and the passthru export `<extension><Words>`. The assembly assigns every module
  variable before the directory's first fragment (so a fragment `cp`s its module
  from a variable and the store path stays a real build input), then the
  fragments, then the module's own `install` lines. A malformed module, a
  fragment name outside `NN-<words>.sh`, an unexpected regular file in a patch
  directory (a `*.yaml`/`*.yml` data file is the one exception: it is accepted and
  ignored, deriving neither a shell variable nor a passthru export), and a
  duplicate passthru export are each an evaluation error, never a silent skip or
  override. `extension-patch-discovery`, `extension-patch-validation` and
  `extension-patch-exports` pin all of that against fixture trees under
  `checks/fixtures/` and against the real tree; the phase's own build behaviour
  is covered by the aggregate building `pi-extra-extensions` itself.

Current patch: `@gotgenes/pi-subagents-worktrees`. Its `cleanupWorktree()` stages
a subagent worktree with `git add -A`, which respects `.gitignore`; this repo
gitignores `.agent/` (agent-validate's bookkeeping), so `.agent/validated.json`
never reached the committed branch — and `agent-stage` reads that artifact FROM
the branch, so its checks could never pass. The patch force-adds
`.agent/validated.json` right after `stageAll()`, tolerating its absence (a
no-changes worktree is removed without committing, so it has no branch at all).

Further patches cover `picrophone`'s launch and its playback, see "Voice input"
below. Their payloads are the `picrophoneOpenDiagnostics`,
`picrophoneVoiceLaunch`, `picrophoneTtsDiagnostics`,
`picrophoneTtsPlayback`, `picrophoneWakePhrases`, `picrophoneVoiceConfig`,
`picrophoneAckTimer`, `picrophoneAcknowledgments` and
`picrophoneFollowUpWindow` module texts written beside `mac.ts` as committed
`.mjs` files in `extensions/patches/picrophone/` rather than strings in a `.nix`
file, because a flake's git source carries exactly the tracked files and their
text is what the checks run. `mac.ts` itself only gets one-line
`substituteInPlace` edits, asserted the same way.

`picrophone`'s dependency tree also has one lockfile-level special case, which
belongs to `package-lock.json`, not `installPhase`: 0.10.3 declares an optional
dependency on `picrophone-win32`, which was never published, so regeneration
cannot resolve it and drops it while `npm ci` refuses a lockfile without it. The
lockfile therefore carries a `{ version, optional: true }` placeholder at
`node_modules/picrophone/node_modules/picrophone-win32` (no
`resolved`/`integrity`, so the npm cache — and `npmDepsHash` — never include it),
and `scripts/update-pi-extensions.sh` re-adds it after every regeneration.
`picrophone-darwin` needs no such treatment: it is a normal os-gated optional
dependency, so it installs on Darwin and is skipped elsewhere. This is
deliberately picrophone-specific rather than a general optional-dependency
workaround; see [extensions/README.md](extensions/README.md) "`picrophone`
(voice) and its win32 placeholder".

### Voice input (`picrophone`, macOS only)

`picrophone` is pinned like any other npm extension (`extensions/package.json`,
0.10.3). Upstream resolves its helper app through the `picrophone-darwin`
optional dependency, which npm installs only on macOS. Two packaging rules exist
for it in `extra-extensions.nix`, both name-keyed so a version bump needs no
other change:

- `linuxOmittedExtensions` skips the flat `$out/<dir>/` copy on Linux, so `pi`
  never discovers `/voice` there (there is no Linux implementation). The
  dependency stays declared on every platform, which keeps ONE lockfile and ONE
  `npmDepsHash`: Linux builds resolve it into the shared `node_modules` and never
  surface it.
- `trimImmuneDirs` excludes `picrophone-darwin` from the `.d.ts`/`.map` trim,
  because it ships a code-signed `Picrophone.app` and removing files from a
  signed bundle invalidates the signature — which is also what the macOS
  microphone/speech TCC grants are tied to.

Both lists are exported from `extra-extensions.nix` and pinned by the
`picrophone-platform-gating` check, since a Linux bundle cannot be built on
Darwin to prove the gating works.

**Executable modes** (`picrophone-darwin/bin/picrophone` and
`Picrophone.app/Contents/MacOS/Picrophone`): the build output is correct — Nix
normalizes both to `0555`, and `$out/node_modules` is deliberately `chmod -R u+w`
before the patchelf/trim steps, which never touches exec bits. Seeding therefore
goes through `start-agent.sh`'s `seed_bundle_as_pi`, which copies with
`cp -R --preserve=mode` (carrying the exec bits onto both new and already-existing
destination files) and then `chmod -R u+w` to restore owner write on the read-only
store copy, so the next launch can reseed it in place. It `chmod -R u+w`'s the
destination once BEFORE the copy as well, so a destination left read-only by an
interrupted earlier seed cannot block it. Modes are not covered by a Mach-O code
signature, so `Picrophone.app` stays signed and its TCC grants stand. A copy that
lost the exec bit fails at `execFile(BIN, ["version"])` with `EACCES` →
`picrophone: failed to read version; rebuild the binary.` `extension-bundle-modes`
pins the artifact modes (Darwin only) and runs that same function, extracted from
the launcher, hermetically over a store-like source over a destination that
already lost the exec bit.

**Startup diagnostics.** A launch hands the app to the host helper, which runs
`/usr/bin/open` and answers with its outcome, and Picrophone.app calls back over
the socket afterwards, so a refusal or an app that never dials back left voice
mode on "starting…" with nothing said. `extra-extensions.nix`'s
`picrophoneOpenDiagnostics` — written beside `mac.ts` as `open-diagnostics.mjs` —
turns exactly one of those signals into a single `warn` notification: a failed
launch request (with its bounded reason), or nothing connecting within
`OPEN_CONNECT_TIMEOUT_MS` (30s). That path also closes the socket server and
unlinks the `.sock`. `connected()` and `stopped()` cancel the timeout and silence
every later event, so a normal `open` exit, a `/voice` off, or a session shutdown
never reads as a failure. The module is pure — `mac.ts` injects the clock. The
extension's own log (`/tmp/picrophone-ext.log`) records STT message TYPES plus
each tts child's exit code and signal: transcripts and audio never reach it.

**Host-helper playback.** A reply is spoken by `picrophone tts`, whose process
runs on the HOST: the sandbox cannot reach macOS audio (`tts say`/`tts av` are
silent as `pi` while audible as the invoking user), so `speak()` never spawns it.
`extra-extensions.nix`'s `picrophoneTtsPlayback` — written beside `mac.ts` as
`tts-playback.mjs` — sends one authenticated `{token, tts: {text, engine,
voice}}` request to the same helper socket the launch uses and keeps that
connection open until the audio has finished, so the helper's answer IS the
playback's outcome. `mac.ts` drives the returned handle like the child it
replaced (`stdin.end(text)`, `close`/`error`, `kill`), which is what keeps
`SpeakHandle.done` and barge-in sequential: `done` resolves only when the host
answered, and `kill()` closes the socket, which the helper treats as a hang-up
and answers by killing the process group it started. There is deliberately no
direct-spawn fallback; a session without `--voice` reports the actionable
warning instead. The text is never in argv, never in the helper's environment,
never in a log line and never in an error.

`picrophoneTtsDiagnostics` — written beside `mac.ts` as `tts-diagnostics.mjs` —
turns exactly one failure signal into a single `warn`: the host's nonzero exit
status, an unexpected signal, a helper refusal or timeout, or the safety timer's
own timeout, each quoting the engine plus a bounded, scrubbed stderr tail. The
sink travels through `SpeakOptions.warn` — `protocol.ts` declares it,
`tts/system.ts` and `tts/qwen.ts` pass it on, and `index.ts` answers with
`ctx.ui.notify(…, "error")`. `exited(0, …)` and `stopped()` settle the run without
a word, and every later event on a settled run is inert. The spoken text is never
logged: `redactSpokenText()` replaces the whole text, its whitespace-collapsed
form and each of its lines with `[spoken text]` before stderr is buffered. Both
diagnostics modules are pure — `mac.ts` injects the sinks and the safety bound.

**Wake phrases, the system voice, the thinking acknowledgment, and follow-up
speech.** Five more module payloads beside `mac.ts` (`wake-phrases.mjs`,
`voice-config.mjs`, `ack-timer.mjs`, `acknowledgments.mjs`,
`follow-up-window.mjs`) hold the decision logic `index.ts` is patched to call, so
each stays pure and runs under `node --test` in its own check:

- `wake-phrases.mjs` gates every final transcript. `detectWake(text, phrases,
  mode)` returns `{heard, phrase, rest}`, where `rest` is the speaker's own words
  after the phrase: `mode: "start"` is a fresh utterance (`^`-anchored, whole
  words only, punctuation-insensitive), while `mode: "anywhere"` is a transcript
  captured over our own playback, where the echo garbles whatever precedes the
  phrase. Phrases are normalized (lowercase, single spaces, no surrounding
  punctuation), de-duplicated, capped at four of 40 characters, and default to
  `["jarvis"]`. The bare control words deliberately sit BEFORE the gate in
  `index.ts`, so `stop`/`cancel`/`wait` and `mute`/`unmute` keep working without a
  wake phrase. `/wake` sets the phrases for the session (`wakeOverride`);
  otherwise `picrophone.json`'s `wake.phrases` are re-read per utterance, which
  is what makes a config edit apply without restarting voice mode.
- `voice-config.mjs` resolves `tts.system.voice`, `tts.system.rate` and the wake
  phrase list out of a parsed `picrophone.json`. It never trusts the schema: both
  sections are OPTIONAL, so a file written before they existed keeps working, and
  an unusable value falls back instead of failing a session. The voice is
  `DEFAULT_TTS_VOICE` (`com.apple.voice.compact.en-GB.Daniel`) whenever the file
  names none — a missing field, a blank string and a non-string all resolve to it
  rather than to whatever the engine would pick — and a configured
  `tts.system.voice` always wins, which is the only override path (there is
  deliberately no `/voice` picker). The rate is a FACTOR of the engine's own
  default speaking rate: default `1.3`, accepted in `0.5`–`2.0`, the same window
  the host helper enforces, which `picrophone-voice-settings` cross-checks in both
  languages. Only `av` and `say` have a rate at all, so
  `describeVoiceSettings(settings, engine)` names the engines a rate does not
  reach.
- `ack-timer.mjs` replaces upstream's looping hum with ONE spoken acknowledgment
  per thinking turn: `createAcknowledgment({phrases, delayMs, random,
  acknowledge})` schedules at 2s, fires only if nothing has spoken yet, and
  settles once, so a reply that speaks first, a turn that ends, a barge-in and
  `/voice` off all cancel it silently. `notice(phrases)` swaps the pool a PENDING
  acknowledgment draws from and is inert once the acknowledgment settled.
  `index.ts` starts it from `agent_start`, cancels it from
  `enqueueSpeak`/`drainSpeak`, `handleStop`, `stopVoice` and `agent_end`, and
  speaks the phrase through the ordinary reply queue — which serializes it
  against the reply and lets a barge-in kill it like any other playback. No
  `cues.hum()` call is left in `index.ts`.
- `acknowledgments.mjs` is which phrases that acknowledgment may say, loaded from
  YAML. `acknowledgments.yaml` ships in `extensions/patches/picrophone/` and the
  patch installs it beside the module in the bundle (the only payload that is
  data rather than code — `patches/default.nix` accepts and ignores
  `*.yaml`/`*.yml`). A persona's own
  `PI_CODING_AGENT_DIR/acknowledgments.yaml` is layered over it: a section it
  states replaces that section, one it omits is inherited, and the file is never
  created or rewritten. Rules are ordered and the first match wins:
  `message_type` is the message's role for a user message and a custom message's
  own `customType` (`message-inbox`), and an optional `contains` is a
  case-insensitive substring of the text. With no rule matching, a text whose
  last non-whitespace character is `?` takes the `question` pool and everything
  else the `period` pool. `describeMessage()` reads an inbox message's
  `details.body`, never the generated envelope, and returns null for anything
  that is not an incoming message. `createAcknowledgments().resolve(message)`
  re-reads both files on every call and returns `{phrases, problem}`: validation
  rejects an unknown key or an empty pool by name, and the problem string carries
  the file and the YAML error's first line only — never the incoming message and
  never a phrase. `index.ts` reports a changed problem once and falls back to the
  shipped pools, and to `ACK_PHRASES` when the shipped file is unusable too. The
  retarget is the PRIMARY path, not a defensive extra: pi's agent loop emits
  `agent_start` BEFORE the starting message's `message_start`, so the pool
  `start()` resolves is the previous turn's and the message that starts the turn
  retargets it a moment later. A steered message is picked up mid-turn and
  retargets the same way when a turn is still under two seconds old, and
  `lastResort` keeps the pool non-empty so the timer is always schedulable.
- `follow-up-window.mjs` is when the wake gate lets ordinary speech through. For
  `FOLLOW_UP_WINDOW_MS` (60s) after a reply's playback finished an utterance needs
  no wake phrase. `createFollowUpWindow({windowMs, ...})` exposes
  `arm`/`close`/`isOpen` only — it knows nothing about replies, which keeps the
  policy in one place: `index.ts` arms it from the two points where a reply's
  playback finishes with the turn handed back (`drainSpeak`'s empty-queue
  transition off `speaking`, and `agent_end`'s nothing-queued branch), and both
  arm points are guarded by `replySpoken`, set only when `enqueueSpeak` queues an
  item as a `"reply"`. The acknowledgment is queued as `"acknowledgment"`, so a
  turn that only acknowledged never opens the window. Every arm restarts the
  minute (one timer, never stacked) and a generation counter makes an expiry that
  outlived its window inert. `agent_start`, `handleStop` and `stopVoice` close it.
  A transcript with no wake phrase is delivered verbatim when `isOpen()`, and
  ignored as before otherwise, so `stop`/`mute` (decided above the gate) and mute
  as a whole are untouched. The post-playback echo tail still applies, so the
  first ~0.7s of the minute are echo-suppressed.

The voice and the rate travel exactly like the text: `SpeakOptions.rate` ->
`system.ts` -> `speak()` -> `requestTtsPlayback({..., rate})` -> the helper's
`tts` request, which validates the factor against `ttsRateMin`/`ttsRateMax`
(`0.5`–`2.0`) and hands it to `nativeRate(engine, factor)` — the one place the
factor becomes the units an engine actually takes. `av` takes an absolute
`AVSpeechUtterance` rate: the factor times `avDefaultRate` (`0.5`), rounded to
three decimals and clamped to the `0`–`1` macOS accepts, so the default `1.3`
reaches the binary as `--rate 0.65`. `say` takes whole words per minute: the
factor times `sayDefaultWPM` (`175`), so `1.3` arrives as `--rate 228`. `qwen` has
no rate control, and an `auto` or unpinned engine may resolve to one that has
none, so those requests carry no `--rate` at all and the helper logs that the rate
was left at the engine's default. `--voice` and `--rate` are the binary's own
options, so nothing here writes a macOS-wide voice setting.

**The one socket grant.** `pi` binds the socket the app connects to
(`tmpdir()/picrophone/stt-<pid>-<time>.sock`), and Seatbelt treats a pathname
AF_UNIX `bind(2)` as a NETWORK operation: `/tmp` being read-write says nothing
about it, and the extension logged `listen EPERM` binding that path while the same
bind succeeded as `pi` outside nono. So the shared base carries

```json
"filesystem": {
  "unix_socket_dir_bind": [
    { "path": "/tmp/picrophone", "when": "macos" }
  ]
}
```

Four properties make that the narrowest form that can work, and the
`work-profile`/`dm-profile`/`profile-inheritance`/`picrophone-socket-dir` checks
pin them:

- `unix_socket_dir_bind`, not `unix_socket` — the filename is generated at
  runtime (`stt-<pid>-<time>.sock`), so no exact path can be named in advance.
- `_dir_bind`, not `_subtree_bind` — sockets live DIRECTLY in the directory; the
  recursive variant would also grant anything an attacker could create in a
  subdirectory.
- `when: macos` — picrophone has no Linux implementation, and the Linux profile
  stays exactly as it was.
- both personas — the extension bundle is shared, so whichever persona runs can
  reach `/voice`. The grant therefore lives ONCE, in the shared base, and neither
  persona file may re-declare it (`profile-inheritance` refuses that: re-declaring
  a key replaces the base's, which is how a second, wider entry would get in).

It implies read-write on that one directory, which both profiles already had for
all of `/tmp`; it grants no new path reach, and it is not a TCC/LaunchServices
grant.

**Directory preparation.** Because `/tmp` is world-writable, `start-agent.sh`
creates `/tmp/picrophone` (macOS only, both personas) as `pi`-owned mode `0700`
before nono starts — a directory another user created first would let them
connect to the socket the extension binds. A foreign-owned directory is reported
and left alone rather than chmod'd: `pi` then cannot bind in it, which fails
closed, and removing it is a human decision. The launcher's
`PICROPHONE_SOCKET_DIR` and the profiles' grant path must stay equal, which
`picrophone-socket-dir` cross-checks.

**The invoking user's two ACL entries.** `0700` excludes the one client that has
to connect: Picrophone.app runs outside the sandbox in the invoking user's GUI
session, so `connect(2)` on a `pi`-owned `0700` directory fails `EACCES` for a
non-owner. When (and only when) the launch carries `--voice`,
`prepare_picrophone_socket_dir` therefore makes the directory carry exactly two
ACL entries for the invoking user:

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
  normalize to exactly those two, nothing is run at all. Otherwise every entry for
  that user is deleted (by descending index) and the two are re-added, so a repeat
  launch cannot duplicate entries and a stale, wider grant of that user's cannot
  survive. Other principals' entries are never touched.
- **Fails closed on anything else.** An `allow` entry for any principal other than
  `pi` and the invoking user that grants traversal (`list`/`search`/`execute`), a
  write-ish permission, or inheritance into children makes the launcher refuse to
  modify the directory. A file-inherit entry applies to future children
  generally, which is only acceptable because the directory is dedicated to this
  one socket. A directory that is not `pi`-owned, or a symlink at that path, is
  refused too (checked before anything is touched). Deny entries grant nothing
  and are preserved.
- **Persistence beats tidiness.** A voice launch that cannot prepare the directory
  exits non-zero instead of starting `/voice` on an unreachable socket; a launch
  *without* `--voice` only warns and continues, and never touches the ACLs — so
  neither a non-voice session nor any shutdown path (the launcher's `trap`, the
  detached wrapper, `nix run .#stop`) removes entries a concurrent voice session
  depends on. Nothing at shutdown knows `PICROPHONE_SOCKET_DIR` at all.
- **One trusted host user.** The socket is unauthenticated, so the invoking user
  is as trusted as `pi` for it. That is why the directory stays dedicated,
  `pi`-owned and `0700` rather than being widened, and why the entries are exactly
  two.

**The host helper launches the app; the sandbox cannot.** A sandboxed `pi` has no
GUI session and no LaunchServices access at all — both profiles carry no
`allow_launch_services`, and the launcher passes nono no
`--allow-launch-services`, so `open_urls` brokering stays the only way an open or
URL leaves the sandbox. Picrophone's app is started by `voice-launch-helper`
instead (a sibling of `approval-helper`: stdlib-only Go, `buildGoModule`,
`vendorHash = null`, `go test ./...` in its package build). `start-agent.sh`'s
`--voice` (macOS only, foreground only — refused on any other OS and together
with `--detached`, since the helper dies with the launcher) is the only way it
starts:

- **Socket, token, grant.** The helper binds a Unix socket in a fresh `0700`
  directory under `/tmp` and keeps both owner-only (`0600` socket), then adds
  exactly two macOS ACL entries — `user:pi allow search` on the directory and
  `user:pi allow write` (what `connect(2)` checks) on the socket — with
  `/bin/chmod`, and re-reads them with `/bin/ls -lde` before it announces
  anything. Both commands are absolute-path, never a PATH lookup. The ACL step
  runs after `bind(2)` and *before* the info file is written, so the launcher's
  "info file exists" gate also means "access is in place", and any chmod failure
  or entry that did not take aborts startup. It then writes `{socket, token}` to a
  `0600` info file (`O_EXCL`, so a file already at that path is never written
  into), and never prints the token. The launcher reads that file, exports
  `PI_VOICE_LAUNCH_SOCKET`/`PI_VOICE_LAUNCH_TOKEN` (environment only — the `PI_*`
  `allow_vars` pattern carries them, and they never reach argv or a log), and
  passes `gen-profile.sh --unix-socket <path>` so the generated profile adds that
  one path to `filesystem.unix_socket`. This is why the helper starts BEFORE the
  profile is generated.
- **Teardown.** The launcher's `EXIT` trap kills the helper and removes its info
  file, the same trap that covers every startup failure between the helper's start
  and the `nono run`; the helper itself removes its socket and directory on every
  exit path, including a startup failure.
- **Request.** One newline-terminated JSON object per connection, carrying exactly
  one of `argv` (a launch) or `tts` (a playback). The helper compares the token in
  constant time, refuses a request that carries both or neither, and refuses any
  other field. A launch is bounded to 4096 bytes and accepts only picrophone's own
  `stt` option list — `--socket`, `--silence-ms` (1..60000), `--locale`,
  `--on-device`, `--engine apple|whisper`, `--model` — each value validated and
  every other token refused; it then requires the `--socket` value to be a direct
  child of `/tmp/picrophone` named `stt-<pid>-<time>.sock`, a real socket (not a
  symlink, not reached through one) owned by the `pi` account, and runs the fixed
  `/usr/bin/open` with an argv it builds itself. The app is `--app` from the
  launcher — the read-only `pi-extra-extensions` `Picrophone.app` bundle, refused
  unless it is inside `/nix/store`, named `Picrophone.app` and not
  group/other-writable — never anything from a request. No shell is involved
  anywhere.
- **The playback request.** `{"token": ..., "tts": {"text", "engine", "voice",
  "rate"}}`, whose line is bounded to 32 KiB of text. The engine is `auto`, `av`,
  `say`, `qwen` or absent; the voice is a bounded voice-identifier pattern or
  absent; the rate is a JSON number in `0.5`–`2.0` or absent (`ttsRateMin`/
  `ttsRateMax`, which `nativeRate` then turns into the engine's own units); the
  text must be non-blank, valid UTF-8, NUL-free and inside the bound. The child is
  the `picrophone` CLI in the same validated `--app` directory (never a
  request-supplied path), run with the fixed argv `tts [--engine <e>] [--voice
  <v>] [--rate <r>]` — the last in that engine's own units, and absent for an
  engine that has no rate — and the text on its **stdin** — never in argv, the
  environment, a file or a log. Its stdout and stderr are discarded rather than
  quoted, because an engine may echo the text; a failure is reported as the status
  or signal alone. The connection stays open until the audio has finished, so
  `{"ok":true}` means played. The child runs in its own process group, and a
  client hang-up, an explicit stop, the request's own bound (40s..3min, scaled by
  the text) or a helper shutdown each cancel it: SIGTERM to the group, SIGKILL
  after `ttsStopGrace`. A shutdown also waits for the requests it cancelled
  before the helper exits.
- **What it does not authenticate.** The token authenticates a request, not a
  process: anything else running as `pi` reads the same environment and could
  speak for the session. The trust boundary is `pi`-as-session, the same one
  picrophone's own unauthenticated callback socket rests on.
- **No fallback.** `mac.ts`'s `open` child is replaced by `requestVoiceLaunch`
  (`voice-launch.mjs`, also shipped from `extra-extensions.nix`), which reports
  the actionable "relaunch with `--voice`" warning when the socket or token is
  absent. A `nix run .#shell` session never carries voice, so that is what
  `/voice` reports there.

The helper app therefore runs OUTSIDE the nono profile, started by the helper as
the invoking user: its microphone access, its WhisperKit model cache
(`~/Library/Caches/picrophone`) and its side of the socket sit outside this
stack's grants — which is also what makes TCC prompts reachable at all. Whether
the sandbox can reach the helper's socket (the two per-user ACL entries plus
nono's exact `filesystem.unix_socket` connect grant for a `/tmp` path) is
UNVERIFIED on hardware, and so is whether this bind grant is what the original
EPERM needed (`nono why --unix-socket <path> --socket-op bind` reports macOS
socket binds as unrestricted under nono 0.82.0's default policy, so the grant may
be intent-encoding plus implied filesystem access rather than the operative fix)
— see README.md's "Voice input" section for the failure points and the manual
validation checklist. Do not add TCC/LaunchServices/socket grants on speculation:
if the trial needs one, add the narrowest grant to
`personas/work/profile.base.json` (or `gen-profile.sh` for a per-launch path) and
record the evidence there.

## Making changes

- **Adding a persona**: create `personas/<name>/` with `profile.base.json` and
  `agent/`, and optionally `runtime.json` and `launch.json` (see
  [personas/README.md](personas/README.md)). That is the whole change: discovery
  picks it up, `--profile <name>` launches it through the same settings mechanism
  as `work` and `dm`, and it gets the standard
  `/var/lib/pi/.pi/agent-<name>` agent dir. Anything its `runtime.json` does not
  set resolves to the minimal defaults; pin the result in
  `checks/nix/persona-discovery.nix` and, if it is meant to ship, in
  `persona-launch-mapping` and (for a `launch.json` of its own) in
  `persona-launch-config` and `persona-launch-apply`.
- **Changing what EVERY persona gets**: edit
  `personas/shared/common.base.json`. That file is the shared `pi-sandbox-common`
  base both persona files extend by name, so a grant there widens both at once
  and persona-specific reach never belongs in it — `profile-inheritance` pins
  that. When you touch it, resolve BOTH personas the way a launch does (see "How
  nono resolves the shared base" above) before believing the result: `nono
  profile show` on a bare repo file cannot see the base at all.
- **Changing the work profile**: edit `personas/work/profile.base.json` directly
  (static content) or `scripts/gen-profile.sh` (per-launch composition logic).
- **Changing the DM profile**: edit `personas/dm/profile.base.json` (static
  content) and/or `personas/dm/runtime.json` (its launcher settings). The
  `dm-profile` check pins the reductions that must survive (no daemon socket, no
  mediated `nix`, six deny-only commands, PF2 egress, no `open_port`, no `GO*`
  env) — extend it, don't relax it, if a real requirement changes. Note what is
  deliberately NOT a DM/work difference: the `HELM_*` `set_vars` block and the
  shared `environment.allow_vars` list, because they fix a property of the
  sandbox's `HOME` and of nono's own filtering rather than anything
  persona-specific.
- **Adding a permanent egress domain**: add it to the persona file whose
  `network.allow_domain` should grow — `personas/work/profile.base.json` for
  coding reach, `personas/dm/profile.base.json` for the PF2 persona — and to
  `personas/shared/common.base.json` only when BOTH personas legitimately need it
  (the model/search providers, the chart-repository hosts and the LAN hosts are
  the sets that belong there). For a one-off exception, let the approval helper
  prompt instead — grants from a prompt are session-scoped only.
- **Adding a helm chart repository**: nothing to wire up in this stack. Commit the
  `Chart.lock` that references it and the next launch seeds its
  `repositories.yaml` entry — but DO add its host(s) to
  `personas/shared/common.base.json`'s `network.allow_domain`, or every dependency
  build prompts for approval and fails closed when nobody answers. `oci://` and
  `file://` dependencies need no `repositories.yaml` entry at all; an `oci://`
  registry still needs its host allow-listed.
- **Changing agent config**: edit the source under `personas/<persona>/agent/`
  (see [personas/work/agent/README.md](personas/work/agent/README.md)) — never a
  deployed copy. A file that is identical for every persona belongs in
  `personas/shared/agent/` instead, which layers in first. Never add a secret
  here.
- **Changing models or providers**: `personas/work/agent/settings.json` (default
  model, `enabledModels` cycling) and `personas/shared/agent/models.json` (custom
  providers, the one copy both personas get — a persona-specific catalogue would
  be a `models.json` in its own agent tree, overriding the shared one), plus the
  DM persona's `personas/dm/agent/settings.json`; the automatic Codex→Ollama-Cloud
  fallback lives in
  `personas/work/agent/extensions/codex-failover-router/index.ts`.
- **Updating pinned extensions**: `nix run .#update-pi-extensions`
  (`scripts/update-pi-extensions.sh`) regenerates
  `extensions/package-lock.json`/`git-extensions.nix`; see
  [extensions/README.md](extensions/README.md). It also re-adds the
  picrophone-win32 placeholder the regeneration drops. It REWRITES the files in
  the stack it is run from, so run it from a writable checkout of the stack you
  mean to update; it is outside the launch path and does not follow a renamed
  stack directory.
- **Voice input**: bump `picrophone` in `extensions/package.json` and run the same
  update tooling. macOS-only; Linux discovery is gated by
  `linuxOmittedExtensions` and the signed app bundle is protected by
  `trimImmuneDirs`, both in `extra-extensions.nix`. Its two binaries' exec bits
  are carried into the agent dir by `start-agent.sh`'s `seed_bundle_as_pi`.
- **Patching an extension's source**: add an `NN-<words>.sh` fragment (the
  `substituteInPlace` + `grep -Fq` assertion pair, one concern per fragment) under
  `extensions/patches/<extension>/`, and a `<words>.mjs` file for any multi-line
  payload it writes beside the upstream source — that file name is also the
  `$<EXTENSION>_<WORDS>` variable the fragment copies from and the
  `<extension><Words>` passthru export the flake checks read, so neither name is
  written by hand. A directory without `default.nix` is a malformed module, so a
  NEW extension to patch also needs one. No `npmDepsHash` or lockfile
  regeneration is involved, and no list is edited: the `NN-` prefix is the
  fragment's only position and the whole tree is discovered.
- **Updating pinned skills**: edit `extra-skills.nix` (sources/`enable` list) —
  see README.md's "Agent skills" section.
- **Adding, splitting or renaming a check**: add (or extend) a module under
  `checks/nix/`, one subject per file and each file under 500 lines, returning an
  attrset of check name -> derivation. Discovery is automatic and a duplicated
  name is a hard evaluation error, so nothing in `flake.nix` needs editing. A
  JavaScript test program the check runs goes in `checks/javascript/` and is `cp`ed
  into the build by the check; only the payload it tests stays a committed `.mjs`
  file under `extensions/patches/<extension>/`, exported through the bundle's
  passthru.
- **The `IMPLEMENT` agent definition and worktrees**:
  `personas/work/agent/agents/IMPLEMENT.md` is the base template for the
  implementation subagent. `personas/work/agent/subagents-worktrees.json` opts
  `IMPLEMENT` and its per-dispatch `IMPLEMENT-1`..`IMPLEMENT-10` slot copies into
  isolated git worktrees via `@gotgenes/pi-subagents-worktrees`; this slot count
  must stay in sync with `MAX_SLOTS` in
  `nix/scripts/scripts/agent/agent-plan-create/run.sh`. Per-dispatch model
  selection is `agent-plan-create --model <id>`, which pins `.model` in the copy
  and leaves the template's model and lock alone. See
  `personas/work/agent/AGENTS.md`'s "Worktrees" section for how
  dispatch/validate/stage fits together.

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
  routinely contains `$`, backticks and `$(...)`; an unquoted `<<EOF` would try to
  expand those before `read` ever sees them.
- **`read -r -d '' VAR`** slurps the ENTIRE heredoc into the variable: `-d ''`
  sets the delimiter to the empty string, i.e. read to EOF, so newlines are kept
  verbatim. `-r` stops `read` interpreting backslashes.
- **`"$VAR"` at use** keeps the embedded newlines as ONE argument. An unquoted
  `$VAR` would word-split on the newlines and glob the result.
- **`read -r -d '' VAR` exits 1 by design** once it hits EOF, so this idiom needs
  `|| true` at the end of the call under `set -e`.

Per-argument heredoc blocks (rather than one giant block split apart) keep each
plan section readable and independently copy-pasteable. Short, single-paragraph
values (`--out-of-scope 'No code changes.'`) are fine inline; the heredoc
discipline is for the multi-paragraph ones. The script itself is unchanged by all
of this — this is purely how to invoke it from bash without the shell eating the
plan.

## Checks (`checks.<system>.agent-validate`)

`agent-validate` preflights every affected flake for
`checks.<system>.agent-validate` and builds exactly that aggregate (`nix build
<local-flake-dir>#checks.<system>.agent-validate`); without the attribute it
refuses to validate any path at or below this flake's root (exit 24) before
running a single check. That ATTRIBUTE name is fixed by the contract and must
stay `agent-validate`.

The derivation the attribute points at is deliberately named `aggregate-check`
(see `flake.nix`'s `aggregateCheck`), **not** `agent-validate`/
`agent-validate-checks`, so it is never confused with the `agent-validate` SCRIPT
package from the `nix/scripts` flake (also wired into `devShells.default` here).
They are unrelated things: one is this flake's aggregate check derivation, the
other is the validator binary that preflights and builds it.

`nix build .#checks.<system>.agent-validate` builds `aggregate-check`, an
empty-output marker whose `buildInputs` are every derivation in
`packages.<system>` (the `nono`/`pi-coding-agent` aliases and the opt-in
`pi-extra-extensions`/`pi-extra-skills` bundles included), every app derivation in
`flake.nix`'s private `stackApps` (the public `apps.<system>` entries are derived
from those in `apps`, because `nix flake check` rejects an app carrying anything
but `type`/`program`), and every check from the modules described next. A failure
anywhere in the flake therefore fails the aggregate.

### Check layout and discovery

`flake.nix` holds the wiring only: `inputs`, the per-system `packages`, `apps`,
`devShells.default`, and the aggregate. Every check lives in its own file under
`checks/nix/`, one module per subject, and every JavaScript test program those
checks run lives under `checks/javascript/` as a standalone `.mjs` file rather
than an indented string in the flake.

- **Module contract.** Each `checks/nix/*.nix` file is a function of exactly
  `{ pkgs, pkgsUnstable, self, system }` returning an attrset of check name ->
  derivation. That argument set is the module's whole dependency surface: no
  module reaches into the flake's lexical scope, and anything else it needs (a
  package, the launcher script, `personas/shared/common.base.json`) it either
  receives as an argument or references with its own relative path.
- **Discovery.** `flake.nix` reads the directory with `builtins.readDir` and keeps
  the regular `.nix` files, sorted with `builtins.lessThan`, so merge order never
  depends on filesystem order. Nothing names a module anywhere else; adding a
  check means adding a file here and nowhere else.
- **Duplicate names are fatal.** The merge `throw`s if two modules produce the
  same check name, so a copy-pasted module cannot silently shadow a real check.
  Keep check names globally unique across `checks/nix/`.
- **Laziness is unchanged.** Each module still returns plain attrsets of thunks,
  and `aggregate-check` still consumes `builtins.attrValues fixtureChecks`;
  packages and apps never depend on `checks`, and no check depends on
  `aggregate-check`, so there is no cycle and nothing is built that the aggregate
  would not have built before.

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
check's own `PATH` — and so `launcher-checks`'s `uname` shims — in charge.

`checks/javascript/` holds the test programs a `node --test` fixture copies into
its build directory: `open-diagnostics.test.mjs`, `voice-launch.test.mjs`,
`wake-phrases.test.mjs`, `ack-timer.test.mjs`, `acknowledgments.test.mjs`,
`follow-up-window.test.mjs`, `voice-config.test.mjs`, `tts-diagnostics.test.mjs`
and `tts-playback.test.mjs`. Each imports the payload module by its bare name
(`./open-diagnostics.mjs`), which is what the build directory holds; the fixture
`cp`s the test in and leaves the payload to be written from the bundle, from the
passthru export it pins. `acknowledgments.test.mjs` is the one test whose payload
imports a package: its fixture also copies the shipped `acknowledgments.yaml`
(which the module's default path resolves to) and the bundle's own
`node_modules/yaml` into the build directory. `tests/` still holds the two
harnesses that predate this layout: `message-inbox.test.mjs` and
`share-cleanup.test.sh`, whose fixture reproduces the repository layout it derives
its own root from.

`checks/fixtures/` holds fixture TREES a check imports at EVAL time, which no
derivation can create for it: today the patch trees the `extension-patch-*`
checks run `extensions/patches/default.nix` against (a discoverable one, and the
malformed ones that must fail evaluation). A fixture tree is source like any
other, so it is committed and formatted like the rest; nothing else reads it.

Fixtures — each check's own module is the authority on its assertions; this
table records what each one exists for.

| Check | Pins |
| --- | --- |
| `approval-helper-tests` | the package's own `go test ./...` (`decide()`, the deny cache, prompt dedupe/timeout, prompter selection), so removing the package from `packages` cannot silently drop that coverage |
| `gen-profile-self-test` | `gen-profile.sh --self-test` hermetically (fake closure command, no `nix`/`nono`), including `extends` passing through untouched — a scalar stays a scalar, an array is neither resolved nor rewritten |
| `work-profile` | the REAL work profile composed with `--os darwin` and the shared base installed beside it, asserted on `nono profile show --json`: `extends` and the group set, `security`/`workdir`/no `deny`, read-write exactly `/tmp` + workdir, `unix_socket` = the daemon only, the one macOS `/tmp/picrophone` bind entry, `allow_domain`/`open_port`/`rollback`/`open_urls`, the six deny-only commands plus the mediated `nix` (its `HOME`, the literal `@git` tokens, no `/var/lib/pi` grant, the `["--version"]` prefix), webhook substitution, the `allow_vars` split and the four `HELM_*` values |
| `dm-profile` | the same for DM, pinning each reduction on the RESOLVED profile so a base grant cannot widen it silently: no connect socket, the bind entry alone, no mediated `nix`, six deny-only commands, groups minus `git_config`, exact egress, empty `open_port`, no `GO*`; it cannot assert anything about `personas/dm/agent/` |
| `profile-inheritance` | the wiring the resolved-profile checks cannot see: one shared name in three files, a persona-neutral base, both platforms' `when` predicates in the base, both launch paths installing the base beside the profile, `nono profile guide` still documenting the `allow_vars` append, DM a subset of work |
| `persona-discovery` | the hierarchy on a fixture tree: names/paths derived, the reserved, unknown and malformed names plus symlinked entries refused, the shared agent layer's own cases, every runtime-settings failure, a new persona launchable on the defaults, no per-persona branch left anywhere, permission rules naming `agent_dir_for`'s directory, no agent-dir deletion, and the pre-hierarchy alias staying safe |
| `persona-launch-config` | the `launch.json` schema: the shipped work/dm contracts, `launch_config_expand`'s kubeconfig placeholder/fallback/spaces, and a refusal battery over every malformed shape and wrong value |
| `persona-launch-apply` | what the launcher DOES with a valid file, via `--dry-run` against a stack-tree copy with stub executables: flag ordering, secret retrieval, campaign-workdir creation, caller precedence, abort-before-side-effects cases, the 0600 stderr file, a keepass helper outside the store refused, and the real coreutils `cat` symlink case |
| `persona-launch-mapping` | `--profile` resolution: both shipped personas, a synthetic one on the minimal defaults, its own `runtime.json` changing exactly what it names, unusable settings refused before any grant, and an unknown name or malformed directory refused |
| `persona-shared-layer` | `layer_agent_config_trees`: shared-then-persona precedence, untouched existing state, byte-identical second run, absent or regular-file shared tree, read-only sources still landing owner-writable, and one guarded call site after bundle seeding |
| `persona-shared-models` | `personas/shared/agent/models.json` as the only catalogue under `personas/`, arriving byte-for-byte in both agent dirs |
| `auth-seeding` | `seed_shared_auth_link`: store creation at mode 0600, reuse without rewrite, a pre-existing `auth.json` never read, merged, relinked or chmod'd, and one call site inside the `auth: shared` branch |
| `helm-repositories` | `helm_repositories_yaml` pinned byte-for-byte over a fixture chart tree (first-seen ordering, trailing-slash dedupe, `oci://`/`file://` skipped, URL-derived names); `helm_seed_repositories` is deliberately not exercised |
| `git-identity-warning` | `git_author_identity_env` against a stub `git`: the `--optional` warning's literal text, no call beyond the two read-only lookups, required mode still aborting, and the two `GIT_CONFIG_*` pairs forwarded |
| `message-inbox` | `inbox.mjs` under `node --test` against real temporary directories (validation, umask, entry filtering, atomic publication, one delivery per header, removal only after a successful send, `stop()`, one real `fs.watch` run) and `index.ts`'s wiring |
| `picrophone-socket-dir` | the launcher's `PICROPHONE_SOCKET_DIR` equal to the base's macOS-gated bind path, no persona re-declaration, and `prepare_picrophone_socket_dir`'s `0700`/ownership rules, gated on `Darwin` |
| `picrophone-socket-acl` | the ACL preparation with `ls -lde`/`chmod` simulated: exactly two entries for the invoking user, idempotent replacement, no-voice launches touching nothing, foreign-principal grants refused, one call site, and `/bin` paths with `sudo -u pi` |
| `voice-flag` | the REAL launcher under `--dry-run` with `uname` shims: no `--allow-launch-services` anywhere, `--voice` refused off macOS and with `--detached`, and the helper wiring (info file, parent pid, token through the environment, `--unix-socket`, before profile generation) |
| `voice-launch-helper-tests` | the package's `go test ./...`: the only accepted `stt` argv, the app-bundle and socket constraints, every refusal path, the two IPC chmod rules plus their re-read, playback request validation and `nativeRate` units, and cancellation/teardown |
| `picrophone-voice-launch` | the `voice-launch.mjs` payload (request shape, refusals, one outcome per launch) and `mac.ts`'s wiring, with no `open` spawn left |
| `picrophone-tts-playback` | the `tts-playback.mjs` payload (request shape, settlement, `kill()`, text never logged) and `mac.ts` building its handle with `requestTtsPlayback(` |
| `picrophone-wake-phrases` | `detectWake` in both modes, and `index.ts`'s gate sitting after the bare stop and mute words |
| `picrophone-ack-timer` | the 2s once-only acknowledgment, every `index.ts` cancel site, and no `cues.hum()`/`stopHum`/`humming` left |
| `picrophone-follow-up-window` | the one-minute window on a fake clock, and `index.ts`'s two guarded arm points, three close sites and gate ordering |
| `picrophone-voice-settings` | the optional schema, defaults and fallbacks, the factor window shared with the helper, `nativeRate`, and the default voice against `ttsVoicePattern` |
| `picrophone-open-diagnostics` | one warning and one cleanup per launch failure, none on success or stop, and `mac.ts`'s call sites |
| `picrophone-tts-diagnostics` | one warning per playback failure, the spoken-text scrubber, and the warn sink out to `ctx.ui.notify` |
| `picrophone-lockfile` | the `picrophone-win32` placeholder in the real lockfile (same version, `optional: true`, no `resolved`/`integrity`) and the regeneration script that re-adds it |
| `picrophone-platform-gating` | `linuxOmittedExtensions`/`trimImmuneDirs` still listing picrophone, asserted at eval time |
| `extension-runtime-libraries` | `runtimeLibraryDeps` present in the bundle's `node_modules` and absent from the flat copies |
| `extension-bundle-modes` | the artifact exec bits (Darwin) plus `seed_bundle_as_pi` reseeding a `0644` destination from a store-like source, leaving both files owner-writable, idempotently, with no `--no-preserve=mode` reintroduced |
| `extension-patch-discovery` | `extensions/patches/default.nix`'s discovery over a fixture tree: name order, `NN-` fragments, the module's `install` lines, and each `*.mjs`'s derived variable and passthru name |
| `extension-patch-validation` | three malformed fixture trees rejected under `tryEval` (a duplicate passthru export, a bare attrset module, a wrongly named fragment) |
| `extension-patch-exports` | the real tree: directory order, the 14 phase lines in order, and the eight-name `picrophone*` passthru surface |
| `share-cleanup` | the standalone ACL harness (one walk per operation, the exact ACEs, batched `chmod`, untouched symlinks, `share_release` walking once), with `sudo`/`chmod`/`find`/`uname` replaced |
| `stack-instance-launch` | a launch resolving personas, profile file and config tree from the SELECTED copy only, driven from outside every copy against two decoy stacks and a read-only instance |
| `stack-instance-detached` | the generated wrapper/supervisor against a read-only, renamed instance, with no repository stack directory named anywhere |
| `stack-instance-source` | the source-side aggregator resolving `STACK_DIR`/`PERSONAS_DIR` from its own tree with no `PI_STACK_INSTANCE` |
| `stack-bundle-reference` | `stack_flake_ref`/`build_stack_bundle`/`seed_bundle_as_pi` over a recording `nix` stub: `path:` on every reference, seeding the package output, and the source-tree answer REFUSED instead of seeded |
| `helpers` | the `helpers/` derivations build and run their own `go test` coverage |
| `app-definitions` | the public `apps.<system>` surface: `{ type; program; }` only, the shipped names, each pinned command, and every app derivation building |

Keep new fixtures in a `checks/nix/` module, not in `packages`/`apps`: packages
and apps must stay lazy and must never depend on `checks`, while
`aggregate-check` depends only on packages, apps, and the discovered check
modules — no self-reference, no cycle. A check name may come from exactly one
module; the merge throws on a duplicate. The individual fixtures stay exposed for
debugging (`nix build .#checks.<system>.gen-profile-self-test`, etc.).

## Improvements (not built)

- **Mediated tools with their own credentials**: `kubectl`, `gh`,
  `agent-validate` with per-plan domains via nono's `command_policies`, using
  per-provider credential routing instead of broad ambient access.
- **Phantom-token credentials**: an OAuth capture provider for `pi`'s login and
  credential routes for static API keys, instead of handing `pi` the real
  token/key value directly.
- **Rollback snapshots** (`--rollback`), primarily useful for a future debug
  profile.
- **Signed instruction files/skills** via Sigstore trust.
- **A curated `deny_domain` list** — hosts that can never be approved, regardless
  of user action. Sources for such a list are undecided; start hand-curated and
  auditable rather than importing a third-party blocklist wholesale.
- **A debug profile**: restricts only critical files/secrets and any ability to
  update or rebuild the system, rather than the much narrower work profile's
  allow-list model — read-only exposure of the user's home (via ACLs) and system
  state access via group membership (e.g. `systemd-journal`). Edits to system
  config would still go through a mono-flake copy + `agent-stage` + the user
  running `update`, same as the work profile.
- **Output-directory exec gate** (build results readable but not executable): not
  achievable on Linux today, because read implies exec there. Revisit only if
  nono separates read and exec grants in a future version.
- **Resource limits** (cgroups), Linux-only.
- **DNS exfiltration mitigation**: DNS resolves inside the sandbox even for hosts
  that haven't been network-approved — an open exfiltration channel that Landlock
  does not close by itself.
- **`unlink_protection` vs. worktree cleanup/`agent-stage`**: this group is kept
  in the work profile, but its interaction with git worktree teardown and
  `agent-stage`'s own operations has not been verified end to end — confirm before
  relying on it under load.

**Not planned at all**: per-endpoint L7 network rules (deeper than host-level
allow/approve).
