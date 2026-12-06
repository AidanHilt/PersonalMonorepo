# miura — Implementers

Miura is the Go operator that unfolds a `Function` (and, in future, a
`FunctionRepository`) into everything needed to run a Knative function
with Istio networking and JWT authentication. "miura" is the name of
this fold: spec in, generated cluster objects (build `Job`, Knative
`Service`, `VirtualService`, `RequestAuthentication` /
`AuthorizationPolicy`, `Trigger`, `PingSource`) out.

See [../../IMPLEMENTERS.md](../../IMPLEMENTERS.md) for how this operator
is built (Nix discovery, CRD/RBAC generation, chart assembly) — this
file covers miura's own API design and conventions, not the shared
build tooling.

## API

- Group: `miura.io` (placeholder — not yet registered/reserved
  anywhere outside this repo)
- Version: `v1alpha1`
- Scope: Namespaced
- Kinds: `Function` (`fn`), `FunctionRepository` (`funcrepo`)

Full field-level specs: [docs/function.md](docs/function.md) and
[docs/funcrepo.md](docs/funcrepo.md). **These spec sheets are
authoritative** — the Go types under `api/v1alpha1/` must be written to
match them, not the other way around.

## Cross-CRD conventions

- Spec and status field names use `camelCase`; enum values use
  `PascalCase`.
- `status.conditions` is `[]metav1.Condition`, following the standard
  Kubernetes condition shape (`type`, `status`, `reason`, `message`,
  `lastTransitionTime`, `observedGeneration`).
- `status.observedGeneration` is set on every reconcile to track
  whether status reflects the latest spec generation.
- Object reference fields follow an `xRef` naming pattern (e.g.
  `secretRef.name`, `gateway.name`), consistent with core Kubernetes API
  conventions.

## Decision log

**Authentik ownership.** Authentik (the IdP) configuration — OAuth2/OIDC
providers, clients, scope/group mappings — is owned by Terraform, not
miura. Miura only *enforces* JWT validation, via a generated
`RequestAuthentication` + `AuthorizationPolicy` scoped to the function's
gateway/host/path, validated against the operator-wide default issuer
(or a per-function override). Miura does not create or manage any
Authentik API object. The Authentik-side objects a function's
`triggers.http.auth.mode: Jwt` configuration requires are documented
from the user's perspective in [README.md](README.md), not implemented
here.

**JWT-only in v1alpha1.** `triggers.http.auth.mode` supports only `None`
and `Jwt`. A browser-based frontend that needs full authorization-code
flow can use PKCE directly against Authentik, or sit behind its own
backend-for-frontend (BFF) that holds the session and attaches a JWT to
calls into miura-fronted functions — so JWT-only is sufficient for
v1alpha1 without also implementing a `forwardAuth` mode. `forwardAuth`
(validating via a cookie/session through a mesh `ExtensionProvider`) is
deferred; see docs/function.md's open questions.

**Istio VirtualService over Gateway API.** Routing is expressed with
Istio's native `VirtualService` rather than the Kubernetes Gateway API,
matching how the rest of this environment's Istio installation is
configured elsewhere in the repo.

**`ko` as the builder.** Functions are built with `ko` rather than
buildpacks or a hand-rolled `go build` + image-assembly step: `ko` is
daemonless (no Docker-in-Docker needed in the build `Job`), requires no
Dockerfile, and is purpose-built for Go. This is also why miura's
function contract is Go-only for v1alpha1 — `ko` doesn't build other
languages.

**Function contract.** A function is a plain HTTP server (the standard
Knative contract: listen on `$PORT`). HTTP requests arrive as normal
HTTP; CloudEvents from `triggers.events`/`triggers.schedules` arrive as
HTTP POSTs, not through a separate event-handling SDK surface.

**Source polling.** Miura polls `git ls-remote` on `source.pollInterval`
to detect new commits on `source.ref` and trigger a rebuild, rather than
relying solely on webhooks (see docs/function.md's open questions for
webhook-based rebuild as a possible future addition).

