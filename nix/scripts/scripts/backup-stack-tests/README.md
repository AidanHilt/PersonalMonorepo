# backup-stack-tests

End-to-end verification of the Google Drive backup stack: the
rclone-bridge chart (two `rclone serve s3` planes in front of one Drive
remote), Longhorn's backup target, CNPG's `barmanObjectStore`, SeaweedFS'
remote filer mount, and the miura `restore-scanner` function that
repopulates re-created PVCs.

`backup-stack-tests --help` is the reference for the flags. This file is the
checklist: what each tier proves, what it needs from the cluster, and what
it deliberately leaves out.

## Consume-only

The script asserts that the stack's resources exist and are healthy. It
never deploys, repairs, or reconfigures them:

- the four Secrets, both bridge Services and the `restore-scanner` Function
  are read, never created;
- the miura resources (Function, ServiceAccount/RBAC, `restore-mappings`
  ConfigMap) are provisioned by the `miura-funcrepo` and the rclone-bridge
  chart, so a missing one is a FAIL pointing at its owner, not something
  this script fixes;
- the Longhorn `RecurringJob`s are not created either: they belong to the
  stack, and the rclone-bridge chart provisions them (`longhornRecurringJobs`,
  groups `standard` and `frequent`). tier1 only asserts that an enabled
  `task: backup` job exists for `--job-group`, labels the Longhorn volume of a
  scratch PVC with `recurring-job-group.longhorn.io/<group>: enabled` and waits
  for the backup that label triggers. `--ephemeral-recurring-job` is the one
  opt-in exception: when no chart-provisioned job groups `--job-group`, the
  recurring-job gate applies its own minutes-cadence `RecurringJob`
  (`backup-stack-tests-ephemeral`, deliberately not named like a chart job) so
  the backup happens within minutes instead of within a cron interval, and
  cleanup deletes it again.
  Without the flag the missing job is a FAIL, exactly as before. The fixture
  carries `spec.name` equal to its `metadata.name`, because Longhorn 1.8's
  datastore validation rejects a `RecurringJob` without it (`invalid job Name
  empty`); if the API still rejects the apply, the gate records that FAIL and
  the tier skips its dependent scratch-PVC backup drill instead of waiting for
  a backup nothing would start. The SeaweedFS and CNPG checks in tier1 do not
  depend on Longhorn and run either way.

The only objects it creates are its own fixtures - the `--namespace`
namespace holding scratch PVCs and marker data, short-lived canary pods
next to the Secret each one mounts, and the `--ephemeral-recurring-job`
`RecurringJob` - and it removes them again unless `--keep` is given. The
one field it sets on something it did not create is the recurring-job group
label on the Longhorn volume of its own scratch claim (see the next
section); that volume exists only because of, and is addressed only
through, this run's fixture claim. Fixture pods carry the run id in their
name, so a pod a
previous run left behind (a `--keep` run, or an interrupted one) can never
collide with this run's: a Pod's env is immutable, and an apply onto an
existing pod would be rejected rather than updated. Cleanup deletes fixtures
by the `backup-stack-tests/run-id` label, so it never touches another run's.
Consumer credentials reach a canary only as
`secretKeyRef` env vars, so they are never written to disk: a Secret cannot
be mounted across namespaces, which is why each canary runs in its
consumer's own namespace (`longhorn-system`, `postgres`, `seaweedfs`)
rather than in the test namespace.

The one-shot fixture pods are deliberately not left for that cleanup: each is
deleted as soon as its log has been captured, because a finished pod still
references its claim and `kubernetes.io/pvc-protection` then keeps the claim in
`Terminating`. A restore drill deletes and re-creates its own claim, so a
leftover writer pod would stall that drill forever instead of releasing the
volume. `--keep` does not keep them either, for exactly that reason; it keeps
the namespace, the claims and the data. Claim deletion itself is bounded rather
than an open-ended `kubectl delete --wait`: when the wait expires the drill
names the claim and every pod still referencing it and fails, and nothing here
removes a finalizer or force-deletes storage.

