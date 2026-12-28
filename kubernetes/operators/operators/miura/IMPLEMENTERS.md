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
- **`br-defaults.default-br-config`** — the template a `Broker` with no
  template of its own is created from, i.e. its channel. The dotted name is a
  `spec.config` key plus a data key inside the ConfigMap that key names: the
  operator writes `spec.config[key]` as the data of the ConfigMap named
  `config-<key>`, so the first half is `br-defaults`, not `br`. With `br` the
  operator consulted a `config-br` that no eventing manifest ships and silently
  left `config-br-defaults` untouched, so every `Broker` failed
  `Ready=False`/`ChannelTemplateFailed` until the key was corrected (live,
  2026-12-08). The knative-operator applies `config-br-defaults` from its static
  manifest verbatim, and that manifest names namespace `knative-eventing` for the
  channel ConfigMap (`config-br-default-channel`). Nothing lives there under
  miura's dedicated eventing instance — eventing, and that ConfigMap with it, is
  installed into `miura-eventing` — so a Broker created from the untouched
  default would point its channel at a ConfigMap in a namespace that does not
  exist. Miura writes the operator's own block with only the namespace corrected,
  so the broker class (`MTChannelBasedBroker`, the in-memory channel) stays the
  operator's choice.

Why on the CR miura owns, rather than patching the two ConfigMaps itself: the
operator is their writer (it applies them from its manifests and would revert a
direct edit), while `spec.config` is the one interface it offers for changing
them — and the interface miura already uses for the serving instance. Both values
are string leaves for the same reason every serving `spec.config` value is (see
"Knative platform ownership" above). Nothing else about eventing is asserted:
`config-features` and the rest stay operator-managed, and the version stays
`--knative-serving-version`.

**Build result via ConfigMap handoff (2026-12-13).** A build's image
reference is recorded by the build Pod itself, into a ConfigMap named after the
build `Job`, and read back from there — not out of the build container's
`/dev/termination-log`. The principle, settled with the user and not up for
renegotiation: **an object's status plus a persisted object it names is the
source of truth for a build result; Pod logs and terminated containers'
messages never are.**

