# pvc-restore-audit

A staging-only deployment that answers one question the backup stack cannot answer for
itself: after a staging cluster is destroyed and re-created, is the data that came back to
a claim the data that went in?

See [IMPLEMENTERS.md](../../IMPLEMENTERS.md) for chart conventions; this file is about using
the chart.

## Why it exists

Staging's restore path is admitted, not scripted: `MutatingPolicy/pvc-auto-restore`
(chart [`kyverno-policies`](../kyverno-policies)) binds a re-created claim to the
`VolumeSnapshot` prepared for its previous volume, and `functions/restore-scanner` is what
prepared that snapshot from a completed Longhorn backup. Both halves report success at the
level of the API objects they write: a bound claim, a `readyToUse` snapshot, a `completed`
`Backup` CR. None of them say which backup the restored claim's data actually came from.

That distinction is the point of this chart:

- **backup health** — Longhorn's own verdict on the upload: the `Backup` CR reached
  `completed` and the object is in the backup target. It is evidence that *a* copy exists.
- **the audit** — a record of which backups the audit *proved* exist: a checkpoint of the
  volume's snapshots, plus the associations it watched turn into `Completed` backups. It is kept
  outside everything a teardown deletes and checked after a restore against the handle the
  restored claim actually came from. It is evidence that *this* copy is the right one.

The ledger is why the two are different: `/var/lib/staging-restore-audit` on the staging
host is untouched by `staging-cluster-teardown`, which deletes
`/var/lib/rancher/rke2` and `/var/lib/longhorn` and therefore every volume. A restore that
brings back an older backup, or one the audit never proved, still has a `completed` backup
behind it and still passes every backup-health check; it cannot pass a provenance check whose
ledger survived the wipe.

## What the chart creates

Everything lands in namespace `restore-audit`, which the chart itself renders.

| Object | Why |
| --- | --- |
| `Namespace` | one namespace, out of the Istio mesh (see the gotcha below) |
| `PersistentVolumeClaim/pvc-restore-audit-data` | the audited claim: `ReadWriteOnce`, the `frequent` group label plus Longhorn's label-sync marker, no `dataSource` and no opt-out |
| `Deployment/pvc-restore-audit` | one non-root pod, uid/gid/fsGroup 20001, `Recreate` strategy |
| `ServiceAccount` + `Role`/`RoleBinding` (this namespace) | read the claim and its `VolumeSnapshot` |
| `ServiceAccount` + `Role`/`RoleBinding` (longhorn-system) | read Longhorn `Backup`/`Snapshot` CRs |
| `ClusterRole`/`ClusterRoleBinding` | read `PersistentVolume`s and `VolumeSnapshotContent`s |

Every permission is `get`/`list`/`watch`. The audit cannot patch a claim, trigger a restore,
delete a backup or write anything into the cluster, so a verdict nobody agrees with needs a
human rather than a second automation.

The pod mounts:

- the claim at `/data` (`DATA_DIR`), holding a record-for-record mirror of the audit's journal, so
  a snapshot of the volume carries the prefix of the evidence that existed when it was taken,
- the host directory `/var/lib/staging-restore-audit` at `/audit` (`AUDIT_DIR`), as a
  `hostPath` of type `Directory`, holding the authoritative journal under `witness/`, plus
  `ledger.json`, `block.json` and the `archive-<audit id>/` directories.

`Directory` rather than `DirectoryOrCreate` is deliberate: a `DirectoryOrCreate` path is
created `root:root 0755`, which the non-root pod cannot write, so a missing host directory
would produce a pod that runs and audits nothing. A missing `Directory` keeps the pod from
starting, which is the failure worth having.

## Prerequisites

Two things must exist before a sync can succeed, and neither is created here.

1. **The image.** `ghcr.io/aidanhilt/pvc-restore-audit`, built from
   [`nix/custom-images/images/pvc-restore-audit`](../../../../nix/custom-images/images/pvc-restore-audit)
   (see its README) and published separately from this chart. The chart pins a tag and does not
   build it; a cluster that cannot pull it sits in `ImagePullBackOff`. Two tags are in use: the
   chart's default is the released `0.1.0`, and staging overrides it with
   `project-rockhard-backup-audit` — the branch staging's `version` names, sanitized for Docker,
   since a tag cannot carry `/` — together with `pullPolicy: Always`, because a branch tag is
   republished as the branch moves rather than pinned to a release. Publish (and, for a release
   build, bump `image.tag` here) *before* syncing.
