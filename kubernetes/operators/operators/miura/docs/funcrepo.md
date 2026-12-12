# FunctionRepository

## Purpose

`FunctionRepository` points miura at a git repository whose directory
layout is the source of truth for a set of functions: every directory
matching the layout contract below generates one `Function`, managed
wholesale by its owning `FunctionRepository`. Repositories declare *what
exists*; miura reconciles their generated Functions with the same
pipeline user-authored Functions already go through (source resolution is
inherited, build via `ko`, Knative Serving, edge/JWT auth, eventing
delivery).

## GVK and scope

- Group: `miura.io`
- Version: `v1alpha1`
- Kind: `FunctionRepository`
- Short name: `funcrepo`
- Scope: Namespaced

## Relationship to Function and `Function.md`

A `FunctionRepository` owns (via owner references) the `Function`
objects it generates; deleting a funcrepo garbage-collects its
Functions. Generated Functions' `spec` is replaced wholesale by the
funcrepo's reconcile — like the `Trigger`/`PingSource` children of a
user-authored Function — while their `status` remains the Function
controller's own output. Generated Functions carry their own
`miura.io/funcrepo` labels, are never edited by users (edits are
reverted, see "Drift"), and are otherwise indistinguishable from
user-authored Functions to the Function reconcile pipeline.

## Spec fields

| Field | Type | Required | Default | Validation | Immutable |
| --- | --- | --- | --- | --- | --- |
| `paused` | bool | no | `false` | — | no |
| `source.url` | string | yes | — | git `https://` or `ssh://` URL; max length 512 | yes |
| `source.ref` | string | no | `main` | — | no |
| `source.root` | string | no | `.` | relative path, no `..` segments, no leading `/`; max length 256 | no |
| `source.pollInterval` | duration | no | op default | `0` disables polling; otherwise minimum `30s`; Go duration syntax; max length 32 | no |
| `source.secretRef.name` | string | no | — | — | no |
| `build.registry` | string | no | op default (operator-configured external registry) | — | no |
| `build.imageRepository` | string | no | `<funcrepo namespace>/<funcrepo name>` | — | no |
| `build.pushSecretRef.name` | string | no | op default (`--default-push-secret`) | — | no |
| `domain` | string | no | op default (`--default-domain`) | valid DNS name; max length 253 | no |

