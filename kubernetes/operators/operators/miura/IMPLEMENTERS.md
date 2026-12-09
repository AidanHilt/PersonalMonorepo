# miura — Implementers

Miura is the Go operator that unfolds a `Function` (and, in future, a
`FunctionRepository`) into everything needed to run a Knative function
with Istio networking and JWT authentication. "miura" is the name of
this fold: spec in, generated cluster objects (build `Job`, the
`KnativeServing`/`KnativeEventing` instances miura owns, Knative
`Service`, edge `AuthorizationPolicy`, `RequestAuthentication`, `Trigger`,
`PingSource`) out. It publishes no Istio `VirtualService`/`Gateway` of its
own: routing is net-istio's (see the decision log's "Knative platform
ownership" entry).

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
`RequestAuthentication` + `DENY` `AuthorizationPolicy` scoped to the
function's host on the edge gateway, validated against the operator-wide
default issuer (or a per-function override). Miura does not create or
manage any Authentik API object. The Authentik-side objects a function's
`triggers.http.auth.mode: Jwt` configuration requires are documented
from the user's perspective in [README.md](README.md), not implemented
here.

**JWT auth objects: placement and enforcement shape.** The generated
auth objects live in the *gateway* namespace (`--default-gateway-namespace`,
selecting onto those workloads by `--default-gateway-selector`), next to the
`ALLOW` policy from `gateway.go`, for the same reason that policy does: an
Istio security object attaches only to workloads in its own namespace, and
the workloads that terminate requests belong to the edge gateway. Being
cross-namespace, they carry no owner reference, so the `miura.io/*` label
scheme and a label sweep — not a finalizer — are what garbage-collect them.

Enforcement is a *second, dedicated* host-scoped `action: DENY` policy, not
more clauses on the `ALLOW` policy. Istio unions `ALLOW` policies, so a JWT
requirement expressed as an `ALLOW` clause is only as strong as the weakest
`ALLOW` policy attached to the same host — another host rule admitted by
something else would bypass it. `DENY` wins over any `ALLOW`, and `DENY`
rules union too, which is what makes each requirement one independent rule:
no principal at all, `requiredGroups` any-of, one rule per required scope
(`all-of`). The whole feature is gated on the existing
`--ensure-function-gateway` flag: one flag owns everything miura writes into
the gateway namespace, so a deployment that reconciles its own edge objects
opts out of all of them at once and there is no second opt-out to keep in
sync.

A `Jwt` Function whose *effective* issuer/JWKS pair is incomplete — neither
its own `triggers.http.auth.jwt.issuer`/`jwksUri` nor the operator-wide
`--default-jwt-issuer`/`--default-jwt-jwks-uri` supplies both halves — is a
**settled condition**, not a reconcile error: `AuthConfigured=False` with
reason `IssuerMissing`, `Ready` then `False` through the condition AND, and
no auth object written (or left behind from an earlier reconcile). Half a
pair cannot validate anything, and requeueing would only repeat the same
answer until the spec is edited or the operator is reinstalled with the
flags set.

**Dedicated function gateway (2026-12-07).** Since this entry the auth objects
attach to a gateway workload the *stack* runs for Functions alone: master-stack's
`miura-gateway` dependentApp, the upstream istio `gateway` chart installed a
second time (release and namespace `miura-gateway`, its own load-balancing Service
and therefore its own address from the MetalLB pool; `enabled: false` in the
chart's defaults, turned on by the staging cluster's configuration-data). That is
an amendment of the ownership model below, not a reversal of it: the *operator*
still deploys no workload and writes nothing but its own policy objects, but the
environment now runs a second proxy for it to select. All three gateway defaults
moved with it — `--default-gateway-namespace miura-gateway`,
`--default-gateway-selector app=miura-gateway`,
`--edge-gateway-service miura-gateway.miura-gateway.svc.cluster.local` — and
net-istio needs nothing else from miura: the static Gateway objects the
knative-operator writes for it select `istio: ingressgateway`, which that
gateway's pods pin in master-stack alongside their release-derived `app` label
(2026-12-07; see "Knative platform ownership" below for why the pin is
load-bearing).