The trigger was a live cluster property, not a taste: the staging cluster has an
external, event-less sweeper that deletes completed Pods within minutes
(observed 2026-12-08 — every completed Pod gone, including the knative-operator's
own migration Jobs, with no events, cleanup policies or node pressure). A
termination message lives on the terminated container in the Pod, so every build
whose Pod was swept before miura's 5s poll looked at it reported `Job`
`Complete` with nothing to read. The old code then had no honest answer: it
called a build that had succeeded `Failed` ("build job succeeded but its image
could not be read") and requeued forever. No read-failure handling can fix that,
which is why the mechanism was replaced rather than its error path.

What was deliberately *not* chosen: a tag-based `status.image` (the digest is
the point — it is what makes the reference an immutable identity), and a
registry-side digest lookup (miura would have to resolve `<registry>/<repo>:tag`
back to a digest through the registry's own API, per registry flavour, with the
push credentials, for information the build already had in hand). Both were on
the table and both lose either the digest or the race-immune property.

The handoff is race-immune to the sweeper *and* to `ttlSecondsAfterFinished`
(600s): by the time either removes the Pod or the Job, the digest is in the
ConfigMap, and by the time the ConfigMap is collected with the Job the digest is
in `status.image`/`status.builds[]`. A missing ConfigMap is reported as a wait
(`ResultNotRecorded`, backoff) rather than as a failure, because "the Job
succeeded and the result is not persisted yet" and "the build failed" are
different things and the old code could not tell them apart. The Pod's one API
write rides on a namespace-scoped `miura-build` ServiceAccount with a Role
granting exactly `create` on `configmaps` and `get` on `jobs`; one shared set per
namespace is enough because the Pod carries no secret beyond the image digest.
See "Build Job design" above for the mechanics and the deployment note about
pre-existing old-shape Jobs.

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

**Custom-host routing via `serving.knative.dev/v1beta1` DomainMapping.**
Since the 2026-12-12 VirtualService retirement, miura authors no route: it
relies on net-istio's generated ingress for the one host Knative derives
(`<name>.<--default-domain>`). A `spec.triggers.http.hostname` that differed
from that was admitted by the edge ALLOW policy and routed by nothing —
observed live as the funcrepo-generated `hola` answering 404, since
funcrepo-derived hostnames made overrides load-bearing. domainmapping.go
fixes it inside the knative object model, not with an Istio object: miura
reconciles a Knative `DomainMapping` per Function whose effective hostname
differs from the derived route host (with `--default-domain` empty, any
hostname), names it the hostname itself (the API requires the mapping's
name to BE the fqdn it serves), and net-istio generates the mapping's
ingress from the same gateways — routing ownership stays net-istio, there
is still no miura-authored VirtualService. It runs inside
`reconcileServing` (it binds exactly the Service that stage writes, and
inherits its built-image gate), is owner-referenced and label-swept like
the eventing children, and is deliberately NOT gated on
`--ensure-function-gateway`: that flag owns only gateway-namespace edge
objects, while a mapping is serving-plane, in the Function's namespace.
Miura also reconciles the mapping's claim gate — the cluster-scoped
`ClusterDomainClaim` named the fqdn is ensured (create-only, never-adopt)
before the mapping and swept after the hostname stops being effective,
because this install's net-istio webhook carries no
`AUTOCREATE_CLUSTER_DOMAIN_CLAIMS` (the knative-operator applies its static
manifests verbatim — the config-br-defaults precedent), so nothing else
ever creates the claim and every `DomainMapping` would stay
`DomainAlreadyClaimed`.
status.go folds the mapping's `Ready` into the existing `Routed` condition
(both RoutesReady and, when a mapping exists, mapping-Ready must be True;
same `Configured`/`Failed`/`NotReady` reasons, no new condition type) and
moves `status.url` to the custom host once the mapping is `Ready`.
TLS stays out: the Function API has no certificate field.

**FunctionRepository.** A `funcrepo` turns a git repository's directory
layout into managed `Function`s: its reconcile resolves `source.ref`
in-process with the same `lsRemote` machinery, lists the layout through a
clone Job (the build Job's ConfigMap handoff, the shared `miura-build`
identity, `ttlSecondsAfterFinished` and the stale-ConfigMap sweep — the
bundle rides as ONE ConfigMap data value, since ConfigMap keys forbid `/`),
validates the whole layout atomically, and applies/prunes the generated
Functions with no finalizer; the drift trigger is a label-selected watch on
`Function`s, and the revert is the refreshed `status.functions[]` entry of
the re-apply. The layout rules — scan root, defaults cascade, field
ownership, naming, hostname derivation — live in `internal/funcrepo` as
pure, table-tested logic (the controller only orchestrates it), and
[docs/funcrepo.md](docs/funcrepo.md) is the authoritative spec: validation
is the whole layout in one `Synced=False` message, never a partial sync,
and a funcrepo never adopts a name another funcrepo or a user already
owns in the namespace.

**Triggerless cluster-local Functions are a future enhancement.** The
`triggers` level requires at least one of `http`, `events` or `schedules`
(CEL-enforced), so a Function whose only caller is another in-cluster client
still has to declare a trigger nothing uses. `functions/restore-decision` is
that case today: the Kyverno `pvc-auto-restore` policy is its only caller, so
it declares one daily `schedules` entry as a placeholder and its HTTP server
acknowledges a delivery without running a decision. The shape a real fix would
take is a cluster-local Function with no trigger at all — `triggers` optional
when nothing is wanted, the Knative Service still created with
`networking.knative.dev/visibility: cluster-local` and no `PingSource`/
`Trigger` children — which is strictly a relaxation of the existing CEL rule
plus the empty-trigger arm of the child sweep, not a new routing model. It is
deliberately not part of this round: the placeholder tick costs one no-op
delivery a day, while an API relaxation is a versioned change to a schema the
funcrepo validates as a whole.