Fixture claim names are fixed (`scratch`, `scratch-restore`, `scratch-optout`,
`scratch-nobackup`, `scratch-tier3`, `scratch-csi`, `scratch-csi-restore`,
`scratch-auto`), so a run
refuses rather than adopts. If
the `--namespace` already holds a claim this run did not create - the
`--keep` run's, or an interrupted one's - the run fails naming that claim and
its run id, and changes nothing: it never relabels or deletes another run's
fixture. A concurrent run therefore needs its own `--namespace`. Cleanup
removes this run's own claims by its own `run-id` label and removes the
namespace itself only once nothing else lives in it, so a namespace that still
holds another run's fixture claim is left standing.

## Backup opt-in, and what a restore looks like from outside

Longhorn backs a volume up only when a `RecurringJob` applies to it, which it
decides by label on the volume: `recurring-job-group.longhorn.io/<group>: enabled`.
`recurring-job.longhorn.io/<job name>: enabled` attaches
one specific job instead of a whole group. No label means no backup, ever - the
stack never labels anything automatically. The rclone-bridge chart's
`longhornRecurringJobs` owns the schedules (`standard`: daily, 14 kept;
`frequent`: 4-hourly, 7 kept).

A group label on the PVC is *not* the same thing: Longhorn's jobs select
volumes, not claims, and the scratch volume has been observed coming back with
only the default group while its PVC carried `standard`. So tier1 applies the
label to the claim's Longhorn Volume CR (`pvc-<claim uid>`, the CSI
external-provisioner name) once the claim is bound and its marker data is
written, and reads the label back. A patch the API rejects, or a readback that
does not show `enabled`, fails the scratch-PVC drill immediately - waiting out
`BACKUP_WAIT` for a backup nothing would start would only hide the real cause.
The claim keeps its own copy of the label as recorded intent; nothing relies on
it propagating. Only volumes of the recurring scratch claims this script
creates are ever labelled, and a plain (no-backup) fixture PVC never gets a
label at all.

Opting out of backup is also opting out of restore. `restore-scanner` initiates
a restore by setting `spec.fromBackup` on the Longhorn Volume CR named
`pvc-<claim uid>` while that volume is still pre-attach (Longhorn 1.8 has no
PVC-annotation or PV-annotation restore mechanism), so a claim whose previous
volume has no *completed* backup is skipped rather than restored - as is a claim
labelled `backup.aidanhilt.com/auto-restore: "false"`.

## Tiers

| Tier | Proves |
| --- | --- |
| `tier0` | Pipeline plumbing: the four Vault-synced Secrets exist with the keys their consumers read (`rclone.conf` plus both plane auth-key CSV lists; `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` or `ACCESS_KEY_ID`/`ACCESS_SECRET_KEY`, plus `AWS_ENDPOINTS`); both plane Services have ready endpoints; the `restore-scanner` Function is `Ready` with its ServiceAccount and state ConfigMap; and each consumer's own SigV4 pair does a PUT/GET/HEAD/DELETE against the plane its `AWS_ENDPOINTS` names. A final cross-plane read (write through the data plane, read through the backup plane) shows the object reached the Drive remote instead of a pod's local VFS cache - a WARN rather than a FAIL, because the upload happens after rclone acknowledges the write. |
| `tier1` | Per-consumer happy paths: an enabled Longhorn `RecurringJob` in the `--job-group` group (the chart ships `standard` and `frequent`) backs up a scratch PVC (Longhorn-backed, asserted) whose volume tier1 labels into that group after writing byte-identical marker data; the SeaweedFS filer's `/buckets/gdrive` mount answers a live probe from its own sidecar and the data plane round-trips an object; a CNPG on-demand `Backup` reaches `completed` after a marker row is inserted into the primary. |
| `tier2` | Restore drills: delete the scratch PVC, wait for `restore-scanner` to archive its volume, re-create it, and verify that the re-created Longhorn Volume CR (`pvc-<claim uid>`) carries a restore reference in `spec.fromBackup`, then that the restored data is byte-identical; a PVC labelled `backup.aidanhilt.com/auto-restore=false` and a PVC whose previous volume has no completed backup are both left untouched across two scanner ticks, which for them means their volume's `spec.fromBackup` stays empty; a scratch CNPG cluster bootstraps from the backup store (`bootstrap.recovery`) and comes `Ready` containing this run's marker row; with `--destructive`, the filer's metadata PVC is deleted and rebuilt (`remote.meta.sync`) until an object that lives only in Drive is readable through the filer again. A `--longhorn-only` run applies the recurring-job gate first: a failed gate skips the two drills that need a completed backup and still runs the no-backup one. |
| `tier3` | Failure drills, all requiring `--destructive`: the backup-plane pod is deleted while a Longhorn backup is in flight and the backup still completes; a data-plane pod is deleted mid-write and a retrying canary still writes every object; the data plane is scaled to zero for `--outage-seconds`, clients fail, and they recover once it returns; and a cross-replica read-your-write loop reports the staleness it observes against the data plane's 1m `dir-cache-time` as a WARN, never a FAIL. |
| `tier-csi` | CSI restore, on one claim of this run's own and never part of `all` (see "CSI restore" below): the environment's restore index object (`restore-index-<environment>.json` in the backup target) is read through the backup plane with the reconciler's own credential Secret and has to name this run's claim, its observed Longhorn volume generation and its completed `Backup` CR; the managed `VolumeSnapshot`/`VolumeSnapshotContent` pair prepared for that backup has to exist exactly once, name the backup as `bak://<volume>/<backup>`, carry `driver.longhorn.io` and `deletionPolicy: Retain`, name its configured class, be bound to each other, and report `readyToUse`; and a second claim of this run's own, created with that exact snapshot as its `spec.dataSource`, has to serve the marker bytes and blob digest this run wrote before the backup, on a Longhorn volume of its own rather than the source volume. It runs no legacy `spec.fromBackup` drill. |
| `tier-auto` | Automatic admission restore, on one claim of this run's own and never part of `all` (see "Automatic admission restore" below): the same backed-up claim, index record and ready wrapper pair, and then the drill that needs no data source at all — the claim is deleted, re-created **without** `spec.dataSource`, and the cluster's own `MutatingPolicy/pvc-auto-restore` has to bind it to that snapshot. The admitted object has to carry exactly that CSI source, no reference other than the `dataSourceRef` Kubernetes mirrors from it, mount a newly provisioned Longhorn volume rather than the source volume, and serve this run's marker bytes and blob digest. It runs no legacy drill either. |

