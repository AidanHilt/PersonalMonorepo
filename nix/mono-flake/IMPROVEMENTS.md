# nix/mono-flake — Improvements

Backlog of known issues and decided cleanups, each independently
actionable. Paths are relative to this flake's root. Nothing here is
implemented by this document.

## Future refactor: capability-oriented modules

Large, agreed in direction only — a sketch, not an implementation
specification.

- Today a host selects behaviour by importing whole role files or
  `shared-machine-configs/*.nix` bundles. Target: features are discovered
  automatically, enabled by declarative host options, and each enabled
  feature pulls in the features it depends on. One shared capability
  interface per feature, with platform-specific files behind it, keeps
  Linux/Darwin differences out of the host's own configuration.
- The `machines/<system>/<name>/` layout stays exactly as it is:
  discovery keeps keying off a directory containing `configuration.nix`,
  and per-host files are neither generated nor moved.

## Future refactor: library and package assembly

- Shared Home Manager modules live in `home-manager/{modules,
  shared-configs,config-files}` at the flake root, away from everything
  else reusable. Relocate them under `modules/` so one directory holds
  the shared module tree. Per-host `home.nix` files stay in
  `machines/<system>/<name>/`, and no separate flake is created.
- `lib-internal/` is a folder of hand-imported files (`default.nix` lists
  `builders`, `configs`, `discovery`, `packages`, `values`). Rename it
  (to `lib` or `internal-lib`), assemble its parts automatically rather
  than by hand, and expose a single namespaced `lib.mono` extension usable
  from both system and Home Manager modules. The attribute wiring and the
  collision behaviour against `nixpkgs.lib` and home-manager's own `lib`
  need verifying before the namespace is introduced.
- Remove `lib-internal/discovery.nix`'s dead `getAllHosts` (see "Dead
  code" below) as part of that rename rather than carrying it across.
- `packages/` holds `callPackage`-able derivations (currently only
  `helmfmt.nix`), consumed through relative
  `pkgs.callPackage ../../../packages/<name>.nix` paths. Discover local
  package definitions under `modules/` automatically and expose them
  through an overlay under a dedicated `pkgs.mono` namespace.

## Secrets

- **Post-quantum exposure.** Stored secrets are age files under
  `secrets/`, and every recipient in `secrets/secrets.nix` is an
  `ssh-ed25519` host or user key — classical elliptic-curve crypto only.
  Assess what post-quantum protection would require for secrets at rest
  and for the paths that deliver them (agenix at activation on both
  NixOS and Darwin, rclone config, the rke2 kubeconfig flow). Nothing
  here should claim such a migration exists, or is possible with current
  tooling, until it has been built and tested.
- That assessment should cover host key management and migration as well:
  what rekeying an existing machine fleet onto a new recipient type
  involves, what happens to `nixos-key-retrieval` in that world, and
  whether host keys remain the right trust root.
- **Secret creation tooling.** Creating a brand-new secret *file* is
  fully manual: add an entry (name + `publicKeys`) to
  `secrets/secrets.nix`, then run `agenix -e <file>.age` from
  `nix/mono-flake/secrets/`. Only adding a host's key and rekeying the
  existing files is scripted (`nixos-key-retrieval`). Improve the tooling
  so creating a secret is one command.

## Darwin install flow (`darwin-install.sh`)

- **Add real `zsh` checks.** The script's only automated coverage is the
  `darwin-install-sh` fixture: `bash -n` plus `shellcheck --shell=bash`
  with three codes excluded for the zsh-only constructs it uses. Neither
  its zsh syntax nor its behaviour is verified anywhere. Add a proper zsh
  syntax check and behavioural coverage.
- **README invocation.** The tl;dr fetches the script from
  `staging-cluster-k8s-work` and executes `/tmp/installer` directly, so
  the installer revision and the configuration it installs can come from
  different branches. It should fetch from `main`, invoke the script
  under `zsh`, and document that its first argument selects the branch
  installed (default `main`). Requested for separate dispatch.

## Darwin guided setup

- `modules/roles/darwin/_guided-setup.nix`'s `finish-setup` runs
  `darwin-rebuild switch --flake ~/PersonalMonorepo/nix/mac-setup`, but
  the flake lives at `nix/mono-flake` in this repo — `nix/mac-setup`
  does not exist, so that step fails as written.

## Inputs and pinning

- **One source/revision for the monorepo inputs.** `personalMonorepo`,
  `scripts` and `pf2tools-nix` are three inputs cut from the same
  repository, all on branch `project-rockhard/backup-audit` and currently
  locked to the same revision (`bbcd377`), but nothing keeps them in
  step: each needs its own update, and `globals.personalMonorepoBranch`
  in `flake.nix` is a fourth hardcoded copy of the branch name.
  Investigate a single source/revision so they cannot drift, in the same
  work as the local development overrides `_update.nix` already applies
  with `--override-input` for `nix/scripts` and `nix/pf2tools-nix`.
- `nix-cachyos-kernel` is pinned to a bare commit SHA rather than a
  branch or tag, making deliberate bumps harder to spot and to review.

## Lima insecure packages

- `lib-internal/packages.nix`'s `config.permittedInsecurePackages` lists
  the exact versions `lima-full-1.2.2` and
  `lima-additional-guestagents-1.2.2`. These silently stop matching the
  moment `nixos-lima` bumps lima's version, with no hint why until a
  build fails. Remove the allowances and validate every host that pulls
  in `nixos-lima`.

## Branch naming

- **Standardize on `main`.** `modules/roles/nixos/server/gitops-updater.nix`
  has comin's local branch `main` tracking the remote branch `master`,
  while its local `testing` branch tracks
  `globals.personalMonorepoBranch` — currently
  `project-rockhard/backup-audit`, not `main`. `modules/roles/universal/_update.nix`
  mixes the same two defaults (`main` for the interactive prompt,
  `master` for the non-interactive fallback). Converge on `main`
  everywhere, but evaluate the live GitOps impact first: what comin
  tracks determines what every homelab node deploys, so the branch hosts
  currently follow has to be confirmed before the defaults change.

## Dead code

- `lib-internal/discovery.nix`'s `getAllHosts` calls
  `builtins.discovery.getConfigsForSystem`, which is not a real Nix
  builtin. Nothing calls `getAllHosts` — `flake.nix` and
  `lib-internal/configs.nix` use `getConfigsForSystem` directly — so it
  is dead and broken. Remove it, ideally as part of the library rename
  above.

## Documentation drift

- `IMPLEMENTERS.md` ("Overlays and pinned inputs") and `README.md` (the
  comin section) still describe the old pins: `scripts` on
  `project-lockstep/release-mgmt`, `personalMonorepo` on `main`,
  `globals.personalMonorepoBranch` hardcoded to `"main"`, and a
  `kernel70Nixpkgs` input. All four are stale — the inputs are on
  `project-rockhard/backup-audit`, and `kernel70Nixpkgs` no longer
  exists.

## Inventory scripts
- Get an inventory on what scripts are provided by the mono flake, and
  determine which are to be migrated to the scripts flake, and which
  are to be updated to use that flake's output to build, to allow
  more code reuse and consistency

## Intentional, not a hardening gap

- `modules/shared-machine-configs/bootstrap-image.nix` (the `iso-image-*`
  hosts) sets `services.openssh.settings.PermitRootLogin = "yes"`,
  `PermitEmptyPasswords = "yes"` and
  `security.pam.services.login.allowNullPassword = true`. This is
  deliberate for an unattended installer image reachable only with root
  SSH keys, and is recorded as intent rather than backlog — the image
  should simply never outlive the install.