**Operator-wide defaults.** The following are configured once at the
operator level, not per-`Function` (each is called out inline as "op
default" in docs/function.md): build registry (an external registry
reachable from the cluster — miura has no internal/in-chart registry) and
push Secret (mounted into the build `Job`, and attached to the Knative
`Service` as `imagePullSecrets` — see "Runtime image pull Secret"
below), default JWT issuer/JWKS URI, default
gateway (including which workloads implement it, and whether miura
manages the external serving network at all — see "External serving
network" above), default domain (for `triggers.http.hostname`), default
runtime resources, default `source.pollInterval`, default
`runtime.maxScale`, and the build history length cap for `status.builds`.

## Reconciler implementation (`internal/controller/`)

The `FunctionReconciler` is split by concern, one file per stage of the
fold described at the top of this file:

- `function_controller.go` — top-level `Reconcile` orchestration (always
  patches `status` exactly once, via `client.MergeFrom`, regardless of
  which stage below returns early), RBAC markers, and `SetupWithManager`
  (owns `batch/v1` `Job`, plus the unstructured Knative `Service` and
  Istio `VirtualService` described below — `Owns()` accepts
  `unstructured.Unstructured` as long as its GVK is set before being
  passed in).
- `source.go` — resolves `spec.source.ref` using `go-git`'s `Remote.List`
  (an in-process, no-clone equivalent of `git ls-remote`) against an
  in-memory `storage/memory.Storage`; matches a branch first, then a
  tag. A 40-hex-character `ref` is treated as an already-resolved commit
  SHA with no remote lookup at all (there's no ref to list a bare SHA
  against). Requeues at `spec.source.pollInterval` (or the operator
  default) only for a resolved branch; tags/SHAs are never re-polled. A
  failed lookup is reported via the `SourceResolved` condition
  (`RefNotFound`, or `AuthFailed` for `transport.ErrAuthenticationRequired`/
  `ErrAuthorizationFailed`) rather than as a reconcile error, and is
  retried at the poll interval (or a 30s fallback when polling is
  disabled) so a since-fixed `ref` or transient network blip isn't stuck
  forever.
- `build.go` — the build `Job`. See "Build Job design" below.
- `serving.go` — the Knative `Service`. See "Why unstructured, not a
  typed client" and "Knative Service template drift guard" below.
- `routing.go` — the Istio `VirtualService`, the two small helpers
  (`httpHost`, `gatewayRef`) that decide a Function's hostname and which
  Gateway it routes through, and `populateVirtualService`/`functionServiceHost`
  (the route's destination). See "VirtualService routing choice" below.
- `gateway.go` — the operator's *external* serving network objects: the
  shared Istio `Gateway` and one `ALLOW` `AuthorizationPolicy` per HTTP
  Function, plus the label-based sweep that cleans them up. See "External
  serving network" below.
- `status.go` — computes the `Ready` condition as the logical AND of
  whichever of `SourceResolved`/`Built`/`Routed` currently apply (see
  `presentConditionTypes`); deliberately excludes `AuthConfigured` since
  this round never sets it (see "Scope of this round" below) —
  including an condition type the reconciler never sets in that AND
  would wedge `Ready` at `False` forever.
- `unstructured.go` — `toJSONValue`, which round-trips a typed `corev1`
  value (e.g. `[]corev1.EnvVar`, `corev1.Probe`) through JSON into a plain
  `map[string]interface{}`/`[]interface{}` tree for embedding into the
  unstructured Knative Service, and `templateDrift`, the recursive diff
  that decides whether the Knative Service's `spec.template` is written at
  all and names the paths that differ. See "Knative Service template drift
  guard" below.

### Scope of this round

This implementation round targets `test/fixtures/valid/minimal.yaml`
(HTTP trigger, `auth.mode: None`) end-to-end. Deliberately **not**
implemented: JWT auth (a `RequestAuthentication` plus a
`AuthorizationPolicy` scoped to the *Function*, and the
`AuthConfigured` condition — `triggers.http.auth.mode: Jwt` is accepted
by the API but the reconciler does nothing extra for it yet; this is
unrelated to the host-scoped `ALLOW` `AuthorizationPolicy` that
`gateway.go` attaches to the *gateway* workloads, which is implemented
and documented under "External serving network"),
`triggers.events`/`triggers.schedules` (`Trigger`/`PingSource`),
`source.secretRef` (private repository support — only public repos
resolve/clone), and `FunctionRepository`.

### Build Job design

One `batch/v1` `Job` per `(resolved commit, build-spec hash)` pair,
named deterministically `<function-name>-build-<hash10>` (`hash10` is
the first 10 hex characters of a SHA-256 over the commit plus every
`build.*`/`source.path` field that affects the built image — see
`buildSpecHash`). This is the whole rebuild-trigger mechanism: there is
no separate status field recording "last built spec"; the reconciler
just computes today's name and does a `Get` — `NotFound` means start a
new `Job`, found means read that `Job`'s current state. A commit or
build-spec change changes the hash, which changes the name, which is
indistinguishable from "no Job exists yet" and so always triggers a new
build, matching docs/function.md's "any change to source, ref, path, or
build.* triggers an immediate rebuild" rule without extra bookkeeping.

Each Job: owner-referenced to the `Function`, `ttlSecondsAfterFinished`
set (so finished Jobs clean themselves up — `status.builds[].jobName`
may reference a Job that no longer exists, as docs/function.md already
notes) and a small `backoffLimit`. Pod spec:

- An init container (image: `--git-image`, default `alpine/git`) runs
  `git clone <source.url> <checkout>; git checkout <commit>` into a
  shared `emptyDir` volume.
- The main container (image: `--ko-image`, default
  `ghcr.io/ko-build/ko`) has its `workingDir` set to
  `<checkout>/<source.path>` and runs `ko build --bare
  <build.mainPackage>`, with:
  - `KO_DOCKER_REPO=<registry>/<imageRepository>` (registry from
    `build.registry` or `--default-registry`; repository from
    `build.imageRepository` or `<namespace>/<name>`);
  - `KO_DEFAULTBASEIMAGE` from `build.baseImage` or
    `--default-base-image`;
  - every `build.env` entry passed through as a plain env var (sorted by
    key, for deterministic Job specs);
  - `DOCKER_CONFIG` pointing at a volume mounted from the push Secret
    (`build.pushSecretRef` or `--default-push-secret`), with only its
    `.dockerconfigjson` key projected to `config.json` — the shape
    `ko`'s underlying go-containerregistry keychain expects. The Secret
    is preflighted before the Job is created; see "Push secret
    preflight" below.
  - `terminationMessagePolicy: File` (the default, set explicitly for
    clarity): the container's script captures `ko build`'s stdout (the
    resulting `image@digest` on success) and writes it to
    `/dev/termination-log`.
- The reconciler reads that image back by listing the Job's Pods
  (`job-name=<job>` label, set automatically by the Job controller) and
  finding the `build` container's terminated status; a successfully
  terminated container with no termination message is treated as a
  failure (surfaced via the `Built` condition) rather than silently
  leaving `status.image` stale.
- A failed build (Job `Failed` condition true, i.e. `backoffLimit`
  exhausted) never touches `status.image` — the previous successful
  image keeps serving, per docs/function.md.

### Push secret preflight

Before creating a build `Job`, the reconciler `Get`s the effective push
Secret (`build.pushSecretRef.name`, else `--default-push-secret`, else
nothing configured) and requires it to exist and to carry the
`.dockerconfigjson` key the Job projects into `DOCKER_CONFIG`. Without
that check the Job is accepted happily and then never runs: a projected
Secret volume that can't be resolved leaves the Pod stuck in
`ContainerCreating`, so `Built` sits at `Building` while the reconciler
polls every 5s forever — or, when the volume does resolve but holds no
credentials, `ko` pushes unauthenticated and fails opaquely. A blocked
build is reported as `Built=False` with reason `PushSecretNotFound` or
`PushSecretKeyMissing`, creates no Job, and records no
`status.builds` entry. Otherwise it behaves like a failed build: the
previously built image keeps serving (or, with no successful build yet,
the first build simply stays pending). `effectivePushSecret` is shared
with `desiredBuildJob`, so the Secret that is checked and the Secret
that is mounted can't drift.

The requeue while blocked is an exponential backoff (30s initial, 5m
cap) derived **statelessly** from the `Built` condition's
`LastTransitionTime`: twice the elapsed time since the block began,
clamped to that range. No in-memory state exists, so a controller
restart mid-block continues the ladder from the persisted condition
timestamp instead of resetting it (and there is nothing to leak between
Functions). Note that `meta.SetStatusCondition` in apimachinery v0.29
only advances `LastTransitionTime` when the condition's `Status` flips —
a `Reason` change alone does not move it — so the block path sets the
timestamp explicitly when a push-secret block starts; a stable
reason/message then leaves it fixed for the length of the block, which
is exactly the clock the ladder reads. Recovery is automatic: once the
Secret is usable a Job is created and the reason becomes `Building`
(fresh transition time), so a later block starts over at 30s. A `Secret`
watch would make recovery immediate and is deliberately out of scope for
this round, as is parsing the `.dockerconfigjson` payload or checking
that it has an `auths` entry for the target registry.

### Runtime image pull Secret

`populateKnativeService` attaches the *same* effective push Secret
(`effectivePushSecret`, below and in `build.go`) as
`spec.template.spec.imagePullSecrets: [{name: <secret>}]` on the Knative
Service, and omits the field entirely when no push Secret is configured.
One resolver, two consumers: the Secret the build pushes with and the one
the serving revision pulls with cannot disagree.

This exists because of a live failure, not a hypothetical: in-cluster
`ko` build Jobs pushed to `ghcr.io` successfully (Jobs `Completed`, using
the push Secret's `DOCKER_CONFIG`), while the revision Pods they produced
sat in `ImagePullBackOff` with `401 Unauthorized` from
`ghcr.io/token?...scope=repository:<repo>:pull`. A ghcr package is private
unless someone flips it, and an anonymous pull of a private package is
denied at the token endpoint — so only the one package that had been made
public by hand ever ran. The credential that can push can pull, so
pointing the runtime at the push Secret is the miura-owned fix; it needs
no new API field or flag (it follows from the operator's existing
ownership of the build credential) and no registry-credential creation or
rotation. The Secret is referenced by name only, with no in-cluster
existence check at serve time: the push-secret preflight already requires
it to exist before anything reaches `status.image`, and if it is deleted
later the pull fails exactly as it did before the field existed.

Because `populateKnativeService` replaces `spec.template` wholesale, the
field is also *removed* deterministically if the effective push Secret
goes away — no stale pull credential is left behind.

`serving_test.go` covers exactly the three shapes (Function-level push
Secret, operator default, none configured) builder-level, like
`gateway_test.go` and for the same reason: the behavior is pure data
shaping.

### Why unstructured, not a typed client

The Knative `Service`, Istio `VirtualService`, Istio `Gateway` and Istio
`AuthorizationPolicy` are built and reconciled as
`unstructured.Unstructured` with their GVK set explicitly, rather than
importing `knative.dev/serving`/`istio.io/api` client-go types. This keeps
miura's own `go.mod` free of two more large dependency trees (each with
their own transitive version constraints to reconcile against the pinned
`k8s.io/*`/`sigs.k8s.io/controller-runtime` versions) for what is, from
miura's side, a small, mostly-static shape of object.
`controller-runtime`'s `client.Client` and `controllerutil`
(`CreateOrUpdate`, `SetControllerReference`) work against
`unstructured.Unstructured` exactly as they do against typed objects —
the only extra step is setting the GVK before `Get`/`Owns()`, since
there's no registration in `runtime.Scheme` to infer it from.

### Knative Service template drift guard

`serving.go`'s `reconcileServing` does not write `spec.template` on every
reconcile. It assembles the desired template the same way as ever — on a
*copy* of the live object, via `populateKnativeService` — compares it with
the live template (`templateDrift`, `unstructured.go`), and then either
writes nothing to `spec.template` at all (identical: a steady-state
reconcile leaves the object, including whatever a webhook defaulted into
it, exactly as it was) or logs `ksvc template drift` with `function` and
the changed paths and then replaces the template wholesale as before.

Only the template is guarded. The Knative Service's own labels/annotations
are still synced every reconcile: they live outside `spec.template` and
create no Revisions.

Why: `spec.template` is the only part of a Knative Service that creates
Revisions, and every distinct template becomes a new Configuration
generation. The motivating evidence was a live Function whose two
Configurations were created one second apart with byte-identical Revision
specs (containers, template labels and annotations all compared equal) —
i.e. a template write that changed nothing, or changed only a field another
writer puts back. `templateDrift` consequently compares numbers numerically:
an `int64` read back from the API server is not a change against the
`float64` `toJSONValue` (unstructured.go) produced, so representation alone
can never read as drift and make the guard rewrite the template forever.

Reading the log:

- Drift at paths a Function's own spec explains (image, env, resources, the
  min/max-scale annotations, ...) is ordinary desired-state movement: one
  write, no churn.
- The *same* paths on every reconcile mean miura is fighting another writer
  of the template — it strips the field, the other writer puts it back, so
  the next reconcile finds drift again. The usual suspects are Knative's
  webhooks (net-istio logs a `securityContext`-defaulting warning at write
  time) defaulting `spec.template` fields, or a second controller patching
  the Knative Service. The named paths say which fields, so the fix is to
  render that field in `populateKnativeService` (agreeing with the other
  writer), or to teach the comparison to ignore it — not to widen the
  write.

#### Ignoring Knative's webhook defaulting surface

One recurring family of those paths is Knative's own defaulting webhook, and
it is handled by normalizing the live template before comparing rather than
by rendering the defaults. For a `Function` that sets none of the optional
runtime fields, the webhook fills `spec.template` with `containerConcurrency:
0`, `timeoutSeconds: 300`, `enableServiceLinks: false`,
`containers[].name: user-container`, `containers[].ports[].protocol: TCP`,
`containers[].resources: {}` and `containers[].readinessProbe:
{successThreshold: 1, tcpSocket: {port: 0}}`. miura renders none of them (it
renders only what `spec.runtime` sets), so `templateDrift` read all six as
`(removed)`, the guard rewrote the template without them, the webhook put them
back — 154 `ksvc template drift` lines and 15 Revisions minted in about five
minutes on 2026-12-06, every line naming the same six paths.

`enableServiceLinks` is the seventh entry, and the one that first surface
missed. With the other six already stripped, the drift log of the next
deployment (2026-12-06 19:48Z) named only
`spec.template.spec.enableServiceLinks (removed)`, once per Function, and every
Function minted two Revisions there — the initial template, then that one
drift rewrite. It also shows why the value comparison is per-type rather than
per-path: `false` is the webhook's default and is invisible, while a live
`true` is somebody else's configuration and is still written as a removal.

`unstructured.go`'s `knativeWebhookDefaults` is that surface as a named table
(one entry per field, each with the reason it exists), applied by
`stripWebhookDefaults` to the *live* copy in `applyKnativeService`. A live
field is dropped only when its path is in the table, its value is exactly the
defaulted value, **and** the desired template says nothing about it at all.
Value equality is the load-bearing property: a live `timeoutSeconds: 600` left
over after `spec.runtime.timeout` was removed is not the webhook's 300, so it
still reads as `(removed)` and is still written — the strip can only hide
filler the webhook added to a template miura would otherwise have left alone.
The defaulted `readinessProbe` is why this is a comparison-side ignore rather
than a rendering-side fix: it carries `port: 0`, which the API rejects when set
explicitly, and is only legal because the webhook injects it after validation.

The write path is unchanged: when real drift exists the desired template (with
no webhook defaults) is written wholesale, the webhook re-defaults it, and the
next reconcile strips those defaults and finds nothing.

### VirtualService routing choice

The generated `VirtualService` routes matched external requests **directly
into the mesh**, to the Function's own Knative Service:
`route[].destination.host` is `<name>.<namespace>.svc.cluster.local` on
port 80, and an HTTP header operation (`headers.request.set`) rewrites
`Host` to that same cluster-local hostname. That host is exactly what the
mesh-mode `VirtualService` Knative's net-istio controller generates for the
Service (`gateways: [mesh]`, `hosts: <name>.<namespace>...`) matches, and
that object is what applies the revision routing and sets the
`Knative-Serving-Namespace`/`Knative-Serving-Revision` headers — so matching
its host is all miura has to do. The destination host and the rewritten
`Host` header come from one helper (`functionServiceHost`), so they cannot
drift apart.

**Why not the documented `knative-local-gateway` hop.** The
frequently-published pattern for fronting a Knative Service with a
hand-authored `VirtualService` on a custom (non-Knative-owned) `Gateway` is
to forward to the cluster-local
`knative-local-gateway.istio-system.svc.cluster.local` Service and rewrite
`Host` — Knative's internal routing is Host-header-based once traffic is in
the mesh. That pattern was implemented here first and **abandoned**: it only
works if something actually serves that Service. `knative-local-gateway`
selects workloads labelled `istio=ingressgateway`, and at the time no
workload carried it (the operator owns only the shared edge gateway, then
labelled `istio: gateway` and selected by `--default-gateway-selector`
`istio=gateway`), so the Service had empty Endpoints and every external
request to a Function died at that hop with `503 no healthy upstream` —
observed live on a `minimal` Function's fully-ready (3/3 pods) Knative
Service, while its generated mesh `VirtualService` was already proving the
direct route works. Deploying an `istio=ingressgateway` workload to make the
hop functional is serving infrastructure, not operator work, and it would
put a second proxy in a serving path the operator otherwise owns end to
end; the direct-mesh destination keeps that path single-owner.

That label gap was closed in the workload's own chart rather than here
(2026-12-06): the shared edge gateway's pod template now carries
`istio: ingressgateway` — Knative's standard value, and the one key that
gap was about — and every repo-owned selector that used to say
`istio: gateway` now says `app: istio-gateway`, a label the same pods carry
(see "External serving network" below). So the `knative-local-gateway` hop
is served now, and a Function's cluster-local `Service` (an `ExternalName`
to that Service) resolves back to these same gateway pods. miura's route
destination is unchanged and deliberately still the direct mesh host: it
does not depend on that hop being served at all. What *does* depend on it is
the per-Function `ALLOW` policy, which therefore admits both hosts — see
"Both the external and the cluster-local host are allowed" below.