`domain` is the base domain for every hostname the funcrepo generates
(see "Hostnames" below). `source.root` is the scan boundary *and* the
defaults-cascade anchor for monorepo-style layouts (see "Repository
layout" below).

Everything else about each generated function — triggers, runtime, the
per-function build knobs — lives in the repository's own files, not on
the funcrepo CR:

- A `FunctionRepository` does **not** set `build.mainPackage`,
  `build.env`, or `build.baseImage`; those belong to the per-directory
  manifests and defaults files.
- Polling is the funcrepo's job. `source.ref` resolving to a tag or a
  full commit SHA disables polling permanently (matching Function's
  tag/SHA rule): a pinned funcrepo never re-syncs on its own.

## Repository layout

### The scan root

`source.root` (default `.`) is the directory in the target repository
where both scanning and defaults resolution start:

- Only `miura.yaml` files at-or-below the scan root are functions.
- The defaults cascade starts at the scan root; `miura-defaults.yaml`
  files anywhere above it (e.g. the true repository root) are ignored.
- A scan root is therefore a self-contained unit: a monorepo can host
  several funcrepos over different subtrees with independent layouts and
  defaults.

Changing `source.root` (or any spec field except `source.url`) is
allowed; the next sync prunes and regenerates accordingly.

### Function directories

Any directory at any depth at-or-below the scan root containing a file
literally named `miura.yaml` is a function. The scan:

- skips directories whose names start with `.` or `_` (fixtures,
  examples, docs, scratch areas),
- does **not** descend into a directory once it has matched — a
  function directory's contents are its Go module root, and a
  `miura.yaml` inside it is that function's own, not a nested function's.

`miura.yaml` is a document shaped like a subset of `Function.spec` (see
"Field ownership" below) plus one extra key: `name`. It carries no
`apiVersion`/`kind` wrapper — it is repository data, not a
kubectl-applyable object. `source.path` of the generated Function is the
directory containing the manifest, relative to the repository root.

### Defaults files

A directory may contain a file named `miura-defaults.yaml`, shaped like
`miura.yaml` minus `name`. Defaults cascade from the scan root downward:
for a function, every `miura-defaults.yaml` on the path from the scan
root to its own directory applies, chain-merged per-field, **deeper
files overriding shallower ones**, and `miura.yaml` values always
overriding defaults. A function without any ancestor defaults file uses
only its own manifest.

### Field ownership

What repository files may set, and who may set it:

| Field | `miura.yaml` | `miura-defaults.yaml` | Funcrepo CR |
| --- | --- | --- | --- |
| `name` | optional (else directory name) | forbidden | n/a |
| `triggers.http` | yes | yes | — |
| `triggers.http.hostname` | yes (literal) | template only (with `{name}`) | — |
| `triggers.http.auth.jwt.mintGroups` | yes | yes | — |
| `triggers.events` | yes | yes | — |
| `triggers.schedules` | yes | yes | — |
| `runtime.*` | yes | yes | — |
| `build.mainPackage` | yes | yes | — |
| `build.env` | yes | yes | — |
| `build.baseImage` | yes | yes | — |
| `build.registry`, `build.imageRepository`, `build.pushSecretRef` | forbidden | forbidden | yes |
| `source.*` | forbidden | forbidden | yes |

A repository file setting a forbidden field is a sync error. This split
is deliberate: build infrastructure (where images go, which push
credentials) and source (which repository, which ref) are operator-level
properties shared by every function in the layout; per-function variation
stays in the cascade.

The `mintGroups` row is the one auth key worth calling out. `auth` is
cascaded as one atomic block (see `internal/funcrepo/cascade.go`), so a
manifest overriding an inherited `jwt.mintGroups` must restate `mode` and
`audiences` alongside it. There is no partial merge, which is exactly the
replacement semantics the declaration needs: an explicit `mintGroups: []`
in a `miura.yaml` overrides an inherited list outright instead of merging
with it, and a manifest list replaces rather than extends one. Empty is the
fail-closed declaration the mint gate (the `miura-auth` Terraform module, not
the operator — see [function.md](function.md), "JWT authentication") reads as
"nobody may mint"; an inherited group surviving it would silently reopen
minting. Nothing in the layout logic reads `mintGroups` itself: it rides the
cascade into the generated `Function` verbatim.

### Naming

- A generated Function's effective name is the manifest's `name` field,
  else the directory's basename.
- An effective name must be a valid Kubernetes object name (DNS-1123:
  lowercase alphanumerics, `-`, `.`) and satisfy Function's existing
  root-level rule of at most 40 characters. A directory whose basename is
  not name-safe is a sync error; the fix is a `name` field in its
  `miura.yaml`.
- Two functions resolving to the same effective name anywhere in the
  layout is a sync error naming the collision.
- Renaming a directory (or its `name` field) deletes the old generated
  Function — with its build history — and creates a new one. There is no
  rename-stability machinery; keep names stable when moving directories.
- Cross-funcrepo collisions (another funcrepo, or a user-authored
  Function, already owns the desired name in the namespace) surface on
  the *apply* stage as a sync error: a funcrepo never adopts an object it
  does not own.

## Hostnames

The default hostname of a generated function is derived from its
directory path: every directory between the scan root and the function
directory contributes its basename as a DNS label, joined so that the
leaf-most parent is adjacent to the function name:

    user/alice/hello  ->  hello.alice.user.<base>

where `<base>` is `domain` on the funcrepo spec, falling back to the
operator-wide `--default-domain`. A function directly at the scan root
contributes no labels: its host is the bare `<name>.<base>`, identical to
a user-authored Function's default. Whatever hostname a function ends up
with — path-derived or overridden — is its effective external host, and it
is actually routed: whenever it differs from the route host Knative derives
from the Function's name and the operator's `--default-domain`, miura
generates a Knative DomainMapping for it (see
[function.md](function.md), "Routing ownership"), which is what makes a
funcrepo-hosted function reachable under the funcrepo's own base domain.

Rules, in precedence order:

1. `miura.yaml`'s `triggers.http.hostname` — a literal, full hostname;
   wins outright.
2. A `miura-defaults.yaml` hostname in the cascade chain. A
   defaults-file hostname is a **template** and must contain `{name}`
   (exactly once — a value without it is a validation error, because one
   literal host for a whole subtree could only be a collision). Values
   are **full hostnames** including the base domain, e.g.
   `"{name}.legacy.apps.example.com"`. A defaults-set hostname replaces
   the path-derived labels wholesale for everything below it.
3. The path-derived labels described above.
4. The bare `<name>.<base>` default (a function with no directory
   contribution and nothing resolved higher) — or, when neither `domain`
   nor `--default-domain` resolves at all, the operator default: such a
   function has no `triggers.http.hostname` at all and its Knative
   Service simply stays cluster-local.

Additional rules:

- An intermediate directory whose basename is not a valid DNS label
  (uppercase, spaces, `_`) is a sync error — rename the directory, or set
  `hostname` explicitly in its functions' manifests. A function directly
  at the scan root never trips this rule.
- Derivation is suppressed entirely once the chain or the manifest
  resolves a hostname.
- Hostname collisions (two functions resolving to the same final host)
  are sync errors. Because generation can already produce colliding
  names, this finally gives miura the cross-Function hostname-conflict
  detection the `Function` spec deferred.
- `triggers.http.pathPrefix` is accepted in repository files exactly as
  it is on a user-authored Function, with the same non-enforcement
  (routing is net-istio's).

## Generated Function mapping

For each function, the funcrepo computes a `Function` object:

| Generated field | Value |
| --- | --- |
| `metadata.name` | effective name (above) |
| `spec.source.url` | the funcrepo's `source.url` |
| `spec.source.path` | the function directory, repository-root-relative |
| `spec.source.ref` | the funcrepo's **resolved 40-character commit SHA** |
| `spec.source.pollInterval` | unset — children never poll; the funcrepo is the sole mover of the pin |
| `spec.build.mainPackage` | from the cascade (default `.`) |
| `spec.build.env`, `spec.build.baseImage` | from the cascade, over the funcrepo build spec where applicable |
| `spec.build.registry`, `imageRepository`, `pushSecretRef` | from the funcrepo spec |
| `spec.runtime.*`, `spec.triggers.*` | from the cascade |
| `metadata.labels` | `miura.io/managed=true`, `miura.io/funcrepo`, `miura.io/funcrepo-namespace` |
| owner reference | the `FunctionRepository` |

Because `spec.source.ref` is always a resolved SHA, generated Functions
take the immutable-pref branch of the Function reconciler: no per-child
polling, no per-child ref churn. A new commit on the funcrepo's ref is
propagated to every child's `spec.source.ref` in one sync, and each
child's own pipeline (build → serve) takes it from there.

The spec is **replaced wholesale** on every sync: whatever the last
applied spec said is recomputed from today's resolved layout. Child
`status` is not touched by the funcrepo.

## Sync mechanics

1. **Ref resolution** happens in-process — the same `git ls-remote`
   machinery a Function's `source` resolution uses (`lsRemote`). A failed
   lookup is reported via the `SourceResolved` condition with the usual
   retry/backoff semantics; nothing is synced or pruned while the ref
   does not resolve.
2. **Listing** requires a checkout, unlike ref resolution. A clone `Job`
   runs only when the resolved commit differs from `status`'s last-synced
   commit: the operator-wide `--git-image` clones `source.url` at the
   resolved SHA into an `emptyDir`, and a second container walks the scan
   root, collects every `miura-defaults.yaml` and `miura.yaml`
   (path-keyed), and records the bundle in a ConfigMap named after the
   Job — the same ConfigMap-handoff, ServiceAccount/Role,
   `ttlSecondsAfterFinished`, and sweep-of-stale-handoff-ConfigMaps
   patterns the build Job already establishes.
3. **Validation** is atomic: the entire resolved layout (manifests parse,
   cascade joins resolve, the field-ownership table holds, names and
   hostnames are valid and collision-free) is validated before anything
   is written to the cluster. A validation failure leaves **all existing
   children untouched**, sets `Synced=False` with a message naming every
   problem, and retries on backoff. A broken manifest never produces a
   partial sync, and a function whose manifest fails validation is not
   pruned — only a genuinely absent directory is.
4. **Apply** replaces each generated child's spec wholesale and prunes
   (label sweep, no finalizer) generated Functions whose directory no
   longer exists in the layout. The sweep's selector is the
   `miura.io/funcrepo` + `miura.io/funcrepo-namespace` label pair — the
   same label sweep, no-finalizer contract as every other miura-owned
   child.
5. **Drift** — a user editing a generated Function's spec — is detected
   by watching the funcrepo's generated Functions (a label-selected watch
   on a served kind; no lazily-installed-CRD deadlock). Each drift event
   re-reconciles the funcrepo, which re-applies the manifest spec. The
   revert is recorded in status (see below). Generated functions are
   strictly repo-managed; edits are transient by design.

Caveats:

- The manifest bundle rides one ConfigMap (1 MiB limit, the API server's
  data ceiling). A repository whose layout exceeds it fails the listing
  Job loudly rather than silently truncating; the fix is splitting the
  repository. This is a validation-visible error, not silent state.
- A repository reorganization that moves or renames function directories
  reproduces that churn in the namespace (old Functions deleted, new
  ones built). That is the intended meaning of "layout is the source of
  truth".

## Paused

`spec.paused` freezes everything: no ref polling, no listing/syncs, no
sweeps, no drift reverts. Existing generated Functions continue serving
unchanged (their own `paused` stays whatever it last was), children of
directories that vanish during a pause are **not** pruned, and user
edits to children are **not** reverted until unpaused. Unpausing
resumes the normal loop, and the first post-resume sync prunes and
reverts whatever accumulated.

## Status and conditions

| Field | Type | Notes |
| --- | --- | --- |
| `status.observedGeneration` | integer | standard observed-generation field |
| `status.conditions` | []metav1.Condition | see below |
| `status.resolvedCommit` | string | commit SHA last resolved from `source.ref` |
| `status.lastPolledTime` | metav1.Time | last successful ref poll |
| `status.syncedCommit` | string | commit the last successful listing/apply pass rendered |
| `status.functions` | []object | one summary entry per generated Function (below) |

Condition types (`metav1.Condition`):

- `SourceResolved` — mirrors the Function reconciler's source resolution
  (`Resolved`, `RefNotFound`, `AuthFailed`). While `False`, nothing is
  synced or pruned.
- `Synced` — the per-sync outcome. `True` after a successful
  validate-and-apply pass; `False` with a message naming: every
  layout/validation problem (validation is atomic — existing children
  stay untouched), a failed or missing listing Job result (`Listing`,
  derived from the same `ResultNotRecorded`-style wait logic as the
  build handoff), or a cross-object name collision on the apply stage
  (`NameConflict`). Drift detected on a watch event is not a failure:
  the re-apply that follows it resolves the condition back to `True`.
- `Ready` — the overall condition: `SourceResolved` ∧ `Synced` ∧ every
  generated child's `Ready` is `True`.

`status.functions[]` is a **summary**, not a child-status mirror (the
same principle that keeps Function from mirroring its children's state):
each entry carries `name`, `commit`, and `lastReconciled` time. Per-child
health is read off the children themselves — `kubectl get fn -l
miura.io/funcrepo=<name>` in the funcrepo's namespace.

Status does not echo repository contents (manifests, defaults, resolved
specs); the namespace's Function objects are that record.

## Lifecycle and finalizers

No finalizer is used. Generated Functions are owner-referenced to their
funcrepo and garbage-collected by Kubernetes when it is deleted; built
images already in the registry remain. The clone Job's result ConfigMap
rides the same owner reference. `source.url` is immutable (the same CEL
rule as Function's) — repointing at a different repository means deleting
the funcrepo (and its children, via GC) and creating a new one.

## Out of scope this round

- **Private repositories.** `source.secretRef` is documented but not
  implemented for user-authored Functions either; generated Functions
  inherit the same public-repository-only behavior. The clone Job has no
  credential wiring yet.
- **Webhook-triggered syncs.** Polling only, like Function's source
  resolution.
- **Rename stability.** Directory renames/moves delete and recreate the
  affected Functions.
- **Per-function `paused`** on a manifest (a whole-repo pause via
  `spec.paused` is the granularity).
- **Path filters / include-exclude globs.** The layout conventions above
  (hidden/underscored dirs, the scan root) are the entire story.
