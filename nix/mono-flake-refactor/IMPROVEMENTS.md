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

### Agreed action items

- **Context-aware discovery and option-based selection.**
  `internal-lib/discovery.nix` currently finds hosts and modules by
  directory shape; discovery becomes context-aware, and hosts select
  features through options instead of importing role files or
  `modules/shared-machine-configs/*.nix` bundles directly.
- **Underscore-prefixed modules are internal.** Files such as
  `modules/roles/universal/_rclone-constants.nix`, `_update.nix` and
  `_home-manager.nix` stay out of discovery and are imported explicitly by
  the modules that own them.
- **Consolidate the shared directories.** `modules/` carries
  `shared-disko-configs`, `shared-hardware-configs`,
  `shared-machine-configs` and `shared-values` next to `roles`,
  `home-manager` and `packages`; these become one shared location. Data and
  assets (`modules/home-manager/config-files/`, the hardware configs) are
  excluded from module discovery rather than treated as modules.
- **Retire the host `values.nix`.** Host values become module options; the
  host identity defaults and computation in `internal-lib/values.nix` move
  into a universal module.
- **Review the shared bundles for retirement, Home Manager first.**
  `modules/shared-machine-configs/` and
  `modules/home-manager/shared-configs/` exist to be replaced by the modules
  that supersede them.
- **Universal foundations are active by default**, so a host inherits them
  without importing a bundle.
- **Home Manager is active only for hosts that carry a home
  configuration**, rather than being pulled in by a shared bundle.

### Open decisions

- How shared values replace the inputs host `values.nix` supplies today,
  once that file is retired.
- Whether Home Manager shared configs move under the consolidated shared
  parent or stay under `modules/home-manager/`.
- Which shared bundles are retained instead of retired.

## Final refactor: size and comment compliance

- **Last, after the refactors above.** Inventory every file in this flake
  against the two rules that apply to it, then bring it into compliance
  without changing behaviour.
- Size: a file over 500 lines should be split out somehow; any
  `IMPLEMENTERS.md` may run to 750. Splitting wins over trimming, so
  explanatory content that no longer fits moves into the appropriate
  `README.md`/`IMPLEMENTERS.md` rather than being deleted.
- Comments: avoid wherever possible, cap them at roughly one percent of
  the code produced, and keep any that survive as a terse present-tense
  statement of domain fact — no change history, rationale, ticket
  references or multi-line narrative blocks. A comment that carries
  operational knowledge (a procedure, a hash that must be re-verified, a
  slice marker another file depends on) becomes documentation instead of
  being removed.
- Classify before editing: hand-written documentation, generated files
  (`cog.toml`'s sync section, the `agentic-ai-stack` lock files, the
  `application-health`/`rke2-status` markers), machine-generated hardware
  config under `machines/`, and pure data are judged by what actually
  applies to them. Generated content is fixed at its generator, never
  hand-edited.

## Secrets