The alternative *not* worth revisiting — reading the Knative Service's own
`status.address`/generated child `Service`/`VirtualService` and pointing at
those — is still not used: it would mean watching more Knative-owned objects
(racy against their own reconciliation) to learn a hostname that is
derivable from the `Function` itself.

### External serving network (Gateway + AuthorizationPolicy)

`gateway.go` owns the *external* half of a Function's networking: the
`Gateway` object traffic enters through, and the per-Function rule that
lets this Function's host through whatever the edge already enforces.
User-facing description: [docs/function.md](docs/function.md),
"External serving network (Gateway + AuthorizationPolicy)".

**Option A: select the gateway workload, never deploy one.** Miura
reconciles an Istio `Gateway` *object*, not the `Deployment`/`Service`
that terminates connections. A real environment already runs the
upstream istio `gateway` chart's workload (the same one this repo's
`istio-ingress-config` chart attaches to), and reusing it is what lets a
Function's route and its allow rule coexist with everything else served
there — one fewer workload to feed, patch, expose and certificate. The
consequence to remember: the operator must be told how to *find* that
workload, hence `--default-gateway-selector` (`app=istio-gateway` by
default), which is rendered into both the managed `Gateway`'s
`spec.selector` and every generated `AuthorizationPolicy`'s
`spec.selector.matchLabels`. Getting it wrong means the operator's
objects attach to nothing. `GatewaySelectorLabels` rejects an empty or
malformed selector instead of falling back to `{}`, which would select
every pod in the namespace.