`all` runs tier0 through tier2 (plus tier3 when `--destructive` is given)
and stops at the first tier that records a failure, because the later tiers
build on it. `tier-csi` and `tier-auto` are never part of `all`: an environment
that has not opted into CSI reconciliation has no index and no wrapper, and one
without the admission policy admits nothing, so folding either in would fail every
cluster that has not opted in.

## Longhorn-only runs

`--longhorn-only` narrows any tier to the Longhorn consumer, so the Longhorn
tiers can be exercised while CNPG or SeaweedFS is broken. What it keeps:

- tier0's bridge Secret (`rclone.conf` plus both plane auth key lists), the
  backup-plane Service, Longhorn's own credentials, the `restore-scanner`, and
  the backup-plane PUT/GET/HEAD/DELETE round trip with Longhorn's SigV4 pair;
- tier1's recurring-job gate and scratch-PVC backup drill;
- tier2's recurring-job gate, then its three PVC drills (auto-restore,
  opt-out skip, no-backup skip) - a standalone run never went through tier1, so
  a failed gate skips the two drills that need a completed backup and still runs
  the no-backup one, whose fixture volume is deliberately never backed up;
- with `--destructive`, tier3's backup-plane interruption drill alone.

Everything that belongs to the other two consumers is left out of the run
entirely rather than recorded as a skip:

- no CNPG or SeaweedFS Secret, no filer-mount check, no data-plane Service and
  no cross-plane probe, no CNPG `Backup`, no CNPG recovery cluster, and no
  filer-metadata drill;
- neither consumer's namespace is contacted at all, cleanup included, so a
  `--longhorn-only` run creates, reads and removes only Longhorn's own
  fixtures: the test namespace, its scratch PVCs, the canaries next to
  Longhorn's Secret, the `--ephemeral-recurring-job` job, and the objects under
  `backup-stack-tests/<run id>/` in the `longhorn-backups` bucket;
- `--keep` reports only those, never a CNPG backup, the marker table or a
  recovery cluster it did not create.

Tier3 still requires `--destructive` in this mode, and it is the only drill the
mode runs. Its backup-plane interruption drill needs a job that groups
`--job-group`, so a standalone `tier3 --longhorn-only` run applies the same gate
tier1 does (with `--ephemeral-recurring-job` covering a cluster that has no
chart-provisioned job) instead of waiting for a backup nothing would start;
`tier2 --longhorn-only` applies it for the same reason.
That drill kills a pod on the backup plane, which is shared: CNPG's barman
uploads go through it too, so the interruption can delay them even though this
mode never looks at CNPG. It stays behind `--destructive` for that reason, and
`--longhorn-only` does not relax that.

