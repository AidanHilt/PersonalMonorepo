# nix/terraform — Implementers

Nix modules that generate Terraform (via terranix) for Authentik,
SeaweedFS, Vault, and Vault PKI. The generated modules are run by
[terragrunt/](../../terragrunt).

See the [root IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the repo-wide
convention and architecture overview, [README.md](README.md) for the
"helm-linked terraform" concept and usage, and
[IMPROVEMENTS.md](IMPROVEMENTS.md) for known issues and cleanups not yet
scheduled.

## Overview

`flake.nix` discovers every directory under `modules/` that has an
`infra.nix` and builds it with `terranix.lib.terranixConfiguration` into a
`packages.aarch64-linux.<name>` Terraform-JSON derivation. Every `.nix` file
directly under `lib/` is imported and its returned attrset merged into a
single `libFunctions` attrset (via `//`), which is passed to every module
alongside `lib`, `inputs`, and `pkgs`. Modules read Helm chart values
(base + per-cluster overrides) from this repository's own tree through
`lib/helm-value-loader.nix` (the non-flake `personalMonorepo` input,
`path:../..`), and emit Terraform resources gated by
a per-environment boolean variable, so a single build output can be
selectively applied per cluster with `-var <env>=true`.

## Directory layout

- `flake.nix` — discovers and builds one Terraform package per directory
  under `modules/` that has an `infra.nix`.
- `modules/<name>/infra.nix` — per-module Terraform generation. Current
  modules: `authentik`, `miura-auth`, `seaweedfs`, `vault`, `vault-pki`.
- `modules/miura-auth/` — the module plus its two entry sources:
  `generator.nix` (derives audience entries from the repository's
  `functions/` funcrepo layout, read through the `personalMonorepo` input) and
  `data.yaml` (the hand-listed audiences that have no layout manifest). Both
  are imported/read by that module's own `infra.nix`; nothing else uses them.
- `lib/` — shared helper code, merged into `libFunctions`:
  - `helm-value-loader.nix` — `loadMergedValues "<chart>"`: reads a
    cluster-resource chart's base `values.yaml` (from
    `k8s-resources/<chart>/`) and merges every cluster's `master-stack.yaml`
    over it. There is no application-chart fallback: only
    `k8s-resources/` charts are helm-linked.
  - `vault-secret-generator.nix` — `mkVaultSecret`/`mkVaultSecrets`: turns
    one `vault-config`-shaped entry (or a whole `loadMergedValues
    "vault-config"` result) into a Vault KV-v2 mount, policy, Kubernetes
    auth role, secret, and any generated `random_password`s/`tfVar`
    variables (plus `template` composition of a data value out of the
    entry's other data values). `mkVaultSecrets` picks the entries to provision with the
    chart's own enablement rule — an entry is enabled by its own
    `enabled: true`, or by the `enabled: true` of the entry it names in
    `groupName` (see [README.md](README.md)'s `groupName` note).
  - `vault-pki.nix` — `mkVaultPkiCertManager`/`mkPkiStackForEnv`: per
    hostname, a root CA, intermediate CA, and `cert-manager`
    role/policy/Kubernetes auth role.
  - `seaweedfs-object-generator.nix` — `mkSeaweedFsBucket`/
    `mkSeaweedFsUser`/`mkSeaweedFsStack`: a SeaweedFS bucket, an IAM user +
    policy + access key, and (via `mkSeaweedFsStack`, which combines the
    two and also creates the Vault secret for the resulting creds) a
    complete per-service SeaweedFS stack.
  - `authentik-resource-generator.nix` — `mkProxyApplication`: an Authentik
    proxy provider, application, and outpost for one `istio-ingress-config`
    entry.
  - `vault-provider.nix` — the `vault` Terraform provider block, plus (when
    `standalone = true`) the `vault_auth_backend.kubernetes` resource and
    its config (reads a pre-existing `vault-sa-token` secret); when
    `standalone = false`, a `data.vault_auth_backend.kubernetes` lookup
    instead.
  - `kubernetes-provider.nix` — the `kubernetes` Terraform provider block
    (`kubeconfig_location`/`kubeconfig_context` variables).

  `vault-provider.nix` and `kubernetes-provider.nix` are **not** meant to be
  called through `libFunctions` — every module imports them directly by
  path instead (see "Gotchas").

## How it works

- **Module discovery**: `flake.nix`'s `moduleNames` is every directory
  under `modules/` for which `modules/<name>/infra.nix` exists
  (`builtins.pathExists`). Each becomes
  `packages.aarch64-linux.<name>`, built via
  `terranix.lib.terranixConfiguration { modules = [ ./modules/<name>/infra.nix ]; extraArgs = { inherit libFunctions lib inputs pkgs; }; }`.
- **`libFunctions` merge**: `flake.nix` reads every `.nix` file directly
  under `lib/` (not recursively), imports each with
  `{ inherit lib pkgs inputs; }`, and folds the results together with `//`
  (last file wins on key collision — see "Gotchas").
- **Helm-linked values**: `lib/helm-value-loader.nix`'s `loadMergedValues`
  reads a chart's `values.yaml` from the `personalMonorepo` flake input
  (converted YAML→JSON via `yq-go` in a `runCommand` derivation, evaluated
  through import-from-derivation), then for every directory under
  `kubernetes/argocd/configuration-data/` in that same input, recursively
  merges that directory's `master-stack.yaml` (if present) over the base
  values with `lib.recursiveUpdate` (master-stack wins). The result is
  `{ <env> = merged; ...; original = <base values, unmerged>; }`.
- **Per-environment gating**: every generated resource that should only
  exist for a given environment sets `count = "${var.<env> ? 1 : 0}"` and
  the generator that creates it declares `variable.<env> = { type = "bool"; default = false; ...}`.
  Terragrunt (out of scope here) is what actually sets `<env> = true`, by
  setting the input named after its own cluster directory.
- **One module reads no chart values, but does follow the input discipline**:
  `miura-auth` has two entry sources. `modules/miura-auth/generator.nix`
  derives entries from the repository's funcrepo layout
  (`functions/**/miura.yaml`, one entry per declared
  `triggers.http.auth.jwt.audiences` item) read through the SAME
  `personalMonorepo` flake input every helm-linked module reads — so a layout
  change is read from the working tree on the next evaluation, like any other
  helm-linked value.
  `modules/miura-auth/data.yaml` is hand-maintained and now only holds
  audiences with no layout manifest (the `http-jwt-fixture` and
  `http-jwt-wrong` test fixtures); it is inside this flake's own source, so it
  takes effect with no push and is filtered at evaluation time on
  `enabled: true`. A key declared in both sources, a missing `functions/` root
  and an empty derived set are all evaluation errors by design (an empty set
  would destroy live Authentik/Vault objects on the next apply). The
  environments are a plain hardcoded Nix list in that `infra.nix`
  (`qa-cluster`, `staging-cluster`, `prod-cluster`) rather than derived from
  `configuration-data/`. `data.yaml` and `generator.nix` both have to be
  tracked/staged (see "New files" below) because the flake source is
  git-filtered.
- **`original` is not uniformly filtered**. `vault-secret-generator.nix`'s
  `mkVaultSecrets` explicitly filters out the `original` key
  (`lib.filterAttrs (key: _: key != "original")`) before iterating, and the
  `seaweedfs` module (which also drives off `loadMergedValues
  "vault-config"`) follows that same convention. `authentik`'s and
  `vault-pki`'s generators do **not** filter it out — they iterate every key
  `loadMergedValues` returns, `original` included, and will declare an
  `original` boolean variable and emit (always-`count = 0`, since no
  terragrunt cluster directory is named `original`) resources for it. This
  looks unintentional (there's no sign `original` is meant to be a real,
  applyable environment) but is the current, accurate behavior — be aware
  of it rather than assuming it's filtered everywhere.
- **Standalone vs non-standalone**: `vault-provider.nix`'s `standalone`
  flag controls whether a module creates the Vault Kubernetes auth backend
  itself (`standalone = true`, used only by `modules/vault`) or reads an
  existing one via a `data` source (`standalone = false`, used by
  `vault-pki`, `authentik`, `seaweedfs`). `vault-secret-generator.nix`'s
  `mkVaultSecret` takes its own `standalone` option (defaulting to `true`)
  that controls whether its Kubernetes auth role `depends_on` the
  auth-backend resources `vault` module creates — pass this through
  consistently with the module's own `standalone`.

## Making changes

- **Adding/changing a module**: see [README.md](README.md)'s "Adding a new
  module" section for the mechanical steps. Remember: `libFunctions`
  functions only, providers by path, `lib.mkMerge` to combine, gate every
  resource with the environment `count`.
- **Adding/changing a `lib/` helper**: it becomes part of `libFunctions` for
  *every* module as soon as the file exists under `lib/` with a `.nix`
  suffix — there's no opt-in. Check its name doesn't collide with another
  `lib/` file's top-level keys (see "Gotchas").
- **Changing what a module reads from Helm values**: update the relevant
  chart's `values.yaml`/`master-stack.yaml` in this repo; the next build
  reads it from this checkout's own tree (see "Gotchas" — the input is
  `path:../..`, so there is nothing to push and no lock to refresh).
  `miura-auth` has one foot on each side of that rule:
  - Its **layout-derived audiences** come from
    `modules/miura-auth/generator.nix`, which reads `functions/**/miura.yaml`
    through the same `personalMonorepo` input — so a manifest change is also
    read from the working tree. Declaring an
    audience (`triggers.http.auth.jwt.audiences`) is all it takes; the entry
    key is the audience string, the directory name is only where the manifest
    lives. `mintGroups` (optional) is read from the same block and falls back
    to `requiredGroups`; see README's "The mint gate".
  - Its **hand-listed audiences** live in `modules/miura-auth/data.yaml`, which
    is edit-in-place with no push either, but is
    reserved for audiences with no layout manifest (the test fixtures). A key
    present in both sources is an evaluation error.

  Keep the shared contract intact — key = audience = Authentik `client_id` =
  application name/slug = provider name,
  with credentials in Vault at mount `miura-auth`, path `<key>`, keys
  `client_id`, `client_secret`, and optional space-separated
  `default_scopes`. `default_scopes` is the baseline `"openid profile"` a
  default mint requests, deliberately excluding the entry's
  `requiredScopes` — the negative JWT-test mints (`bruno-matrix`'s
  `authTokenNoScope`) depend on a no-scope mint lacking the scope it is
  denied for, so don't append `requiredScopes` back in.
- **New files**: `git add` them. The flake's own source is a git-filtered
  store copy, so an untracked new `lib/*.nix`, `modules/*/infra.nix`,
  `modules/miura-auth/generator.nix` or `modules/miura-auth/data.yaml`
  silently won't be picked up. Files read through `personalMonorepo`
  (`kubernetes/**`, `functions/**`) come from the checkout's tree instead of
  git's index, so for those `git add` is not what makes a file visible.
- **Formatting/linting**: `nixfmt` (formatting) still runs in
  `agent-validate`'s FORMAT phase, and `statix` (lint) now runs as a flake
  check -- it is one of the fixtures in the `checks.<system>.agent-validate`
  aggregate described in "Checks" below, which replaces `agent-validate`'s
  legacy per-file lint/build runs for everything under this directory. Keep
  both clean. There's no project-specific override beyond what those tools
  apply by default.

## Checks

`flake.nix` exposes `checks.<system>`, which is what gives `agent-validate`
the `checks.<system>.agent-validate` aggregate its flake contract requires:
any path at or below this flake's root is validated by building that
aggregate instead of the legacy per-file lint/build checks.

The aggregate is the `agent-validate` **attribute**, pointing at the
`aggregate-check` **derivation**. The attribute name is fixed by the
contract; the derivation name is deliberately different (the same convention
as `nix/mono-flake`, `nix/scripts`, and `nix/agentic-ai-stack`) so it is never
confused with the `agent-validate` script package from the scripts flake. It
is an empty-marker `runCommand` (`touch $out`) whose real work is in
`buildInputs`, so `nix build .#checks.<system>.agent-validate` builds -- and
thereby validates -- everything that tier covers. The graph stays lazy and
acyclic: no fixture or module package ever references `checks` or an
aggregate.

There are **two tiers**, because everything this flake *packages* is
`aarch64-linux`-only, while `agent-validate` preflights
`checks.<currentSystem>.agent-validate` against whatever host it runs on:

- `checks.aarch64-linux` -- the full check set. The aggregate's
  `buildInputs` are every module package (i.e. every entry of
  `packages.aarch64-linux`) plus the `statix` fixture. Building a module
  package is what forces that module's complete terranix evaluation, Helm
  value `loadMergedValues` IFD included, so this tier is the one that
  actually validates the generated Terraform. It needs a real `aarch64-linux`
  builder.
- `checks.aarch64-darwin` -- a deliberately small, locally runnable subset for
  the `currentSystem` preflight on this repo's Darwin dev machines: the same
  `statix` fixture, built from `nixpkgs.legacyPackages.aarch64-darwin`, and an
  `aggregate-check` whose only `buildInput` is that single fixture. It must
  **never** reference a module package or anything else from the
  `aarch64-linux` package set: such a dependency would leave the Darwin
  aggregate unbuildable *and*, because the modules evaluate Helm values
  through IFD, unevaluatable locally as well.

Both tiers also expose the `statix` fixture under its own attribute, so it can
be debugged directly with `nix build .#checks.<system>.statix`. The fixture is
`statix check .` from this directory's own source (`cd ${./.}`), following
`nix/mono-flake`'s shape -- there is no `templates/`-style exclusion to make
here, because every `.nix` file in this directory is standalone valid Nix.
Adding a check means adding an attribute to the tier in `flake.nix`; there is
no discovery framework.

**Linux-side checks cannot currently be realized from a Mac.** The
`linux-builder` remote builder is provisioned in `/etc/nix/machines`, but it
is not wired into `/etc/nix/nix.conf` (there is no `builders` line), so
`nix build .#checks.aarch64-linux.agent-validate` cannot be built from this
repo's Darwin dev machines as configured. Run that tier on a Linux host (or
after wiring the builder in); on a Darwin host `agent-validate` only ever
exercises the Darwin tier.