**Why the default selector names `app` and not `istio`.** `istio` is a
single-valued label key, so a pod cannot satisfy both of the values that
matter here: Knative's `knative-local-gateway` `Service` and `Gateway`
hardcode `istio=ingressgateway` (the ingress-service default), while this
repo's own `Gateway` objects and policies used to select
`istio=gateway`. Since the workload can only carry one of them, the
repo unified on Knative's standard on 2026-12-06: the edge gateway's pod
template is labelled `istio: ingressgateway` (master-stack's
`istio-gateway` dependentApp), and every repo-owned selector moved to
`app: istio-gateway` — a label those pods carry too, and one this
operator therefore selects by default. That keeps miura's `Gateway` and
policies attached to the pods regardless of the `istio` value, and makes
Knative's local-gateway hop resolve to them instead of standing up a
second proxy for it. The flip is a one-time `Deployment` recreate: the
`istio` label is part of the chart's immutable selector, so ArgoCD
cannot patch it in place.

The managed `Gateway` is named/placed by the existing
`--default-gateway-name`/`--default-gateway-namespace` (the same values
`routing.go` already binds `VirtualService`es to), serves HTTP/80 on
`*.<--default-domain>` (a single-label Istio wildcard, so a new Function
needs no `Gateway` edit; `*` when no default domain is configured,
because `*.` is not a valid Istio host), and carries no owner reference:
it is shared by every Function, and no single Function may own — or
delete — it. `miura.io/managed=true` is its ownership marker.