```sh
backup-stack-tests all --longhorn-only --ephemeral-recurring-job
backup-stack-tests tier3 --longhorn-only --destructive
```

Without the flag nothing changes: every consumer, every drill, and cleanup
across all of them. `tier-csi` needs no flag to stay on the Longhorn consumer: it
only ever reads Longhorn's objects, its own fixture claims and the reconciler's
objects, so it is Longhorn-scoped by construction.

## CSI restore (`tier-csi`)

`tier-csi` is the CSI half of the restore path, verified on claims of its own and
nothing else. The rclone-bridge chart's `restoreCSI` values (off by default, on in
`staging-cluster`) make the `restore-scanner` function keep an environment's
restore index object in the Longhorn backup target and prepare a pre-provisioned
`VolumeSnapshot`/`VolumeSnapshotContent` pair for each retained backup of each
bound claim. The tier then restores from that wrapper, which is a data restore, not
just a prepared object. It **admits nothing**: no PVC and no policy reads those
objects on the cluster's behalf, there is no admission implementation yet, and the
legacy `spec.fromBackup` scanner keeps running beside it.

What the tier proves, in order. Every check is a FAIL, never a skip or a pass:

- the chart's half of the opt-in exists: `miura/restore-csi-config`
  (`RESTORE_CSI_ENABLED=true` plus the environment, class and backup-target
  keys), the `Retain` `driver.longhorn.io` `VolumeSnapshotClass` those values
  name, and `miura/restore-csi-credentials`
  (`RESTORE_CSI_ACCESS_KEY_ID`/`RESTORE_CSI_SECRET_ACCESS_KEY`);
- the function itself is `Ready`, reported separately because a deployed process
  says nothing about a prepared snapshot;
- one completed Longhorn backup of this run's own `scratch-csi` claim exists, via
  the same recurring-job gate, marker data and backup wait the other tiers use
  (`--ephemeral-recurring-job` included);
- the restore index object names that claim: exactly one record for
  `<namespace>/scratch-csi`, its uid, its observed volume generation
  (`sourceVolume`/`sourceVolumes`, the CSI volume handle the cluster binds) and a
  reference to that completed backup whose timestamp matches the `Backup` CR's
  own `status.backupCreatedAt` to the second, which is the precision Longhorn
  records;
- the wrapper pair for it: exactly one `VolumeSnapshot` and one
  `VolumeSnapshotContent` carrying this environment's managed labels for the
  claim and backup, the content naming `bak://<volume>/<backup>` under
  `driver.longhorn.io` with `deletionPolicy: Retain` and the configured class,
  the snapshot bound to exactly that content, and both reporting `readyToUse`;
- the restore itself, and only once that pair has positively been verified: a second
  claim of this run's own, `scratch-csi-restore` in the same namespace, is created
  with that exact `VolumeSnapshot` as its `spec.dataSource` (asserted on the stored
  object, not on the manifest this script handed over), at the source claim's own
  requested size and storage class. Reading it back has to yield the marker file and
  the blob digest this run wrote to `scratch-csi` before its backup, byte for byte,
  and the claim has to be bound to a Longhorn volume provisioned for it: the source
  claim's volume handle or PV, or any other driver, fails the tier.

The restore's only side effects are its own fixtures: the second claim and the
Longhorn volume provisioned for it, both labelled with this run's run id, so cleanup
removes the claim and Longhorn deletes the volume behind it unless `--keep` is given.
The source claim, its volume, the prepared wrapper, the backup and the index object
are only ever read. Longhorn's `WaitForFirstConsumer` class means the claim is
provisioned when the reader pod attaches it, so the read's bounded wait (scaled by
`--timeout-multiplier`) is what covers provisioning, and a claim that never binds is
reported with its own events rather than only as a timed-out pod.

