# kyverno-policies

Kyverno policies that every cluster running this repository applies through the
`master-stack` chart's `kyverno-policies` dependentApp (so they are installed
whenever `kyverno.enabled` is set for that cluster). Three independent policy
sets:

| Source | Policy resources | Effect |
| --- | --- | --- |
| `templates/istio-namespace-labeler.yaml` | `MutatingPolicy/default-istio-injection` | labels new namespaces `istio-injection: enabled`, except excluded names and opted-out namespaces |
| `templates/nvidia-request.yaml` | `ValidatingPolicy/block-nvidia-direct-access-pods`, `ValidatingPolicy/block-nvidia-direct-access-workloads` | denies direct GPU access unless a container carries an `nvidia.com/gpu: 1` limit |
| `templates/pvc-auto-restore.yaml` | `MutatingPolicy/pvc-auto-restore` | binds a re-created claim to the CSI snapshot of its previous volume, or refuses the create (see "PVC auto-restore contract") |

They target Kyverno 1.20 (chart `3.10.0`, pinned in
[`master-stack/values.yaml`](../master-stack/values.yaml)) and are written in
the CEL policy types (`policies.kyverno.io/v1`: `MutatingPolicy`,
`ValidatingPolicy`). Kyverno 1.20 does not execute the legacy
`kyverno.io/v1` `ClusterPolicy` resources this chart used to ship.

