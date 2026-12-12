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
- the Longhorn `RecurringJob` is not created either: tier1 labels a scratch
  PVC with `recurring-job-group.longhorn.io/<group>` and waits for the
  backup that label triggers.

The only objects it creates are its own fixtures - the `--namespace`
namespace holding scratch PVCs and marker data, and short-lived canary pods
next to the Secret each one mounts - and it removes them again unless
`--keep` is given. Consumer credentials reach a canary only as
`secretKeyRef` env vars, so they are never written to disk: a Secret cannot
be mounted across namespaces, which is why each canary runs in its
consumer's own namespace (`longhorn-system`, `postgres`, `seaweedfs`)
rather than in the test namespace.

## Tiers

| Tier | Proves |
| --- | --- |
| `tier0` | Pipeline plumbing: the four Vault-synced Secrets exist with the keys their consumers read (`rclone.conf` plus both plane auth-key CSV lists; `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` or `ACCESS_KEY_ID`/`ACCESS_SECRET_KEY`, plus `AWS_ENDPOINTS`); both plane Services have ready endpoints; the `restore-scanner` Function is `Ready` with its ServiceAccount and state ConfigMap; and each consumer's own SigV4 pair does a PUT/GET/HEAD/DELETE against the plane its `AWS_ENDPOINTS` names. A final cross-plane read (write through the data plane, read through the backup plane) shows the object reached the Drive remote instead of a pod's local VFS cache - a WARN rather than a FAIL, because the upload happens after rclone acknowledges the write. |
| `tier1` | Per-consumer happy paths: a Longhorn `RecurringJob` in the `--job-group` group backs up a scratch PVC (Longhorn-backed, asserted) with byte-identical marker data recorded first; the SeaweedFS filer's `/buckets/gdrive` mount answers a live probe from its own sidecar and the data plane round-trips an object; a CNPG on-demand `Backup` reaches `completed` after a marker row is inserted into the primary. |
| `tier2` | Restore drills: delete the scratch PVC, wait for `restore-scanner` to archive its volume, re-create it, and verify the PVC annotation (`longhorn.io/from-backup`), the re-created volume's `spec.fromBackup`, and byte-identical restored data; a PVC labelled `backup.aidanhilt.com/auto-restore=false` and a PVC whose previous volume has no completed backup are both left untouched across two scanner ticks; a scratch CNPG cluster bootstraps from the backup store (`bootstrap.recovery`) and comes `Ready` containing this run's marker row; with `--destructive`, the filer's metadata PVC is deleted and rebuilt (`remote.meta.sync`) until an object that lives only in Drive is readable through the filer again. |
| `tier3` | Failure drills, all requiring `--destructive`: the backup-plane pod is deleted while a Longhorn backup is in flight and the backup still completes; a data-plane pod is deleted mid-write and a retrying canary still writes every object; the data plane is scaled to zero for `--outage-seconds`, clients fail, and they recover once it returns; and a cross-replica read-your-write loop reports the staleness it observes against the data plane's 1m `dir-cache-time` as a WARN, never a FAIL. |

`all` runs tier0 through tier2 (plus tier3 when `--destructive` is given)
and stops at the first tier that records a failure, because the later tiers
build on it.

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

- **Longhorn backups are RecurringJob-driven.** A fresh scratch volume is
  not backed up until that job's next tick, so a `BACKUP_WAIT` of 15
  minutes (the default) only covers an hourly-or-faster job. Raise
  `--timeout-multiplier` to match the job's interval.
- **`restore-scanner` ticks every 5 minutes** and its drills need two to
  three ticks each (record the claim, archive the vanished one, then stamp
  the re-created one). A full tier2 therefore takes tens of minutes by
  design; the multiplier is the knob.

## What this deliberately does not do

- **No tier 4 / full disaster recovery.** Rebuilding an empty cluster from
  Drive (restoring every Longhorn volume, re-bootstrapping the CNPG
  cluster, re-mounting the filer) is a runbook, not a script. It needs
  judgement per workload, and automating it here would make the highest
  blast-radius operation in the stack a one-liner.
- **No deployment of anything in the stack**, including the `RecurringJob`
  a cluster needs for Longhorn backups.
- **No CI wiring**, and no in-cluster RBAC for the script itself.
- **`--keep` leaves real state behind**: the test namespace, the CNPG
  `Backup` CR (deleting it later also removes that backup from the object
  store), the recovery cluster, the marker table in the `postgres`
  database, and the test objects under `backup-stack-tests/<run id>/` in
  all three buckets. The script prints each of them at exit. Without
  `--keep` it removes all of it except the `backup_stack_tests` marker
  table, which holds the row a CNPG recovery drill verifies.