2. **The host directory.** Provisioned by NixOS on `big-boi-desktop` in
   `nix/mono-flake/machines/x86_64-linux/big-boi-desktop/configuration.nix`:

   ```nix
   users.groups.staging-restore-audit = {
     gid = 20001;
     members = [ machine-config.username ];
   };

   systemd.tmpfiles.rules = [
     "d /var/lib/staging-restore-audit 0770 root staging-restore-audit - -"
   ];
   ```

   A host rebuild has to land before the pod starts: the group exists so gid 20001 can write
   there, the host user's membership in it is what lets them rename a ledger without root,
   and the age of `-` on the tmpfiles rule means nothing expires or is ever cleaned up.
   Verify on the host with:

   ```sh
   stat -c '%A %u %g %n' /var/lib/staging-restore-audit   # drwxrwx--- 0 20001
   getent group staging-restore-audit                     # staging-restore-audit:x:20001:aidan
   ```

## Enabling it

Off everywhere by default: the chart's `enabled` is `false`, and the `master-stack` entry
that deploys it is `enabled: false` too. Staging is the only cluster that turns it on
(`kubernetes/argocd/configuration-data/staging-cluster/master-stack.yaml`), at sync wave 10
so the restore machinery it observes (wave 9) is already synced.

That entry is also the only place its revision and image are set: it pins `version` to the
branch the image was published under, and passes the chart's own `enabled`, `image.tag` and
`image.pullPolicy` in `defaultValues`. Every other application keeps the cluster's global
`gitRevision`, and both the entry's `enabled` and the chart's are needed — the first decides
whether ArgoCD renders the Application at all, the second whether it renders anything.

Nothing else in the stack has to change: the RecurringJob it relies on belongs to
`applications/rclone-bridge` (`longhornRecurringJobs`), and the claim carries the group label and
the label-sync marker that job selection needs (see "Backup coverage and cadence").

## Running and inspecting it

```sh
kubectl -n restore-audit get deploy,po,pvc
kubectl -n restore-audit logs deploy/pvc-restore-audit --tail=100
kubectl -n restore-audit logs deploy/pvc-restore-audit -f
# the one-shot view, in the pod that already holds both mounts
kubectl -n restore-audit exec deploy/pvc-restore-audit -- /bin/pvc-restore-audit verify
```

Both subcommands read the same environment (`POD_NAMESPACE`, `PVC_NAME`,
`LONGHORN_NAMESPACE`, `RECURRING_JOB`, `DATA_DIR`, `AUDIT_DIR`, `MAX_DATA_BYTES`,
`MAX_AUDIT_BYTES`), which the Deployment sets. `serve` is the long-running process;
`verify` is for a human asking once.

A pod that will not start is almost always one of the two prerequisites, and it says which:

| Symptom | Cause |
| --- | --- |
| `ImagePullBackOff` | image not published (or `image.tag` bumped ahead of the release) |
| `Pending`, `0/N nodes are available ... node(s) didn't match Pod's node affinity/selector` | the node is not named `big-boi-desktop` |
| `FailedMount`/`CreateContainerConfigError` naming `/var/lib/staging-restore-audit` | the host directory has not been provisioned yet |
| `CrashLoopBackOff` with a permission error on `/audit` | the directory exists but is not group-owned by gid 20001 |

`serve` exits `0` on a pass, `1` on a fail and `2` when the outcome is inconclusive. A finding —
the thing that stops all writes — is what it prints a `recovery:` line for before it exits.

## The ledger, and the recovery a finding prints

`/audit` is the half of the audit `staging-cluster-teardown` does not delete:

| File | What it is |
| --- | --- |
| `witness/records-*.log` | the authoritative append-only, hash-chained journal: every transition the audit ever recorded |
| `ledger.json` | the materialized checkpoint: the claim, the volume, the snapshot checkpoint, candidates, the backups proved to exist, prior claim UIDs and archived epochs |
| `block.json` | the block marker: the finding that stops all writes, with the digest of the ledger it blocks |
| `archive-<audit id>/` | where a blocked ledger goes when an operator authorizes recovery |

The journal the ledger is rebuilt from is authoritative on the host path, under `/audit/witness`,
so it is the half that survives the wipe; the claim's `/data` holds a mirror of the same records,
so a snapshot of the volume freezes it at a record boundary. Startup replays the host journal and
refuses when it and the ledger disagree, so the ledger can never claim more than the journal does.
A restore is verified by comparing the two: the data-side mirror must be an intact prefix of the
host journal, and the backup the claim came from must be the newest one the host journal proved.
Only the host half is written until that verdict is in — a restore that fails or cannot be decided
leaves the claim's `/data` exactly as the snapshot cut it, so the evidence the verdict rests on is
still there to read.