**Label scheme.** Objects miura creates outside a Function's own
namespace are tagged, because an owner reference is impossible for
cross-namespace objects and undesirable for the shared `Gateway`:

- `miura.io/managed=true` — the sweep's only selection criterion.
- `miura.io/function`, `miura.io/function-namespace` — which `Function`
the policy describes (the pair, not the name alone: names are unique
only within a namespace).
- `miura.io/host` — the host the policy was written for, so a policy
whose Function's effective host changed is detected as stale rather
than left admitting the old host alongside the new one.

`setManagedLabels` merges rather than replaces, so labels someone else
put on the object survive.

**Deterministic names.** A policy is named
`miura-allow-<function-name>-<function-namespace>` (`ingressPolicyName`).
Function names are capped at 40 characters and namespaces at 63, so the
worst case is 116 characters, well inside the 253-character object-name
limit. Deriving the name rather than recording it somewhere means
`ensureFunctionIngressPolicy` and `deleteIngressPolicy` can both address
the object without a lookup, and `CreateOrUpdate` is a single `GET` in
steady state.

**Only the operator's own Gateway gets policies.** A Function that
overrides `triggers.http.gateway.name`/`.namespace` still gets a
`VirtualService` bound to that Gateway, but no managed `ALLOW` policy:
miura cannot know which workloads that Gateway selects, or what
policies they already carry, so that Function's edge access stays with
whoever owns the Gateway (`usesManagedGateway`). If such a Function
previously used the operator's Gateway, its now-obsolete policy is
deleted.