- **Post-quantum encryption — deferred, research only.** Not implemented:
  stored secrets stay classical, with `ssh-ed25519` host and user keys as
  every recipient in `secrets/secrets.nix`. What a later attempt should
  start from:
  - `age` itself supports hybrid post-quantum recipients in recent
    releases (X25519 combined with ML-KEM), so the recipient type a
    migration would target exists — see the release notes at
    <https://github.com/FiloSottile/age/releases>.
  - `agenix` runs the `age` from the pinned nixpkgs, so three things are
    unverified against agenix's own sources rather than assumed: whether a
    host's `age` is new enough, whether the `secrets.nix` manifest and
    `agenix -e`/`agenix -r` accept the new recipient form, and what
    provisioning a new identity on both NixOS and Darwin would take. Treat
    agenix's post-quantum material as draft, not a supported path
    (<https://github.com/ryantm/agenix>).
  - Every recipient needs a new identity, and that is a rotation rather
    than a rekey: existing `*.age` files stay decryptable to today's
    classical keys, and repository history keeps that ciphertext whatever
    happens next. Whether host keys remain the right trust root belongs to
    the same decision, as does what `nixos-key-retrieval` becomes in it.
  - Transport is separate. SSH and TLS sessions that carry these files are
    classical until their own migration, so encrypting secrets at rest does
    not close the gap by itself.
  - Secret creation tooling (below) is still wanted regardless, and should
    not be built twice — settle the recipient story first.
- **Secret creation tooling.** Creating a brand-new secret *file* is
  fully manual: add an entry (name + `publicKeys`) to
  `secrets/secrets.nix`, then run `agenix -e <file>.age` from
  `nix/mono-flake/secrets/`. Only adding a host's key and rekeying the
  existing files is scripted (`nixos-key-retrieval`). Improve the tooling
  so creating a secret is one command.
- **WSL recipients outlive the removed WSL host.** The WSL machine and its
  keys are gone from `secrets/secrets.nix`, but `agenix -r` has not been
  run: every `*.age` file under `secrets/` is still encrypted to
  `wsl-user` and `wsl-system`, so the old WSL install can still decrypt
  all of them, and repository history keeps that ciphertext either way.
  Revoking that access is a human-authorized rekey of every secret
  (`agenix -r` from `nix/mono-flake/secrets/`), together with a decision
  on whether the old WSL keypair should be considered burned.

## Kubeconfig provisioning

- **Replace `sync-kubeconfig` with an automated service.**
  `modules/roles/universal/kubernetes-admin.nix` embeds a
  `writeShellScriptBin "sync-kubeconfig"` that resolves
  `${KUBECONFIG:-$HOME/.kube/config}`, creates the file's parent directory
  if absent, copies the agenix-decrypted
  `config.age.secrets.kubeconfig.path` over that file and `chmod 600`s it.
  Nothing invokes it automatically, so a rotated kubeconfig reaches a
  machine only when someone remembers to run it by hand. Deliver the
  secret through a service instead.
- Open questions to settle before implementing: what triggers the delivery
  (system activation, a timer, an explicit command), and what a re-run does
  to a kubeconfig the user has since edited; whether the service ships on
  both NixOS and Darwin, since the module is a universal role; the
  destination and permission model, given the current script overwrites
  `$KUBECONFIG` wholesale and forces mode 600; whether existing contexts and
  files are preserved rather than replaced; and how it coordinates with the
  rest of the secret path — `update-kubeconfig` writes
  `secrets/kubeconfig.age`, and the decrypted file is mode 400 owned by
  `machine-config.username`. See also the post-quantum assessment above,
  which covers this kubeconfig flow.

## Rclone sync group

- **Consolidate interactive commands and scheduled jobs.** The same rclone
  invocations are spelled out in three places:
  `modules/roles/universal/_rclone-constants.nix` builds the interactive
  wrappers (`sync-atils-config`, `sync-wallpapers`, `sync-keepass`,
  `sync-download-all`) with
  `writeShellScriptBin`, and defines several of them twice — once in `let`,
  once in the returned attribute set;
  `modules/roles/nixos/rclone.nix` repeats them inline as systemd oneshot
  services with 5-minute timers, running as root;
  `modules/roles/darwin/rclone.nix` repeats them again as launchd agents
  calling rclone directly. Per-remit settings (remote, local directory,
  flag set) therefore live three times, and the copies have already drifted:
  the NixOS unit syncs `drive:ATILS` to `$ATILS_CONFIG_DIRECTORY/contexts`
  with `--exclude=` and `--resync` while the Darwin agent syncs `drive:Atils`
  to `~/.atils` without them.
- Consider deriving the interactive wrappers, the systemd timers/services and
  the launchd agents from one per-remit definition, as a shared module or
  function. The shape is not decided here, and neither the wrapper names nor
  the remote/destination drift is resolved by this entry.

## Inputs and pinning

- **One source/revision for the monorepo inputs.** Resolved: `scripts` and
  `pf2tools-nix` are relative path inputs into this repository
  (`path:../scripts`, `path:../pf2tools-nix`), so whatever tree is evaluated
  supplies all three flakes at one revision. The `personalMonorepo` input is
  gone and `_update.nix` no longer overrides anything — see IMPLEMENTERS.md,
  "Sibling inputs". The one hardcoded copy left is
  `globals.personalMonorepoBranch` in `flake.nix`, which comin's `testing`
  branch and the staging bootstrap manifests read; that is tracked in
  "Branch naming" below.
- `nix-cachyos-kernel` is pinned to a bare commit SHA rather than a
  branch or tag, making deliberate bumps harder to spot and to review.


## Branch naming

- **Standardize on `main`.** Done for comin and the `update` fallback:
  `modules/roles/nixos/server/gitops-updater.nix` has comin's local
  `main` branch tracking remote `main`, and
  `modules/roles/universal/_update.nix` defaults to `main` interactively
  and non-interactively. Each deployed homelab node now follows remote
  `main` on its next comin poll.
  Remaining: the local `testing` branch tracks
  `globals.personalMonorepoBranch` — currently
  `project-rockhard/backup-audit`, not `main` — so decide whether it stays
  a deliberate non-`main` rollout channel or converges on `main` too.
  Evaluate the live GitOps impact before changing it: what comin tracks
  determines what every homelab node deploys.


