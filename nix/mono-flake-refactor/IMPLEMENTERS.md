# nix/mono-flake — Implementers

NixOS, nix-darwin and home-manager configuration for all hosts/machines in
this repository.

See the [root IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the repo-wide
convention and architecture overview, and
[IMPROVEMENTS.md](IMPROVEMENTS.md) for known issues referenced below.

## Overview

`flake.nix` exposes `nixosConfigurations`, `darwinConfigurations` and a
per-system `checks` set (see "Checks" below).
It computes `systems` as the subset of `inputs.systems` (the
[nix-systems](https://github.com/nix-systems/default) list) that have a
`machines/<system>/` directory, builds a `pkgsFor.<system>` package set
per system (with overlays — see "Overlays and pinned inputs" below), and
hands everything to `internal-lib/configs.nix`'s `buildAllConfigs`, which
discovers and builds every host. The flake's own helpers and every
system/home-manager module read that code through the single `monoLib`
namespace — see "The internal library namespace" below.

## Directory layout

- `flake.nix` — the flake entry point: `description`, the pinned `inputs`
  attrset (which has to stay literal), and `outputs`, imported from
  `flake/outputs.nix`.
- `flake/outputs.nix` — `monoLib` assembly, `globals`, `systems`, the
  overlay sets, `pkgsFor`/`extraPkgsFor`, `buildAllConfigs`, and the
  `checks` wiring into `checks/`.
- `checks/` — one file per per-system check, plus `snippets.nix` (see
  "Checks" below).
- `tests/` — the shared-group fixtures (see "Shared groups" above).
- `machines/<system>/<name>/` — per-host configuration. A directory only
  becomes a host if it has a `configuration.nix` (that's the entire
  discovery rule — see "How it works").
- `modules/` — shared NixOS/nix-darwin modules:
  - `modules/roles/{darwin,nixos,universal}` — composable role modules,
    organized by platform; `universal` applies to everything.
  - `modules/shared-disko-configs`, `modules/shared-hardware-configs`,
    `modules/shared-machine-configs` — larger, host-category-level
    bundles (e.g. `homelab-node.nix`, `linux-desktop.nix`,
    `bootstrap-image.nix`) that a host's `configuration.nix` imports
    directly.
  - `modules/shared-values` — shared `machine-config` fragments (see
    "Values / machine-config merge" below).
  - `modules/packages/` — tools this flake packages itself as plain
    `callPackage`-able derivations, for tools nixpkgs doesn't (or doesn't yet)
    carry. Every regular `.nix` file here is exposed automatically as
    `pkgs.local.<file basename>` (see "Overlays and pinned inputs" below).
    Currently just `helmfmt.nix`, a pinned `stdenv.mkDerivation` over
    upstream's prebuilt release tarballs (per-system asset/checksum map).
- `modules/home-manager/{modules,shared-configs,config-files}` — home-manager
  modules and shared config consumed by per-host `home.nix` files.
- `internal-lib/` — internal Nix library code used by this flake, assembled
  into one `monoLib` namespace (see below).
- `secrets/*.age` + `secrets/secrets.nix` — agenix-encrypted secrets (see
  "Secrets" below).

## How it works

### Discovery and `mkSystem`

- `internal-lib/discovery.nix`'s `getConfigsForSystem system machinesDir`
  lists every subdirectory of `machines/<system>` that contains a
  `configuration.nix`; that's the full host list for that system. This is
  the function `configs.nix` actually uses.
- `internal-lib/configs.nix`'s `buildAllConfigs` runs discovery per
  system, then `internal-lib/builders.nix`'s `mkSystemsForArch` /
  `mkSystem` build each host.
- `mkSystem` picks `darwin.lib.darwinSystem` for `aarch64-darwin`,
  otherwise `nixpkgs.lib.nixosSystem`. Every host always gets
  `home-manager`, `agenix` and `comin`'s module, plus
  `nixpkgs.pkgs = pkgsFor.<system>`; NixOS hosts (anything not
  `aarch64-darwin`) additionally get the `disko` and `nixos-lima`
  modules, whether or not the host actually uses them.
- `specialArgs` passed to every host module: `machine-config` (see
  below), `inputs`, `globals`, `monoLib` (see "The internal library
  namespace" below), `machineDir = "<system>/<name>"` (used
  by `_home-manager.nix`, to resolve `machines/<machineDir>/home.nix`, and
  by `roles/universal/kubernetes-admin.nix` as a config-free way to tell a
  NixOS host from a darwin one — see the `isNixOS` comment there),
  and one `pkgs-<name>` entry per `flake/outputs.nix` `extraPkgsInputs`
  entry (see
  "Overlays and pinned inputs" below) — e.g. `pkgs-unstable`, so any
  NixOS/darwin module can take it as an argument without re-declaring the
  input itself. `mkSystem` also sets `home-manager.extraSpecialArgs` to the
  same `pkgs-<name>` attrs plus `monoLib` inline, since home-manager modules
  read their special args from `home-manager.extraSpecialArgs`, not from the
  host's own `specialArgs` above — this is a second place
  `extraSpecialArgs` gets assembled, alongside `_home-manager.nix` and the
  two bootstrap ISO `configuration.nix` files; all of them merge harmlessly
  as plain attrsets, which is why it's kept inline in `builders.nix` rather
  than threaded through the others.

### The internal library namespace

`internal-lib/default.nix` is the whole assembly step: it reads its own
directory, takes every regular `*.nix` file except `default.nix` itself,
and exposes each one as `monoLib.<basename>`. Today that is `builders`,
`configs`, `discovery`, `packages` and `values`. Adding a part is dropping
in a file — `default.nix` needs no edit.

Each part is imported with `{ nixpkgs, darwin, inputs, monoLib }`, so a
part reads its siblings as `monoLib.<part>.<function>` instead of importing
them itself, and there is exactly one copy of the library in the
configuration. Discovery only reads file names (`builtins.readDir` plus an
attribute-set constructor), so it never forces a part's import: listing
`monoLib`'s names costs nothing, and a part is imported on first access to
it.

`monoLib` deliberately does not extend `nixpkgs.lib` or home-manager's own
`lib`. Nixpkgs reserves `specialArgs.lib` for its standard library and
home-manager extends that same argument with `lib.hm`, so a flake-owned
namespace is a separate special arg (`monoLib`) that leaves both
untouched; `pkgs.lib` is likewise unmodified. Flake-level helpers are
reached as `monoLib.*` in `flake/outputs.nix`, host and home-manager modules as a
`monoLib` argument, and the per-host `home.nix` files are imported with
`monoLib` passed explicitly alongside `inputs`/`globals`/`pkgs`.

### Values / `machine-config` merge

`internal-lib/values.nix`'s `getMachineConfig name system` builds the
`machine-config` attrset every module receives, by merging, in order
(host wins via `lib.recursiveUpdate`):

1. The shared values file named by the host's `values.nix`
   `defaultValues` attribute (if set) —
   `modules/shared-values/<defaultValues>.nix` (currently `prod-cluster`).
2. `hostname = <host name>` and `userBase` (`/Users` on
   `aarch64-darwin`, `/home` otherwise).
3. The host's own `machines/<system>/<name>/values.nix`.

### Role composition

- `modules/roles/universal/universal-base.nix` is imported by both
  `modules/roles/nixos/linux-universal.nix` and
  `modules/roles/darwin/darwin-universal.nix`, and in turn imports
  `_update.nix` (installs the `update` command, see the README) and
  `_home-manager.nix` (wires up `home-manager.users.${machine-config.username}`
  from `machines/<machineDir>/home.nix`). `_update.nix` passes no flake
  overrides in either mode: `nix/scripts` and `nix/pf2tools-nix` are relative
  path inputs into the tree being rebuilt, so whichever tree the rebuild
  names already carries them (see "Sibling inputs" below). Nearly every host
  imports `linux-universal.nix` or `darwin-universal.nix` (directly, or via a
  `shared-machine-configs/*.nix` bundle), so this is where truly
  universal config belongs — see the comment at the top of the file.
- NixOS homelab nodes import
  `modules/shared-machine-configs/homelab-node.nix`, which pulls in
  `roles/nixos/server/{adguard,rke,gitops-updater}.nix` and
  `roles/nixos/fixed-ip-machine.nix`, plus
  `roles/nixos/server/keepalived.nix` when the host's
  `machine-config.networking.loadBalancerIp` is set.
- `roles/universal/ttrpgs.nix` is likewise not in any bundle: only
  `machines/aarch64-darwin/hyperion` and
  `machines/x86_64-linux/big-boi-desktop` import it, because the packages it
  installs (`pf2scribe`, `pf2monster`, from the `pf2tools-nix` input's
  overlay) only support those two platforms. Hyperion's `home.nix` adds
  `pf2monster-vscode-preview` and the pinned-marketplace
  `ricardofrantz.pdf-preview-next` viewer to its `programs.vscode`
  extensions, which otherwise come from the shared
  `modules/home-manager/modules/vscode.nix`. It is the sole consumer of that
  overlay, which is why the overlay can sit in `baseOverlays` without forcing
  a build anywhere else.
- `roles/nixos/server/llama-server.nix` is not part of any bundle: only
  `machines/x86_64-linux/big-boi-desktop` imports it, because it needs the
  NVIDIA GPU. It owns the `services.llama-server.*` options (`enable`,
  `port`, `contextSize`, `idleTimeout`, `extraFlags`), builds
  `pkgs.llama-cpp` with `cudaSupport = true`, and is a thin facade over
  nixpkgs' `services.llama-swap`: the module's unit is always on and owns
  port `port`, while the role's `settings` describe one model whose `cmd`
  spawns that CUDA `llama-server` on a private loopback port with the
  flags the role fixes (`--parallel 1`, q8_0 KV, `-c` = `contextSize`) plus
  `extraFlags`. The role passes no `--n-gpu-layers`, so GPU offload is
  what llama.cpp's automatic fitting decides for the free VRAM at load
  time rather than a fixed layer count. `idleTimeout` is llama-swap's
  per-model `ttl`. The child's `--api-key` comes from the
  `config.age.secrets.llama-server-key.path` credential the unit loads via
  `LoadCredential`, through a wrapper script so the token stays out of the
  store; the role assumes that secret is declared — currently by
  `roles/universal/personal-development.nix`, which every host importing
  the role also imports. `PrivateUsers` and `MemoryDenyWriteExecute` are
  `mkForce`d off for the CUDA child. The user-facing side (base URL, alias,
  first-request model pull) is in the README's "Local model server"
  section.
- `roles/nixos/server/staging-rke2.nix` (the staging cluster's install knob —
  see the README's "Staging cluster" section) carries two things sliced back out
  by `checks/snippets.nix` and run by the `staging-*` fixtures: the helper
  script's read-only
  `status` classification, between `rke2-status: begin`/`end`, and ArgoCD's
  `resource.customizations.health.argoproj.io_Application`, as Lua inside the
  bootstrap `HelmChart` manifest string it writes. Under it a child
  `Application` gates its parent's health only when it carries
  `miura.io/wait-for-health: "true"` (reporting `Progressing` until the child
  reports health); every other child reports `Healthy` to the parent and never
  holds a later sync wave, while keeping its own ArgoCD status. The annotation
  is rendered by `master-stack`'s per-entry `waitForHealth` — see
  [kubernetes/helm-charts/IMPLEMENTERS.md](../../kubernetes/helm-charts/IMPLEMENTERS.md).
  No other cluster installs that customization, so there the annotation is
  inert metadata. The `staging-application-health` fixture (see "Checks"
  below) runs that body against stub Applications.
- Darwin hosts import `roles/darwin/darwin-universal.nix` plus a
  "flavor" module (`personal.nix` or `work.nix`) that adds
  machine-specific packages/Homebrew casks/etc. The casks every Mac gets
  live in `darwin-universal.nix`; the one hand-maintained piece there is
  Hammerspoon's accelerated arrow-key repeat, whose Lua config lives in
  `modules/home-manager/config-files/hammerspoon-init.lua` (installed by
  `modules/home-manager/modules/hammerspoon.nix`) and is tuned via the `TUNING`
  table at the top of that file — see the README's "Accelerated
  arrow-key repeat" note for the one-time Accessibility grant.

### comin (GitOps auto-update)

`modules/roles/nixos/server/gitops-updater.nix` (imported by
`homelab-node.nix`) configures `services.comin` with
`repositorySubdir = "nix/mono-flake"` against `remotes.origin.url =
globals.personalMonorepoURL`. Two tracked branches:

- `main` (comin's local branch name) tracks the remote branch named
  `"main"`.
- `testing` tracks the remote branch named `globals.personalMonorepoBranch`
  (hardcoded to `"project-rockhard/backup-audit"` in `flake/outputs.nix`), with
  `operation = "switch"`.

`testing` is the only branch whose local and remote names differ — see
[IMPROVEMENTS.md](IMPROVEMENTS.md).

### `PERSONAL_MONOREPO_LOCATION`

Set by `modules/roles/universal/_personal-monorepo-constants.nix`
(default `<userBase>/<username>/PersonalMonorepo`, only wired up via
`modules/roles/universal/development-machine.nix`) and directly by
`modules/roles/darwin/personal.nix`. The scripts referenced throughout
this doc require it (via the `nix/scripts` `env-checks` lib's
`require_monorepo`). `finish-setup` — a `nix/scripts` leaf
(`scripts/finish-setup`) that `modules/roles/darwin/_guided-setup.nix`
installs from the `scripts` input — uses it for its `git pull` and its
`darwin-rebuild switch --flake <location>/nix/mono-flake`.

### The `pi` user

The `pi` user/group (uid/gid 10001, home `/var/lib/pi`) is a dedicated,
**untrusted** user that the `nix/agentic-ai-stack-nono` agent sandbox runs
as — see that project's `PLAN.md`, section 2 ("Isolation user"), for why.
It's defined across three files rather than one, because NixOS modules
cannot select *option names* based on `pkgs` (`pkgs` itself derives from
`config`, so branching an option's existence on
`pkgs.stdenv.hostPlatform.isLinux`/`isDarwin` inside a single shared
module is a recursion bug, not just a style choice — an earlier version
of this module did exactly that and triggered infinite recursion on
evaluation):

- `modules/roles/universal/_pi-user.nix` (imported by `universal-base.nix`,
  so every NixOS and nix-darwin host gets it) declares only the options
  that exist identically on both platforms: `users.groups.pi`,
  `users.users.pi`'s common attrs (`uid`, `home`, `description`, `shell`),
  and `environment.systemPackages = [ pkgs.nono ]`.
- `modules/roles/nixos/_pi-user-linux.nix` (imported only by
  `linux-universal.nix`) adds the NixOS-only options:
  `users.users.pi.group`/`isSystemUser`, `systemd.tmpfiles.rules`
  (provisions `/var/lib/pi`), and `security.sudo.extraRules` (the
  `NOPASSWD`+`SETENV` rule letting `machine-config.username` run
  `sudo -u pi` without a password, with `PI_SANDBOX__SECRET__*` env vars
  surviving the call).
- `modules/roles/darwin/_pi-user-darwin.nix` (imported only by
  `darwin-universal.nix`) adds the nix-darwin-only options:
  `users.users.pi.gid`/`isHidden`, `users.knownUsers`/`knownGroups`,
  `security.sudo.extraConfig` (the raw sudoers-fragment equivalent of the
  NixOS rule above, since nix-darwin's `security.sudo` module has no
  structured `extraRules`), and `system.activationScripts.piHome` (the
  nix-darwin equivalent of `systemd.tmpfiles`, since darwin has no
  tmpfiles). This whole file is **unverified** — it has not been built or
  run on an actual Darwin host.

`machine-config.username` is made a member of the `pi` group via
`users.groups.pi.members` (not per-user `extraGroups`), so adding a new
host doesn't require repeating the membership by hand — this replaced a
hand-rolled `users.groups.pi` + `extraGroups` pair that used to live
directly in `machines/x86_64-linux/big-boi-desktop/configuration.nix` and
`machines/aarch64-linux/devbox/configuration.nix`. `pi` is deliberately
kept out of `nix.settings.trusted-users`, has no password/SSH keys/wheel
membership, and is reached only via `sudo -u pi` from
`machine-config.username`.

### Overlays and pinned inputs

`internal-lib/packages.nix`'s `genPkgsFor` applies, per system:
`baseOverlays` (nur, agenix, nix-vscode-extensions, nix-cachyos-kernel,
`overlays/nono.nix`) and any `platformOverlays.<system>` from
`flake/outputs.nix`
(currently just a `nodejs_22` override on `aarch64-darwin`). Both
`genPkgsFor` and `genExtraPkgsFor` (below) share config (allowUnfree, nvidia
licensing) via a common `mkPkgs` helper.

`localOverlay` in `flake/outputs.nix` is the last entry of `baseOverlays` and is what
makes `modules/packages/` self-service: for each system it maps every regular
`.nix` file in that directory to `pkgs.local.<file basename>`, built with
`final.callPackage` against the fully-composed package set. Adding a local
package is therefore dropping in a file — nothing else needs editing, and it
is consumed as `pkgs.local.<name>` (`roles/universal/personal-development.nix`
installs `pkgs.local.helmfmt` that way). Discovery is a `builtins.readDir`
filter for regular files with a `.nix` suffix, so the attribute names are
deterministic, and the values stay lazy, so a package is only evaluated on the
platforms something references it from. `local` is not a nixpkgs attribute, so
the namespace shadows nothing — nixpkgs' own `mono`/`mono6` (.NET) stay as
they are.

`flake/outputs.nix`'s `extraPkgsInputs` is the single place new, unoverlaid package
sets get declared — currently just `unstable = inputs.nixpkgs-unstable`.
`genExtraPkgsFor` builds each entry for every system (no overlays applied),
returning `{ <system>.<name> = pkgs; }`; `builders.nix`'s `mkSystem` then
threads each one into `specialArgs` (and `home-manager.extraSpecialArgs`) as
`pkgs-<name>` — see "Discovery and `mkSystem`" above. Adding another extra
package set (e.g. a second nixpkgs checkout, or a different flake entirely)
is just another `extraPkgsInputs` entry; no other file needs to change.

`internal-lib/packages.nix` previously also applied a fixed `patches`
overlay that re-hashed two `grub2` patches and disabled `aiohttp`'s test
suite (`doCheck = false`). Both were temporary pins against a specific
nixpkgs revision; they were removed once `nixpkgs` moved to a revision that
already carries the grub2 patches' exact hashes (and the aiohttp override
was confirmed unneeded by a trial build) — see
[IMPROVEMENTS.md](IMPROVEMENTS.md).

`nix-cachyos-kernel` is pinned to a bare commit SHA rather than a branch or
tag, which makes deliberate bumps harder to spot and to review.

`overlays/nono.nix` builds `pkgs.nono` (the Landlock/Seatbelt sandbox used
by `nix/agentic-ai-stack-nono`) from source via `rustPlatform.buildRustPackage`,
pinned to a `nolabs-ai/nono` git tag, because nixpkgs lags far behind
upstream's releases and upstream's own flake `#prebuilt` output was found
to ship a stale hash for x86_64-linux. Its `src.hash`/`cargoHash` are
hand-computed and **must be re-verified on every version bump** — see the
comment at the top of that file for the fake-hash-then-rebuild procedure.
Its first version bump (to 0.81.0, done alongside the `pi` user work above)
could not be completed in a sandboxed environment with no general network
or build access; both hashes are still placeholders there and must be
filled in by whoever next has the access to actually build it.

### Sibling inputs

`flake.nix`'s `scripts` and `pf2tools-nix` inputs are relative paths into
this monorepo — `path:../scripts` and `path:../pf2tools-nix` — rather than
git references with a revision of their own. Nix resolves a relative
`path:` input against the directory of the flake that declares it, so both
always mean the sibling directory beside `nix/mono-flake` in whichever tree
is being evaluated: a local checkout, or the store copy of a tree fetched
with `?dir=nix/mono-flake`. One revision of the repository therefore
supplies all three flakes at once, and neither input is pinned — `flake.lock`
records each as `{"type": "path", "path": "../scripts"}` with no revision
or narHash, so there is nothing to bump and `nix flake update scripts` moves
nothing. Relative `path:` inputs are a newer Nix feature: a Nix old enough
to reject them fails evaluation outright instead of falling back to a pin.

The lock graph around them is otherwise unchanged. `pf2tools-nix` keeps
`inputs.nixpkgs.follows = "nixpkgs"`, so it builds against the per-system
`pkgsFor` (including `nixpkgs-darwin` on darwin) and adds no second nixpkgs
checkout; `scripts` keeps its own `nixpkgs` and `flake-utils` nodes, because
its leaves are built by its own flake rather than by a host's package set.
`pf2tools-nix`'s overlay is in `baseOverlays`, so every system's package set
carries `pf2scribe`/`pf2monster`; only the `roles/universal/ttrpgs.nix`
importer ever forces them, and only hyperion and big-boi-desktop import that
role (`aarch64-darwin` and `x86_64-linux` are the only platforms the
upstream build supports).

Same-tree resolution has a cost: the sibling directory has to be there. A
checkout holding `nix/mono-flake` but not `nix/scripts` or
`nix/pf2tools-nix` no longer evaluates at all, and an evaluation that reads
the repository through Git (every `github:` reference — remote `update`,
`darwin-install.sh`, comin) sees only committed files, so a script that
exists in a working tree as an untracked file is absent there, while a local
evaluation copies the sibling directory from disk and builds the uncommitted
version. Neither the remote resolution nor any host build has been exercised
end to end since these inputs became relative paths; the lock, the
`agent-validate` aggregate and every host's `drvPath` evaluate on Nix
2.34.9, nothing more.

### Shared groups (`modules/shared-groups`)

The foundation the parallel migration workstreams build on, frozen before role
and host migration: see [SHARED-GROUPS-DESIGN.md](SHARED-GROUPS-DESIGN.md) for
the contract it implements. Nothing outside `tests/` uses it yet — live hosts
and roles keep their `machine-config` behaviour until their own migration.
`import-tree` is a pinned `flake.lock` input but nothing imports through it
yet; discovery in separate universal/NixOS/Darwin/Home Manager contexts is the
migration's job, not this foundation's.

- `registry.nix` — the registered groups. Each entry is a schema factory that
takes the identity context (`{ hostname, userBase }`) and returns a module, so
adding a group is one schema file plus one registry entry.
- `schemas/identity.nix` — `hostname` (defaults to the machine directory
  name), `username` (no default: required only where a role creates that user,
  never on bootstrap images), `userBase` (`/Users` on Darwin, `/home`
  elsewhere), `hashedPassword` (`null` when unspecified) and `workMachine`
  (`false`).
- `schemas/networking.nix` — `fixedIp` (`false`), `address`,
  `mainNetworkInterface`, `prefixLength`, `defaultGateway`, `loadBalancerIp`
  (`null` when unspecified) and `nameservers` (`[ ]`). No address or prefix
  default is invented. `virtualRouterId` stays role-local (keepalived) and
  cluster settings stay under `roles.rke`.
- `system.nix` — the system-side module, imported once per host. Declares
  `machine.<group>` for every registered group, the internal
  `_sharedGroups.{values,participants}` options, and the
  configured-with-no-enabled-participant assertions. Group defaults derive from
  the `machineDir` specialArg (`<system>/<name>`): the last component is the
  hostname default and a `darwin` system selects `/Users`. They are derived
  without reading `config`, because an option type is forced while option
  declarations are collected, before any config value exists.
- `participant.nix` — system-role registration:
  `(import …/participant.nix { role; groups; defaultEnable ? false; })` declares
  `roles.<role>.enable` and one `roles.<role>.<group>` option per registered
  group the role names. Import it once per role; a second import of the same
  role registers its contributions twice and conflicts.
- `home-manager.nix` — the Home Manager side, added to
  `home-manager.sharedModules` once per host, and `hm-participant.nix` — the
  same registration for a Home Manager role.
- `default.nix` — the public surface: `{ groups, system, homeManager,
  systemParticipant, homeManagerParticipant }`.

Every path of a group — `machine.<group>` and each participating
`roles.<role>.<group>` — is the same typed submodule, and every one of them is a
read-back of the single merged value rather than an independent copy:
`config.roles.fixedIp.networking == config.machine.networking`, and writing at
any path contributes. Contributions are forwarded as *definitions*, so each path
keeps its own strongest priority and every field keeps its own: field-level
`mkForce`/`mkDefault` resolve across participants, and a whole-group `mkForce`
at one path suppresses the other paths' group definitions, as Nix resolves
priorities for any single option.

Invariants:

- A group is active once at least one registered participant is enabled,
  including a Home Manager one. Schema defaults exist only while it is active.
- A disabled participant's contributions never reach the group.
- Configuring `machine.<group>` with no enabled participant is an assertion
  failure, and a throw when the group is read.
- Only registered groups are declared on either side; naming an unregistered
  group fails the role's own registration assertion. One Home Manager user per
  host; multi-user semantics are out of scope.
- Role activation must never be derived from a group the role participates in,
  and the primary username must never be derived from the Home Manager user
  keyed by it. Those are the two reproduced cycles (SHARED-GROUPS-DESIGN.md,
  "Evaluation boundaries and cycle rules"); the foundation forbids them by
  contract, not by detection, so a violation surfaces as Nix infinite
  recursion.

Home Manager wiring is identical on both platforms (`osConfig` is not used):

```nix
home-manager.sharedModules = [
  sharedGroups.homeManager
  (sharedGroups.homeManagerParticipant { role = "firefox"; groups = [ "identity" ]; })
];
home-manager.extraSpecialArgs.sharedGroups = {
  values = config.machine;
};
```

`values` is a read-back source only, never a contribution. Nothing a Home
Manager contribution depends on may force `config.machine.<group>` — in
particular not the `home-manager.users` key — or the two evaluations recurse.

### Migrated Home Manager roles (`modules/home-manager/roles-migrated`)

Side-by-side replacements for `modules/home-manager/modules/*` and the two
`shared-configs` bundles. No host imports them yet: a host opts in by adding
these files to `home-manager.sharedModules` and setting `roles.<name>.enable`
in its `home.nix`, at which point it can drop the old module import. Each role
is a flat `roles.<name>.enable` in the Home Manager namespace, off by default
except `universalBase`. `_role.nix` is the shared shape: it registers the role
with `homeManagerParticipant` (an empty group list when the role reads no
shared group) and wraps the whole settings attrset in one `lib.mkIf`, so a
disabled role contributes nothing at all — no option, `home.file` entry or
activation block survives it.

- `universalBase` — what both old bundles had in common: the vim and zsh
  configuration, also available standalone as `roles.vim` and `roles.zsh`, plus
  `programs.home-manager.enable`. It sets no `stateVersion`, username or home
  directory; hosts keep owning those. Enabling a role whose configuration
  `universalBase` already provides duplicates its list options (zsh plugins),
  so a migrated host enables `universalBase` and neither of the two. A
  bootstrap ISO root that adopts these roles turns `universalBase` off so it
  gains no programs.
- `firefox` — reads `roles.firefox.identity.workMachine` for its add-on set and
  contributes nothing to `identity`. That replaces
  `machine-config.configSwitches.workMachine`, which the work MacBook never
  set (`configSwitches.work` instead): the work host sets
  `machine.identity.workMachine` when it migrates. The Darwin profiles.ini
  rewrite now hangs off `writeBoundary` rather than the old misspelled
  `writeBoundry`.
- `git` — still reads `machine-config.git.{email,username}` with the old
  fallbacks, until a group carries a git identity.
- `updateConfig` — off by default, enabled by the applicable non-server hosts
  in their own migration. Its activation seeds `.atils/update-config.env` with
  the hostname and the `nix/mono-flake` location through `run install -Dm0644`
  and only when the file is absent, so a user or update-tool edit survives and
  a dry run writes nothing. It is deliberately not a `home.file` entry, whose
  store symlink would be read-only.
- `hammerspoon`, `keepassxc`, `kubernetes`, `vim`, `vscode`, `zsh` — the old
  module bodies unchanged, inside the role's guard. The old `vscode.nix`
  computed a `platformSpecificExtensions` binding it never used; the role keeps
  the effective extension set rather than starting to apply it.

`checks/migrated-home.nix` (fixture `tests/migrated-home.nix`) evaluates real
NixOS and Darwin `nixosSystem`/`darwinSystem` configurations with option
checking on: every role enabled and disabled, both Firefox branches driven
through the shared group, parity against the old modules, and the update-config
seed run against absent, edited and dry-run homes.

## Secrets

`secrets/secrets.nix` defines age recipient groups (lists of SSH public
keys) and, at the bottom, which group can decrypt each `*.age` file:
per-user/dev machines (`user-machines`), and per-cluster machine groups
(`prod-cluster-machines`, `external-user-1-machines`) composed into each
secret's `publicKeys` list (e.g. `hosts.age`, `github-config.age`,
`rclone-config.age`, `kubeconfig.age`, `adguardhome.age`,
`llama-server-key.age`, and one `rke-config-<cluster>.age` per cluster).

`llama-server-key.age` holds one bare bearer token, shared by both ends of
one connection: `roles/nixos/server/llama-server.nix` loads it into the
`llama-swap` unit's credentials directory and the `llama-server` child
underneath takes it as `--api-key` on big-boi-desktop, and the `nix/scripts`
launchers read the same decrypted file for `LLAMA_API_KEY` (that one
launcher secret is the deliberate exception to the KeePass convention —
see `nix/scripts/IMPLEMENTERS.md`).

- **Adding a new host's key and rekeying** (the common case — installing
  a new machine, or rotating a key): use
  [`nix/scripts/scripts/nixos/nixos-key-retrieval`](../scripts/scripts/nixos/nixos-key-retrieval),
  which appends the key to `secrets.nix` via
  [`_modify-secrets-nix-let-statement`](../scripts/scripts/_modify-secrets-nix-let-statement)
  and then runs `agenix -r` from the `secrets/` directory to rekey every
  file.
- **Adding a brand-new secret *file*** (a new `*.age` nobody has created
  before): there is no script for this. Add an entry (name +
  `publicKeys`) to `secrets/secrets.nix` by hand, then run
  `agenix -e <file>.age` from `nix/mono-flake/secrets/`.
- **Removed recipients keep access until a rekey.** Dropping a recipient
  from `secrets/secrets.nix` only changes which keys future encryptions
  use: every existing `*.age` file stays encrypted to the recipients it
  already had, and repository history keeps the older ciphertext. The
  former WSL recipients are in exactly that state after WSL support was
  removed; revoking them requires a human-authorized `agenix -r` rekey
  (see IMPROVEMENTS.md, "Secrets").
- Don't confuse this with `app-creator-add-secret` (`nix/scripts`) —
  that script adds a secret to the Kubernetes `vault-config` Helm chart,
  which is unrelated to agenix/`secrets.nix`.

## Making changes

Prefer the scripts under `nix/scripts/scripts/` over hand-editing, in
roughly this order of how often you'll need them:

- New host: `mono-flake-new-machine` (scaffolds from its own
  `blank-machine/` templates).
- Clone an existing host: `mono-flake-copy-machine`.
- New module: `mono-flake-new-module` (`--home-manager` for a
  home-manager module; otherwise from `module.nix.tmpl`).
- New host's SSH key / rekey: `nixos-key-retrieval`.
- Bootstrap ISOs: `nixos-build-x86_64-iso` / `nixos-build-aarch64-iso`.

A command that moves out of a module into `nix/scripts` is installed as
`inputs.scripts.packages.${pkgs.system}.<name>`, which makes it exist only when
the `nix/scripts` of the tree being built contains that script's directory.
That input is the same tree rather than a separate pin (see "Sibling
inputs"), so the command arrives with the change itself: a local `update`
builds your checkout's `nix/scripts` immediately, and a remote `update` once
the branch it fetches carries it.

Scaffolding templates live inside the `nix/scripts` leaf that uses them
(`mono-flake-new-machine/blank-machine/`, `mono-flake-new-module/*.nix.tmpl`),
not here: `nix/scripts`' `readDirScript` rewrites a leaf's `./` paths to that
leaf's store path, so the built script reads its templates from its own
package. They end in `.nix.tmpl` because they hold shell-substitution
placeholders and are not standalone Nix.

See the [README](README.md#common-tasks) for the full list with
descriptions, and "Secrets" above for the one common manual step (new
secret *file*). Everything else not covered by a script (editing a
`modules/roles/*` file, wiring a new `shared-machine-configs/*.nix`
bundle, adjusting `internal-lib/`) is a normal hand-edit — there's no
generated/derived state in this flake beyond what's described above.

## Checks

`flake.nix` exposes `checks.<system>` for every system that has a
`machines/<system>/` directory. That is what gives `agent-validate` the
`checks.<system>.agent-validate` aggregate its flake contract requires: any
path at or below this flake's root is validated by building that aggregate
instead of the legacy per-file lint/build checks.

The aggregate is the `agent-validate` **attribute**, pointing at the
`aggregate-check` **derivation**. The attribute name is fixed by the
contract; the derivation name is deliberately different (the same convention
as `nix/scripts` and `nix/agentic-ai-stack`) so it is never confused with the
`agent-validate` script package from the scripts flake. It is an
empty-marker `runCommand` whose `buildInputs` are every fixture below, so
`nix build .#checks.<system>.agent-validate` builds — and thereby validates —
all of them.

`checks/default.nix` is `mkChecksForSystem`: it builds the per-system context
(`pkgs`, `lib`, this flake's root path, `hostReport`, `monoLib`, `allConfigs`,
the shared-group module, and the two `snippets.nix` extras) and hands it to one
file per fixture. `checks/snippets.nix` slices the embedded `staging-rke2.nix`
bodies back out for the two `staging-*` fixtures.

Every fixture is also exposed under its own attribute, so one can be debugged
directly with `nix build .#checks.<system>.<name>`:

- `host-evaluation` — forces evaluation of EVERY entry in
  `nixosConfigurations` and `darwinConfigurations` and writes a JSON report
  (`$out/hosts.json`) keyed by hostname whose values are each host's
  `config.system.build.toplevel.name`. Reading `.name` is what forces the
  host's complete module evaluation (option fixpoint, every imported module,
  every package reference), and a derivation's `name` is a plain string
  rather than a store path, so no host's toplevel output enters the build
  graph. In other words: every host is evaluated, no host is built.
- `library-namespace` — evaluates the assembled `monoLib` (see "The internal
  library namespace" above) and asserts, for every host, that both its
  system modules and each of its home-manager users received `monoLib` with
  the full discovered part set, that both still see `lib`'s core nixpkgs
  helpers with no flake-injected `mono` attribute, and that home-manager
  users still see their own `lib.hm`. It re-evaluates each host through the
  module system's own `extendModules` with a probe module and a
  `home-manager.sharedModules` entry, so the probe reads the real
  `specialArgs` and `home-manager.extraSpecialArgs` wiring rather than a
  re-declared copy of it; that costs an evaluation per host, never a build,
  and needs no live host. The part names are asserted against a literal list,
  so a part that stops being discovered, a stray file that becomes one, or a
  resurrected dead helper fails here. On mismatch the check `throw`s with the
  offending host and attribute, so the failure names itself instead of being a
  bare derivation failure. Otherwise it writes a JSON report (`$out`) of the
  discovered parts and the host names.
- `statix` — `statix check` over the complete mono-flake Nix source tree, not
  just the files a change happens to touch. The scaffolding templates are
  `nix/scripts` files, not mono-flake ones, so nothing here is excluded.
- `darwin-install-sh` — `bash -n` plus `shellcheck --shell=bash
  --severity=error` on `darwin-install.sh`, which has no other automated
  coverage. Coverage is deliberately limited: the script is `bash` and stays
  within what the Bash 3.2 that ships with macOS supports, so no zsh-specific
  codes are excluded any more. Only error-severity findings gate, and
  warning/style-level advice is not enforced. No behavioural test drives the
  script — hostname discovery hits the GitHub API and the flow ends in a
  `darwin-rebuild` switch, so exercising it end to end belongs to a real
  machine, not to this check (see [IMPROVEMENTS.md](IMPROVEMENTS.md)'s
  "Darwin install flow").
- `lua-config` — `stylua --check` plus `luacheck --no-color` over
  `modules/home-manager/config-files`, which today holds only
  `hammerspoon-init.lua`. Nothing else in this flake (or `nix/scripts`) lints
  Lua, and because the file is flake-owned, `agent-validate` suppresses its
  legacy `luacheck` check entirely — this fixture is what replaces it.
  `stylua --check` is read-only on purpose: reformatting is the `lua`
  `FORMAT` profile's job in `nix/scripts`' `agent-format`, so a stale
  formatting here fails the check rather than being silently rewritten. The
  `.luacheckrc` at this flake's root configures luacheck: it selects
  `std = "lua54"`, pins `max_line_length = 120` to match the `column_width`
  stylua is given here (so the two tools cannot disagree about line length),
  and declares the Hammerspoon-injected `hs` global read-only for the one file
  that needs it. `stylua.toml`, alongside it, is what supplies that
  `column_width` and the rest of the formatter profile (`indent_type =
  "Spaces"`, `indent_width = 2`) — without it stylua would fall back to its
  tab-indented defaults, which is the same file the `lua` `FORMAT` profile in
  `nix/scripts`' `agent-format` picks up. Keep it tracked: it is what makes the
  fixture and the formatter agree.
- `staging-application-health` — runs the staging cluster's ArgoCD
  `Application` health customization against stub Applications: an annotated
  child's reported health reaches its parent, an unannotated one reports
  `Healthy` and keeps its own status. The body is Lua embedded in the
  bootstrap-manifest string in
  `modules/roles/nixos/server/staging-rke2.nix`, so nothing else in this flake
  (or `nix/scripts`) would ever run it; `checks/snippets.nix`'s
  `stagingApplicationHealthLua` slices it back out between the
  `application-health: begin`/`end` comment markers that file carries. The
  indentation of the manifest is left in place, since Lua ignores it — that is
  also why the whole body is indented to the YAML block's column in that file.
- `staging-rke2-helper-status` — runs the staging cluster's helper `status`
  classification, which `nix/scripts`' `staging-cluster-teardown` asks before a
  kubeconfig or its backup gate: `absent` (server not up, no leftover rke2
  process, neither data directory present), `present` (server up, or on its way
  up or down), `incomplete` (everything else). The body is shell embedded in the
  helper script in `modules/roles/nixos/server/staging-rke2.nix`, where nothing
  else in this flake (or `nix/scripts`) would ever run it; `checks/snippets.nix`'s
  `stagingRke2HelperStatus` slices it back out between the `rke2-status:
  begin`/`end` comment markers, and the fixture runs it against stub
  `systemctl`/`pgrep` binaries and fixture directories. It takes its service
  name, both data-directory paths and its `pgrep` as arguments for exactly that
  reason. The one case a Nix build has and the host's root run does not — a
  directory this user may not search — is skipped where the lock does not hold.
- `shared-groups-system` and `shared-groups-integration` — evaluate the
  shared-group foundation (`tests/`, see "Shared groups" above) and report the
  case names each exercised. Every case
  is an in-evaluation module-system assertion, so a failing case `throw`s with
  the case name and the expected and actual values instead of surfacing as a
  bare derivation failure; no host is built and nothing is deployed. Home
  Manager cases run inside a real `nixosSystem` and a real `darwinSystem` with
  option checking left on. A genuine indirect cycle between a role's activation
  and its own group cannot be evaluated without aborting the whole evaluation,
  so the cyclic designs are covered by their supported alternatives only.
- `migrated-home` — evaluates the migrated Home Manager roles (see "Migrated
  Home Manager roles" above) in a real `nixosSystem` and a real
  `darwinSystem` with option checking left on, compares each role with the old
  module it replaces, and runs the `updateConfig` activation block against a
  temporary home: an absent file is seeded, an existing one is preserved, and a
  dry run writes nothing.
- `helmfmt` — `pkgs.local.helmfmt`. Only the hosts that install the
  `personal-development` role realize it, so this fixture is what actually
  fetches the pinned upstream release tarball, and therefore what verifies its
  per-system hash. Those checksums are upstream's own published release
  checksums, re-fetched whenever `version` in `modules/packages/helmfmt.nix` is
  bumped.

These are explicit fixtures, not a discovery framework: adding a check means
adding `checks/<name>.nix` and an attribute to `fixtureChecks` in
`checks/default.nix`. Every fixture touches
`$out` only on success, so a failing tool fails the check, and the aggregate
stays lazy/acyclic because `fixtureChecks` never references `checks` or
`aggregate-check`.

## Gotchas

- `internal-lib/default.nix` takes every regular `*.nix` file in its own
  directory as a library part, named after the file — a scratch file or a
  backup copy left there becomes `monoLib.<name>` and fails the
  `library-namespace` check.
- `modules/shared-machine-configs/bootstrap-image.nix` (the ISO image
  config) permits root SSH login with an empty password — intentional
  for an unattended installer image, but don't reuse the module for
  anything that isn't the bootstrap ISO.
- See [IMPROVEMENTS.md](IMPROVEMENTS.md) for a fuller list of known
  issues (input pinning, overlay cruft, branch-naming inconsistencies,
  the Darwin install flow) that aren't repeated here.