A document that is present but malformed, for another environment or schema,
ambiguous, or a wrapper that names another backup fails on the spot instead of
being polled for: waiting cannot correct any of those. What a later reconciler tick
can still rewrite is polled instead, with bounded waits
(`BACKUP_STACK_TESTS_CSI_INDEX_WAIT`, `BACKUP_STACK_TESTS_CSI_PAIR_WAIT`, polled
every 5 seconds): a missing record, a missing pair, a pair that is not ready
yet, and a record that is structurally valid and unambiguous but still describes an
earlier observation of this claim - another claim uid, another volume generation, or
the claim's earlier backups without the one this run just completed.

That last case is a lag rather than corruption, and it is the common one: a fixture
claim re-created under a name an earlier run used keeps its earlier uid and volume
generation in the retained index, and a backup that completed after the reconciler's
last tick is not recorded yet, so both wait for the next tick. Waiting never makes
it a pass, though. Every fact the record has to carry has to hold at once, so a
record that is still stale when the wait expires fails it, naming the stale value
and the one the run expects. That is what distinguishes a slow reconcile from a
broken one, and this tier cannot tell the two apart before the wait ends.

The index is read the way the reconciler writes it: a short canary pod in
`miura`, next to the credential Secret, so the pair reaches it only as
`secretKeyRef` variables and the endpoint is the ConfigMap's own value. Nothing
is written to the object store, and the index object is never created, replaced
or deleted here.

```sh
# against staging, whose RecurringJob is `frequent` (4-hourly)
backup-stack-tests tier-csi --namespace backup-test-csi-$(date +%s) --job-group frequent --timeout-multiplier 17
# or, without a chart-provisioned job for the group: minutes instead of a cron wait
backup-stack-tests tier-csi --namespace backup-test-csi-$(date +%s) --ephemeral-recurring-job
```

Give each live run its own `--namespace`. The fixture claim names are fixed, and the
legacy scanner remembers what it has seen per namespace: a `scratch-csi` re-created
under a name it has already archived makes it attempt a `spec.fromBackup` restore of
the recycled claim, which is a different (and unsupported) path than the explicit
snapshot restore this tier verifies. A namespace this run did not create is refused
outright, so a fresh one per run is both the recommendation and the cheap option.

Limitations, stated rather than implied:

- **It restores, but it admits nothing.** Data restoration is proven for an
explicitly named source: the claim this tier creates names the prepared snapshot
itself. Admission, a PVC appearing without a data source, and any automatic
restore are not implemented, so nothing here exercises them.
- **It cannot show that a cluster can be replaced.** Rebuilding from the backup
store is the documented runbook, not this script.
- **It says nothing about the legacy path**: a failing legacy scanner does not
fail this tier, and a passing one does not pass it. No claim is deleted or
re-created, and nothing reads or writes `spec.fromBackup`.

The tier cannot see around one operational fact: the function reads its
environment when its pod starts, so a `restore-csi-config` that appeared after
the pod did, or a rotated credential, leaves the reconciler on its old values
until the pod is replaced - and then the index wait is what times out.

## Automatic admission restore (`tier-auto`)

`tier-auto` verifies the admission half of the restore path on one claim of its own,
and it is the tier that needs no data source anywhere in its fixtures: the claim is
backed up, deleted and re-created **without** `spec.dataSource`, and the cluster's
own `MutatingPolicy/pvc-auto-restore` (chart `k8s-resources/kyverno-policies`) is
what has to bind it to the snapshot prepared for that backup. A pass is an admitted
object, not a manifest this script handed over.

What it proves, in order. Every check is a FAIL, never a skip or a pass:

- the environment opted in as `tier-csi` requires it: `miura/restore-csi-config`,
the `Retain` `VolumeSnapshotClass` those values name, and
`miura/restore-csi-credentials`;
- the two Functions are `Ready`: `restore-scanner`, which records the history the
decision reads, and the cluster-local `restore-decision`, which answers the policy.
A cluster with no `restore-decision` Function refuses every claim create the policy
sees, so its absence fails the tier instead of passing it;
- `MutatingPolicy/pvc-auto-restore` exists. Without it nothing asks the decision, so
a re-created claim is provisioned empty and there is nothing to verify;
- one completed Longhorn backup of this run's `scratch-auto` claim exists, via the
same recurring-job gate, marker data and backup wait the other tiers use;
- the index record and the ready wrapper pair for that backup are the ones
`tier-csi` verifies, checked the same way;
- the fixture claim carries no `miura.io/auto-restore` opt-out, and it is then
deleted;
- the same claim name is re-applied with the source claim's own resolved class and
size and **no** data source, and the API server accepts it — a refusal here is the
restore decision, and the decision Function's log names why;
- the stored object reads back `spec.dataSource` = `snapshot.storage.k8s.io` /
`VolumeSnapshot` / the prepared snapshot's own name, and `spec.dataSourceRef` either
absent or exactly the reference the API server mirrors from that source (same group,
kind and name, no namespace) — a reference that differs, is incomplete or names a
namespace is a FAIL;
- mounting it yields the marker bytes and blob digest this run wrote before the
backup, on a Longhorn volume that is neither the source volume nor another driver's.