**Both the external and the cluster-local host are allowed.**
`populateAuthorizationPolicy` writes two hosts into the policy's single
`to[0].operation.hosts` entry: the external host `httpHost` derives, and
`functionServiceHost(fn)` — the
`<name>.<namespace>.svc.cluster.local` host the Function's own
`VirtualService` rewrites `Host` to. Routing past the gateway is
Host-header based and a Function's cluster-local `Service` is an
`ExternalName` to `knative-local-gateway`, which selects
`istio=ingressgateway` — so the rewritten request loops back into the
same gateway pods and is evaluated against this policy a second time. A
policy that admitted only the external host would deny that loopback
with `403`. Both values come from the same helpers `routing.go` routes
with, so the allow rule and the route cannot disagree; the labels,
selector, sweep and `miura.io/host` bookkeeping still describe the
external host only.

**Sweep instead of a finalizer.** Cleanup is label-driven and runs at
the end of every Function reconcile: list the managed policies in
`--default-gateway-namespace`, and delete any whose `(function,
namespace)` no longer resolves to a live `Function`, that has no
`triggers.http` any more, that no longer routes through the managed
`Gateway`, or whose recorded host no longer matches its Function's
(`sweepFunctionIngressPolicies`). The reconciling Function's own policy
is skipped by name, since the informer cache may not yet reflect the
write that just happened. Policies without the function labels are left
alone — a version of miura that did not attribute them must not be
blamed for them.

