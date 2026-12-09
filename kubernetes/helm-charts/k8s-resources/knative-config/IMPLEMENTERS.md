# knative-config — Implementers

**Retired 2026-12-12. This chart renders nothing.** Miura owns the Knative
control plane now: `kubernetes/operators/operators/miura/internal/controller/platform.go`
creates and reconciles the `KnativeServing` (and, lazily, `KnativeEventing`)
custom resources, and its `IMPLEMENTERS.md` decision log entry "Knative platform
ownership" records why the chart was retired, the single-writer rule on
`spec.config`, and the shared-`istio-system`-names caveat that comes with
net-istio.

See the [root IMPLEMENTERS.md](../../../../IMPLEMENTERS.md) for the repo-wide
convention, and
[kubernetes/helm-charts/IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the shared
chart conventions.

## What is left, and what replaced it

| Formerly here | Now |
| --- | --- |
| `KnativeServing`/`KnativeEventing` CRs from `templates/main.yaml`, gated on `knative-serving.enabled`/`knative-eventing.enabled` | Miura's `internal/controller/platform.go`, configured by `--knative-serving-version`/`-name`/`-namespace`, `--default-domain`, `--default-gateway-selector` and `--edge-gateway-service`. Eventing is installed on demand, the first time a `Function` sets `triggers.events` or `triggers.schedules`. |
| the `knative-serving`/`knative-eventing` `Namespace`s from `templates/namespace.yaml` | Namespaces `miura-serving`/`miura-eventing`, created by `platform.go` with the same `istio.io/injection-policy: "disabled"` annotation. |
| `values.yaml`'s `version` + two `enabled` flags | operator flags on miura's manager (see `operators/miura/chart/values.yaml`). |

The **knative operator** is unchanged and still an environment prerequisite: the
`knative` app in
[`master-stack/values.yaml`](../master-stack/values.yaml), installed into a
`knative` namespace no chart here defines (ArgoCD's `CreateNamespace=true`
creates it, which is why the Kyverno exclude-list entry below is its only
sidecar-injection protection).

## Why the control plane must not be sidecar-injected

This is the reason the retired chart existed at all, and it still applies to the
namespaces miura creates. Both carry the annotation
`istio.io/injection-policy: "disabled"`, and both are named in the
`default-istio-injection` Kyverno ClusterPolicy's exclude list
([k8s-resources/kyverno-policies](../kyverno-policies/templates/istio-namespace-labeler.yaml)).
Without one of those, that policy labels every namespace
`istio-injection: enabled`, and every pod created in it gets an `istio-proxy`
sidecar.

Why this matters: kube-apiserver dials a control plane's admission webhooks
directly — `knative-serving/webhook` and `net-istio-webhook`, Service port 443
-> targetPort 8443. That TLS stream does not survive passthrough through an
injected sidecar, so admission fails and, among other things, every Knative
revision `Deployment` creation is rejected. Observed live: the webhook
container logging `http: TLS handshake error ... EOF` while kube-apiserver
reported `failed calling webhook ...: EOF` for every revision, leaving all
Knative Services `Ready=Unknown/RevisionMissing` with no revision pods.
net-istio's own `PeerAuthentication`s (`portLevelMtls: 8443` `PERMISSIVE`) do
not help: the sidecar breaks the connection before any mTLS policy applies.

mTLS impact is accepted: nothing in the Knative control plane requires
sidecar-mediated mTLS, and revision pods run in the function's own namespace
(still injected), so function traffic stays in the mesh.

Deliberately *not* used: a hard `istio-injection: "disabled"` label. The
policy's patch is `+(istio-injection): enabled` (strategic-merge overwrite), so
it would fight that label if the exclude list ever regressed.

## Gotchas

- **These manifests do not remove an existing `istio-injection: enabled`
  label.** Neither the annotation nor the exclude list un-labels a namespace
  that was already labelled (Kyverno only stops *adding* the label), and pods
  that already exist keep their sidecars. On such a cluster, removing the
  label and restarting the affected webhook deployments is a manual step. The
  namespaces miura now creates inherit the problem: a `miura-serving` that
  already exists and is labelled is left alone (`ensureNamespace` does not
  reconcile an existing namespace's metadata).
- **A leftover `knative-serving`/`knative-eventing` CR from this chart is not
  cleaned up by miura.** Miura writes its own `miura-serving` instance and
  never touches `knative-serving`; two net-istio-based instances in one cluster
  collide on the fixed-name `knative-local-gateway` plumbing in `istio-system`
  (see miura's `IMPLEMENTERS.md`). Delete the old CRs — a cluster recreate does
  it for you.
- **This directory should be deleted.** It is a comment-only stub because the
  dispatch that retired it could not delete files; `Chart.yaml`, `Chart.lock`
  and `README.md` remain so `helm lint` still has a valid chart to look at.