The restore's only side effects are its own fixture: the one claim, and the volume
admission provisions for it. The source volume's backup, the wrapper pair and the
index object are only ever read. `--keep` keeps that claim and its volume.

```sh
# against staging, whose RecurringJob is `frequent` (4-hourly)
backup-stack-tests tier-auto --namespace backup-test-auto-$(date +%s) --job-group frequent --timeout-multiplier 17
# or, without a chart-provisioned job for the group: minutes instead of a cron wait
backup-stack-tests tier-auto --namespace backup-test-auto-$(date +%s) --ephemeral-recurring-job
```

Give each live run its own `--namespace`, as for `tier-csi`: the fixture claim names
are fixed, and a namespace this run did not create is refused outright.

What a run of this tier assumes, stated rather than implied:

- **Secret bootstrapping comes first.** The credential Secret is
  `miura/restore-csi-credentials`, synced out of Vault by
  `k8s-resources/vault-config`'s `restore-csi` entry, so the `vault` Terraform
  module has to have been applied against the cluster. A missing Secret fails the
  tier's own precondition rather than being created here.
- **The index is the only history there is.** A lost index object (a recreated
  bucket, a wiped `restore-index-<environment>.json`) is read as "no history", so
  the claim is admitted untouched and the tier fails at the data check with an empty
  volume rather than at a parse error. Losing it is not recoverable from the
  cluster: the reconciler records history forward from what it observes, and a
  backup taken before the loss is only found again if its volume generation is
  still listed in a record. Treat this as a warning before reading a failed run as a
  regression.
- **Webhook ordering is a cluster property.** The policy preserves a
  `dataSource`/`dataSourceRef` that is already on the object, and nothing re-verifies
  it afterwards, so a later mutating webhook that removes or replaces this policy's
  patch is outside what the tier (and the policy) can promise.
- **A refusal is not diagnosable from the API error.** A `MutatingPolicy` has no deny
  verb, so the admission error is a CEL evaluation error; the reason a decision
  refused lives in the `restore-decision` Function's own log.

## Prerequisites

- `kubectl` and `jq` (both are flake runtime dependencies, so run the
  script through `nix run`/`nix shell` from `nix/scripts`).
- A kubeconfig with admin rights on the cluster under test. The script
  runs from a workstation and never runs in-cluster.
- The cluster is already synced: ArgoCD owns the stack, the funcrepo owns
  the miura resources, and Vault owns the Secrets. `tier0` is the check
  that all of that actually happened.
- Images: the S3 canaries run `rclone/rclone:1.75.1` (the version the
  bridge itself pins) and the PVC fixtures run `busybox:1.36`. Override
  with `BACKUP_STACK_TESTS_CANARY_IMAGE` / `BACKUP_STACK_TESTS_FIXTURE_IMAGE`
  if a cluster cannot pull those.

## Timings

Every built-in wait is multiplied by `--timeout-multiplier`, and two waits
are dominated by cron rather than by the stack:

- **Longhorn backups are RecurringJob-driven, and the stack's cadence is
  daily.** The chart's `standard` group (what `--job-group` defaults to) runs
  at 02:00 daily, so a fresh scratch volume waits up to a day for its first
  backup and a 15-minute `BACKUP_WAIT` (the default) will not cover it. For a
  timed run, use `--job-group frequent` (4-hourly) with
  `--timeout-multiplier` around 17, which stretches every wait enough for one
  four-hour cycle plus the upload, or run `standard` with a multiplier around
  the day.