`values.yaml` gates two of the three sets: set `istio-namespace-labeler.enabled:
false` in a cluster's `master-stack` values override to stop labelling namespaces,
and `pvc-auto-restore.enabled: true` to turn automatic restore on (see "PVC
auto-restore contract"). The GPU policies are always rendered.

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
`restore-audit` is the one exclusion that is not a control plane: it is
`k8s-resources/pvc-restore-audit`, whose pod should not have a second container
holding its claim and its host-mounted ledger.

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

## PVC auto-restore contract

`MutatingPolicy/pvc-auto-restore` (values `pvc-auto-restore.*`, **off by default**)
is the admission half of the CSI restore path. It matches `CREATE` on
`v1/persistentvolumeclaims` in any namespace and makes one HTTP call per create to
the cluster-local `restore-decision` Function (values `pvc-auto-restore.endpoint`,
`http://restore-decision.miura.svc.cluster.local/decide`). Everything that decides
is behind that call: the Function resolves the claim's Longhorn storage class, reads
the environment's restore index from the backup plane, selects the newest backup
whose metadata still exists, and validates the prepared
`VolumeSnapshot`/`VolumeSnapshotContent` pair against the cluster as it is at that
moment. The policy only asks, validates the answer, and patches or refuses.

What the four answers mean:

| Answer | What the policy does |
| --- | --- |
| `fresh` | no patch: the claim is created untouched. The response must hold exactly two members — `action` and the `statusCode` Kyverno adds — and nothing else |
| `restore` | patches `spec.dataSource` to `snapshot.storage.k8s.io/VolumeSnapshot` named by the answer, after checking the response holds exactly four members — `action`, `namespace`, `snapshot` and `statusCode` — with the three strings in the claim's own namespace and a non-empty, at-most-253-character DNS subdomain snapshot name. A fifth member is refused |
| `deny` | refuses the create |
| any other status than 200 | refuses the create, whatever the action says |
| anything else, or no answer at all | refuses the create |

The call is `http.Post(url, payload, headers)`: the payload is the JSON object
`{namespace, claim, storageClassName, storageClassSpecified}` and the response is
the decoded object `http.Post` returns — there is no `.body` member to read. The
payload is one homogeneous string map, because a map literal with a boolean in it is
rejected before the policy is stored, so `storageClassSpecified` is sent as the
string `"true"` or `"false"` and the Function requires exactly that form (the only
place the bool exists). Every string the policy compares or patches is cast with
`string(...)`, and every field it reads is type-checked first, so a
dynamically-typed answer cannot reach a patch by accident.

The answer is not the response body alone. `http.Post` decodes a JSON body into an
object and Kyverno's HTTP library adds a `statusCode` member to that object, so what
a policy reads for a `{"action":"fresh"}` body is
`{"action":"fresh","statusCode":200}`. That is the `executeRequest` helper in
[`kyverno/sdk`'s `extensions/cel/libs/http/http.go`](https://github.com/kyverno/sdk/blob/ec436f305bf4/extensions/cel/libs/http/http.go),
which the `kyverno:v1.20.0` image pinned in `master-stack` runs. Every shape check
therefore counts that member: `fresh` is exactly two, `restore` exactly four, and
both accepted branches require `statusCode == 200` before they look at the action.
An answer with a missing or non-`int` `statusCode`, an answer with one member more or
fewer than its action allows, and an answer with any other status is refused rather
than read as the action it names. Counting the Function's own members instead — one
for `fresh`, three for `restore` — refused both actions on staging: the Function
answered `HTTP 200 {"action":"fresh"}` and the policy denied the create with
`type conversion error from 'string' to 'int'`, its refusal branch,
recorded in host command 057 on 2026-12-28.

The two bypasses short-circuit before the call rather than synthesizing an answer, so
they are never validated as a response and never reach the status check.

Guarantees that are worth reading the expression for:

- **An existing source is preserved.** A claim that already carries `spec.dataSource`
  or `spec.dataSourceRef` is not patched, whoever wrote it: the policy never
  removes, replaces or overrides a source. What it does not do is re-verify that
  source, so a *later* mutating webhook that removes or replaces this policy's own
  patch is outside its control. Webhook ordering is a cluster property: this policy
  assumes every other source-mutating webhook either does not touch a claim's source
  or is trusted to do what it says.
- **One opt-out, matched exactly:** the label `miura.io/auto-restore: "false"`. No
  annotation opts out, no other value does, and there is no implicit exemption —
  including for CloudNativePG: a CNPG-owned claim is decided like any other.
- **No annotation is trusted.** There is no decision annotation, no cached index and
  no way for a caller to answer the question by writing a field: the only input the
  Function reads is the namespace, the claim name and the claim's own storage-class
  field.
- **Fail-closed is a CEL runtime error.** A `MutatingPolicy` has no deny verb, so
  `failurePolicy: Fail` and an evaluation error are the refusal: a `deny` answer, a
  malformed or unrecognised answer, a network failure, a timeout and an evaluation
  error all end in the same refusal instead of an unpatched create. An unpatched
  create would provision an empty volume over data that exists. The refusal is
  raised by converting the claim's own name to an integer inside a patch value,
  which cannot succeed and cannot be folded away: a constant error expression is
  rejected when the policy is written, so the failing value has to be computed from
  the request.
- **Bounded.** The Function's own decision deadline is 8s and its Knative
  `runtime.timeout` is 10s, both under Kyverno's webhook timeout. A slow backup
  plane therefore refuses the create rather than stalling kube-apiserver.

This is a staging activation, and it can block PVC creates in staging: it is on in
`staging-cluster` only, while every other environment keeps the chart default
(`enabled: false`). To turn it off, set `pvc-auto-restore.enabled: false` in that
cluster's `master-stack` values (`kubernetes/argocd/configuration-data/<cluster>/master-stack.yaml`,
under `kyverno.dependentApps.kyverno-policies.defaultValues`) and let ArgoCD prune
the policy; the Function it calls stays installed and answers nothing.

Nothing here is a bootstrap or a cluster-replacement mechanism: it decides about a
claim that is being **re-created on a cluster that already has the index and the
prepared pair**, and a cluster rebuilt from backups is still the documented runbook.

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
- the CEL the `pvc-auto-restore` policy depends on: `type(...) == string`,
  `type(...) == int` for the injected `statusCode`, the `statusCode == 200` guards,
  the `answer.size()` shape checks, and the `snapshot.matches(...)` DNS-subdomain
  test that a `restore` answer has to pass. All are standard CEL on cel-go, and none
  has run on a Kyverno 1.20 server beyond the dry-run type check recorded under
  "Rendered policy check".
- the resulting labels of the `unchanged` namespace fixtures. `kyverno apply`
  has not been observed to echo a resource whose mutation patches nothing, so
  those cases assert the policy's `--explain` scope for the fixture and that
  the output never carries `istio-injection: enabled` — not the labels of a
  rendered resource.
- that the stored pods policy autogenerates no controller rules. The staging
  probe above used a copy of the policy pinned to match nothing; the chart's own
  policy is a different object, and what it generates live is checked against
  the cluster, not here.
- anything about `MutatingPolicy/pvc-auto-restore`. It is off by default, so
  `helm template` in this suite does not render it and no fixture reaches it; with
  it rendered every fixture that names a claim would need the cluster-local
  `restore-decision` service to answer, which an offline CLI cannot dial. Its
  decision logic is covered by that function's own Go tests, and its branches
  (existing source, exact opt-out, refusal) by the staging probes behind the
  contract above. `tests/policy-render.sh` asserts its rendered text only, so no
  `fresh`, `restore`, non-200, malformed, extra-member or bypass answer is exercised
  by either script. Running the suite against an enabled chart, and the remaining
  live checks, are separate steps.

## Rendered policy check

`tests/policy-render.sh` covers the part of that gap that needs no Kyverno and no
cluster: it renders the chart twice (`bash tests/policy-render.sh`, `helm` on
`PATH`, `HELM` overrides it) and asserts the enabled policy's own text — the
`CREATE` rule on claims, `failurePolicy: Fail`, the exact opt-out, the
`http.Post(url, payload, headers)` call with the claim question as its payload and
no `.body` member, the non-reserved `targetNamespace` binding, the bypass
short-circuit that answers both bypasses before the call, the injected-`statusCode`
guard, the two-member `fresh` and four-member `restore` shapes, the
`statusCode == 200` guard on both of them, the verified-`restore` condition and the
refusal branch — and that the chart default renders no policy at all. It also
rejects the two shape counts that read the Function's own members only
(`answer.size() == 1` and `== 3`), which is the regression that refused every
`fresh` and `restore` create on staging. It is a text assertion over the
rendered manifest, so it catches a call shape or a branch that drifted; it never
executes the expression, so no answer, status or bypass is exercised, and it cannot
catch an expression a Kyverno API server rejects.

That gap is open for this policy today. The first revision of the expression —
`http.Post(url, headers, body)` and an integer-valued refusal branch — passed no
server: a staging server-side dry run of the create rejected it with
`no matching overload for 'Post' applied to 'http.Context.(string, map(string, string), string)'`
and `found no matching overload for '_?_:_' applied to '(bool, list(JSONPatch), int)'`,
so no policy was installed and no claim was ever decided by it. Three probes after
that (`/tmp/pi-agent-commands/047`, `048`, `049`) found, in turn, the reserved CEL
binding name `namespace`, one surplus closing parenthesis, and a heterogeneous
payload map type. A fourth
(`/tmp/pi-agent-commands/050-probe-pvc-policy-string-payload-typing`) got staging's
`kubectl create --dry-run=server` to **accept** the object after three corrections:
the response's namespace binding renamed to `targetNamespace`, the parenthesis
count fixed, and `storageClassSpecified` sent as the string `"true"`/`"false"` so
the payload stays one `map(string, string)`.

That acceptance is a type check of that one expression and nothing more, and it was
temporary in the strict sense: a server-side dry run stores nothing. The expression
rendered here is not the one 050 accepted either: the `answer.size()` shape checks
and then the injected-`statusCode` guard and two- and four-member shapes under "PVC
auto-restore contract" were added afterwards, so no server has accepted this
revision, and the parenthesis count of an expression this deep is exactly the class
of mistake probe 048 found.

What the staging failure did establish is the refusal branch. The deployed
expression evaluated, recognised an answer it could not read and denied the create
with `type conversion error from 'string' to 'int'` (host command 057) —
`failurePolicy: Fail` plus a CEL runtime error behaving as documented, a refused
claim instead of an admitted one that would provision an empty volume over data that
exists. Nothing about the admitting side is established: no create has been admitted
with this policy's `spec.dataSource` patch, and no `restore` answer has come back
through `http.Post` and been patched. Nothing here is a bootstrap or a
cluster-replacement mechanism, and auto-restore has not been demonstrated: the next
steps are a server-side dry run of this revision's rendered object, then the live
staging drill over both actions.
