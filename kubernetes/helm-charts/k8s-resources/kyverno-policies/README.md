# kyverno-policies

Kyverno policies that every cluster running this repository applies through the
`master-stack` chart's `kyverno-policies` dependentApp (so they are installed
whenever `kyverno.enabled` is set for that cluster). Four independent policy
sets:

| Source | Policy resources | Effect |
| --- | --- | --- |
| `templates/istio-namespace-labeler.yaml` | `MutatingPolicy/default-istio-injection` | labels new namespaces `istio-injection: enabled`, except excluded names and opted-out namespaces |
| `templates/nvidia-request.yaml` | `ValidatingPolicy/block-nvidia-direct-access-pods`, `ValidatingPolicy/block-nvidia-direct-access-workloads` | denies direct GPU access unless a container carries an `nvidia.com/gpu: 1` limit |
| `templates/pvc-auto-restore.yaml` | `MutatingPolicy/pvc-auto-restore` | binds a re-created claim to the CSI snapshot of its previous volume, or refuses the create (see "PVC auto-restore contract") |
| `templates/pvc-backup-enrollment.yaml` and `templates/pvc-backup-enrollment-rbac.yaml` | `MutatingPolicy/pvc-backup-enrollment`, `ClusterRole/kyverno-pvc-backup-enrollment` | enrolls a new claim Longhorn provisions in the `standard` recurring-job group, or refuses the create (see "PVC backup enrollment contract") |

They target Kyverno 1.20 (chart `3.10.0`, pinned in
[`master-stack/values.yaml`](../master-stack/values.yaml)) and are written in
the CEL policy types (`policies.kyverno.io/v1`: `MutatingPolicy`,
`ValidatingPolicy`). Kyverno 1.20 does not execute the legacy
`kyverno.io/v1` `ClusterPolicy` resources this chart used to ship.