- **`--ephemeral-recurring-job` removes the cron-bound wait instead.** It
  makes the recurring-job gate apply its own `RecurringJob` for `--job-group`
  when the chart provisions none, scheduled every 5 minutes by default
  (`--ephemeral-job-cron` overrides that), so the first backup of a fresh
  scratch volume comes within minutes: `--timeout-multiplier 1` (the default) is
  enough. The fixture is
  named `backup-stack-tests-ephemeral` so it can never be mistaken for a chart
  job, and cleanup deletes it again unless `--keep` is given. When the chart's
  job for the group *does* exist, tier1 keeps asserting that one and creates
  nothing.
- **`restore-scanner` ticks every 5 minutes** and its drills need two to
  three ticks each (record the claim, archive the vanished one, then stamp
  the re-created one). A full tier2 therefore takes tens of minutes by
  design; the multiplier is the knob.

## When a scanner wait times out

The scanner's tick is a CloudEvent from the `<function>-pingsource-<hash8>`
PingSource miura generates for its `triggers.schedules` entry, POSTed by Knative
Eventing's `pingsource-mt-adapter`. That adapter is not an injected workload, so
it has no mesh identity, and an ingress allow-list that does not admit its
source IP answers the POST `403 RBAC: access denied` - the Function stays
`Ready`, the scanner never runs, and the `restore-mappings` ConfigMap keeps the
empty map the chart rendered. Nothing about that is visible in the ConfigMap a
scanner wait reads.

So a scanner wait dumps three more things when it times out, each best effort
and bounded (the newest `40` log lines per source, at most `60` lines printed
per dump), after its own error rather than instead of it:

- the PingSources miura generated for the scanner, with their `Ready` state and
  sink;
- the PingSource adapter's log, filtered to this function and to failures, which
  is the only place the status code a sink answered is recorded;
- the revision pods' own log, selected by their Knative Service label.

That distinction is worth knowing before debugging the scanner itself: a state
ConfigMap that never changes is a delivery symptom, and the adapter's `403` in
the dump names the CIDR tier in `istio-ingress-config`
(`internalPodCIDRs`) that a cluster has to set for its own pod network - see
that chart's `IMPLEMENTERS.md`, "The pod CIDR is per cluster".

## Tests

The script has a `test.sh` harness (`nix build .#checks.<system>.backup-stack-tests-test`
from `nix/scripts`). It runs the built script against a stub `kubectl`, handed
over through `BACKUP_STACK_TESTS_KUBECTL`, so it needs no cluster, and it
shortens the scanner wait through `BACKUP_STACK_TESTS_SCANNER_WAIT` so a scanner
timeout is exercised in seconds rather than in its real quarter-hour. It asserts
that a `RecurringJob` the API rejects fails the Longhorn gate and skips the
dependent backup drill while the independent SeaweedFS and CNPG checks still
run; that the scratch claim's Longhorn volume is labelled with the group -
exactly once, after the marker is written - and that a rejected patch or a
readback that does not show the label fails the drill instead of waiting for a
backup; that a fixture pod left behind by an earlier run is never updated in
place nor deleted; that a standalone `tier2 --longhorn-only` run applies the
recurring-job gate before its backup-dependent drills, and, when the gate's own
fixture apply is rejected, skips those two while the independent no-backup drill
still runs; that a scanner wait that never sees its ConfigMap state reports the
PingSource, the adapter's rejected delivery and the scanner's own log (each
bounded to the newest lines) on top of its own timeout error, while a passing
scanner wait dumps none of that; that a one-shot fixture pod is deleted only
after its log is read, on the failure path as well, and that its claim is
deleted with a bounded request rather than `--wait=true`; that a claim the
cluster accepts and never drops times the drill out with the pods still
referencing it named, without touching a finalizer or re-creating a claim it
could not delete; that a namespace already holding another run's fixture claim
is refused with nothing applied, relabelled or deleted there; and that
`--longhorn-only` reaches Longhorn's own checks
while never contacting the CNPG or SeaweedFS namespaces, cleanup included,
with `tier3` still refused without `--destructive`, and that a run without the
flag still exercises every consumer.

`tier-csi` is covered the same way: a run whose index and wrapper pair read back
consistent passes every check; a missing configuration or credential Secret, an
index that is missing, unreadable, malformed, for another environment, or naming
another claim, volume or backup, and a pair that is ambiguous, mismatched or
never ready each fail the tier instead of passing it; and a passing run deletes
and re-creates no claim and never reads or writes `spec.fromBackup`, which is the
guard that it runs no legacy restore drill. The stub reports one document per index
read, so the bounded eventual consistency is exercised directly: a record still
naming an earlier claim uid and volume generation, or the claim's earlier backups
without the one just completed, passes once a later read holds the expected one,
and one that stays stale fails at the bounded wait naming the difference. A
malformed or ambiguous document is still refused on the first read, and the harness
shortens the poll cadence through `BACKUP_STACK_TESTS_POLL_INTERVAL` so a state that
only converges on a later read costs no real poll interval.