A `finalizer` on `Function` would make cleanup guaranteed rather than
eventual: deletion would block until the operator removed the policy, so
a Function deleted while the operator was down would not leave a stale
allow rule behind. It is deliberately **not** used in this round and is
recorded as a future nice-to-have ([docs/function.md](docs/function.md),
"Lifecycle and finalizers"). The operator's own lifecycle in development
churns — restarted, rebuilt and reinstalled constantly — and a finalizer
whose controller is not running leaves `Function` objects stuck in
`Terminating`, which is a far worse failure mode than an allow rule
outliving the host that had no Function left to serve. The accepted
cost is stated where it matters: with no Functions reconciled at all, a
stale policy survives until the next reconcile of *any* Function; and
changing `--default-gateway-namespace` leaves the old namespace's
policies behind, findable by `miura.io/managed=true`.

**RBAC.** `function_controller.go` carries
`+kubebuilder:rbac` markers for `networking.istio.io` `gateways` and
`security.istio.io` `authorizationpolicies`. controller-gen cannot scope
a marker to a namespace, so these are cluster-wide grants in the
generated role; the operator only ever writes them in
`--default-gateway-namespace`, which is the Gateway workloads' namespace
(the same one the existing `--default-gateway-namespace` flag already
names).

**Tests.** `gateway_test.go` covers the builders (`populateGateway`,
`populateAuthorizationPolicy`, `gatewayHosts`, `ingressPolicyName`),
the shared host derivation (`httpHost`), the managed-Gateway predicate,
and the opt-out gate. They are builder-level on purpose: the repo has no
fake-client harness (its `test/` tree is hand-authored fixtures, not Go
tests), and the interesting behavior here is pure data shaping. The gate
test is the load-bearing one — it runs `reconcileExternalAccess` with a
`nil` `Client`, so any API access on the `--ensure-function-gateway=false`
path panics the test rather than silently reaching the cluster. The same
file also holds the template drift tests (`TestTemplateDrift`,
`TestTemplateDriftAfterJSONRoundTrip`, `TestStripWebhookDefaults`,
`TestApplyKnativeServiceIgnoresWebhookDefaults`) for the `spec.template`
write guard described under "Knative Service template drift guard" above:
they pin the added/removed/changed paths the helper reports, that a template
read back through JSON (integers as float64 rather than int64) does not read
as drift, that the webhook's defaults are invisible while any non-default
value at the same path (a user-set `timeoutSeconds: 600`, a live
`enableServiceLinks: true`, a real `readinessProbe`, non-empty `resources`) is
still reported, and that applying
a webhook-defaulted template writes nothing while a real spec change is still
written.
`routing_test.go` covers `populateVirtualService`/`functionServiceHost` the
same builder-level way, and pins the load-bearing bit of "VirtualService
routing choice": the route destination is the Function's own Knative
Service host, never the `knative-local-gateway` hop.

### Operator-wide flags (`internal/config`)

`cmd/main.go` parses `internal/config.Config` from flags (each with an
`MIURA_*` environment-variable fallback, see `config.go`'s doc comment
for the full flag/env table) and passes it into `FunctionReconciler`.
The shared chart template
(`../../nix/templates/manager.yaml`) renders an optional
`manager.args`/`manager.env` list on the manager container, and
`operators/miura/chart/values.yaml` sets `manager.args` to one entry per
flag above with placeholder values — a real install is expected to
override at least `--default-registry` (and usually
`--default-push-secret`/`--default-domain`) via `--set-string`/`-f` at
install time, since there's no single correct default for those across
environments.

The external-serving-network flags are the exception in the other
direction: `--ensure-function-gateway` defaults to `true` (the feature is
on unless opted out — a production-shaped edge needs an explicit allow
rule for every host) and `--default-gateway-selector` defaults to
`app=istio-gateway` (see "External serving network" for why the selector
names `app` and not the single-valued `istio` key). A deployment that
already reconciles its own `Gateway`
and edge policies for these hosts sets `--ensure-function-gateway=false`,
which makes `reconcileExternalAccess` a no-op before its first API call —
no read or write in the gateway namespace at all. See "External serving
network" above.

