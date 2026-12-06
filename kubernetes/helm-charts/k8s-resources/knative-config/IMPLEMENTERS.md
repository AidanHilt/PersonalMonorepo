# knative-config — Implementers

The `Namespace`s and Knative operator custom resources of the Knative
control plane.

See the [root IMPLEMENTERS.md](../../../../IMPLEMENTERS.md) for the repo-wide
convention, and
[kubernetes/helm-charts/IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the
shared chart conventions.

## Overview

The chart renders three kinds of object and nothing else:

| File | Renders | Gated on |
| --- | --- | --- |
| `templates/namespace.yaml` | the `knative-serving` and `knative-eventing` `Namespace`s | nothing (always rendered) |
| `templates/main.yaml` | a `KnativeServing` / `KnativeEventing` (`operator.knative.dev/v1beta1`) | `knative-serving.enabled` / `knative-eventing.enabled` |

`values.yaml` holds the `version` (the Knative release the operator installs)
and the two `enabled` flags. The Knative **operator** itself is a separate app
(`knative` in `master-stack/values.yaml`, chart `knative-operator`), deployed
into a `knative` namespace that this chart does not define — see "The `knative`
namespace is not defined here".

`master-stack` renders this chart with `destinationNamespace: ""` (its objects
are cluster-scoped/self-namespaced) and `defaultValues` that turn both CRs on.
`kubeconform` has no Knative CRD schemas, which is why the CRs are gated on
explicit `enabled` flags rather than validated — the comment in
`master-stack/values.yaml` says the same thing.

## Istio sidecar injection is deliberately blocked here

Both namespaces carry the annotation `istio.io/injection-policy: "disabled"`,
and all three knative namespaces are named in the `default-istio-injection`
Kyverno ClusterPolicy's exclude list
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

Two mechanisms are set on purpose, and neither is redundant:

- the **annotation** is the policy's designed per-namespace opt-out and
  records the intent in the manifest itself;
- the **exclude-list entry** keeps the namespaces unlabelled even when the
  annotation is missing — on an existing namespace that is already labelled,
  or on one with no manifest (see below).

Deliberately *not* used: a hard `istio-injection: "disabled"` label. The
policy's patch is `+(istio-injection): enabled` (strategic-merge overwrite), so
it would fight that label if the exclude list ever regressed.

## The `knative` namespace is not defined here

`knative-serving` and `knative-eventing` are the only namespaces this chart
creates. The `knative` namespace (the operator's, from `master-stack`'s
`knative.destinationNamespace`) has **no repo-defined `Namespace` manifest**
anywhere in this repository — ArgoCD creates it via the `CreateNamespace=true`
sync option — so it cannot carry the opt-out annotation, and its protection
comes from the Kyverno exclude-list entry alone. Its operator deployments
already set `sidecar.istio.io/inject: "false"` upstream.

## Making changes

- Change the Knative version, or toggle eventing: edit `values.yaml` **and**
  the `defaultValues` copy in
  [`master-stack/values.yaml`](../master-stack/values.yaml) (master-stack's
  copy is what ArgoCD actually renders with).
- Add a namespace here: add it to `templates/namespace.yaml` with the
  `istio.io/injection-policy: "disabled"` annotation **and** to the exclude
  list in
  [`istio-namespace-labeler.yaml`](../kyverno-policies/templates/istio-namespace-labeler.yaml).

## Gotchas

- **These manifests do not remove an existing `istio-injection: enabled`
  label.** Neither the annotation nor the exclude list un-labels a namespace
  that was already labelled (Kyverno only stops *adding* the label), and pods
  that already exist keep their sidecars. On such a cluster, removing the
  label and restarting the affected webhook deployments is a manual step.
- **`helm lint` is the only check.** There is no kubeconform coverage of the
  Knative CRs (no CRD schemas), so a bad `spec` reaches the operator before
  anything notices.
