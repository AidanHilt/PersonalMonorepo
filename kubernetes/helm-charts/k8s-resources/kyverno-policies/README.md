# kyverno-policies

Kyverno policies that every cluster running this repository applies through the
`master-stack` chart's `kyverno-policies` dependentApp (so they are installed
whenever `kyverno.enabled` is set for that cluster). Two independent policy
sets:

| Source | Policy resources | Effect |
| --- | --- | --- |
| `templates/istio-namespace-labeler.yaml` | `MutatingPolicy/default-istio-injection` | labels new namespaces `istio-injection: enabled`, except excluded names and opted-out namespaces |
| `templates/nvidia-request.yaml` | `ValidatingPolicy/block-nvidia-direct-access-pods`, `ValidatingPolicy/block-nvidia-direct-access-workloads` | denies direct GPU access unless a container carries an `nvidia.com/gpu: 1` limit |

They target Kyverno 1.20 (chart `3.10.0`, pinned in
[`master-stack/values.yaml`](../master-stack/values.yaml)) and are written in
the CEL policy types (`policies.kyverno.io/v1`: `MutatingPolicy`,
`ValidatingPolicy`). Kyverno 1.20 does not execute the legacy
`kyverno.io/v1` `ClusterPolicy` resources this chart used to ship.

`values.yaml` gates only the injection policy: set
`istio-namespace-labeler.enabled: false` in a cluster's `master-stack` values
override to stop labelling namespaces. The GPU policies are always rendered.

## Sidecar injection contract

Every namespace a chart here creates is labelled `istio-injection: enabled`, and
pods in it get an `istio-proxy` sidecar. A namespace that must **not** be
injected has two designed opt-outs, and the convention is to use both:

- the namespace's name in the policy's exclude list
  (`templates/istio-namespace-labeler.yaml`), and
- the `istio.io/injection-policy: "disabled"` annotation on the `Namespace`.

Namespaces created outside a chart here — ArgoCD's `CreateNamespace=true`
namespaces, and the ones operators create — can only rely on the exclude list.
The exclude list is also the reason control-plane namespaces stay
uninjected: kube-apiserver dials their admission webhooks directly (port 443 →
targetPort 8443) and that TLS stream does not survive passthrough through an
injected sidecar, so every admission call to an injected control plane fails.

An existing `istio-injection` label is never overwritten — the policy adds the
label only when the namespace does not already carry the key.

## GPU access contract

Direct GPU access — the `nvidia` RuntimeClass, or an `NVIDIA_VISIBLE_DEVICES`
environment variable — is denied unless **a** container in the pod declares
`resources.limits["nvidia.com/gpu"]: 1`. Any other limit value (including `2`)
is denied, and `requests` are not consulted. Both policies exempt the `nvidia`
namespace.

The two resources exist because CEL expressions are typed per resource, so the
pod-level paths (`spec.containers`, `spec.runtimeClassName`) and the pod-template
paths (`spec.template.spec.containers`,
`spec.template.spec.runtimeClassName`) cannot live in one policy:

- `block-nvidia-direct-access-pods` matches `v1/pods`.
- `block-nvidia-direct-access-workloads` matches
  `apps/v1` deployments, statefulsets, daemonsets and replicasets, plus
  `batch/v1` jobs.

`CronJob` is deliberately **not** matched. The previous `ClusterPolicy` listed
it, but neither of its object paths resolved below
`spec.jobTemplate.spec.template`. The one legacy shape probed on staging — a
`batch/v1` CronJob in `default` with `runtimeClassName: nvidia` and
`NVIDIA_VISIBLE_DEVICES: all`, at a server-side dry run — was admitted, while
the equivalent `Pod` was denied, so that shape never had an effect. One probe of
one shape does not establish that no CronJob was ever denied; this chart
removes the question instead, by leaving `cronjobs` out of `matchConstraints`
and rendering `spec.autogen.podControllers.controllers: []` on the pods policy.
Without that empty list Kyverno derives pod-controller rules from the `pods`
match, which denied the tested CronJob under the 1.20 CLI although the workload
policy skips it. Init containers are likewise ignored, as before.

The autogeneration switch is an **empty controller list**, not a boolean. The
`policies.kyverno.io/v1` `ValidatingPolicy` schema declares only
`spec.autogen.podControllers.controllers`, a list of controller kinds, so an
`enabled: false` key there is not in the schema and the API server prunes it as
soon as the object is stored. The chart rendered exactly that key at first, and
the live pods policy stored `spec.autogen.podControllers` as an empty mapping:
the pruned key was gone and no controller list replaced it. Under
`ServerSideDiff=true` ArgoCD then diffed, on every refresh, the field the
cluster would never keep. Probed on staging 2026-12-20 against Kyverno 1.20.0
(`policies.kyverno.io/v1`): a server dry run and the stored object both keep
`podControllers: {controllers: []}`, and a ready, deliberately never-matching
policy carrying that list reports `status.autogen` with no configs. On this API
version an empty list therefore means "autogenerate for no controller kind".

## Migration / recreate note

Moving to this chart version means moving to Kyverno 1.20, which stops
executing legacy `ClusterPolicy` resources. Pin and policies therefore have to
land **together** and against a **recreated** environment (or a separately
reviewed in-place migration): an in-place upgrade that keeps the legacy
policies leaves the cluster running with no policies at all — no namespace
labelling, and no GPU restrictions.

Kyverno 1.20 supports Kubernetes 1.34–1.37. Check a cluster's version before
applying; staging runs v1.34.11+rke2r1, the other environments' versions are not
pinned in this repository (they follow the `rke2` package from nixpkgs).