`operators/miura/chart/templates/_helpers.tpl` is an
empty Helm partial (leading-underscore filename, never rendered as a
manifest) that exists purely so `chart/templates/` is a non-empty
directory git will actually track — see
[../../IMPLEMENTERS.md](../../IMPLEMENTERS.md) "Chart assembly": once
`chart/` exists at all (because of `chart/values.yaml`),
`mk-operator.nix` unconditionally copies `chart/templates/*`.

## Test fixtures

`test/` holds hand-authored material for exercising a running miura
installation against real `Function` objects — it is not Go unit tests
for the operator itself, and is out of scope for the Nix discovery in
[../../IMPLEMENTERS.md](../../IMPLEMENTERS.md) (its `go.mod` is a
separate, nested Go module; `operators/miura/`'s own module boundary
stops at `test/functions/go.mod`).

- `test/functions/` — a small, stdlib-only Go module with one `ko`-buildable
  `main` package per fixture function:
  - `cmd/hello` — plain HTTP server (the Knative Serving contract: listen
    on `$PORT`), used by the `minimal` and `http-jwt` fixtures below.
  - `cmd/event-sink` — logs every CloudEvent it receives; used by the
    `events` and `events-and-schedule` fixtures.
  - `cmd/cron-sink` — same behavior as `cmd/event-sink`, used by the
    `schedule` and `events-and-schedule` fixtures; both share their
    implementation via `internal/eventlog`.
  - Building these with `ko` (or any tool that clones `source.url` at
    `source.ref`) requires the branch under test to actually be pushed to
    the configured repo URL first — `ko` does not see local, uncommitted,
    or unpushed changes.
- `test/fixtures/valid/` — one `Function` per distinct spec shape the CRD
  supports, each pointing `source` at `test/functions/` above:
  - `minimal` — HTTP trigger, `auth.mode: None`.
  - `http-jwt` — HTTP trigger, `auth.mode: Jwt` with `audiences`,
    `requiredGroups`, and `requiredScopes` all set.
  - `events` — no HTTP trigger; a single `triggers.events[]` entry with a
    `filter`.
  - `schedule` — no HTTP trigger; a single `triggers.schedules[]` entry
    with `cron`, `data`, and `timezone` all set.
  - `events-and-schedule` — both `triggers.events[]` and
    `triggers.schedules[]` set on the same `Function`.
  - Every fixture's `spec.source.url`/`spec.source.ref` are the literal
    strings `${FIXTURE_REPO_URL}`/`${FIXTURE_REF}` — placeholders meant to
    be `envsubst`-rendered by `operator-test-reconcile`
    (`nix/scripts/scripts/operator-test-reconcile`), not applied as-is.
- `test/fixtures/invalid/` — one `Function` per CEL/validation rule in
  `api/v1alpha1/function_types.go`, each crafted to violate exactly that
  one rule so the API server must reject it: `name-too-long`,
  `minscale-gt-maxscale`, `no-triggers`, `jwt-mode-without-jwt`,
  `jwt-block-with-none-mode`, `issuer-without-jwksuri`, `bad-source-url`,
  `bad-source-path`, `pollinterval-too-short`. These also use the
  `${FIXTURE_REPO_URL}`/`${FIXTURE_REF}` placeholders wherever `source.url`
  itself isn't the thing under test.
- `test/api/` — Bruno collection with one HTTP request per `valid/`
  fixture above, for driving a deployed installation by hand; see
  [test/api/README.md](test/api/README.md) and
  [../../IMPLEMENTERS.md](../../IMPLEMENTERS.md), "API test collection".
- `FunctionRepository` has no fixtures — it isn't implemented yet (see
  [docs/funcrepo.md](docs/funcrepo.md)).

`operator-test-reconcile` is the generic (operator-agnostic) counterpart
to `operator-reconcile`: it reads only `operators/<name>/test/fixtures/
{valid,invalid}`, so it has no miura-specific knowledge beyond the
fixtures themselves.

## Gotchas

- `zz_generated.deepcopy.go` under `api/v1alpha1/` is not committed —
  it is generated at Nix build time (`controller-gen object` runs in a
  `preBuild` hook in `nix/mk-operator.nix`'s `binary` derivation) and is
  gitignored. A plain `go build`/`go vet` run outside that Nix build
  will fail to compile `api/v1alpha1` until you generate it yourself
  (`controller-gen object paths=./api/...`).