## Gotchas

- **`personalMonorepo` is this repository's own tree, not a pinned ref.**
  `flake.nix`'s `inputs.personalMonorepo` is `path:../..` with `flake =
  false`, resolved against this flake's root, so it is the working tree of the
  checkout the build runs in — the same shape `nix/mono-flake` uses for
  `path:../scripts`. A `kubernetes/helm-charts/**/values.yaml`,
  `kubernetes/argocd/configuration-data/**` or `functions/**` edit therefore
  reaches the next evaluation with no commit, push, `nix flake update` or
  `--override-input`, which also means a build reflects whatever is checked
  out, uncommitted edits included. Files the flake itself owns
  (`lib/`, `modules/`) are still read from a git-filtered source copy, so
  those do need to be tracked/staged.
- **New files must be `git add`ed.** Flake evaluation only sees files known
  to git (tracked or staged); a brand-new `lib/*.nix` or
  `modules/<name>/infra.nix` that's only on disk won't be picked up by
  `builtins.readDir`-based discovery until it's added.
- **IFD needs an `aarch64-linux` builder.** `loadMergedValues` converts YAML
  to JSON via a `pkgs.runCommand` derivation evaluated through
  import-from-derivation, so *evaluating* these flakes — not just
  building — requires a working `aarch64-linux` Nix builder, regardless of
  the machine you're actually evaluating from.
- **`libFunctions` is a flat `//` merge of every `lib/*.nix` file**,
  including `vault-provider.nix` and `kubernetes-provider.nix` — so
  `libFunctions` ends up with junk top-level keys like `variable` and
  `provider` from those two files (their returned attrsets are Terraform
  resource fragments, not function collections), and a later `lib/` file
  reusing an existing key name (e.g. two files both exporting
  `mkFoo`) silently overwrites the earlier one with no warning. This is why
  `vault-provider.nix`/`kubernetes-provider.nix` are imported by path in
  every module instead of through `libFunctions`, and it's worth
  double-checking new `lib/` files don't shadow an existing export.
- **`vault` must apply before everything else.** It owns
  `resource.vault_auth_backend.kubernetes` (`standalone = true`); every
  other module reads that backend via
  `data.vault_auth_backend.kubernetes` (`standalone = false`), which will
  fail to resolve if `vault` hasn't been applied against that Vault
  instance yet.
- **Generated passwords live in Terraform state.** `random_password`
  resources created by `mkVaultSecret` for any `data.*` entry that isn't a
  literal, `{value}`, `{template}`, or `{tfVar}` have their plaintext result
  stored in Terraform state (and then written into the corresponding
  `vault_kv_secret_v2`) — treat the state file as sensitive accordingly. They
  are created once and never re-rolled on their own, so rotating one is an
  explicit `-replace` of that resource.
- **Provider version pinning is inconsistent, and pins are per-module.**
  `authentik` and `miura-auth` both use `goauthentik/authentik` but at
  different versions: `authentik` (`goauthentik/authentik`, pinned
  `2026.2.0` — proxy-grant support deliberately deferred) and `miura-auth`
  (`goauthentik/authentik`, pinned `2026.5.2` — needs the writable
  `grant_types` field, which authentik 2026.5.0+ servers require for M2M
  providers), along with `seaweedfs`
  (`registry.terraform.io/JonasKop/seaweedfs`, pinned `0.2.0`), declare
  `terraform.required_providers`; `vault`, `kubernetes`, and `random` do not
  appear anywhere in this directory, so their provider versions are whatever
  Terraform/terragrunt resolves unpinned. `seaweedfs` spells out the registry
  hostname because that provider is published only on
  `registry.terraform.io`, not on `registry.opentofu.org` (a bare
  `JonasKop/seaweedfs` source fails `tofu init` with "provider not found");
  naming the host explicitly makes `tofu init` print a warning about it on
  every run — a trade-off the repo accepted, see
  [IMPROVEMENTS.md](IMPROVEMENTS.md).
- **`vault` module needs a pre-existing `vault-sa-token` secret.**
  `vault-provider.nix`'s `standalone = true` path reads a Kubernetes secret
  named by `var.auth_secret_name` (default `vault-sa-token`) in
  `var.auth_secret_namespace` (default `vault`) to configure the Kubernetes
  auth backend — that secret must already exist in-cluster before `vault`
  is applied.
- **`seaweedfs` needs a running instance**, and Vault has to own its mount
  first. Ownership split, because both modules read the same `vault-config`
  entry and creating the same Vault resources twice fails with a `400`
  "path already in use":
  - the `vault` module owns **every** Vault resource for the `seaweedfs`
    entry — the KV-v2 mount, policy, Kubernetes auth role, and the
    `seaweedfs/config` secret holding the admin `access_key`/`secret_key`
    (declared as `tfVar`s on that entry in `vault-config`'s `values.yaml`, fed
    from KeePass by each cluster's `vault` terragrunt inputs). That entry must
    therefore be `enabled: true` in the environment before `seaweedfs` is
    applied.
  - `modules/seaweedfs` owns only the SeaweedFS side (buckets, IAM
    users/policies) plus the per-stack credential KV secrets, which its stacks
    build with `mkVaultSecret`'s `existingMount = true` so they reference the
    vault-owned mount by name instead of emitting a `vault_mount` of their own.

  The instance itself has to be reachable at `var.seaweedfs_endpoint` (default
  `http://localhost:8333`) while the apply runs, because the `seaweedfs`
  provider talks to it directly. The S3 API is ClusterIP-only (the istio
  gateway only routes the web UI), so that endpoint is served by a
  `kubectl port-forward svc/seaweedfs-s3 -n seaweedfs 8333:8333`. The
  `terragrunt/<cluster>/seaweedfs/terragrunt.hcl` configs manage that forward
  themselves through a `before_hook`/`after_hook` pair on `plan`/`apply`
  (inline `sh`, pid file `/tmp/terragrunt-seaweedfs-forward-<context>.pid`,
  torn down after the run), so no manual forward is needed. Starting your own
  forward works too: the hooks see port 8333 already open, reuse it, and
  leave it running — see
  [terragrunt/IMPLEMENTERS.md](../../terragrunt/IMPLEMENTERS.md) for the exact
  semantics and gotchas.

  The module also needs pre-existing admin `access_key`/`secret_key` supplied as
  its own terraform variables (its own terragrunt inputs — the vault-stored copy
  is not read back), plus a working `kubeconfig_*` for the Vault Kubernetes auth
  role bindings.
- **`authentik` needs a running Authentik instance** and a valid API token
  (`authentik_access_url`, `authentik_token`), since it manages live
  Authentik resources (providers/applications/outposts), not just
  Kubernetes/Vault objects.
- **The terragrunt `basename(dirname(get_terragrunt_dir())) = true` line is
  intentional, not a typo.** It's how an environment gets selected: the
  grandparent directory of a module's `terragrunt.hcl` (e.g.
  `qa-cluster/vault/terragrunt.hcl` → `qa-cluster`) names the Terraform
  variable that gets set to `true`, which must match a directory name under
  `kubernetes/argocd/configuration-data/`.
- **`mkVaultSecrets` filters `original`; `authentik`/`vault-pki` don't.**
  See "How it works" above — don't assume `original` is uniformly excluded
  across every generator; check the specific one you're touching.
- **`enabled: false` does not mean "not provisioned".** `mkVaultSecrets`
  also provisions an entry whose `groupName` names an entry that is enabled
  in the same environment (the rule `vault-config`'s chart templates use,
  `common.isItemEnabled`). The Google-Drive backup stack is why: cluster
  `master-stack.yaml` mirrors its `rclone-bridge` app switch into the chart's
  values, which turns on `rclone-bridge` itself plus the three consumers
  (`longhorn-backup`, `postgres-backup`, `seaweedfs-remote`) that are not apps
  at all. `enabled: true` on an entry and `enabled: true` on the entry its
  `groupName` names are the same outcome, so an entry whose own flag stays
  `false` still needs every value its secret data references.

  The flip side is that a group's entries share the values they declare: a `tfVar` declares
  one `variable` block per name, merged by `recursiveUpdate` from every entry that
  declares it, so two entries' declarations have to stay identical (name, description,
  sensitivity). The same applies to a generated `random_password`: `key_name` names the
  resource (`<key_name>-<environment>`), so entries that declare the same `key_name`
  collapse onto one resource and must agree on its options (`length`, `special`,
  `override_special`, `postgresPassword`) — the backup stack relies on exactly this to
  give the bridge's auth-key CSVs and each consumer's Secret the same six SigV4 values.
- **Vault resources for a `vault-config` entry have exactly one owning
  module.** `mkVaultSecret` emits a mount, policy, auth role and KV secret per
  entry, so two modules generating the same entry collide at apply time
  (`400 path already in use`). `seaweedfs` is the case that matters: the
  `vault` module owns that entry's whole Vault family, and the `seaweedfs`
  module's stacks pass `existingMount = true` to write their per-stack
  credentials into the mount the `vault` module created. Any new generator
  writing into a mount it does not own needs the same option — otherwise it
  re-emits `vault_mount."<mount>-<env>"` and the policy/auth-role resources
  and the two owners fight over them.