Recovery is one rename, and a finding prints it:

```
recovery: mv /audit/ledger.json /audit/archive-<audit id>/ledger.json
```

Use the audit id from the finding that printed it, and nothing else. That rename *is* the
authorization: on the next start the audit checks the archived ledger's digest against the digest
the block recorded, records the recovery, starts a new epoch keeping the archived one's proved
associations (marked as inherited) and every audit record, then removes the block marker. It is
spent once — the same archive cannot authorize a second recovery, and a ledger that disappears
again needs a new finding and a new rename.

Nothing else recovers the audit:

- **do not delete the ledger to clear a complaint.** A complaint is the audit doing its job, and a
  ledger missing without an authorizing archive is a `FAIL`, not a reset.
- **restoring `ledger.json` from a host backup is not supported.** A finding means the evidence no
  longer supports continuing, and the rename is how an operator says "I have looked, archive this
  epoch".
- **a capacity stop is not a finding.** It prints the cap, the footprint and the ways forward, but
  no audit id, so there is nothing to rename: raise `MAX_AUDIT_BYTES`, or copy an
  `archive-<audit id>/` directory off the host path and remove it there yourself, since an archive
  stops counting against the cap once it is gone.

After a recovery, restart the pod so the new epoch starts from a known point:
`kubectl -n restore-audit rollout restart deploy/pvc-restore-audit`.

The host side only has to keep the directory group-writable by gid 20001, which the NixOS rule
above is what provides. Renaming needs write permission on the directory, not on the file, so a
ledger the pod wrote as `20001:20001` is movable by the host user in that group.

Nothing on the host deletes or cleans this directory: there is no recursive tmpfiles rule,
no age, and the teardown helper does not name it.

## Backup coverage and cadence

The claim is backed up because of two labels on it:
`recurring-job-group.longhorn.io/frequent: enabled`, which selects the job, and
`recurring-job.longhorn.io/source: enabled`, which is what makes Longhorn carry the claim's
recurring-job labels onto the volume it provisions (in the Longhorn 1.7 this stack pins, the group
label alone is never synced, so a claim carrying only the group is silently never backed up, and
never restorable). Nothing labels the claim automatically: the chart renders both labels itself
rather than relying on anything else to add them, and an unlabelled volume is never backed up.

Staging's `frequent` group is `longhorn-backup-frequent`, defined by
`applications/rclone-bridge` with staging's own override: every 8 hours (`0 */8 * * *`),
retaining 2 backups per volume. That is the number to keep in mind when reading an audit:
the most recent completed backup of this claim is at most 8 hours older than the audit's
ledger, so after a claim is rewritten the backup carrying the new data may not be proved yet,
and a restore that comes from it is `INCONCLUSIVE` rather than a pass or a fail.

This chart creates no `RecurringJob`, no snapshot job and no schedule of its own. Deleting a
backup or changing the cadence is `applications/rclone-bridge`'s business.

## Limits, and failing closed

`MAX_DATA_BYTES` (default 67108864 = 64 MiB) and `MAX_AUDIT_BYTES` (default 100663296 =
96 MiB) bound the bytes the audit itself occupies, one cap per mount: the mirror under `/data`,
and the witness journal, `ledger.json`, `block.json` and the archives under `/audit`. Files that
merely share a mount — the claim's own data above all — are not counted, so a cap can never fire on
them. The host bound is the larger of the two because the host path holds a full copy of the
journal the claim mirrors, plus the ledger, the marker and one archive per recovery.

They are bounds, not truncation points. A write that would cross its cap is refused, nothing is
written or deleted, and the run exits `1` with the cap, the footprint and the ways forward. A
partial record that was allowed through would leave evidence claiming more than the audit read,
which is the one failure mode worth being loud about.

The rest of the fail-closed behaviour is structural rather than a value:

- the pod cannot start without its host directory (`hostPath` type `Directory`);
- it cannot write the ledger unless the host directory's group matches its gid;
- it cannot repair, re-trigger or delete anything (every permission is read-only), so a
  failed audit waits for a human;
- a claim that fails to be admitted is refused by the cluster's policy, not repaired here.

## Destroying and re-creating the cluster

This is the drill, and it is manual on purpose:

