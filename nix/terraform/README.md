# nix/terraform

Nix modules that generate Terraform (as JSON, via [terranix](https://terranix.org/))
for Authentik, miura Function auth, SeaweedFS, Vault, and Vault PKI. The
generated modules are run by [terragrunt/](../../terragrunt) (not covered here
— see [terragrunt/README.md](../../terragrunt/README.md)).

## Overview

Each directory under `modules/` with an `infra.nix` becomes one buildable
Terraform package: `modules/vault`, `modules/vault-pki`, `modules/authentik`,
`modules/miura-auth`, `modules/seaweedfs`. `lib/` holds the shared Nix helpers
each module is built from — value loading, per-service Vault secret/mount
generation, Vault PKI cert-manager stacks, SeaweedFS buckets/IAM, Authentik
proxy applications, and the two Terraform providers (`vault`, `kubernetes`).
`miura-auth` is the one module that does not read Helm chart values: its entries
come from this repository's funcrepo layout (`functions/`) plus a small
hand-listed file — see ["The `miura-auth` entries"](#the-miura-auth-entries).

## The "helm-linked terraform" concept

These modules don't take their own standalone configuration — they read the
same Helm chart `values.yaml` files (and per-cluster overrides) that
configure the rest of the cluster via ArgoCD, so a service's Vault secret,
SeaweedFS bucket, or Authentik proxy application is driven by the exact same
source of truth as its Kubernetes deployment.

Concretely:

- A flake input, `personalMonorepo`, is a non-flake source tree: this
  repository itself, declared as `path:../..` against this flake's root in
  `flake.nix`'s `inputs.personalMonorepo`.
- `lib/helm-value-loader.nix`'s `loadMergedValues "<chart>"` reads that
  chart's `values.yaml` from `kubernetes/helm-charts/k8s-resources/<chart>/`
  in that input as the base values (converted from YAML to JSON via `yq`,
  evaluated with import-from-derivation), then, for every directory under
  `kubernetes/argocd/configuration-data/<env>/`, recursively merges that
  env's `master-stack.yaml` over the base values (the env's values win on
  conflict). Application charts (`kubernetes/helm-charts/applications/`) are
  not helm-linked: only `k8s-resources/` charts are.
- The result is an attrset `{ <env1> = merged1; <env2> = merged2; ...;
  original = base; }` — one merged value set per configured environment, plus
  `original`: the unmerged base `values.yaml`, returned alongside the
  per-environment merged attrsets.

Because `personalMonorepo` is this repository's own tree, a `values.yaml` or
`master-stack.yaml` edit takes effect on the next build with no push and no
lock refresh — uncommitted edits included, so the generated Terraform
follows whatever is checked out rather than a reviewed pin (see
[IMPLEMENTERS.md](IMPLEMENTERS.md)). Nothing here compares the generated
resource set against anything: read a `plan` before applying one.

## How an environment is selected

Every resource these modules can create is gated with:

```nix
count = "\${var.<env> ? 1 : 0}";
```

and each generator that creates such a resource also declares a `bool`
Terraform variable named after that environment, defaulting to `false`. To
actually create resources for an environment, pass `-var <env>=true` (or
equivalently, set that Terraform input to `true`).

In practice you don't do this by hand: terragrunt sets
`basename(dirname(get_terragrunt_dir())) = true` as an input, so **the name
of the terragrunt cluster directory must exactly match the name of the
corresponding `kubernetes/argocd/configuration-data/<env>/` directory**
(e.g. a terragrunt directory named `qa-cluster/` enables the `qa-cluster`
environment).

## Modules

| Module | Purpose | Helm values consumed | Key variables | Provider notes |
| --- | --- | --- | --- | --- |
| `vault` | Creates the Vault Kubernetes auth backend + config, then one Vault KV-v2 mount/policy/auth-role/secret per enabled `vault-config` entry, per environment. This is the sole owner of every Vault resource for those entries, the `seaweedfs` entry included: its mount, policy, auth role, and the KV secret at `seaweedfs/config` holding the SeaweedFS admin `access_key`/`secret_key` (the `seaweedfs` module's stacks then write their per-stack credentials into that mount instead of creating it). | `vault-config` (every entry that is enabled by its own `enabled: true` **or** by the `enabled: true` of the entry its `groupName` names) | Per-entry `tfVar`s declared in `data.*` (e.g. `access_key`, `secret_key`, `email`), plus `vault_url`, `vault_token`, `kubeconfig_*` (from the providers) | `standalone = true` — creates the `vault_auth_backend.kubernetes` resource itself. **Must be applied before every other module.** |
| `vault-pki` | Per environment, per hostname in `istio-ingress-config` (every hostname, including bare IPs — no filtering), creates a root CA, an intermediate CA, and a `cert-manager` Vault role/policy/Kubernetes auth role. | `istio-ingress-config` (`hostnames` list per env) | None beyond the environment bools | `standalone = false` — reads the Kubernetes auth backend via `data.vault_auth_backend.kubernetes`, so it needs `vault` applied first. |
| `authentik` | Per environment, per non-IP hostname, per `istio-ingress-config` entry with `auth.proxy.enabled: true`, creates an Authentik proxy provider, application, and outpost. | `istio-ingress-config` (every entry with `auth.proxy.enabled: true`) | `authentik_access_url`, `authentik_token`, `authentik_insecure`, `authentik_subdomain`, `secure` | `standalone = false`. Requires a running Authentik instance + API token. |
| `miura-auth` | Per environment, per audience entry (layout-derived from `functions/**/miura.yaml`, plus the hand-listed `data.yaml` fixtures), creates the Authentik OAuth2 provider whose `client_id` **is** the audience, its scope mappings, its groups, a pre-created `service_account` user, the application, a mint-gate expression policy + policy binding on that application (which groups may mint for the audience), and a Vault KV-v2 secret at `miura-auth/<key>` with keys `client_id`, `client_secret`, `default_scopes` (the baseline `"openid profile"` a default mint requests, deliberately *excluding* that entry's `requiredScopes` — the negative JWT-test mints depend on a no-scope mint lacking the scope it is denied for). | **None** — not chart values. Reads the repository's `functions/` funcrepo layout through the `personalMonorepo` input (the same input helm-linked modules read, i.e. this checkout's working tree), plus `modules/miura-auth/data.yaml` for audiences with no layout manifest | `authentik_access_url`, `authentik_token`, `authentik_insecure`, `authentik_subdomain`, `secure`, `mint_gate_fail_closed` (default `false`: an audience with no effective mint groups gets no binding and mints exactly as before; `true` gives it a deny-all binding) | `standalone = false`. Requires a running Authentik instance + API token; `vault` applied first. Pins `goauthentik/authentik` at **2026.5.2** (first series with the writable `grant_types` argument, matching the 2026.5.0 server schema) and sets `grant_types = ["client_credentials"]` on every provider — authentik 2026.5 defaults API-created providers to an *empty* grant allowlist, which denies every grant. also sets `signing_key` to the authentik Self-signed Certificate — with signing_key unset, authentik 2026.5 signs mints with HS256 keyed on the client secret, which the served JWKS cannot verify (upstream issue 9250; diagnosed 2026-12-08). |
| `seaweedfs` | Per environment: a bucket + IAM user + Vault secret for every `vault-config` entry that has `seaweedfsSecret.enabled: true` **and** is enabled in that environment (its own `enabled: true` **or** the `enabled: true` of the entry its `groupName` names — the same rule the `vault` module applies; currently `tandoor`). Emits no Vault resources of its own beyond those per-stack credential KV secrets: the `seaweedfs` mount, its policy and auth role, and the admin-credential secret all belong to the `vault` module's mirrored `seaweedfs` entry, and this module's stacks are generated with `existingMount = true` so they write into that mount rather than creating it. | `vault-config` (any entry's `seaweedfsSecret.enabled`, gated on that entry being enabled in the environment) | `access_key`, `secret_key` (admin creds, from the same KeePass item the `vault` module's inputs use), `seaweedfs_endpoint` (default `http://localhost:8333`), `kubeconfig_*` | `standalone = false`. Requires `vault` applied first, with `vault-config`'s `seaweedfs` entry `enabled: true` in that environment (that entry creates the mount these stacks write into), and a running SeaweedFS instance reachable at `seaweedfs_endpoint`. |

The Google-Drive backup stack (`kubernetes/helm-charts/applications/rclone-bridge` and the Longhorn/CNPG/SeaweedFS
consumers it serves) has no module of its own: its four `vault-config` entries — `rclone-bridge` (mount
`rclone-bridge`, path `rclone-bridge/config`: `rclone.conf` plus the per-plane SigV4 auth-key CSVs), `longhorn-backup`
(`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`/`AWS_ENDPOINTS`), `postgres-backup` (`ACCESS_KEY_ID`/`ACCESS_SECRET_KEY`/
`AWS_ENDPOINTS`, the names CNPG's barman object store reads) and `seaweedfs-remote` (`AWS_*`) — are ordinary entries
provisioned by `vault`, and the three consumers are switched on by `groupName: rclone-bridge`. Only the remote's OAuth
material comes from KeePass, as Terraform variables: `drive_client_id`, `drive_client_secret`, `drive_token` (rendered
into `rclone.conf`). The six SigV4 credentials - a generated access key id and a generated secret access key for each of
longhorn/cnpg/seaweedfs - are `random_password`s instead, shared between entries by `key_name` (the bridge entry and the
consumer that signs with it declare the same one, so the duplicate definitions merge and one value reaches both the
bridge's auth-key CSVs and the consumer's Secret). The CSVs themselves are `template` data keys, since each is several
generated values joined by rclone's `,`/`:` separators.

### The `miura-auth` entries

`miura-auth` is the one module here that does not read Helm chart values, but
its entries follow the same input discipline as the helm-linked ones. Two
sources feed it, both plain YAML read at evaluation time (YAML→JSON via
`yq-go`, then `builtins.fromJSON` — `builtins` has no `fromYAML`):

1. **The funcrepo layout, `functions/**/miura.yaml`**, read through
   `modules/miura-auth/generator.nix`. Every Function manifest declaring
   `triggers.http.auth.jwt` contributes one entry **per declared audience**, so
   declaring an audience in the manifest is what provisions its Authentik
   application and Vault secret — there is no second place to register it. The
   generator mirrors the operator's own layout rules (scan skips `.`/`_`
   subtrees and stops at a function directory; the root-first
   `miura-defaults.yaml` cascade applies; `triggers.http.auth` is replaced
   *atomically* by a deeper layer, never merged). An entry's key is the
   **audience string**, not the directory name: `functions/jwt-hello` declares
   the audience `jwt-hello-fixture`. Each entry carries the manifest's
   `requiredGroups`, `requiredScopes` and `mintGroups`.
2. **`modules/miura-auth/data.yaml`**, hand-maintained and now only the home of
   audiences that have no layout manifest at all — today the test matrix's
   `http-jwt-fixture` and `http-jwt-wrong` fixtures. A `data.yaml` change takes
   effect on the next `terragrunt` invocation with no push required (the file is
   inside this flake's own source, so it just has to be tracked/staged like any
   other source). Entries are gated at evaluation time on `enabled: true`: a
   disabled entry emits nothing, and deleting an entry destroys its Authentik
   and Vault resources on the next apply.

Because the layout half travels through the `personalMonorepo` input, it
follows the same rule as `values.yaml` changes: an edit under `functions/` is
read from this checkout's working tree on the next evaluation, with no push
and no lock refresh. An audience key declared in **both** sources is an
evaluation error rather than a silent winner, and so is an empty derived set
(or a missing `functions/` root): these entries own live Authentik providers,
users and Vault secrets, so an empty set would destroy them on the next apply.

One string is the contract for an entry (`key` = the audience): the Authentik
`client_id` (so `aud` in the minted token is the key, and a Function declaring
`audiences: [<key>]` is validated for real), the application name/slug (the
token URL segment is `/application/o/<key>/token/`), the provider name, and the
Vault KV-v2 path under mount `miura-auth` (`miura-auth/<key>`, keys
`client_id`, `client_secret`, and optional space-separated `default_scopes`).
`default_scopes` is the baseline `"openid profile"` that a default mint (a mint
with no explicit scope request) asks for, deliberately **without** the entry's
`requiredScopes`: it is what makes a default mint the "valid token, missing the
required scope" case that the negative JWT tests (`bruno-matrix`'s
`authTokenNoScope`) rely on. A mint that asks for a scope explicitly still gets
it — see the provider's scope mappings below.

Per entry the module also attaches Authentik's default `openid`/`profile` scope
mappings (`profile` is what puts the service account's groups in the token),
one scope mapping per `requiredScopes` entry, one group per `requiredGroups`
entry, and a
`service_account` user pre-created under the name Authentik auto-generates for
an M2M provider (`ak-<key>-client_credentials`) — whether issuance reuses that
account is verified on the first real token mint, not by this module.

#### The mint gate

Each entry also gets a **mint gate**: an `authentik_policy_expression` plus an
`authentik_policy_binding` on that entry's own application. Authentik
evaluates application policy bindings on the `client_credentials` token request
itself, against the provider's pinned service account, so a rejected caller is
answered `invalid_grant` at issuance instead of receiving a token the edge
later refuses.

Which groups may mint is the entry's **effective mint set**: `mintGroups` if
the source declares it (even as an empty list), otherwise `requiredGroups`,
otherwise nothing. Non-empty means one binding whose expression checks
any-of those group names against the request user's groups; those group names
also join the per-environment `authentik_group` union, so a mint group is
guaranteed to exist as a managed group. Empty is where the module-wide
`mint_gate_fail_closed` variable (default `false`) decides:

- **fail-open (default)** — no binding is emitted at all. Authentik treats an
  application with no policy bindings as open, so minting is unchanged from
  before the gate existed. This is not cosmetic: `http-jwt-wrong` declares no
  groups, and `bruno-matrix`'s `authTokenWrongAudience` fixture mints from its
  provider to get the `401` it asserts.
- **fail-closed** — a deny-all binding is emitted, so nobody may mint for that
  audience. Turning it on is a per-application decision made with
  `-var mint_gate_fail_closed=true`, never a default.

Mint groups are *not* added to the service account's own membership: that stays
`requiredGroups`, because it is what the token's `groups` claim carries, and
widening it would widen every token this audience mints. So a source that
declares `mintGroups` not including `requiredGroups` puts the pinned service
account outside the gate it is also subject to, and its mints are denied until
that membership is managed elsewhere — the `requiredGroups` fallback is exactly
what keeps the entries that declare no `mintGroups` minting.

Every provider also sets `grant_types = ["client_credentials"]` explicitly.
Since authentik 2026.5.0 the server keeps a per-provider grant-type allowlist
that defaults to an *empty* list for API-created providers, which denies every
grant (HTTP 400 `invalid_grant`, `{"event":"Invalid grant_type for provider"}`
in the server log) — upstream goauthentik/authentik issue 28230. Providers that
predate 2026.5 were migrated to all-grants-selected, so only these API-created
M2M providers need it stated, and `client_credentials` is the only grant these
audiences use. The writable `grant_types` argument is why this module pins the
provider at 2026.5.2.

### Apply order

`vault` **must** be applied first — it creates the Kubernetes auth backend
(`vault_auth_backend.kubernetes`) that `vault-pki`, `authentik`, `miura-auth`
and `seaweedfs` all read via `data.vault_auth_backend.kubernetes` (their
`standalone = false`). The other four modules are order-independent
relative to each other.

## Worked examples

### A `vault-config` entry (`kubernetes/helm-charts/k8s-resources/vault-config/values.yaml`)

```yaml
rxresu:
  enabled: false
  secretDestinationNamespace: misc
  postgresSecret: true
  seaweedfsSecret:
    enabled: true
  data:
    postgresUsername: rxresu
    postgresPassword:
      postgresPassword: true
    authSecret: {}
  namespace: misc
  mount: misc
```

- `enabled` gates whether the `vault` module creates this entry's secret at
  all for a given environment (`enabled` here is base-`false`; a cluster's
  `master-stack.yaml` flips it to `true` to opt that service in for that
  environment).
- `mount` defaults to the entry key (`rxresu` here) if omitted. The
  generator reads the plural `namespaces` and `serviceAccounts` keys
  (each a string or a list of strings); `namespaces` falls back to
  `[mount or key]` and `serviceAccounts` falls back to `[key]` if not set.
  The singular `namespace` key shown above is **not** read by terraform
  generation — it's informational here / used by the Helm chart.
- `postgresSecret: true` additionally binds the Kubernetes auth role to the
  `postgres-cluster` service account in the `postgres` namespace.
- `seaweedfsSecret.enabled: true` is what makes the `seaweedfs` module create
  a bucket + IAM user + Vault secret for this entry (mount `seaweedfs`, path
  `rxresu-creds`).
- Each `data.*` value can be:
  - a literal string (`postgresUsername: rxresu`) — used as-is;
  - `{ value: ... }` — used as-is;
  - `{ tfVar: { name, type, description, default, sensitive } }` — resolved
    to `${var.<name>}`, and that variable is declared;
  - `{ template: "…" }` — every literal `{{<dataKey>}}` in the string is
    replaced by that data key's resolved value (literal, `tfVar` or
    generated), for a value that is several values in one string. rclone's
    `--auth-key` CSV (`<access_id>:<secret>,…`) is the current user;
  - `{}` or omitted — a `random_password` is generated
    (`key_name` renames the generated resource; `postgresPassword: true`
    generates a special-character-free password, for safe use in
    Postgres/bash contexts). Giving two entries' data keys the same
    `key_name` is how one generated value is shared between them: both
    merge into one `random_password` per environment, so the resource name
    carries that key plus the environment.

The one `data` value that is required rather than optional is `authentik`'s
`AUTHENTIK_WEB__BASE_URL`:

- It is written as a `tfVar` (`tfVar.name: authentik_base_url`, `type:
  string`, no `default`), so the module declares it as a required Terraform
  variable and terraform fails at plan time for any environment that enables
  `authentik` without supplying a value.
- It is required because authentik 2026.11 made the Base URL mandatory: an
  automated install that leaves it unset fails to boot (the server pod crash
  loops on `ImproperlyConfigured`).
- The value is per cluster, so it lives in that cluster's own `vault`
  terragrunt input — `authentik_base_url` in
  `terragrunt/<cluster>/vault/terragrunt.hcl`. Environments that do not
  enable `authentik` never see the variable, so they need no input.

One more key is read by Terraform only (the chart ignores it):

- `groupName` — the entry counts as enabled when the entry named here is
  enabled in the same environment, mirroring `k8s-resources-common`'s
  `common.isItemEnabled` (and `mkVaultSecrets` now applies the same rule, so
  the Vault side and the VSO side agree on which entries exist). The group's
  own `enabled` flag is what `master-stack` mirrors into the `vault-config`
  chart (`common.generateEnabledValues`), so one cluster-level app switch can
  turn on a family of entries that are not apps themselves. `rclone-bridge`,
  `longhorn-backup`, `postgres-backup` and `seaweedfs-remote` are the current
  users: only the bridge entry is an app, the three consumers just name it.
  An entry can therefore be provisioned with its own `enabled` still `false`
  — it still needs every value its `data.*` references.

### An `istio-ingress-config` entry (`kubernetes/helm-charts/k8s-resources/istio-ingress-config/values.yaml`)

```yaml
prowlarr:
  enabled: false
  prefixes:
    - /prowlarr
  destinationSvc: prowlarr.videos.svc.cluster.local
  auth:
    proxy:
      enabled: true
```

- `hostnames` (top-level, one per environment after merge) is what drives
  `vault-pki` — one root/intermediate CA pair per hostname.
- Per-entry `subdomain` + `destinationSvc` build the external/internal URLs
  an Authentik proxy provider forwards.
- `auth.proxy.enabled: true` is what makes the `authentik` module create a
  proxy provider/application/outpost for this entry.
- Entries whose hostname is a bare IP (e.g. the `external-user-1-cluster`
  example in `configuration-data/`) are skipped by `authentik`, since
  Authentik proxy auth needs a real hostname.

## Adding a seaweedfs-backed service

1. In the service's `vault-config` entry, add `seaweedfsSecret.enabled: true`
   (either directly in `values.yaml`, or via the relevant cluster's
   `master-stack.yaml`).
2. Make sure the entry is **enabled in that environment** — either its own
   `enabled: true` (what an app's `master-stack.yaml` switch mirrors into
   `vault-config`) or a `groupName` naming an entry that is enabled there.
   The `seaweedfs` module emits the bucket/IAM stack only for enabled
   entries, mirroring the rule the `vault` module uses for the same entries,
   so a `seaweedfsSecret` on an entry that is switched off in that cluster is
   inert — and a bucket that already exists for an entry that gets switched
   off is planned for deletion on the next apply.
3. Make sure the `vault-config`'s own `seaweedfs` entry is `enabled: true`
   for that environment too. The `vault` module owns that entry's Vault
   resources — the `seaweedfs` mount, its policy and auth role, and the KV
   secret holding the SeaweedFS admin credentials — and the `seaweedfs`
   module's per-stack credential secrets are written into that mount
   (`existingMount = true`) rather than created with it.
4. Nothing else: helm-linked values are read from this checkout's own working
   tree (the `personalMonorepo` input is `path:../..`), so the next build
   sees the edit — see [IMPLEMENTERS.md](IMPLEMENTERS.md).

No module code changes are needed — the `seaweedfs` module derives its
service list entirely from `vault-config` at eval time.

## Adding a new module

1. Create `modules/<name>/infra.nix`. `flake.nix` auto-discovers any
   directory under `modules/` containing an `infra.nix` and turns it into a
   package — no registration needed.
2. Its function signature is `{ libFunctions, lib, inputs, pkgs, ... }:`.
   `libFunctions` is every function from every file under `lib/` merged
   together with `//` (see [IMPLEMENTERS.md](IMPLEMENTERS.md) for the
   caveats this implies).
3. Import the `vault`/`kubernetes` providers **by path**
   (`import ../../lib/vault-provider.nix { inherit lib; standalone = ...; }`),
   not via `libFunctions` — see [IMPLEMENTERS.md](IMPLEMENTERS.md).
4. Combine the provider(s) and your generated resources with `lib.mkMerge
   [ ... ]`.
5. Gate every resource you create with `count = "\${var.<env> ? 1 : 0}"` and
   declare that environment's `bool` variable (default `false`).
6. Build it with:

   ```sh
   nix build nix/terraform#packages.aarch64-linux.<name>
   ```

   `aarch64-linux` is only a build-system convention here — the output is
   plain Terraform JSON with no architecture dependency — but evaluation
   does need an `aarch64-linux` Nix builder, since loading Helm values goes
   through import-from-derivation.
7. For terragrunt to run it, the terragrunt directory name must equal the
   module name (`modules/<name>` ↔ `terragrunt/<cluster>/<name>/`).