`values.yaml` gates three of the four sets: set `istio-namespace-labeler.enabled:
false` in a cluster's `master-stack` values override to stop labelling namespaces,
`pvc-auto-restore.enabled: true` to turn automatic restore on (see "PVC auto-restore
contract"), and `pvc-backup-enrollment.enabled: false` to stop automatic backup
enrollment (see "PVC backup enrollment contract"; it is on by default). The GPU
policies are always rendered.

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

## PVC backup enrollment contract

`MutatingPolicy/pvc-backup-enrollment` (values `pvc-backup-enrollment.enabled`, **on by
default**) is the admission half of backup *coverage*. It matches `CREATE` on
`v1/persistentvolumeclaims` in any namespace and, for a claim Longhorn provisions, adds
the labels that put the volume in a recurring-job group. Nothing labels a claim per
workload, and no workload has to know its claim is backed up.

The effective class is resolved the way Kubernetes will resolve it, and nothing is
inferred from a class *name*:

| Claim | What the policy does |
| --- | --- |
| carries `miura.io/auto-enroll: "false"` | no patch: enrollment assignments are left exactly as they are |
| `storageClassName: ""` (explicit empty) | no patch: the claim asks for no dynamic provisioning, so there is no Longhorn volume to enroll |
| names a class | read with `resource.Get`; provisioner `driver.longhorn.io` enrolls, any other provisioner is left alone |
| omits `storageClassName` | the cluster's default class is read with `resource.List` and resolved as below, then decided above; no class marked default, or a candidate whose `creationTimestamp` cannot be read, refuses the create |
| names a class that cannot be read, or read a class that names no provisioner | refuses the create |

A claim that omits `storageClassName` is provisioned through whichever class Kubernetes
picks as default, so the policy resolves the default the way Kubernetes does
(`pkg/volume/util/storageclass.go`, v1.34): a class is a candidate when either the stable
`storageclass.kubernetes.io/is-default-class` or the beta
`beta.storageclass.kubernetes.io/is-default-class` annotation is `"true"`; the candidate
with the newest `creationTimestamp` wins, and candidates created in the same second break
by ascending name. The candidates are one filtered list over the one listing, so a class
carrying both annotations is one candidate rather than two that tie-break against each
other, and the timestamps are compared as timestamps rather than as text.

This is deliberately not the rule `functions/restore-decision` applies. That function
refuses a claim when more than one class is marked default
(`internal/decision/class.go`), because a restorer that guessed could restore a snapshot
into the wrong volume. Enrollment follows the class Kubernetes will actually provision
through, so there is no ambiguity left to refuse: resolving differently here would enroll
a claim through a class the cluster does not use. That function is unchanged.

What it patches, and what it preserves:

- `recurring-job.longhorn.io/source: enabled` is always added. Longhorn copies a
  claim's recurring-job labels onto the volume it provisions **only** when the claim
  carries this label, so without it every other label here is inert.
- `recurring-job-group.longhorn.io/standard: enabled` is added only when the claim
  carries no recurring-job assignment of its own: no `recurring-job-group.longhorn.io/*`
  key, and no `recurring-job.longhorn.io/*` key other than the source label. A claim
  that pins a group, or one specific job, was decided about by whoever wrote it, and
  adding the standard group as well would attach a second job to the same volume.
- Every other label and annotation is preserved, and a claim with no label map at all
  gets one carrying both keys. Label keys carry a `/`, so their JSON Patch paths escape
  it as `~1`.

`standard` is the group `applications/rclone-bridge` (`longhornRecurringJobs.groups`)
calls the daily backup. The policy names it literally, so renaming that group without
renaming it here enrolls claims in a group that has no job behind it — a claim that
looks enrolled and is never backed up.

**The `default` group invariant.** Longhorn applies the job group `default` to every
volume that carries *no* recurring-job label at all. Nothing may ever be added to it: a
claim this policy leaves alone (opted out, classless, another provisioner) is precisely
a volume with no such labels, so a job in `default` would back up the claim that opted
out and the opt-out would mean nothing. That is also why enrollment is an explicit
positive label rather than a default: absence has to stay "not backed up".

Fail-closed, like `pvc-auto-restore`: a `MutatingPolicy` has no deny verb, so
`failurePolicy: Fail` plus a CEL runtime error **is** the refusal. A class the policy
cannot resolve — no RBAC, a class that vanished between admission and the read, no class
marked default at all, a default class whose `creationTimestamp` cannot be read — refuses
the create rather than admitting a claim that was silently not enrolled, which is how a
volume ends up with no backup and nobody noticing. The refusal is raised by converting
the claim's own name to an integer inside a patch value, the same idiom the restore
policy uses: a constant error expression is rejected when the policy is written, so the
failing value has to be computed from the request.

The read is `resource.Get`/`resource.List` from Kyverno's CEL `resource` library, which
runs on the admission controller's own client. The `ClusterRole` in
`templates/pvc-backup-enrollment-rbac.yaml` therefore grants `get`/`list` on
`storageclasses` and carries `rbac.kyverno.io/aggregate-to-admission-controller:
"true"`: Kyverno aggregates that label into its `kyverno:admission-controller`
ClusterRole, so the grant reaches the controller without a binding of its own. Both
reads sit inside the branch that needs them, so an opted-out or classless claim never
depends on that grant or on a class existing.

Every part of that read is unexercised: the library's own registration on a
`MutatingPolicy`, the plural resource name and the empty namespace for a cluster-scoped
object (`resource.Get('storage.k8s.io/v1', 'storageclass', '', <name>)`), and whether
`resource.List` answers with the objects themselves or a wrapper holding them. A wrong
answer to any of those is not a quiet degradation: the expression errors, and
`failurePolicy: Fail` refuses **every** claim create in the cluster until it is fixed.
That is the trade this policy makes deliberately — no backup is worse than a loud
outage — but it is also why the first live step is a server-side dry run of this
rendered object and one scratch claim, not a sync into a cluster with workloads
creating claims.

The default-class resolution is as unexercised as the read it sits on, and the offline
suite cannot reach it at all: `tests/policy-render.sh` matches fragments of the rendered
manifest, and rendered text cannot prove what an expression returns for a given cluster.
Neither `timestamp(...)` over `creationTimestamp`, nor the two-annotation candidate test,
has been evaluated by a Kyverno server, and this policy is fail-closed **and on by
default**, so nothing here is grounds for enabling it in a cluster. Live validation of
that resolution — a dry run over a cluster with two default classes and with none — comes
first.

Limitations worth knowing:

- **Existing claims are not enrolled.** This is a `CREATE` rule. A claim that already
  exists is not relabelled by anything here, and relabelling a running volume is a
  separate decision (its volume already exists, with whatever labels Longhorn copied at
  provisioning time).
- **The SeaweedFS bucket-data claim is enrolled otherwise.** It is a Longhorn claim on
  the cluster's default class, and
  `kubernetes/argocd/configuration-data/<cluster>/seaweedfs.yaml` guards against exactly
  that: a backup of a write-through cache re-uploads the whole bucket every run. Chart
  4.20.0 exposes no labels for `dataDirs` entries, so that claim opts out with the
  `miura.io/auto-enroll: "false"` annotation in that chart's values, where the guardrail
  already lives. This chart names no namespace and no claim: a per-chart exemption here
  would be a second copy of that guardrail, in the wrong place.
- **Nothing here proves the labels reached a volume.** Longhorn copying a claim's
  recurring-job labels onto its volume is Longhorn's behaviour, not this policy's, and
  no cluster has run this revision.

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
| `pvc-auto-enroll-opt-out.yaml` | `pvc-backup-enrollment` | unchanged (`miura.io/auto-enroll: "false"` opts out) |

Offline runs use `kyverno 1.20.0` (nixpkgs `07b383c`). The suite's last full
run passed all 15 cases (host command 004, candidate
`aebeed7cb0624606c6fa72b386b46582beeb5920`), over the revision that fixed the
rendered-field assertion (a `yq` blank line, and every `yq` result now drops
blank lines) and the quoted `notContains` items — unquoted
`- istio-injection: enabled` parses as a YAML mapping, `jq` then prints a
multi-line object, and the runner matches `{` and `}` as forbidden substrings.
A non-string in `notMatched`, `contains`, `notContains` or `mutated` is a hard
error, so that class of mistake cannot come back as a passing run. That run
predates the backup-enrollment policy: the case set is now 16, and
`pvc-auto-enroll-opt-out.yaml` has never been applied by the CLI. It is the only
branch of that policy a fixture can reach without a cluster — every other one
resolves a StorageClass, which the offline CLI has no cluster to read — so the
policy's other branches are covered by rendered-text assertions only, and by
nothing at all until a cluster runs it.

The runner also renders the whole chart and gives the CLI only the policy
documents, because the chart emits one non-policy object: the `ClusterRole` the
enrollment policy's StorageClass read is granted by. The rendered-kind and
API-version assertions therefore name two `MutatingPolicy` and two
`ValidatingPolicy` resources, and every rendered policy still has to match at
least one fixture in the whole-set control run.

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
- anything about `MutatingPolicy/pvc-backup-enrollment` beyond its opt-out branch.
  The fixture carries the opt-out annotation, which answers before any class is read,
  so no case in this suite resolves a class, adds a label or refuses a create. Every
  fixture that did would need a `StorageClass` the CLI does not have.
- that the default-class resolution picks the class Kubernetes would. No candidate test,
  `timestamp(...)` comparison or tie break has been evaluated by anything: the offline
  suite reaches only the opt-out branch, and rendered text (below) states the rule
  without running it. A cluster with two classes marked default, with only the beta
  annotation set, and with none, is what decides it.
- that Kyverno 1.20.0 serves `resource.Get` and `resource.List` to a `MutatingPolicy`.
  Kyverno's CEL libraries document both and its `mpol` compiler registers the
  `resource` library, but nothing in this repository has run either call, on a CLI or
  on a server.
- that `metadata.creationTimestamp` reaches an expression as the RFC3339 string
  `timestamp(...)` converts, rather than as a value the conversion rejects. A rejection
  is a runtime error, which with `failurePolicy: Fail` refuses every claim create.
- that the aggregation label reaches the admission controller. The cluster's
  `kyverno:admission-controller` ClusterRole aggregates roles carrying
  `rbac.kyverno.io/aggregate-to-admission-controller: "true"` and carries no
  `storageclasses` rule of its own, which is what the new `ClusterRole` supplies — read
  from the live cluster, not exercised by a read through the policy.
- that a claim is mutated, or a create refused, by that policy. Its expression is
  unevaluated: no Longhorn claim has been admitted through it, and the refusal branch
  has not produced a `type conversion error` anywhere.

## Rendered policy check

`tests/policy-render.sh` covers the part of that gap that needs no Kyverno and no
cluster: it renders the chart three times (`bash tests/policy-render.sh`, `helm` on
`PATH`, `HELM` overrides it) — with `pvc-auto-restore.enabled=true`, with both gates at
their defaults, and with `pvc-backup-enrollment.enabled=false` — and asserts the
restore policy's own text — the
`CREATE` rule on claims, `failurePolicy: Fail`, the exact opt-out, the
`http.Post(url, payload, headers)` call with the claim question as its payload and
no `.body` member, the non-reserved `targetNamespace` binding, the bypass
short-circuit that answers both bypasses before the call, the injected-`statusCode`
guard, the two-member `fresh` and four-member `restore` shapes, the
`statusCode == 200` guard on both of them, the verified-`restore` condition and the
refusal branch — and that the chart default renders no restore policy at all. It also
rejects the two shape counts that read the Function's own members only
(`answer.size() == 1` and `== 3`), which is the regression that refused every
`fresh` and `restore` create on staging. It is a text assertion over the
rendered manifest, so it catches a call shape or a branch that drifted; it never
executes the expression, so no answer, status or bypass is exercised, and it cannot
catch an expression a Kyverno API server rejects.

For the enrollment policy the same script asserts the enablement in both directions
(rendered with the chart defaults, absent under `pvc-backup-enrollment.enabled=false`),
the `CREATE`-on-claims rule, `failurePolicy: Fail`, the exact opt-out annotation, the
absent-versus-empty class distinction, the named-class `resource.Get`, the
default-class `resource.List` with the resolution Kubernetes applies (both default
annotations, newest `creationTimestamp` first, ascending name on a tie, one filtered
list so a class carrying both annotations is one candidate), the
`driver.longhorn.io` provisioner comparison, both refusal branches, the
`recurring-job.longhorn.io/source` and `recurring-job-group.longhorn.io/standard`
paths with their `/` escaped as `~1`, the no-labels-map branch, the
"an existing assignment ends enrollment" test, and the `ClusterRole`'s aggregation
label and `get`/`list` grant on `storageclasses`. It also rejects an unescaped
recurring-job pointer, any `op: 'replace'`, an exactly-one-default rule, and a
`creationTimestamp` ordered as text instead of as a timestamp, so neither a broken label
path, an overwritten assignment nor a stale default rule can pass as green. None of that
is an execution: the expression has never run, the two reads it depends on have never
been served, and a fragment match says nothing about what the resolution returns.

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