```sh
staging-cluster-teardown     # stops RKE2, deletes /var/lib/rancher/rke2 and /var/lib/longhorn
staging-cluster-setup        # bootstraps a fresh cluster; ArgoCD syncs this chart again
```

What survives and what does not:

| Gone | Survives |
| --- | --- |
| every Longhorn volume, including this claim's | the audit ledger in `/var/lib/staging-restore-audit` |
| the cluster's etcd state, ArgoCD's own state | the backup target (Drive), i.e. every Longhorn backup and the restore index |
| the `VolumeSnapshot`/`VolumeSnapshotContent` wrapper pair | the chart, which re-creates the claim, the RBAC and the Deployment |

The claim comes back as a create, the admission policy binds it to the snapshot prepared for
its previous volume, and the volume restores. The audit then checks what that restore came from
against the ledger the teardown did not delete: `PASS` for the newest proved backup, `FAIL` for an
older one, and `INCONCLUSIVE` for a backup it never proved or for a claim with no `dataSource` at
all. Read it with:

```sh
kubectl -n restore-audit logs deploy/pvc-restore-audit --tail=100
kubectl -n restore-audit exec deploy/pvc-restore-audit -- /bin/pvc-restore-audit verify
```

## Render check

`bash tests/render.sh` (Helm only, no cluster) asserts the parts of the contract that are
easy to break by editing values: nothing renders while `enabled` is false, the pod stays
single-replica/`Recreate`/uid 20001 with both mounts, the claim keeps its group label and its
Longhorn label-sync marker and gains no `dataSource`, auto-restore opt-out or per-job label, no
RBAC rule grants a write verb, both byte
bounds render as base-10 integers, the `master-stack` entry is disabled by default, and staging
is what enables it.

It then renders `master-stack` with staging's values and checks the Application that would
actually be applied: `project-rockhard/backup-audit` as its revision, the chart values it
passes (the chart's `enabled`, the branch image tag and `pullPolicy: Always`), and that no
other Application's revision moved. Those same values are rendered against this chart to prove
the pod, the claim and the image they produce. It cannot see inside the image: what `serve` and
`verify` actually do is the image's own tests, built by the `nix/custom-images` flake.

## Gotchas

- **No `k8s-resources-common` dependency.** That library answers "should this item be
  enabled" for a chart holding many items; this chart holds one, and its single enablement
  question is answered by its own `enabled` value plus the `master-stack` entry — the same
  shape as `miura-funcrepo`.
- **Do not give the claim a `dataSource`.** A claim that names a source is left alone by
  `pvc-auto-restore`, so naming one would replace the admission path this chart exists to
  observe (and on a fresh cluster it would name a snapshot that does not exist yet).
- **Do not add `miura.io/auto-restore: "false"`.** It is that policy's only opt-out: the
  claim would come back empty and the audit would be reporting on a restore that was never
  attempted.
- **Do not drop the claim's `recurring-job.longhorn.io/source: enabled` label.** It is not a job
  selector: it is the marker a claim needs before Longhorn 1.7 carries any recurring-job label onto
  the volume it provisions. Without it the group label is inert, the volume is never backed up,
  and the restore drill has nothing to restore from - with no error anywhere.
- **Do not add a per-job label** (`recurring-job.longhorn.io/longhorn-backup-frequent: enabled`).
  The group is the only knob worth holding here: a specific job name would pin this claim to a
  schedule the `applications/rclone-bridge` groups can rename or retire.
- **Do not scale it to two replicas** or switch the strategy to `RollingUpdate`: the claim is
  `ReadWriteOnce` and `/audit` is one host directory, so the second pod is a second writer.
- **The namespace is out of the mesh by two mechanisms** (this chart's
  `istio.io/injection-policy: "disabled"` annotation, and `restore-audit` in the exclude list
  of `kyverno-policies`' `default-istio-injection`). Both are needed: ArgoCD's
  `CreateNamespace=true` can create the namespace before this manifest applies, and the
  policy only labels a namespace that has no `istio-injection` key. Being outside the mesh
  also means nothing in the mesh can dial it — it serves nobody, so there is nothing to dial.
- **No Pod Security Admission labels on the namespace.** The `baseline`/`restricted` profiles
  forbid `hostPath` volumes, and `/audit` is one.
- **The node selector is a real dependency.** Staging is single-node today, so
  `kubernetes.io/hostname: big-boi-desktop` is a name check; on a cluster whose node is
  called something else the pod stays `Pending` rather than writing a ledger on a host nobody
  is looking at.