The restore half is driven through the same stub. A run whose restored claim reads
back this run's marker and digest on a Longhorn volume of its own passes, and that
scenario also carries the guards: the source claim is applied once and never
deleted in place, nothing is patched, and no `spec.fromBackup` reference is read or
written. A restore claim whose stored data source names another snapshot is refused
before anything is mounted; a claim bound to the source claim's own volume handle,
and one bound to another CSI driver, each fail the volume check; a reader pod the
volume never reaches reports the claim's own `ProvisioningFailed` event alongside
its failure, and a claim that never binds fails there instead of judging an empty
PV; and restored marker bytes or a blob digest that differ from the source's each
fail the data check, naming both claims.

`tier-auto` has **no harness coverage yet**. Its drill needs a live admission
policy to answer through a live `restore-decision` Function, which the stub
`kubectl` does not model, and faking that answer would move the thing under test
into the harness. What covers that path today is the decision Function's own Go
tests (`functions/restore-decision`) and the staging probes recorded in
`k8s-resources/kyverno-policies/README.md`; a run of `tier-auto` against staging is
the live check. Stating this here rather than implying coverage is the point:
the tier is not exercised by `test.sh`.

## What this deliberately does not do

- **No tier 4 / full disaster recovery.** Rebuilding an empty cluster from
  Drive (restoring every Longhorn volume, re-bootstrapping the CNPG
  cluster, re-mounting the filer) is a runbook, not a script. It needs
  judgement per workload, and automating it here would make the highest
  blast-radius operation in the stack a one-liner.
- **No deployment of anything in the stack**, including the `RecurringJob`s
  a cluster needs for Longhorn backups (the rclone-bridge chart's
  `longhornRecurringJobs` owns those). The single exception is the
  `--ephemeral-recurring-job` fixture, which exists only for the length of a
  test run and only to shorten tier1's wait.
- **No CI wiring**, and no in-cluster RBAC for the script itself.
- **`--keep` leaves real state behind**: the test namespace, the CNPG
  `Backup` CR (deleting it later also removes that backup from the object
  store), the recovery cluster, the marker table in the `postgres`
  database, the `--ephemeral-recurring-job` `RecurringJob`, and the test
  objects under `backup-stack-tests/<run id>/` in all three buckets. The
  script prints each of them at exit. The one-shot fixture pods are the
  exception: they are deleted during the run as their logs are captured,
  because a pod that still references a claim keeps
  `kubernetes.io/pvc-protection` from letting that claim go. Without
  `--keep` it removes all of it except the `backup_stack_tests` marker
  table, which holds the row a CNPG recovery drill verifies. A
  `--longhorn-only` run leaves and reports only the Longhorn side of that
  list. A `tier-csi` run's `--keep` also keeps its two claims and the Longhorn
  volumes behind them, the restored copy included.
- **Nothing here deletes a restore object.** `tier-csi` creates no backup of
  its own beyond the scratch claim's, and it never deletes a prepared
  `VolumeSnapshot`/`VolumeSnapshotContent`, the restore index object, or a
  Longhorn backup behind either. The reconciler's objects accumulate by design
  (a retained backup keeps its pair for good), so a test that cleaned them up
  would be deleting state a later restore depends on. Cleanup removes this run's
  own claims and the namespace, which takes the namespaced snapshot with it; the
  cluster-scoped content stays.
- **`tier-csi` does not test admission.** It restores this run's data into a claim
  that names the prepared snapshot as its data source, and that is all it does:
  no policy reads the wrapper, a claim without a data source is not restored, the
  legacy scanner is not exercised, and replacing a cluster stays a runbook.
- **`tier-auto` does not test cluster replacement or the legacy path either.** It
  proves that this cluster's admission binds one re-created claim of this run's own;
  it says nothing about another cluster, about a claim whose index record was lost,
  or about the legacy `spec.fromBackup` path (which staging turns off).
