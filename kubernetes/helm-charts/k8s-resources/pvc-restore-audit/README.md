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
`Backup` CR. None of them say the claim's bytes are the ones it had before.

That distinction is the point of this chart:

- **backup health** — Longhorn's own verdict on the upload: the `Backup` CR reached
  `completed` and the object is in the backup target. It is evidence that *a* copy exists.
- **the audit** — a record of what this claim's data looked like, kept outside everything a
  teardown deletes, compared against what the volume actually serves after a restore. It is
  evidence that *this* copy is the right one.

The ledger is why the two are different: `/var/lib/staging-restore-audit` on the staging
host is untouched by `staging-cluster-teardown`, which deletes
`/var/lib/rancher/rke2` and `/var/lib/longhorn` and therefore every volume. A restore that
brings back the wrong backup, or an empty volume, still has a `completed` backup behind it
and still passes every backup-health check; it cannot pass an audit whose expectations
survived the wipe.

## What the chart creates

Everything lands in namespace `restore-audit`, which the chart itself renders.

| Object | Why |
| --- | --- |
| `Namespace` | one namespace, out of the Istio mesh (see the gotcha below) |
| `PersistentVolumeClaim/pvc-restore-audit-data` | the audited claim: `ReadWriteOnce`, one Longhorn group label, no `dataSource` and no opt-out |
| `Deployment/pvc-restore-audit` | one non-root pod, uid/gid/fsGroup 20001, `Recreate` strategy |
| `ServiceAccount` + `Role`/`RoleBinding` (this namespace) | read the claim and its `VolumeSnapshot` |
| `ServiceAccount` + `Role`/`RoleBinding` (longhorn-system) | read Longhorn `Backup`/`Snapshot` CRs |
| `ClusterRole`/`ClusterRoleBinding` | read `PersistentVolume`s and `VolumeSnapshotContent`s |

Every permission is `get`/`list`/`watch`. The audit cannot patch a claim, trigger a restore,
delete a backup or write anything into the cluster, so a verdict nobody agrees with needs a
human rather than a second automation.

The pod mounts:

- the claim at `/data` (`DATA_DIR`),
- the host directory `/var/lib/staging-restore-audit` at `/audit` (`AUDIT_DIR`), as a
  `hostPath` of type `Directory`.

`Directory` rather than `DirectoryOrCreate` is deliberate: a `DirectoryOrCreate` path is
created `root:root 0755`, which the non-root pod cannot write, so a missing host directory
would produce a pod that runs and audits nothing. A missing `Directory` keeps the pod from
starting, which is the failure worth having.

## Prerequisites

Two things must exist before a sync can succeed, and neither is created here.

1. **The image.** `ghcr.io/aidanhilt/pvc-restore-audit:0.1.0`, released from
   `functions/pvc-restore-audit` separately from this chart. The chart pins the tag and does
   not build it; a cluster that cannot pull it sits in `ImagePullBackOff`. Build and publish
   (and bump `image.tag` here in the same change) *before* syncing.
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

Nothing else in the stack has to change: the RecurringJob it relies on belongs to
`applications/rclone-bridge` (`longhornRecurringJobs`), and the claim needs only its group
label to be picked up by it.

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

## The ledger, and renaming it by hand

`/audit` holds the audit's own record of what `/data` is expected to look like. It is the
only piece of this that survives `staging-cluster-teardown`, and it is what makes the
post-teardown run meaningful, so:

- **never delete it to clear a complaint.** A complaint is the audit doing its job; a
  deleted ledger turns the next run into a fresh baseline that can only say "consistent
  with itself".
- **rename it to retire it.** After replacing the claim's contents deliberately (a
  re-seeded fixture, a restore the operator has decided is the new baseline), the old
  expectation no longer describes the data and every later run would report a mismatch.
  Move it aside instead, without root:

  ```sh
  ls -l /var/lib/staging-restore-audit
  cd /var/lib/staging-restore-audit
  mv ./<ledger file> "./<ledger file>.retired-$(date +%Y%m%dT%H%M%SZ)"
  ```

  The next start writes a new ledger; the retired one stays on disk as evidence. The exact
  file name is the image's business and appears in its own log lines — the host side only
  needs the directory to be group-writable by gid 20001 and by the host user in that group,
  which the NixOS rule above is what provides. Renaming needs write permission on the
  directory, not on the file, so a ledger the pod wrote as `20001:20001` is still movable.
- **restart the pod after renaming** so the new baseline is written from a known start:
  `kubectl -n restore-audit rollout restart deploy/pvc-restore-audit`.

Nothing on the host deletes or cleans this directory: there is no recursive tmpfiles rule,
no age, and the teardown helper does not name it.

## Backup coverage and cadence

The claim is backed up because of one label,
`recurring-job-group.longhorn.io/frequent: enabled`, which Longhorn carries onto the volume
it provisions. Nothing labels it automatically: an unlabelled volume is never backed up, and
therefore never restorable.

Staging's `frequent` group is `longhorn-backup-frequent`, defined by
`applications/rclone-bridge` with staging's own override: every 8 hours (`0 */8 * * *`),
retaining 2 backups per volume. That is the number to keep in mind when reading an audit:
the most recent completed backup of this claim is at most 8 hours older than the audit's
ledger, so a mismatch inside that window is expected after a claim was rewritten, and one
outside it is a restore problem.

This chart creates no `RecurringJob`, no snapshot job and no schedule of its own. Deleting a
backup or changing the cadence is `applications/rclone-bridge`'s business.

## Limits, and failing closed

`MAX_DATA_BYTES` (default 67108864 = 64 MiB) and `MAX_AUDIT_BYTES` (default 16777216 =
16 MiB) bound how much one run reads. They are bounds, not truncation points: a claim or
ledger larger than its bound is reported and no verdict is recorded for it. A partial scan
that passed would claim the data is intact without having read it, which is the one failure
mode worth being loud about.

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
its previous volume, the volume restores, and the audit compares what arrived against the
ledger the teardown did not delete. Read it with:

```sh
kubectl -n restore-audit logs deploy/pvc-restore-audit --tail=100
kubectl -n restore-audit exec deploy/pvc-restore-audit -- /bin/pvc-restore-audit verify
```

## Render check

`bash tests/render.sh` (Helm only, no cluster) asserts the parts of the contract that are
easy to break by editing values: nothing renders while `enabled` is false, the pod stays
single-replica/`Recreate`/uid 20001 with both mounts, the claim keeps its one group label
and gains no `dataSource` or auto-restore opt-out, no RBAC rule grants a write verb, the
`master-stack` entry is disabled by default, and staging is what enables it. It cannot see
inside the image: what `serve` and `verify` actually do is `functions/pvc-restore-audit`'s
own tests.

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