Why a second proxy at all: istio scopes a `RequestAuthentication` to *workloads*
and to nothing else. There is no host and no listener scoping (istio/istio#53790),
and the `targetRef` variant (istio/istio#46915) scopes to Gateway API objects whose
CRDs this cluster does not install (checked with `kubectl`). Attached to the shared
edge — release `istio-gateway`, `app: istio-gateway`, serving `iam.`/`vault.`/`bento.`
as well — a `RequestAuthentication` parses the standard `Authorization` header of
every request that proxy terminates, and a token it cannot validate is a parse
failure rather than a pass-through. On 2026-12-06 that made vault and the IdP on
staging unreachable. The host-scoping batch of the same day fixed the *other* half
of that incident (an unhosted `DENY` rule); this half cannot be expressed in the
object at all.

What the fix is *not*: an interim build moved the token to a custom
`X-Miura-Token` header (`jwtRules[].fromHeaders`), which does hide miura's edge
objects from other hosts' `Authorization` headers. It was rejected the same day
and reverted, because it traded an operator-side workaround for a client contract
nobody else in the cluster — or in Bruno, or in the fixtures — uses. The workload
boundary is the isolation istio actually models: istiod programs a gateway envoy
with the servers of the `Gateway` objects that select *its* labels, so a proxy whose
only Gateways are the function ingress gateways can carry any authentication object
without touching other ingress. Two consequences are the visible ones: the client
contract is the standard `Authorization: Bearer <token>` header again (`auth.go`
sets no token location, i.e. Istio's default; `auth_test.go` pins the absence of
`fromHeaders`/`fromParams`), and `X-Miura-Token` is fully retired — no code, test,
fixture or doc names it any more.

Status semantics belong to the same entry, since they are what tells the two
generated objects' rejections apart: a request with **no token at all** is denied
by the `DENY` policy's no-principal rule and comes back `403 RBAC: access denied`,
while a token the `RequestAuthentication` rejects (wrong audience, issuer,
signature, malformed) is an authentication failure answered `401`. The Bruno
collection's `http-jwt` assertion used to claim `401` for the absent-token case,
which the deployed policy never produced; it asserts `403` now, and
`http-jwt-wrong-audience` remains the request that pins the `401`
(`kubernetes/operators/operators/miura/test/api/README.md`, "What each request
asserts").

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
configured elsewhere in the repo. (Since 2026-12-12 the `VirtualService`es
serving a Function are net-istio's, not miura's — see "Knative platform
ownership" below.)

**Knative platform ownership (2026-12-12).** Miura owns its own Knative
Serving instance. `internal/controller/platform.go` creates and reconciles a
`KnativeServing` CR (`operator.knative.dev/v1beta1`, namespace and name from
`--knative-serving-namespace`/`--knative-serving-name`, both `miura-serving`
by default) and derives everything in `spec.config` from its own flags:
`domain` from `--default-domain`, `network.domainTemplate`
`{{ .Name }}.{{ .Domain }}` (Function URLs of the shape
`<name>.apps.example.internal`, the shape the Bruno collection addresses), and
the istio ingress gateway it asks net-istio to generate for, from
`--edge-gateway-service`. The rendered shape, for the defaults
(`--knative-serving-namespace miura-serving`,
`--default-domain apps.example.internal`,
`--edge-gateway-service miura-gateway.miura-gateway.svc.cluster.local`), is:

```yaml
spec:
  version: 1.21.1
  config:
    domain:
      apps.example.internal: ""        # --default-domain (omitted when empty)
    network:
      domainTemplate: "{{ .Name }}.{{ .Domain }}"
    istio:
      # one line on purpose: a ConfigMap value, not YAML for the operator
      external-gateways: '[{"name":"knative-ingress-gateway","namespace":"miura-serving","service":"miura-gateway.miura-gateway.svc.cluster.local"}]'
```

Three things about that shape are load-bearing:

- **Every leaf under `spec.config` is a string.** The knative-operator does not
  apply `spec.config` as structured configuration: it writes each key's value
  verbatim as the *data* of the ConfigMap `config-<key>`, and ConfigMap data is
  `map[string]string`. A nested map there is rejected with
  `spec.config.istio…: Invalid value: "object": must be of type string` — the
  first bootstrap failure on the recreated staging cluster (2026-12-06) — so
  everything below `istio` is a JSON/YAML *string*, never a map.
- **`external-gateways` is net-istio 1.21's key, not `gateways`, and an entry
  carries only name/namespace/service.** net-istio's `config-istio`
  (`pkg/reconciler/ingress/config/istio.go` in release-1.21) has
  exactly `external-gateways` and `local-gateways`, each a string parsed into
  `[]Gateway{namespace, name, service, labelSelector}`; there is no `gateways`
  key, and the older `<ns>/<gw> -> {gatewaySelector, serviceName}` shape was
  never one. Its `parseNewFormat` then admits only "exactly one external
  gateway with no selector": a `labelSelector` inside the entry is rejected
  outright (`InstallSucceeded=False`, "failed to parse configmap: exactly one
  external gateway with no selector can be defined, here: []" — the first
  bootstrap failure on the recreated staging cluster, 2026-12-06). The selector
  belongs to the objects the knative-operator writes out of net-istio's static
  manifests, and in release-1.21 it is hardcoded: with that failing config it had
  already created
  `miura-serving/knative-ingress-gateway` and `miura-serving/knative-local-gateway`,
  both selecting `{istio: ingressgateway}` — the value the shared edge
  `istio-gateway` `Service` carries too (`{app: istio-gateway, istio: ingressgateway}`),
  which is why 2026-12-06 read as derivation until the `last-applied`
  annotations showed the static manifests' own `selector` (live diagnosis
  2026-12-07). The entry above names the dedicated miura gateway's `Service`
  instead (2026-12-07), whose pods carry `{app: miura-gateway}` from the chart's
  release name *and* that same pinned `istio: ingressgateway` (master-stack sets
  it in the dependentApp's `defaultValues`): a pod carrying only the
  release-derived `app` label is selected by neither object, so istiod programs
  this envoy with no Gateway at all and it never opens a listener — every
  function host answering ECONNREFUSED at the MetalLB address while the
  Deployment looks healthy (2026-12-07 live diagnosis). Miura never
  pre-creates or owns those objects, and its own `AuthorizationPolicy` and
  `RequestAuthentication` selectors stay `--default-gateway-selector`,
  independent of this entry.
- **`local-gateways` is deliberately omitted.** net-istio's default local
  gateway (`miura-serving/knative-local-gateway` ->
  `knative-local-gateway.istio-system.svc.cluster.local`) already lands on the
  *shared* edge workload, whose pod template carries `istio: ingressgateway` for
  exactly that purpose, so the cluster-local path needs no custom entry. Since
  2026-12-07 the dedicated gateway's pods pin that same `istio: ingressgateway`
  value, so its endpoints include them too: cluster-local traffic needs no JWT
  enforcement, so the hop does not *depend* on the second proxy, but it does
  share the label value with it — the unified model recorded in the 2026-12-06
  entry above.

What this replaced, and why:

- The `kubernetes/helm-charts/k8s-resources/knative-config` chart is retired.
  It created a `KnativeServing` with nothing but `spec.version`, which left
  `config-domain` empty — and with no domain, Knative marks every ingress
  `ClusterLocal`. Diagnosed live on 2026-12-06: `route.status.url` was
  `minimal.miura-dev.svc.cluster.local`, the ingress `Visibility` was
  `ClusterLocal`, hosts were only `<name>.<ns>[.svc[.cluster.local]]`, no
  net-istio external `VirtualService` existed at all, and every external request
  died in the self-referential `ExternalName` hop with a 503 connection reset.
- It also owned the domain/config split in the wrong place. Configuration that
  has to agree with an operator's own flags (`--default-domain`,
  `--default-gateway-selector`) belongs with the operator; a chart can only
  restate it, and did not.
- **Single writer.** Miura re-asserts only `spec.version` and `spec.config` on
  a reconcile, so anything else on the CR (resources, pod templates, extra spec
  keys) survives. But *within* `spec.version`/`spec.config` miura is the only
  writer: a second writer — a chart, a hand edit — would fight `config-domain`
  and `config-istio` and reintroduce the cluster-local-only ingresses above.
- **Lazy eventing.** `KnativeEventing` (namespace `miura-eventing`) is created
  the first time a Function sets `triggers.events` or `triggers.schedules`.
  Delivery itself is `eventing.go`'s (see "Eventing" below), and it runs only
  while `EventingReady` — this stage's verdict on that instance — is True, so a
  broken eventing install (knative 1.21.1's eventing install fails on staging:
  "manifests of the target version 1.21.1 are not available to this release",
  while serving installs fine) keeps that failure out of the serving path
  entirely: the instance is never created at startup, its failure is reported on
  a condition instead of failing the reconcile, and nothing touches the
  Trigger/PingSource APIs until it is Ready. The instance asserts two
  `spec.config` entries as well — `sugar.namespace-selector` and
  `br.default-br-config` — because without them the delivery stage has nothing to
  deliver from; see the decision log's "Eventing config" entry for the live
  finding that forced them and for why they live on the CR miura owns.
- **Contract.** (1) the knative-operator is installed and healthy — miura
  consumes it, never installs it; (2) an LB-exposed Istio edge gateway workload
  exists and is selected by `--default-gateway-selector` — since 2026-12-07 the
  stack provides a dedicated one for Functions (master-stack's `miura-gateway`
  dependentApp, off unless the environment enables it; see "Dedicated function
  gateway" in the decision log); (3) miura owns the
  `KnativeServing`/`KnativeEventing` lifecycle and is the designated cluster
  owner of Knative configuration.
- **Shared-`istio-system`-names caveat.** net-istio generates fixed-name
  ingress plumbing in `istio-system` (notably the `knative-local-gateway`
  `Service`), so two concurrent net-istio-based `KnativeServing` instances in
  one cluster collide. Miura's isolation holds only while it is the sole
  net-istio consumer; the live cluster is expected to be recreated rather than
  migrated, and there is deliberately no migration code.

**Eventing delivery (2026-12-13).** The eventing half of the fold is
`eventing.go`: one Knative `Trigger` per `triggers.events[]` entry and one
`PingSource` per `triggers.schedules[]` entry, in the Function's own namespace,
owner-referenced, labelled and swept. The choices in it were settled up front by
the user and are recorded here because each one has a plausible alternative:

- **Broker ownership is a namespace label, not a Broker object.** Miura never
  creates a `Broker`. It patches the Function's namespace with Knative
  Eventing's `eventing.knative.dev/injection: enabled`, and the eventing
  controller mints the broker — one per namespace, necessarily named `default`.
  So `broker: default` needs no setup, and any other name is the user's to
  provision (and the user's problem to diagnose, on the `Trigger`'s own `Ready`).
  Writing a `Broker` of our own was rejected: it would mean owning a broker
  class, its addressability, and its lifecycle for a feature whose only
  requirement is "there is a broker here".
- **The label is never removed**, in any code path. Removing it makes the
  eventing controller delete the injected broker, which breaks every Trigger
  already consuming from it — including other Functions' Triggers in the same
  namespace. A Function that stops asking for events keeps its namespace label
  and its broker; only its own children are swept. A different existing value
  (`disabled` is the other documented one) *is* overwritten to `enabled`, with
  the previous value in the log line: the silent alternative is a Trigger that
  never becomes ready, since readiness is not mirrored onto the Function (next
  point).
- **Readiness stays platform-only.** `EventingReady` reports the
  `KnativeEventing` instance, exactly as `PlatformReady` reports
  `KnativeServing`. No child status is mirrored onto the Function and no new
  condition was added; a Trigger's/PingSource's `Ready` is visible on the object
  itself. The reason is the same as `PlatformReady`'s: a condition that has to
  distinguish "the platform is broken" from "this one trigger is misconfigured"
  ends up reporting per-child state miura does not own.
- **No watches on Trigger/PingSource.** Their CRDs are installed lazily, so an
  informer for them would have to be startable before `manager.Start()` — the
  exact class of deadlock `BootstrapPlatform` exists to avoid (see "Startup
  order"). Repair rides the Function's existing requeues (source polling, build
  polling) instead of a child event; the children are content-hashed names, so
  "is today's object there?" is answered by a `Get`/`CreateOrUpdate`, not by a
  watch.
- **Eventing reuses `--knative-serving-version`.** The `KnativeEventing` CR's
  `spec.version` comes from the same flag as the serving instance's (it already
  did), rather than growing a `--knative-eventing-version`. Splitting the flags
  is a contingency only if a serving/eventing version skew actually has to be
  pinned on a live cluster; there is deliberately no code for it this round.

**Eventing config (2026-12-13): sugar + broker defaults.** Miura's
`KnativeEventing` instance asserts two `spec.config` entries, and they are the
whole difference between "events are delivered" and "no broker ever appears":

- **`sugar.namespace-selector`** —
  `{"matchExpressions":[{"key":"eventing.knative.dev/injection","operator":"In","values":["enabled"]}]}`.
  The broker-injection label `eventing.go` patches onto a Function's namespace is
  read by eventing's "sugar" controller, which filters namespaces through the
  `config-sugar` ConfigMap. With no selector configured — what the operator
  ships, its `config-sugar` holding only an `_example` block — the parsed
  selector is nil, and `metav1.LabelSelectorAsSelector(nil)` is
  `labels.Nothing()`, not `labels.Everything()`: every labelled namespace is
  skipped silently and no `Broker` is ever created. The label was therefore inert
  by default, and the `Trigger`s naming `broker: default` never left `NotReady`
  (live diagnosis on staging, eventing 1.21.1, 2026-12-08). The selector is the
  documented label-based opt-in, so the namespaces that get a Broker stay exactly
  the ones that asked for one — the alternative reading (a match-everything
  selector) would inject a broker into every namespace in the cluster.
- **`br.default-br-config`** — the template a `Broker` with no template of its
  own is created from, i.e. its channel. The knative-operator applies
  `config-br-defaults` from its static manifest verbatim, and that manifest names
  namespace `knative-eventing` for the channel ConfigMap
  (`config-br-default-channel`). Nothing lives there under miura's dedicated
  eventing instance — eventing, and that ConfigMap with it, is installed into
  `miura-eventing` — so a Broker created from the untouched default would point
  its channel at a ConfigMap in a namespace that does not exist. Miura writes the
  operator's own block with only the namespace corrected, so the broker class
  (`MTChannelBasedBroker`, the in-memory channel) stays the operator's choice.

Why on the CR miura owns, rather than patching the two ConfigMaps itself: the
operator is their writer (it applies them from its manifests and would revert a
direct edit), while `spec.config` is the one interface it offers for changing
them — and the interface miura already uses for the serving instance. Both values
are string leaves for the same reason every serving `spec.config` value is (see
"Knative platform ownership" above). Nothing else about eventing is asserted:
`config-features` and the rest stay operator-managed, and the version stays
`--knative-serving-version`.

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
manages the edge allow rules at all — see "Edge allow policies"
below), default domain (for `triggers.http.hostname`, and for the
`config-domain` of the Knative Serving instance miura owns), the Knative
Serving instance's namespace/name/version and the edge gateway's
`serviceName` (see "Knative platform ownership" below), default
runtime resources, default `source.pollInterval`, default
`runtime.maxScale`, and the build history length cap for `status.builds`.

## Reconciler implementation (`internal/controller/`)

The `FunctionReconciler` is split by concern, one file per stage of the
fold described at the top of this file:

- `function_controller.go` — top-level `Reconcile` orchestration (always
  patches `status` exactly once, via `client.MergeFrom`, regardless of
  which stage below returns early), RBAC markers, and `SetupWithManager`
  (owns `batch/v1` `Job` plus the unstructured Knative `Service`, and
  *watches* the two knative-operator CRs described below — `Owns()` accepts
  `unstructured.Unstructured` as long as its GVK is set before being
  passed in, but the CRs are watched through a map function because no
  Function owns them). Every one of those unstructured sources needs its CRD
  served before `Start`, which is why the platform bootstrap runs first — see
  "Startup order" below.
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
- `platform.go` — the Knative platform reconciler: the `KnativeServing`
  instance (created and reconciled, with only `spec.version`/`spec.config`
  re-asserted), the lazily-installed `KnativeEventing` instance, the
  namespaces both live in, the derivation of `PlatformReady`/`EventingReady`
  from the operator's own status conditions, and — above the same banner — the
  pre-`manager.Start()` bootstrap (`BootstrapPlatform`) that runs those same
  functions at startup. Self-contained (its own GVKs, constants, RBAC markers
  and helpers). See "Knative platform ownership" and "Startup order" below.
- `gateway.go` — the edge allow rules: one `ALLOW` `AuthorizationPolicy`
  per HTTP Function, plus the label-based sweep that cleans them up, and
  the two small helpers (`httpHost`, `gatewayRef`) that decide a Function's
  hostname and whether miura is responsible for its edge access. See "Edge
  allow policies" below.
- `auth.go` — the JWT half of the edge objects, for
  `triggers.http.auth.mode: Jwt`: one `RequestAuthentication` (the validation
  rule, incl. the resolved issuer/JWKS pair and the Function's audiences) and
  one host-scoped `DENY` `AuthorizationPolicy` (the enforcement rule: token
  required, `requiredGroups` any-of, `requiredScopes` all-of), both in the
  gateway namespace next to `gateway.go`'s ALLOW policy, plus their own label
  sweep and the `IssuerMissing` fallback. See "JWT authentication" below.
- `eventing.go` — event/schedule delivery: one `Trigger` per
  `triggers.events[]` entry and one `PingSource` per `triggers.schedules[]`
  entry, both in the Function's own namespace, owner-referenced, labelled with
  the `miura.io/*` scheme and swept by name; plus the namespace patch that asks
  Knative Eventing to inject the default `Broker`, and the `EventingReady` gate
  that keeps the whole stage off those APIs until the eventing CRDs are served.
  See "Eventing" below.
- `status.go` — computes the `Ready` condition as the logical AND of
  whichever of `SourceResolved`/`Built`/`PlatformReady`/`Routed`/
  `AuthConfigured`/`EventingReady` currently apply (see
  `presentConditionTypes`), and holds `applyServingStatus`, which copies the
  Knative Service's own `RoutesReady` condition and `status.url` onto the
  Function. A spec-dependent condition is only added to that AND for specs
  that make its reconciler set it (a condition the reconciler never sets
  would wedge `Ready` at `False` forever), which is why `AuthConfigured`
  appears only for mode `Jwt` and `EventingReady` only for events/schedules.
- `unstructured.go` — `toJSONValue`, which round-trips a typed `corev1`
  value (e.g. `[]corev1.EnvVar`, `corev1.Probe`) through JSON into a plain
  `map[string]interface{}`/`[]interface{}` tree for embedding into the
  unstructured Knative Service, `statusCondition`/`statusString` for
  reading a status out of one of those trees, and `templateDrift`, the
  recursive diff that decides whether the Knative Service's
  `spec.template` is written at all and names the paths that differ. See
  "Knative Service template drift guard" below.

### Startup order: bootstrap before `manager.Start()`

`cmd/main.go` brings the Knative control plane up **synchronously, before**
`ctrl.NewManager`/`mgr.Start`, via `controller.BootstrapPlatform`
(`platform.go`). The reason is a deadlock, not tidiness: the Function
reconciler watches the Knative `Service` (`serving.knative.dev/v1`), and
controller-runtime starts no controller until *all* of its watch sources have
started — while the only writer that asks the knative-operator to install
those CRDs is the platform reconciler inside that very controller. On a fresh
cluster the process therefore never ran a single reconcile: it logged
`if kind is a CRD, it should be installed before calling Start: no matches for
kind Service.serving.knative.dev` every 10s and crash-looped (diagnosed live
on the recreated staging cluster, 2026-12-06: `miura-serving` namespace absent,
no `KnativeServing` CR, Functions with no status conditions at all, one restart
per ~2.5 minutes). The chart that used to pre-install Knative before miura
started is retired by design, so this ordering cannot come back from outside
the operator.

The bootstrap runs one code path with the reconciler — it builds an *uncached*
`client.Client` (the manager's cache is not running yet, so a cached read would
fail) and drives the same `ensureNamespace`/`ensureKnativeServing` the in-loop
`reconcilePlatform` uses — in this order, which is load-bearing:

1. wait for the knative-operator's own CRD (`operator.knative.dev/v1beta1`) to
   be **served**, because miura creates the `KnativeServing` CR and cannot
   before that (miura consumes the operator, never installs it);
2. write the namespace and the `KnativeServing` CR — the only thing in the
   cluster that triggers a Knative Serving install;
3. wait for `serving.knative.dev/v1` to be served, i.e. until the operator has
   acted on that CR, because that is the watch source that blocked Start.

The waits poll API discovery every 2s (not the client's `RESTMapper`, which
caches what it discovered) and are bounded by `--platform-ready-timeout`
(`MIURA_PLATFORM_READY_TIMEOUT`, default `5m`). On timeout the process exits
with an error that names the knative-operator and the `KnativeServing` CR to
inspect, so the resulting `CrashLoopBackOff` reads as a diagnosis rather than
as controller-runtime's `no matches for kind`. **A crash-looping miura with
that message is the healthy failure signal for a broken install** — it means
the operator is missing, not that miura is buggy; the fix is on the operator
side (or a larger timeout for a slow install). The in-loop `reconcilePlatform`
stays exactly as it was: it is drift repair, idempotent, and cheap when
settled, and the bootstrap deliberately does not grow a second copy of it.

Expected sequence on a freshly recreated cluster: pod start ->
`bootstrapping platform` -> namespace + CR within seconds -> the operator
installs serving, so `serving.knative.dev/v1` served after roughly 1-2 minutes
-> `platform is ready; starting manager` -> the manager starts and Functions
reconcile (`PlatformReady`/`Built`/`Routed`) -> the Bruno collection returns
200. On an already-settled cluster the whole bootstrap is a couple of API round
trips. See also the `operator.knative.dev` gotcha below.

### Scope of this round

This implementation round covers the whole fold described at the top of this
file: the HTTP serving path end to end, in both auth modes, and event/schedule
delivery.

Serving, in both auth modes: `test/fixtures/valid/minimal.yaml`
(`auth.mode: None`) and `test/fixtures/valid/http-jwt.yaml` (`auth.mode: Jwt`,
exercises audiences, required groups and required scopes together). JWT auth is
implemented by `auth.go` — a `RequestAuthentication` plus a host-scoped `DENY`
`AuthorizationPolicy` in the dedicated function gateway's namespace, and the
`AuthConfigured` condition — see "JWT authentication" below and the decision
log's "JWT auth objects" and "Dedicated function gateway" entries. That is
deliberately separate from the
host-scoped `ALLOW` `AuthorizationPolicy` `gateway.go` attaches to the same
workloads ("Edge allow policies" below): the ALLOW policy decides which hosts
the edge admits, the DENY policy decides that one of them requires a token.

Eventing: `eventing.go` delivers both trigger kinds, exercised by
`test/fixtures/valid/events.yaml`, `schedule.yaml` and `events-and-schedule.yaml`
— a `Trigger` per `triggers.events[]` entry and a `PingSource` per
`triggers.schedules[]` entry, plus the namespace label that gets the default
`Broker` injected. See "Eventing" below and the decision log's "Eventing
delivery" entry.

Deliberately **not** implemented: `source.secretRef` (private repository
support — only public repos resolve/clone), `FunctionRepository`, delivery
options (retries, dead-letter sinks) beyond what Knative's own defaults give a
`Trigger`/`PingSource`, and JWT on eventing deliveries (deliveries are
in-cluster and never reach the edge — see "JWT authentication" below).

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

The Knative `Service`, the `KnativeServing`/`KnativeEventing` operator CRs
and the Istio `AuthorizationPolicy` are built and reconciled as
`unstructured.Unstructured` with their GVK set explicitly, rather than
importing `knative.dev/serving`/`knative.dev/operator`/`istio.io/api` client-go
types. This keeps
miura's own `go.mod` free of three more large dependency trees (each with
their own transitive version constraints to reconcile against the pinned
`k8s.io/*`/`sigs.k8s.io/controller-runtime` versions) for what is, from
miura's side, a small, mostly-static shape of object.
`controller-runtime`'s `client.Client` and `controllerutil`
(`CreateOrUpdate`, `SetControllerReference`) work against
`unstructured.Unstructured` exactly as they do against typed objects —
the only extra step is setting the GVK before `Get`/`Owns()`/`Watches()`, since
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

### Routing: why miura publishes none (retired 2026-12-12)

`routing.go` used to build an Istio `VirtualService` per HTTP Function: it
matched the Function's external host on the shared edge `Gateway` and routed
**directly into the mesh** to `<name>.<namespace>.svc.cluster.local:80`, with
`Host` rewritten to that same cluster-local name so the mesh-mode
`VirtualService` net-istio generates for the Knative `Service` would match it
and apply the revision routing.

That whole layer is gone, and the reason is a host collision rather than a
change of taste. net-istio generates an **external** `VirtualService` for every
public Knative `Service` — `gateways: [<serving-ns>/knative-ingress-gateway]`,
`hosts: [<name>.<domain>]`, destination the revision `Service` — which is
exactly `miura-serving/knative-ingress-gateway` since miura's own
`KnativeServing` config names it (see "Knative platform ownership" above). Two
`VirtualService`s claiming one host on one listener is undefined, and istiod
said so: the live symptom was its `duplicate domain from service` dedupe metric
plus the `-ingress` `VirtualService`'s vhosts being dropped from the gateway's
8081 listener, while miura's own `VirtualService` was the only claimant of
`minimal.apps.example.internal`.

One owner for the host is the fix, and it has to be net-istio — it is what knows
a Function's revision set. So miura publishes no route at all and reports the
route it gets instead (`applyServingStatus`, status.go): `Routed` mirrors the
Knative `Service`'s `RoutesReady` condition and `status.url` mirrors its
`status.url`. Two documented consequences: `triggers.http.pathPrefix` is no
longer enforced (net-istio routes the whole host), and `status.url` carries no
path suffix.

The earlier history is worth keeping because it explains the workload's labels.
Before this, the documented pattern miura used was the
`knative-local-gateway.istio-system.svc.cluster.local` hop, and it was
**abandoned**: it only works if something actually serves that `Service`.
`knative-local-gateway` selects workloads labelled `istio=ingressgateway`, and
at the time no workload carried it, so the `Service` had empty Endpoints and
every external request died there with `503 no healthy upstream` — observed live
on a `minimal` Function's fully-ready Knative `Service`. That label gap was
closed in the workload's own chart (2026-12-06): the edge gateway's pod template
now carries `istio: ingressgateway`, Knative's standard value, and every
repo-owned selector moved to `app: istio-gateway`, which those pods also carry.
Nothing depends on the hop now: net-istio's external route sends the public host
straight to the revision `Service`, and the per-Function `ALLOW` policy admits
the external host only (see below).

### Edge allow policies (AuthorizationPolicy)

`gateway.go` owns the *edge allow rule* half of a Function's networking: the
per-Function rule that lets this Function's host through whatever the edge
already enforces. It no longer owns a `Gateway` object (retired 2026-12-12
with miura's `VirtualService` — the `Gateway` serving a Function is net-istio's,
generated from the `KnativeServing` config in platform.go).
User-facing description: [docs/function.md](docs/function.md),
"Edge allow policies".

**Option A: select the gateway workload, never deploy one.** Miura
reconciles an `ALLOW` `AuthorizationPolicy`, not the `Deployment`/`Service`
that terminates connections. A real environment already runs the
upstream istio `gateway` chart's workload, and selecting it is what lets a
Function's route and its allow rule coexist with whatever else that workload
serves — one fewer workload for miura to feed, patch, expose and certificate.
The consequence to remember: the operator must be told how to *find* that
workload, hence `--default-gateway-selector` (`app=miura-gateway` by
default), which is rendered into every generated `AuthorizationPolicy`'s
`spec.selector.matchLabels` and every `RequestAuthentication`'s `spec.selector`.
It is deliberately *not* an input to the owned
`KnativeServing`'s `config-istio` `external-gateways` entry any more: net-istio
rejects a selector there and derives its ingress `Gateway`'s selector from the
backing `Service` (see "Knative platform ownership"). Getting the flag wrong
means the operator's objects attach to nothing; `GatewaySelectorLabels` rejects
an empty or malformed selector instead of falling back to `{}`, which would
select every pod in the namespace.

**The workload selected is a dedicated one (2026-12-07).** The `gateway` chart
is installed a *second* time as master-stack's `miura-gateway` dependentApp, in
its own namespace, with its own load-balancing Service, so the pods this
operator writes into serve function hosts only. The reason is not tidiness but
istio's scoping model: a `RequestAuthentication` attaches to a workload and
cannot be narrowed to a host or a listener, so on the shared edge it would read
(and reject) the standard `Authorization` bearer token of every other host that
proxy serves — the 2026-12-06 staging outage. The operator side of the bargain
is unchanged: it deploys and configures no workload, it selects the one the
stack provides. See the decision log's "Dedicated function gateway".

**Why the default selector names `app`, and `miura-gateway` rather than
`istio-gateway`.** `app` because `istio` is a single-valued label key: a pod
cannot satisfy both of the values that matter elsewhere in this repo — Knative's
`knative-local-gateway` `Service` and `Gateway` hardcode `istio=ingressgateway`
(the ingress-service default), while repo-owned Gateway objects used to select
`istio=gateway`. The repo unified on Knative's standard on 2026-12-06 (the
shared edge's pod template in master-stack carries `istio: ingressgateway`), and
the upstream `gateway` chart derives `app: <release name>`, which is why the
dedicated gateway's release name alone gives it the `app: miura-gateway` label
this operator selects by. The shared edge keeps `app: istio-gateway` for
`istio-ingress-config`'s objects; miura's own objects no longer select it.

The per-Function policy is named/placed by the existing
`--default-gateway-name`/`--default-gateway-namespace` (as
`--default-gateway-namespace` was already the namespace miura writes
generated policies in).

**Label scheme.** Objects miura creates outside a Function's own
namespace are tagged, because an owner reference is impossible for
cross-namespace objects:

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

**Only the gateway miura is configured for gets policies.** A Function that
overrides `triggers.http.gateway.name`/`.namespace` gets no managed `ALLOW`
policy: miura cannot know which workloads that Gateway selects, or what
policies they already carry, so that Function's edge access stays with
whoever owns the Gateway (`usesManagedGateway`). If such a Function
previously used the operator's gateway, its now-obsolete policy is
deleted. Note that the override no longer affects where the Function is
*routed* — net-istio binds every Function's ingress to the gateway miura's
`KnativeServing` config names — so this predicate now only answers "does
miura own this Function's edge allow rule".

**Only the external host is allowed.** `populateAuthorizationPolicy` writes a
single host into the policy's single `to[0].operation.hosts` entry: the host
`httpHost` derives. Until 2026-12-12 it also admitted
`<name>.<namespace>.svc.cluster.local`, because miura's own `VirtualService`
rewrote `Host` to that and the request looped back into the same gateway pods.
That route is gone: net-istio's external `VirtualService` sends the public host
straight to the revision `Service`, so nothing re-enters the gateway pods under
the cluster-local host and admitting it would only widen the rule. The labels,
selector, sweep and `miura.io/host` bookkeeping describe the external host only,
as before.

**Sweep instead of a finalizer.** Cleanup is label-driven and runs at
the end of every Function reconcile: list the managed policies in
`--default-gateway-namespace`, and delete any whose `(function,
namespace)` no longer resolves to a live `Function`, that has no
`triggers.http` any more, that is served by a different gateway, or whose
recorded host no longer matches its Function's
(`sweepFunctionIngressPolicies`). The reconciling Function's own policy
is skipped by name, since the informer cache may not yet reflect the
write that just happened. Policies without the function labels are left
alone — a version of miura that did not attribute them must not be
blamed for them.

Because the namespace miura writes into is the dedicated function gateway's,
repointing `--default-gateway-namespace` (back at the shared edge, or at a
previous dedicated gateway) leaves the policies in the old namespace: the sweep
is single-namespace by design, so they are left behind on purpose rather than
hunted down across the cluster — they are findable by `miura.io/managed=true`.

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
the `+kubebuilder:rbac` markers for `security.istio.io`
`authorizationpolicies` and `requestauthentications`; `platform.go` carries the
ones for
`operator.knative.dev` `knativeservings`/`knativeeventings` and for
cluster-scoped `namespaces` (get/list/watch/create, plus update/patch for the
broker-injection label `eventing.go` writes — the only namespace mutation miura
performs, and a single-key merge patch); `eventing.go` carries the ones for
`eventing.knative.dev` `triggers` and `sources.knative.dev` `pingsources`.
controller-gen cannot
scope a marker to a namespace, so these are cluster-wide grants in the
generated role; the operator only ever writes policies in
`--default-gateway-namespace`, Knative objects in
`--knative-serving-namespace`/`miura-eventing`, and Triggers/PingSources plus
that one namespace label in a Function's own namespace. There is deliberately no
`networking.istio.io` grant any more: miura creates no `VirtualService` and no
`Gateway`.

**Tests.** `gateway_test.go` covers the builders (`populateAuthorizationPolicy`,
`ingressPolicyName`), the shared host derivation (`httpHost`), the
managed-gateway predicate, and the opt-out gate. `platform_test.go` covers the
two CR shapes miura writes (including the `<serving-namespace>/<gateway>` key),
the "only miura's fields on update" rule, and the `PlatformReady`/`EventingReady`
derivation from the operator's status conditions. They are builder-level on
purpose: the repo has no
fake-client harness (its `test/` tree is hand-authored fixtures, not Go
tests), and the interesting behavior here is pure data shaping. The gate
test is the load-bearing one — it runs `reconcileIngressPolicies` with a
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
`routing_test.go` was a retirement stub and has been deleted; its host coverage
lives in `gateway_test.go` (`TestHTTPHost`) and its status coverage in
`serving_test.go` (`TestApplyServingStatus`). `serving_test.go` also pins that
`status.url`/`Routed` mirror the Knative `Service` rather than anything miura
derives. `auth_test.go` covers the JWT half (see "JWT authentication" below):
the two builders (including that a `jwtRule` carries no `fromHeaders`/`fromParams`,
i.e. the standard `Authorization` bearer header stays the client contract), the
deterministic names and their 40/63-character name bound,
the issuer/JWKS precedence (including the both-empty case and half a pair), the
DENY rule composition for groups-only, scopes-only, both and neither, the sweep's
`jwtAuthDesired`/attribution predicates, and — like the gateway gate test —
`reconcileJWTAuth` with a `nil` `Client` under `--ensure-function-gateway=false`,
which panics if the opted-out path touches the API at all.
`eventing_test.go` covers the delivery stage (see "Eventing" below): both
children's naming rules (a Trigger's hash over the broker and the key-sorted
filter, a PingSource's over `cron` + `data`, stable across a JSON round trip and
— for a PingSource — across a delivery-option change), both object shapes
including the owner reference, the merged labels and the omitted empty
`filter`/`data`/`timezone`/`contentType` keys, the sweep's staleness predicate
(another Function's child, or an unlabelled one, is never stale), all three
cases of the broker-injection decision, and `reconcileEventingDelivery` with a
`nil` `Client` on a Function whose `EventingReady` is not True.

### JWT authentication (RequestAuthentication + DENY AuthorizationPolicy)

`auth.go` owns JWT enforcement for `triggers.http.auth.mode: Jwt`. It writes two
objects per such Function, both in the dedicated function gateway's namespace
(`--default-gateway-namespace`, `miura-gateway` by default), selected by
`--default-gateway-selector`, with
the same `miura.io/managed`/`miura.io/function`/`miura.io/function-namespace`/
`miura.io/host` labels as `gateway.go`'s ALLOW policy:

| Object | Name | Job |
| --- | --- | --- |
| `RequestAuthentication` (`security.istio.io/v1`) | `miura-jwt-<function-name>-<function-namespace>` (`requestAuthenticationName`) | the *validation* rule: one `jwtRules[]` entry with the resolved `issuer`/`jwksUri` and the Function's `audiences` |
| `AuthorizationPolicy` (`action: DENY`) | `miura-jwt-deny-<function-name>-<function-namespace>` (`jwtDenyPolicyName`) | the *enforcement* rule: token required, plus claim requirements |

**Why two objects and not one.** A `RequestAuthentication` only validates a token
if one is presented; it never requires one. A policy is what turns validation into
enforcement, and it must be a `DENY` rather than extra clauses on the `ALLOW`
policy from `gateway.go`: Istio unions `ALLOW` policies, so another `ALLOW` on the
same host would let a request past a JWT clause miura's own `ALLOW` matched. `DENY`
overrides any `ALLOW` and `DENY` rules union, so each requirement is one
independent rule that can deny on its own:

1. no principal at all — `from[].source.notRequestPrincipals: ["*"]`. This covers a
   request with no token *and* one whose token failed validation (wrong issuer,
   wrong audience, bad signature, failed JWKS fetch: all of them leave no
   principal);
2. `requiredGroups` (any-of) — one rule matching when the token's `groups` claim
   carries none of the listed groups (`request.auth.claims[groups]` `notValues`);
3. `requiredScopes` (all-of) — one rule *per scope*, because clauses within a rule
   are ANDed while rules union: one rule with every scope as a `notValues` clause
   would only deny a token missing all of them.

**Token location: the standard `Authorization` header.** The `jwtRule` sets no
`fromHeaders`/`fromParams`, so istio reads and validates the ordinary
`Authorization: Bearer <token>` header — the same contract every other client of
this cluster uses, and what the Bruno collection sends. That is only sound
because these objects attach to the dedicated gateway: a `RequestAuthentication`
is workload-scoped, so on the shared edge it was parsing (and rejecting) the
bearer tokens of hosts it knows nothing about, which is the 2026-12-06 staging
outage that produced the second gateway. The custom `X-Miura-Token` header that
shipped as an interim workaround while the RA sat on the shared pods was reverted
with it — see the decision log's "Dedicated function gateway". `auth_test.go`
pins the absence of both keys so the contract cannot drift back silently.

**Audiences live in the `jwtRule`, not in the DENY policy.** Istio enforces
`jwtRules[].audiences` during authentication (“a JWT containing any of these
audiences will be accepted”), so a wrong-audience token is not a valid token at
all and is caught by rule 1. Issuer and signature checks work the same way.
Only the Function API's claim predicates (`groups`, `scope`) need explicit rules;
Istio always treats the `scope`/`permission` claims as space-delimited, so
`request.auth.claims[scope]` matches an individual scope out of the token's
space-separated list.

**The `notValues` reading, and why it is documented here.** The claim rules are
written as `notValues` clauses, i.e. the rule matches when the claim's value is not
in the list — including when the claim is absent entirely, which is the case that
matters for a token minted without a `groups`/`scope` claim (the unauthenticated
rule cannot catch it: such a token *has* a principal). That absent-claim case is
Istio's negative-match semantics rather than something the CRD can express, and
the rule set is deliberately layered so the reading is stated in one place:
`notRequestPrincipals` covers “no valid token”, the `notValues` clauses cover
“valid token, claims insufficient”, and together they deny every request that
fails either. A stricter future model (e.g. requiring a claim to be present) would
need a different object shape, not a tweak to these rules.

**Issuer/JWKS resolution.** The pair comes from
`triggers.http.auth.jwt.issuer`/`jwksUri` when the Function sets it, else from
`--default-jwt-issuer`/`--default-jwt-jwks-uri`; the two spec fields are
both-or-neither by CEL, and the operator defaults are both empty (there is no
portable correct value — the issuer must match the Authentik provider Terraform
owns). `mode: Jwt` with an incomplete effective pair writes nothing, deletes
whatever an earlier reconcile wrote, and settles at `AuthConfigured=False`,
reason `IssuerMissing` — `Ready` then reads `False` through the condition AND.
That is a settled answer rather than a reconcile error: half a pair validates
nothing, and a spec edit or an operator reinstall is what changes it.

**Cleanup and scope.** Same contract as the ALLOW policy: no owner reference (the
objects are in another namespace), deterministic names so ensure/delete need no
lookup, and a label sweep (`sweepJWTAuth`) at the end of every Function reconcile
that deletes objects whose Function is gone, no longer has `mode: Jwt`, or is
served by a different gateway. The AuthorizationPolicy sweep only considers names
carrying `jwtDenyPolicyPrefix`: the gateway namespace also holds the ALLOW
policies, which carry the identical labels and must not be judged by a JWT-only
predicate. Dropping `mode` back to `None` (or removing `triggers.http`) deletes
both objects and removes the `AuthConfigured` condition, exactly as
`applyServingStatus` removes `Routed` when `http` goes away. A Function that
overrides `triggers.http.gateway.name`/`.namespace` gets no managed auth objects
at all — `jwtAuthDesired` uses the same `usesManagedGateway` predicate as the ALLOW
policy, because miura cannot know which workloads another Gateway selects.

With `--ensure-function-gateway=false` the whole stage is a no-op before its first
API call, but a `Jwt` Function is not reported healthy for it: `AuthConfigured` is
in `Ready`'s AND for every `Jwt` spec, so `reconcileJWTAuth` sets it `False` with
reason `Failed` and a message naming the flag, and `Ready` reads `False` until the
Function's auth really is enforced by whatever owns the edge there. Setting it
`True` would claim an unauthenticated Function is fine, and leaving it unset would
wedge `Ready` with the unhelpful "has not been reconciled yet".

**Path prefix plays no part.** net-istio routes a Function's whole host to its
Knative Service (see "Routing: why miura publishes none"), so a host-scoped DENY
covers every path the Function serves. Eventing deliveries bypass the edge (they
are in-cluster), so scoping to the host is not a problem for them either.

### Eventing (Trigger / PingSource delivery)

`eventing.go` owns delivery: for every `triggers.events[]` entry one Knative
`Trigger` (`eventing.knative.dev/v1`), for every `triggers.schedules[]` entry one
`PingSource` (`sources.knative.dev/v1`), both in the Function's own namespace and
both owner-referenced to it:

| Object | Name | Spec |
| --- | --- | --- |
| `Trigger` | `<fn-name>-trigger-<hash8>` (`eventTriggerName`) | `broker` = the entry's broker; `filter.attributes` = the entry's `filter`, the whole `filter` key omitted when the map is empty; `subscriber.ref` = the Function's Knative `Service` (`knativeServiceSinkRef`) |
| `PingSource` | `<fn-name>-pingsource-<hash8>` (`eventPingSourceName`) | `schedule` = `cron`; `timezone`, `data`, `contentType` only when set; `sink.ref` = the same Knative `Service` |

**The name is the identity, and it is a content hash.** `hash8` is the first 8
hex characters of a SHA-256 over a deterministic serialization: a Trigger's
broker followed by its filter's keys in ascending order with their values
(`eventTriggerHash`, via an explicit `[]eventFilterAttribute` rather than the map,
so an encoder change cannot reorder it), a PingSource's `cron` + `data`
(`eventPingSourceHash`) — the derivation docs/function.md pins. It is the same
trick `buildJobName` uses: no status field records "last applied events", the
reconciler computes today's names and reconciles them, and a spec edit produces a
different name, i.e. a new child. Two consequences are intentional:

- PingSource *delivery options* (`timezone`, `contentType`) are not part of the
  identity, so changing one updates the object in place rather than replacing it
  — and the documented `cron` + `data` rule stays exactly what the API docs say.
  The same cron+data with two option sets is therefore one child; that is the
  "one child per distinct trigger" reading the events side has too.
- Function names are capped at 40 characters, so `<name>-pingsource-<hash8>` is at
  most 62 — inside the 63-character DNS-label limit as well as the 253-character
  object-name limit. (The build Job uses `hash10` because `-build-` is shorter
  than `-pingsource-`.)

**Write path.** `CreateOrUpdate` with `applyEventingChild`: the owner reference,
the labels merged (never replaced, so another writer's labels survive) and the
whole `spec` replaced. These objects are entirely miura's — unlike the
`KnativeServing` instance, nobody is expected to hand-edit a Trigger — and their
`status` is Knative's, never written here. Labels are `miura.io/managed=true`,
`miura.io/function`, `miura.io/function-namespace`; `miura.io/host` has no meaning
for a Trigger (it has a broker, not a Function host).

**Sweep instead of names.** A removed entry leaves a child whose name nothing
derives any more, so at the end of the stage both kinds are listed by label
(`miura.io/function` + `miura.io/function-namespace`, in the Function's namespace)
and every object whose name is not in today's desired set is deleted
(`sweepEventingChildren` + `eventingChildIsStale`). An object that does not name
this Function in its labels is never stale — it belongs to another Function or to
a miura that did not attribute its children. The owner reference on top of that is
what deletes the children of a deleted Function instantly; the sweep is what
handles a spec that merely stops asking for a delivery, and a Function that drops
`triggers.events`/`triggers.schedules` entirely runs it with an empty desired set.

**The gate is `EventingReady`, and it is the whole reason this file can exist
safely.** Eventing's CRDs are installed lazily by the platform stage and its
install is known to fail on staging, so the stage runs only when the Function's
`EventingReady` condition is True — the only cheap signal that
`eventing.knative.dev/v1` and `sources.knative.dev/v1` are actually being served.
Anything else (absent, `Installing`, `InstallFailed`) returns before the first API
call, so a broken or still-installing eventing never turns every Function's
reconcile into a `no matches for kind` error, and no `Trigger`/`PingSource` informer
is needed to notice the change (the platform watch re-reconciles every Function
when the `KnativeEventing` CR's status moves).

**Broker: one namespace label, never a `Broker` object.** Miura patches the
Function's namespace with `eventing.knative.dev/injection: enabled`
(`ensureBrokerInjection`), Knative Eventing's own request that its injection
controller create a broker named `default` there — a request that only has an
effect because miura's `KnativeEventing` instance configures the sugar namespace
selector that makes the label mean something (see the decision log's "Eventing
config" entry). `brokerInjectionDecision` is the
testable half: absent/empty → set, already `enabled` → no-op (one `GET` per
reconcile), any other value → overwrite *and log the previous value*. Two rules
that are not up for negotiation in the code:

- The label is **never removed**. Removing it makes the eventing controller delete
  the injected broker, breaking every Trigger already consuming from it —
  including other Functions' Triggers in the same namespace. So a Function that
  stops asking for events keeps the label and the broker; only its own children go.
- Only `default` is ever provisioned. Any other `broker:` name is the user's to
  create; miura knows nothing about it and does not clean it up. A missing broker
  surfaces on the `Trigger`'s own `Ready`, not on the Function.

**No new conditions, no client-side readiness mirror, no new flags.** `EventingReady`
stays exactly what `platform.go` derives from the `KnativeEventing` instance, in
the same way `PlatformReady` derives from `KnativeServing`. A child's `Ready` is
not copied onto the Function and no condition was added for delivery — the settled
choice recorded in the decision log's "Eventing delivery" entry. Eventing's version
also stays `--knative-serving-version` (`desiredKnativeEventing`), with no
`--knative-eventing-version` flag unless a real serving/eventing skew has to be
pinned. The two `spec.config` entries are constants rather than flags for the same
reason: they describe how miura asks for brokers, not where an install happens to
run (see the decision log's "Eventing config" entry).

**A failure in the stage is an ordinary reconcile error**, reported the way
`reconcileServing`'s is (return, requeue) rather than as a condition: the only
conditions this stage could write belong to the platform stage or would be the
readiness mirror ruled out above. It runs last in `doReconcile`, after serving
(the sink it references) and after auth, and before `computeReady`.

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

The edge and platform flags are the exception in the other
direction: `--ensure-function-gateway` defaults to `true` (the feature is
on unless opted out — a production-shaped edge needs an explicit allow
rule for every host), and the three gateway flags default to the dedicated
function gateway rather than the shared edge:
`--default-gateway-namespace miura-gateway`,
`--default-gateway-selector app=miura-gateway` (see "Edge allow policies" for
why the selector names `app` and not the single-valued `istio` key, and why it
is the miura gateway and not `istio-gateway`), and
`--edge-gateway-service miura-gateway.miura-gateway.svc.cluster.local` (what
net-istio turns into the ingress `Gateway`'s selector — see "Knative platform
ownership"). An environment that does not run the `miura-gateway` dependentApp
must override all three, or the operator's objects attach to nothing. The five
flags that
describe miura's own Knative control plane are
`--knative-serving-namespace`/`-name`/`-version`,
`--edge-gateway-service` and `--platform-ready-timeout` (the last one how
long startup waits for the operator to install the serving CRDs before
exiting — see "Startup order"; see "Knative platform ownership"). A deployment that
already reconciles its own edge policies for these hosts sets
`--ensure-function-gateway=false`, which makes `reconcileIngressPolicies` and
`reconcileJWTAuth` no-ops
before their first API call —
no read or write in the gateway namespace at all. It does **not** opt out of
Knative platform ownership: the `KnativeServing` instance is what Functions run
on. See "Edge allow policies" and "JWT authentication" above.

The two JWT defaults, `--default-jwt-issuer` and `--default-jwt-jwks-uri`, are
the exception in the *other* direction again: they default to empty, because
there is no portable correct value (the issuer has to match the Authentik
provider Terraform owns). `chart/values.yaml` carries placeholder values for
them in the same `manager.args` list, commented as such — a real install
overrides them with `--set-string`/`-f`. Empty plus a `mode: Jwt` Function that
sets neither field is the `AuthConfigured=False`/`IssuerMissing` case described
under "JWT authentication", not a startup failure.

The two placeholders are also **deliberately split** (2026-12-08): the issuer is
the provider's external URL (`https://iam.<domain>/application/o/<slug>/`),
because istio only string-matches it against the token's `iss` claim, while the
JWKS URI names the Authentik `Service` in-cluster
(`http://authentik-server.authentik.svc.cluster.local/application/o/<slug>/jwks/`),
because that is where the gateway pod actually fetches signing keys. The external
JWKS URL was live-broken: envoy resolved it out of its own pod through the MetalLB
wildcard path, a hairpin that never arrives, and authentik logged zero `/jwks/`
requests across a full matrix run while every minted token was 401-rejected. `http`
in-cluster is intentional (mesh traffic, no extra TLS hop). Changing the chart
does not touch a live `RequestAuthentication` on its own — the pair is rendered
into it on the operator's next reconcile, so a stale `jwksUri` on a running
cluster is an operator redeploy away, not an operator code change.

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
- **Miura needs the `operator.knative.dev` CRDs to exist.** Its very first
  reconcile writes a `KnativeServing` (platform.go), so a cluster without the
  knative-operator installed fails every Function reconcile with a
  "no matches for kind" error rather than degrading. That is the contract's
  first prerequisite, not a bug — but it is why nothing else may be expected to
  create that CR for miura. Since the bootstrap moved ahead of
  `manager.Start()`, this now fails *earlier and more legibly*: startup waits
  (bounded by `--platform-ready-timeout`) for that CRD and then for the serving
  CRDs it leads to, and exits naming the operator. See "Startup order".
- **`miura-serving` is not migrated from anywhere.** A cluster that still has
  the retired chart's `knative-serving`/`knative-eventing` CRs has *two* Knative
  instances; miura never adopts, edits or deletes them. Delete them (or recreate
  the cluster) — see "Knative platform ownership".
- **The Knative Service is only written while `PlatformReady` is True.** A
  Function that has built an image but sits at `Ready=False` with reason
  `Installing` is expected behavior during an install, not a serving bug:
  builds keep running, and `Routed`/`status.url` stay unset until the platform is
  ready and net-istio has reported on the Service.