The CSI restore policy is deliberately **not** part of this chart.

## Tests

`tests/cases.yaml` declares one expectation per fixture in `tests/resources/`,
and `tests/run.sh` asserts them against the chart rendered by `helm template`:

```sh
bash tests/run.sh
```

It needs `helm`, `kyverno`, `yq` and `jq` on `PATH`; `HELM` and `KYVERNO` select
other binaries. Each case names the policy that must decide its fixture, and
one outcome — `mutate`, `unchanged`, `allow`, `deny` or `unmatched`. Every
fixture runs with `kyverno apply --explain`, so a case passes only on that
policy's trace for it: a `scope` line putting the fixture inside or outside
`matchConstraints`, and a `PASS`, `FAIL` or `SKIP` verdict. The
`Applying N policy rule(s)` header counts the policies the CLI loaded, not the
ones that matched, so it only proves the set loaded — a manifest the CLI
rejects loads no policies and no fixtures. Mutation cases assert the labels on
the resource block `kyverno apply` echoes, and a control run applies the whole
fixture set in one invocation, requiring every rendered policy to match at
least one fixture and the run to exit non-zero. Every case declares all seven
keys — `resource`, `expect`, `policy`, `notMatched`, `contains`, `notContains`,
`mutated` — and the case set must name exactly the fixtures in
`tests/resources/`. A malformed entry is an error rather than text to match, so
a value that is not a string in `notMatched`, `contains`, `notContains` or
`mutated` stops the run before anything is applied.

| Fixture | Policy | Expected |
| --- | --- | --- |
| `namespace-default.yaml` | `default-istio-injection` | mutated: `istio-injection: enabled` added |
| `namespace-existing-unrelated-label.yaml` | `default-istio-injection` | mutated: label added, `team: demo` kept |
| `namespace-existing-istio-label.yaml` | `default-istio-injection` | unchanged (`disabled` kept) |
| `namespace-excluded-name.yaml` | `default-istio-injection` | unchanged (`vault` is excluded) |
| `namespace-excluded-kube-prefix.yaml` | `default-istio-injection` | unchanged (`kube-*` is excluded) |
| `namespace-annotation-opt-out.yaml` | `default-istio-injection` | unchanged (annotation opt-out) |
| `pod-runtimeclass-denied.yaml` | `block-nvidia-direct-access-pods` | denied |
| `pod-runtimeclass-allowed.yaml` | `block-nvidia-direct-access-pods` | allowed |
| `pod-runtimeclass-two-gpu-limit-denied.yaml` | `block-nvidia-direct-access-pods` | denied |
| `pod-visible-devices-denied.yaml` | `block-nvidia-direct-access-pods` | denied |
| `pod-visible-devices-allowed.yaml` | `block-nvidia-direct-access-pods` | allowed |
| `pod-nvidia-namespace-exempt.yaml` | `block-nvidia-direct-access-pods` | allowed |
| `deployment-runtimeclass-denied.yaml` | `block-nvidia-direct-access-workloads` | denied |
| `deployment-runtimeclass-allowed.yaml` | `block-nvidia-direct-access-workloads` | allowed |
| `cronjob-pod-template-unmatched.yaml` | `block-nvidia-direct-access-workloads` | allowed (neither policy matches it) |

Offline runs use `kyverno 1.20.0` (nixpkgs `07b383c`). The suite's last full
run passed all 15 cases (host command 004, candidate
`aebeed7cb0624606c6fa72b386b46582beeb5920`), over the revision that fixed the
rendered-field assertion (a `yq` blank line, and every `yq` result now drops
blank lines) and the quoted `notContains` items — unquoted
`- istio-injection: enabled` parses as a YAML mapping, `jq` then prints a
multi-line object, and the runner matches `{` and `}` as forbidden substrings.
A non-string in `notMatched`, `contains`, `notContains` or `mutated` is a hard
error, so that class of mistake cannot come back as a passing run. The run
above is this revision, which changes one rendered field — `controllers: []`
in place of the `enabled: false` switch — and leaves the fixtures and their
expectations alone.

An offline pass is not a statement about the live cluster. `kyverno apply`
reasons over the rendered manifests; the API server decides what is admitted and
stored. The `enabled: false` switch passed the whole suite and was still wrong
in exactly that gap, which is what produced the pruned-key diff described under
"GPU access contract". The staging probes behind the empty-list form are the
only live evidence recorded here; re-running this suite against the pinned CLI,
and the remaining live checks, are separate steps.

Not established by the offline suite:

- that the cluster's Kyverno serves `policies.kyverno.io/v1` (fall back to the
  beta API group if it does not); staging is the one cluster probed,
- the verdict `kyverno apply --explain` reports for an applied `MutatingPolicy`;
  the mutation cases accept `PASS` or `SKIP` and decide on the mutated labels,
- the `string(...)` comparison of a `resource.Quantity` limit used to detect
  `nvidia.com/gpu: 1`,
- the resulting labels of the `unchanged` namespace fixtures. `kyverno apply`
  has not been observed to echo a resource whose mutation patches nothing, so
  those cases assert the policy's `--explain` scope for the fixture and that
  the output never carries `istio-injection: enabled` — not the labels of a
  rendered resource.
- that the stored pods policy autogenerates no controller rules. The staging
  probe above used a copy of the policy pinned to match nothing; the chart's own
  policy is a different object, and what it generates live is checked against
  the cluster, not here.
