# rclone-bridge

Two [rclone `serve s3`](https://rclone.org/commands/rclone_serve_s3/) gateways in front of **one** Google Drive remote, so
the rest of the cluster can treat Google Drive as an S3 endpoint (SigV4-signed, path-style, bucket = directory in the
environment's own root inside the Drive remote).

It is not a backup system on its own: it is the storage endpoint that Longhorn's `backupTarget`, CNPG's
`barmanObjectStore` and SeaweedFS's remote mount point at.

## The two planes

| Plane | Service | Replicas | VFS cache | Consumers |
| --- | --- | --- | --- | --- |
| data | `rclone-bridge-data.backup.svc.cluster.local:8080` | 1 | `full`, on a cache PVC | SeaweedFS (the live remote mount) |
| backup | `rclone-bridge-backup.backup.svc.cluster.local:8080` | 1 | **off** | Longhorn, CNPG |

The two planes differ only in that table: same image, same remote, same SigV4 auth scheme, different cache behaviour and
auth keys.

**The backup plane's cache is off on purpose.** With `--vfs-cache-mode full`/`writes`, an S3 `200 OK` only means rclone
accepted the object into its local cache; the upload to Drive happens afterwards. That is fine for the data plane (a
SeaweedFS tiering target, where the cache PVC plus a retried upload is the durability story) and unacceptable for CNPG
WAL acknowledgement and Longhorn backup completion, which is why those two talk to the cache-less plane.

Both planes run with a small `--dir-cache-time` (1m data, 5s backup): listings are served from each process's own VFS
directory cache, so with N replicas the cross-instance staleness window is exactly that value.

## The environment root

One Drive remote is shared by every environment that runs this chart, so nothing is served from the remote's top level:
`rcloneBridge.root` names this environment's own directory, and both planes serve `<remote>:<root>` (`gdrive:staging-cluster`
in staging) rather than `<remote>:`. The bucket names the consumers dial do not change - they are interpreted relative to
that root:

| What | Value | Where it lands in Drive |
| --- | --- | --- |
| data plane `serve s3` | `<remote>:<root>` | SeaweedFS' `seaweedfs-data` bucket -> `<root>/seaweedfs-data` |
| backup plane `serve s3` | `<remote>:<root>` | `s3://longhorn-backups@local/` -> `<root>/longhorn-backups` |
| backup plane's `bucket-init` initContainer | `rclone mkdir <remote>:<root>`, then `<root>/<bucket>` per `bucketInit.buckets` entry | the root itself, then one directory per consumer |

The restore path is unchanged by this: the CSI reconciler still writes `restore-index-<environment>.json` into the
`longhorn-backups` bucket through the backup plane, so it ends up at `<root>/longhorn-backups/` and two environments can
never share an index - the bucket is per root, and `restoreCSI.environment` is per environment.

**`rcloneBridge.root` has to be set per environment.** `values.yaml` carries no value for it: a root defaulted in the
chart would be one directory shared by every environment, which is what this separation exists to prevent. Each cluster
sets its own in its `configuration-data` (`staging-cluster` uses `staging-cluster`), and a render that names no root
fails - an omitted or empty root, and anything that is not a single path component matching
`[A-Za-z0-9][A-Za-z0-9._-]*` (`templates/_helpers.tpl`). An empty root would expose the shared remote's top level to
every environment at once, and a `/`, a leading dot or `..` would resolve outside this environment's directory.
`helm lint` renders the chart with these same rootless values and reports the resulting template failure as an info line
rather than a lint error, so a clean lint says nothing about whether a root is set; `tests/render.sh` is what asserts the
failure (see "Render check").

Two consequences worth knowing before changing it:

- **Changing the root does not move data.** Objects already in Drive stay where they are; the planes simply stop listing
  them, so from the consumers' side a different root looks like a remote whose buckets are empty, not like a rename.
  Move them deliberately (`rclone copy`/`move` between the two paths against the remote) or accept the loss, then restart
  the backup plane's pod (`kubectl -n backup rollout restart deploy/rclone-bridge-backup`) so `bucket-init` creates the
  new root and its buckets.
- **Direct remote access names the root explicitly.** A human or a tool signing its own requests against Drive addresses
  `<remote>:<root>/<bucket>/...` - e.g. `rclone cat gdrive:staging-cluster/longhorn-backups/<object>`. The S3 consumers
  above do not: they keep using the bare bucket names.

## Credentials

Nothing secret is in this chart. The Deployment mounts one Secret, `rclone-bridge-config` in namespace `backup`:

| Key | Contents |
| --- | --- |
| `rclone.conf` | the `[<remote>]` stanza: OAuth client id, client secret and token JSON |
| `authKeyDataPlane` | the CSV of SigV4 `access_id,secret` pairs the data plane accepts (one CSV-quoted field per credential) |
| `authKeyBackupPlane` | the CSV of SigV4 `access_id,secret` pairs the backup plane accepts (one CSV-quoted field per credential) |

Each pair is written as a CSV-quoted field, `"<access_id>,<secret_access_key>"` - a comma between the two halves, not a
colon - because `RCLONE_AUTH_KEY` is a stringArray option and rclone's env encoding for one is RFC 4180 CSV: it splits the
value into fields, then requires exactly one comma per field. A colon-separated pair fails that check at startup
(`parsing auth list failed: "invalid auth pair: expecting a single comma"`) and kills `rclone serve s3`.

The Secret also carries a handful of extra keys (`drive_client_id`/`drive_client_secret`/`drive_token`, and the
individual `accessKey*`/`authKey*` values the two CSVs are templated from). They are harmless: the chart reads only the
three keys above.

It is produced by the usual pipeline, never by hand:

1. The four `vault-config` entries behind it (`rclone-bridge`, `longhorn-backup`, `postgres-backup`,
   `seaweedfs-remote`) are what write those Vault paths - `k8s-resources/vault-config/values.yaml` defines the contents and
   `nix/terraform/modules/vault` provisions the mount/KV secret/policy/Kubernetes auth role from them. The `rclone-bridge`
   entry renders `rclone.conf` from the three Google-side values - `drive_client_id`, `drive_client_secret`,
   `drive_token`, fed by `keepass-retrieve-secret` in `terragrunt/<cluster>/vault/terragrunt.hcl` - and its two per-plane
   CSVs (`authKeyDataPlane`/`authKeyBackupPlane`) are **templated from six Terraform-generated `random_password`s**: a
   generated access key id and a generated secret access key for each consumer (`accessKeyLonghorn`/`authKeyLonghorn`, and
   the `cnpg`/`seaweedfs` pairs). Nothing about the SigV4 credentials comes from KeePass.
2. Those same generated credentials are also declared by the consumer entries - `longhorn-backup`, `postgres-backup`,
   `seaweedfs-remote` - which is how each consumer's Secret carries the credentials its own access id signs with. Sharing
   is by `key_name`: the bridge and the consumer declare the same `key_name`, so the generator resolves both to one
   `random_password` per environment and one value reaches the CSV and the consumer's Secret. Longhorn and SeaweedFS read
   the AWS-standard key names (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`); CNPG's barman object store reads
   `ACCESS_KEY_ID`/`ACCESS_SECRET_KEY`, so that one secret uses the CNPG names instead. All three also carry
   `AWS_ENDPOINTS` with the plane URL the consumer dials.
3. `k8s-resources/vault-config` renders the `VaultAuth`/`VaultStaticSecret` pairs that sync those four paths into
   `rclone-bridge-config` (ns `backup`), `longhorn-backup-credentials` (ns `longhorn-system`), `postgres-backup-credentials`
   (ns `postgres`) and `seaweedfs-remote-credentials` (ns `seaweedfs`).

Those four Secret names/keys are a fixed contract with the consumers (Longhorn's `backupTargetCredentialSecret`, the CNPG
cluster spec, SeaweedFS' remote mount) - see the entries at the bottom of
`kubernetes/helm-charts/k8s-resources/vault-config/values.yaml`.

The remote name is set once, in `rcloneBridge.remote` below, and the `[<remote>]` heading of the synced `rclone.conf`
(written by the `rclone-bridge` vault-config entry) has to match it: the Deployment serves `<remote>:<root>` while the
credentials for that remote come from the Secret's config file.

### The config file at runtime: a read-only source plus a writable working copy

rclone rewrites `rclone.conf` at runtime: when it renews the Drive OAuth access token it saves the new token back into its
config file. Mounting the Secret straight at `RCLONE_CONFIG`'s path therefore failed on every boot -
`ERROR: Failed to save config after 10 tries: ... /config/..data/rclone.conf<n>: read-only file system` - and the renewed
token only ever lived in the process's memory. Each plane's pod now gets:

| Path | Backing | Role |
| --- | --- | --- |
| `/config-ro` | the `rclone-bridge-config` Secret, `readOnly` | the SOURCE the token was synced from |
| `/config` | a per-plane `emptyDir`, writable | the working copy rclone reads and saves into |

A `config-init` initContainer in each plane seeds the working copy only when it is missing or empty
(`[ ! -s /config/rclone.conf ]`), so an existing copy - and the freshest token in it - is left alone. `RCLONE_CONFIG` still
points at `/config/rclone.conf`, now the writable copy. The backup plane's `bucket-init` initContainer (see "Bucket init")
seeds that same copy the same way, because its own credentials come from it and it must not depend on which of the two
init containers the library renders first.

What that buys, and what it does not:

- **A container restart inside the same pod keeps the newest token** (a crashed `rclone` restarts, the seed is skipped and
  the saved token is reused). That is the whole point of the layout.
- **An `emptyDir` does not survive pod deletion.** A recreated pod (rollout, eviction, node drain) starts from the
  Vault-synced token again and re-renews on first use. Nothing is lost: the refresh token - the part that actually
  matters - never changes.
- **Each plane has its OWN working copy** (`persistence.working-config-data` / `persistence.working-config-backup`). An
  `emptyDir` volume is shared by everything that mounts it, so one copy per controller is what keeps the two planes from
  ever writing the same `rclone.conf` concurrently.
- **VSO still owns the source and keeps rewriting it** on its own sync interval; nothing here writes back to Vault, so a
  token renewed at runtime is never persisted beyond the pod. A write-back path into Vault - the thing that would give
  continuity across pod recreations - is a separate, future design, not part of this chart.

## Prerequisites

### A Google Drive OAuth client and token

`rclone serve s3` on a server has no interactive login, so the remote's token has to be minted somewhere else first:

1. On a workstation, with `rclone` >= 1.75.1:
   `rclone config create gdrive drive client_id <id> client_secret <secret> scope drive`, then `rclone config reconnect gdrive:` to complete the
   browser flow.
2. Copy the `[gdrive]` section out of `rclone config file` (`rclone config show gdrive` prints it too). The `token` line
   ends up being a JSON object plus a `scope` line; everything in that section is what `drive_token`/the other two
   variables carry, one per Terraform variable.
3. Store the three Google-side values in KeePass (this repo's convention is a `Server/...` entry, read by
   `keepass-retrieve-secret`):

   | Terraform variable | KeePass field |
   | --- | --- |
   | `drive_client_id` | `Username` |
   | `drive_client_secret` | `Password` |
   | `drive_token` | `token` (the JSON object only, single line) |

   Those three are the whole KeePass surface of this chart. The SigV4 credentials the two planes accept never touch
   KeePass: Terraform generates them (`random_password`, one access key id + one secret access key per consumer), writes
   them into the bridge's `--auth-key` CSVs and into each consumer's Secret, and keeps them in state. Terraform never
   re-rolls them spontaneously, so a rotation is a deliberate `-replace` of that one resource - and because the bridge and
   that consumer read the same resource, the new value lands in the CSV and in the consumer's Secret in the same apply. See
   the `Rotation` note at the top of those entries in `kubernetes/helm-charts/k8s-resources/vault-config/values.yaml`.

   The entry path used by the checked-in `terragrunt/staging-cluster/vault/terragrunt.hcl` is `Server/Rclone Bridge`;
   change it there if yours differs.

   **Only a cluster that enables the stack needs these values.** All six variables are declared by the four `vault-config`
   entries above, in that chart's shared base values, so every cluster running `nix/terraform/modules/vault` gets a
   `variable` block for them - and each declares `default: ""`, i.e. optional and empty. That is what lets a cluster which
   never enables the backup group (`qa-cluster`, `prod-cluster`) run its `vault` plan/apply with no KeePass entry and no
   extra terragrunt input at all. `staging-cluster` is the one that turns the group on (`rclone-bridge: {enabled: true}`
   in its `master-stack.yaml`, which the entries' `groupName` mirrors into this chart), so it is the one that has to
   supply all six. The defaults are empty rather than placeholder credentials on purpose: a cluster that enables the
   stack without wiring the values gets a Vault secret of empty strings and an rclone that fails to authenticate at
   use-time, instead of every cluster's `vault` plan demanding secrets it will never use. Variables that declare no
   `default` at all are still required (how `miura_username`/`miura_password` behave), so this is per-variable, not a
   blanket relaxation.
4. `drive_token`'s JSON contains a refresh token, so rclone keeps the access token fresh on its own; the value only has to
   be replaced if the refresh token is revoked (Google expires them after 6 months of disuse, or on a password change).

### A cache StorageClass that can do ReadWriteMany

The data-plane replica mounts the cache PVC, so `persistence.cache` needs an RWX-capable StorageClass (Longhorn's
share-manager provides it). The access mode stays RWX at a single replica because each replica writes its own
`/cache/<pod name>` subdirectory, so scaling the data plane back up must not require a PVC change. Set
`persistence.cache.storageClass` if the cluster default is not RWX-capable.

## Wiring the consumers

- **Longhorn**: `defaultSettings.backupTarget: s3://longhorn-backups@local/` and
  `defaultSettings.backupTargetCredentialSecret: longhorn-backup-credentials` in the cluster's `configuration-data`
  Longhorn values. The bucket name is the `longhorn-backups` directory inside the backup plane's root (so
  `<root>/longhorn-backups` in Drive); the backup plane's `bucket-init` initContainer creates it (see "Bucket init"
  below).
- **CNPG**: a `barmanObjectStore` whose endpoint is `http://rclone-bridge-backup.backup.svc.cluster.local:8080` and whose
  `s3Credentials` reference `ACCESS_KEY_ID`/`ACCESS_SECRET_KEY` in `postgres-backup-credentials`.
- **SeaweedFS**: its remote mount reads `seaweedfs-remote-credentials`, whose `AWS_ENDPOINTS` points at the **data** plane.

## Bucket init

A remote's buckets are directories below the environment root (see "The environment root"), and the consumers above expect
theirs to exist. This chart creates them from a `bucket-init` initContainer on the **backup plane's** Deployment, so
neither a human nor a test harness has to (`backup-stack-tests` is deliberately consume-only):

- **It talks to the remote directly**, `rclone mkdir <remote>:<root>` and then `<remote>:<root>/<bucket>` per
  `bucketInit.buckets` entry, using the same Vault-synced `rclone.conf` and the same pinned rclone image the planes run.
  It does **not** go through either S3 plane: running inside the backup plane's own pod, dialing a plane would mean
  waiting on a Service this pod has to answer.
- **It creates the environment root first**, then one bucket below it per `bucketInit.buckets` entry, so a bucket can
  never exist outside what the planes expose. A path it cannot create stops it with an error, not a warning.
- **It runs on every backup pod start.** `rclone mkdir` on an existing directory succeeds, so re-running it is a no-op,
  and nothing is ever deleted or overwritten.
- **It is backup-plane only.** The data plane's claim is the one the admission-time restore decision refuses, so making
  that plane's own start depend on bucket init would be the same deadlock in a smaller loop. The backup plane has no PVC,
  and this initContainer mounts none either: only the Secret's read-only `rclone.conf` and the plane's writable working
  copy (see "The config file at runtime").

### Why not a post-sync hook Job

It used to be one (`<release>-bucket-init`, `post-install,post-upgrade`), and that was the bootstrap cycle it could not
break: the data plane's cache claim is admitted through the fail-closed restore decision, which reads the environment's
restore index out of the Longhorn bucket through the backup plane - and that bucket did not exist yet, because the Job
that creates it only runs **after** a sync that succeeds. A release whose claim is refused never reaches its post-sync
hooks, so the bucket that would unblock it was never created. Deleting the Job was not enough on its own: the ordering
had to invert, which is what an initContainer does. The buckets are now a precondition of the backup plane starting
rather than a consequence of the sync finishing.

**The accepted trade is eventual, not atomic, recovery.** Nothing here makes PVC admission wait for the bucket; a claim
created in the window before `bucket-init` has run is refused exactly as before. What changes is that the window
closes on its own:

- A failed `bucket-init` fails the backup plane's pod, which kubelet restarts with its own backoff - the retry loop a
  remote that is briefly unreachable, rate-limited or credential-lagging needs. The pod sits in `Init:CrashLoopBackOff`
  for as long as that lasts, which is visible in `kubectl -n backup get pods` rather than silent.
- The refused claim is retried by Argo CD on its own sync retry policy once the sync fails on it. Those retries are what
  normally pick the claim up as soon as the buckets exist.
- If the automatic retries have exhausted themselves by then, nothing is broken - the sync simply has to be started
  again: re-sync (or `argocd app sync rclone-bridge`) after `bucket-init` has succeeded. Nothing is half-created; a
  retried sync re-applies the same objects.

A `bucket-init` that keeps failing without the pod ever starting is a real failure, not a retry in progress: read it and
the pod's events, which is where the shell's own `could not create remote path ...` line shows up.

```sh
kubectl -n backup logs deploy/rclone-bridge-backup -c bucket-init
kubectl -n backup describe pod -l app.kubernetes.io/name=rclone-bridge | grep -A 5 'Init Containers:'
```

It reads `rclone.conf` from the plane's writable working copy at `/config/rclone.conf`, seeding that copy from the
read-only Secret mount at `/config-ro` when it is missing or empty - the same seeding `config-init` does, done in both
places so valid credentials never depend on which init container the library happens to render first.

Override it in the cluster's `configuration-data` overrides:

```yaml
rcloneBridge:
  bucketInit:
    enabled: true          # false drops the initContainer from the backup plane
    buckets:               # one bucket per consumer, each below the environment root
      - longhorn-backups
      - cnpg-backups
```

## Restore scanner RBAC

`restoreScanner` (on by default) ships the cluster-side half of the restore path: the `restore-scanner` ServiceAccount in
namespace `miura`, a ClusterRole/ClusterRoleBinding granting `get`/`list`/`watch` on PVCs and PVs, `get`/`list` on
`backups.longhorn.io`, `get`/`list`/`watch`/`patch` on `volumes.longhorn.io` (group `longhorn.io` - the scanner records its
decision by patching the Volume CR's `spec.fromBackup`), `patch` on PVCs, and an initially empty `restore-mappings`
ConfigMap. The restore implementation itself is not part of this chart.

The three things the scanner touches that a ClusterRole cannot scope are granted as separate, named `Role`s instead:

| Role | Namespace | Grants |
| --- | --- | --- |
| `<release>-restore-scanner-state` | `restoreScanner.namespace` (`miura`) | `get`, `update` on the `restoreScanner.mappingsConfigMap` ConfigMap only |
| `<release>-restore-scanner-backup-target` | `restoreScanner.longhornNamespace` (`longhorn-system`) | `get` on the `backup-target` `settings.longhorn.io` object only |
| `<release>-restore-scanner-recurring-jobs` | `restoreScanner.longhornNamespace` (`longhorn-system`) | `get`, `list` on `recurringjobs.longhorn.io` only |

- The state `Role` carries no `create` on purpose: the ConfigMap is this chart's object, and the scanner treats a missing
  one as a wiring error rather than provisioning it.
- The `backup-target` `Setting` is read-only and only used as a fallback, when a completed `Backup` CR has no
  `status.url` yet and the restore URL has to be composed from the configured backupstore.
- The `recurringjobs` `Role` is read-only and names no object: that read is how a volume's recurring-job labels are
  resolved to the job that actually backs it up, so a job list the scanner cannot read is a run it refuses rather than
  one that silently treats every claim as unbacked (see "Longhorn backup coverage" below).
- `restoreScanner.longhornNamespace` is a hard contract with the scanner's own `LonghornNamespace` and with
  `longhornRecurringJobs.namespace`; all three name where Longhorn's CRs live.
- With `restoreCSI.enabled`, a third Role (`<release>-restore-scanner-lease`) grants `get`/`create`/`update` on `leases` in
  `restoreCSI.namespace`, and the ClusterRole gains the namespace and snapshot rules listed under "CSI restore
  reconciliation" below.

`helm lint` only renders the chart's own `values.yaml`, so the rendered RBAC is worth one look after a change here:

```sh
chart=kubernetes/helm-charts/applications/rclone-bridge
helm dependency build "$chart"
helm template rclone-bridge "$chart" | grep -B 1 -A 14 'restore-scanner-state$'
helm template rclone-bridge "$chart" | grep -B 1 -A 12 'restore-scanner-backup-target$'
```

### Argo CD owns the ConfigMap, the scanner owns its `data`

`restore-mappings` is rendered by this chart with `data: {}`, and the scanner fills that map in as it scans. Left alone,
Argo CD sees the scanner's keys as an out-of-sync diff and, with `syncPolicy.automated.selfHeal` on, reverts them on the
next reconcile - the state never survives a sync.

So the Argo CD side of this lives in the app's `master-stack` entry, not in the chart: `ignoreDifferences` on that
ConfigMap's `/data`, plus the `RespectIgnoreDifferences=true` sync option `master-stack` adds to an Application that
declares one. Metadata and existence stay Argo CD's; only the `data` field belongs to the scanner. A cluster that renders
this chart some other way has to reproduce both halves, or the scanner's state is wiped on every sync.

## CSI restore reconciliation (off by default, on in staging)

The restore-scanner function has a second restore path beside the legacy `spec.fromBackup` scanner: a CSI reconciler
(`functions/restore-scanner/internal/csireconcile`) that owns one environment's restore index and prepares the
pre-provisioned CSI snapshot pair a restored claim would be admitted from. The chart's own default is `restoreCSI.enabled:
false`; turning it on is a per-cluster decision in that cluster's `master-stack` entry, and `staging-cluster` is the one
environment that sets it true today.

The legacy `spec.fromBackup` path is still the only path that ever initiates a restore, and it is unchanged here: it does not
work on Longhorn 1.7 (the chart this repo pins today) and stays running as-is until the CSI path replaces it. A cluster that
has cut over turns it off explicitly with `restoreCSI.legacyScanner.enabled: false`, which renders
`RESTORE_LEGACY_ENABLED: "false"` into `restore-csi-config`; the chart default is `true`, so no environment's behavior changes
unless it says so. `staging-cluster` is the one place that turns it off.

| `restoreCSI.enabled: true` renders | Purpose |
| --- | --- |
| `VolumeSnapshotClass` `<restoreCSI.snapshotClassName>` (`driver.longhorn.io`, `deletionPolicy: Retain`) | the class every prepared wrapper names; a default class would let another controller's snapshot stand in for a backup |
| ConfigMap `restore-csi-config` in `<restoreCSI.namespace>` | the reconciler's non-secret configuration; the function reads it through `runtime.envFrom` |
| `Role`/`RoleBinding` `<release>-restore-scanner-lease` | `get`/`create`/`update` on `leases` in `<restoreCSI.namespace>`, the lease that keeps overlapping runs apart |
| two rules on `<release>-restore-scanner` ClusterRole | `get` on `namespaces`, and `get`/`create` on `volumesnapshots` plus `volumesnapshotcontents` |
| `ServiceAccount` `<restoreCSI.decision.serviceAccountName>` and `ClusterRole`/`ClusterRoleBinding` `<release>-restore-decision` | the admission-time decision function's own least-privilege identity: `get`/`list` on `storageclasses`, and `get` on `volumesnapshots` and `volumesnapshotcontents`. Read-only, no Secret access, no writes |

`helm lint` only renders the default values, where `restoreCSI.enabled` is false and all of the above is absent, so render the
opted-in branch after changing anything here:

```sh
chart=kubernetes/helm-charts/applications/rclone-bridge
helm dependency build "$chart"
render="$(helm template rclone-bridge "$chart" --set restoreCSI.enabled=true \
  --set restoreCSI.environment=example --set restoreCSI.backup.bucket=longhorn-backups)"
printf '%s' "$render" | grep -A 4 'kind: VolumeSnapshotClass'
printf '%s' "$render" | grep -A 16 'restore-csi-config$'
printf '%s' "$render" | grep -B 1 -A 12 'restore-scanner-lease$'
printf '%s' "$render" | grep -B 1 -A 8 'restore-decision$'
```

What one tick does, once enabled: it grows the environment's index from what the cluster currently binds and from the
Longhorn `Backup` CRs, writes it back unconditionally, then makes a pair exist for each retained reference. It **admits
nothing**: no PVC, no `VolumeSnapshot` consumer and no policy reads its report. Admission is a separate object —
`functions/restore-decision`, called by the Kyverno `pvc-auto-restore` policy in `k8s-resources/kyverno-policies` and enabled
per cluster by that chart's own `pvc-auto-restore.enabled` value, which `staging-cluster` alone turns on. Neither the policy nor
the function has been validated against a live staging create yet. It also
**deletes nothing**: no wrapper is ever removed, adopted, overwritten or pointed somewhere else, and the `Retain` policy is
what keeps a wrapper's deletion from touching the backup behind it.

**Only a claim an enabled backup job selects gets new history.** A record's whole purpose is to refuse admission of a
re-created claim until a backup of its previous volume exists, so recording a claim no job backs up would refuse it a
fresh start for coverage it never had. The run therefore resolves each bound claim's Longhorn `Volume` labels against the
enabled `task: backup` `RecurringJob`s in `restoreScanner.longhornNamespace` first: a group label or a per-job label counts
only when it names a job that exists, is enabled and takes backups, the automatic `default` group is never enrollment,
and a claim whose enrollment cannot be settled — a job or group a label names that resolves to nothing, a volume the
cluster's `Volume` list does not hold, a volume two claims are bound through, a job list that cannot be read — fails the
run before anything is written. That is the same reading `nix/scripts`' `staging-cluster-teardown` gate makes, so a claim
the gate reports as unenrolled is one this run records nothing for.

**No record is ever removed.** History is additive: a claim that stops being enrolled (its label removed, its job
retired, or the claim re-created on a volume nothing backs up) keeps every generation and reference the index already
holds, because a later re-creation of that name is still restored from them. Nothing prunes history for a claim that no
longer exists either, and there is no reset of one claim's history: the index object is per environment, so a
deliberately fresh start means deleting `restore-index-<environment>.json` from the backup target, which discards the
history of every claim in that environment.

The credentials are not in this chart. The reconciler signs its own requests against the Longhorn backup target with the same
key pair Longhorn's `backupTargetCredentialSecret` uses, synced into namespace `miura` as `restore-csi-credentials`
(`RESTORE_CSI_ACCESS_KEY_ID`/`RESTORE_CSI_SECRET_ACCESS_KEY`) by `k8s-resources/vault-config`'s `restore-csi` entry, which
belongs to the same group as the rest of this stack.

### Bootstrapping and opting in

1. `terragrunt apply` the cluster's `vault` module. The `restore-csi` Vault entry's mount, KV secret, policy and Kubernetes
auth role are emitted by `nix/terraform`'s generic per-entry generator, so they do not exist until that apply runs. Nothing
about the function can stand in for it.
2. Let `hashi-vault` and its `vault-config` dependentApp sync, then confirm both objects exist in `miura`:

   ```sh
   kubectl -n miura get secret restore-csi-credentials
   kubectl -n miura get vaultauth restore-csi-auth
   ```

3. Set `restoreCSI.enabled: true` for that cluster (its `master-stack.yaml` entry's `defaultValues`, or a
   `configuration-data/<cluster>/rclone-bridge.yaml` value file) together with its own `restoreCSI.environment` and
   `backup` block, and let Argo CD sync. `staging-cluster` already does this, so a staging bootstrap is steps 1, 2 and 4.
4. Replace the function's pod so it reads the new environment: environment from a ConfigMap or Secret is resolved when the
   pod starts, so a Knative scale-from-zero picks it up but a running pod does not. The same applies to a rotated credential,
   and to any later change of `restoreCSI.environment` or `backup`.

Until step 2 has produced the Secret, or until step 4 replaces a pod that predates it, an enabled deployment reconciles
nothing: the function logs the missing configuration every tick and fails that tick's CSI run, while its legacy path keeps
running. Nothing about that is silent - the run's own log line names the unset or unreadable configuration - and nothing about
it is admitted either way, because no policy reads the index or the wrappers.

`restoreCSI.environment` is the reconciler's identity: it names the index object (`restore-index-<environment>.json` in the
backup target) and the labels on every wrapper it prepares, which is why two environments can never share one index and why
nothing defaults it.

### Opting out

Set `restoreCSI.enabled: false`. That removes the `VolumeSnapshotClass`, the ConfigMap and the lease RBAC from the release and
stops new wrapper preparation; the wrappers and the index object already written stay, because nothing here deletes them.
Dropping the ConfigMap's `RESTORE_CSI_ENABLED` is enough to stop the reconciler on its own, and the legacy scanner keeps
running either way.

### Checking it

```sh
kubectl -n miura get configmap restore-csi-config
kubectl get volumesnapshotclass restore-csi-longhorn -o jsonpath='{.deletionPolicy}'
kubectl -n miura get lease restore-csi-reconcile
kubectl get volumesnapshots,volumesnapshotcontents -A -l restore-csi.miura.io/managed=true
kubectl -n miura logs -l serving.knative.dev/service=restore-scanner -c user-container --tail=100 \
  | grep -E 'restore-scanner: (legacy|csi)'

# the index object itself, under the backup target's directory (the bucket below this environment's root)
rclone --config rclone.conf cat gdrive:staging-cluster/longhorn-backups/restore-index-staging-cluster.json | jq .
```

The tick's log line names each path and how it ended, e.g. `csi: outcome=completed lease=true index=true claims=N ready=N
blocked=N`. A `busy` or `lease-held-elsewhere` outcome is logged as `no work done` on purpose: those runs did nothing, and the
request is still a success. **`ready=` is a report, not an admission decision** - nothing acts on it, and a claim it names as
ready is not thereby restorable.

### Deployment risks

- **A missing index starts empty, and that loses history.** An index object that is confirmed absent (from a bucket that
  answered for itself) is initialised empty with a conspicuous warning, because an absent index cannot be told apart from a
  lost one. Nothing recorded before that point is recovered: a claim whose volume was already deleted has no reference to
  restore from until a later run records one, and a claim can be deleted in the meantime. An index that is merely
  unreadable, malformed, or written for another environment fails the run instead of being replaced.
- **Run serialization is best effort.** The backup plane ignores conditional writes, so the lease narrows the window rather
  than fencing it: a run that pauses past its lease duration can be overtaken and can still overwrite a newer index when it
  resumes. That residual stale-writer overwrite is an accepted risk, not a bug to be found later.
- **Superseded wrappers accumulate.** Each claim retains its three newest references, and each retained reference has its own
  pair, so a claim that churns through backups leaves pairs behind for good. There is no automatic deletion to schedule.

## Longhorn backup coverage (recurring jobs)

A Longhorn backup target is only an endpoint. **Nothing is backed up until a `RecurringJob` applies to the volume**, and
Longhorn decides that purely by label, so coverage is opt-in per PVC. This chart ships the schedules, in
`longhorn-system`, from `longhornRecurringJobs`:

| Group | Job | Cron | Retain |
| --- | --- | --- | --- |
| `standard` | `longhorn-backup-standard` | `0 2 * * *` (daily, 02:00) | 14 backups |
| `frequent` | `longhorn-backup-frequent` | `0 */4 * * *` (every 4 hours) | 7 backups |

Both are `task: backup` (incremental: Longhorn takes one full backup of a volume, then increments), `concurrency: 1` so a
tick cannot stampede the cache-less backup plane, and both write through the backup plane's S3 endpoint
(`s3://longhorn-backups@local/` in the cluster's Longhorn values). Being `longhorn.io` CRs in `longhorn-system`, they
require Longhorn's CRDs to exist first; that ordering is what the master-stack sync waves give (Longhorn is wave `-10`,
this app wave `9`). Each job also carries `spec.name`, equal to its `metadata.name`: Longhorn 1.8's datastore validation
rejects a `RecurringJob` whose `spec.name` is empty or differs from `metadata.name` (`invalid job Name empty`).

### Per-cluster cadence and retention

A cluster tightens the schedule in its own `master-stack` entry rather than in this chart, so the values above stay the
default for every environment that says nothing. `staging-cluster` is the one that does: `frequent` every 8 hours
keeping 2, `standard` daily keeping 3.

```yaml
longhornRecurringJobs:
  groups:
    frequent:
      cron: "0 */8 * * *"
      retain: 2
    standard:
      cron: "0 2 * * *"
      retain: 3
```

**Lowering `retain` prunes backups.** It is a per-volume ceiling, not a floor: Longhorn deletes the oldest completed
backups of a volume beyond the count as the job runs, so a cluster dropping from 14 to 3 loses those backups permanently
the first time `longhorn-backup-standard` runs again. It also loses them as restore sources - the restore path can only
restore a backup that still exists (see "Relationship to restore" below).

### Opting a volume in

Put the labels on the volume, or on the PVC and let Longhorn carry them onto the volume it provisions. The PVC route
needs **both** labels: Longhorn 1.7 synchronises a claim's recurring-job labels to its volume only when the claim also
carries the marker `recurring-job.longhorn.io/source: enabled`. A claim carrying the group label without the marker is
not synced, and a volume with no recurring-job label is never backed up - the coverage silently never happens, with no
error anywhere to notice.

```yaml
metadata:
  labels:
    recurring-job-group.longhorn.io/standard: enabled
    recurring-job.longhorn.io/source: enabled
```

- **No label means no backup, ever.** That is the intended default; nothing in this chart labels PVCs automatically.
- `recurring-job-group.longhorn.io/<group>: enabled` attaches every job in that group.
  `recurring-job.longhorn.io/<job-name>: enabled` attaches one specific job by its `RecurringJob` name instead.
  `recurring-job.longhorn.io/source` is the one key under that prefix that is not a job name: it is the
  claim-to-volume sync marker both routes above need.
- **`standard` is this chart's invariant default group**, and stays the daily group. `backup-stack-tests` labels its
  scratch PVCs `--job-group standard`, so renaming that group breaks the harness as well as every claim already
  carrying the label - and renaming a group leaves those claims pointing at a group with no jobs in it.
- **Automatic enrolment is policy-owned, not chart-owned.** A PVC enrolment policy in
  `k8s-resources/kyverno-policies` is what gives a newly created claim the default `standard` group and the source
  marker it needs; that policy's own values decide whether a cluster runs it, and this chart renders neither label and
  labels no claim itself. A claim that has to stay out of automatic enrolment carries the annotation
  `miura.io/auto-enroll: "false"`, which means "do not enrol this claim" rather than "never back it up": a human who
  adds the labels by hand still gets coverage.
- **Nothing here re-labels a claim that already exists.** A policy sees objects created (or updated) from the moment
  it is installed, so a claim created before that is not retroactively enrolled, and a label added to an
  already-provisioned volume's PVC does not reach the volume either. Patch the `longhorn.io` `Volume` CR's labels
  instead (`kubectl -n longhorn-system label volumes.longhorn.io <volume> ...`), or re-create the claim.
- **Never** add these labels to the SeaweedFS bucket-data PVCs (`volume.dataDirs`) - a backup of that write-through
  cache is worthless and re-uploads the whole bucket on every tick. That guardrail is recorded in
  `kubernetes/argocd/configuration-data/<cluster>/seaweedfs.yaml`, and staging's bucket-data claim there opts out of
  automatic enrolment with the `miura.io/auto-enroll: "false"` annotation.

### Relationship to restore

Opting out of backup is also opting out of restore: `restore-scanner` only restores from a completed backup of the
volume the claim's name previously held, so a volume with no backup history is skipped rather than restored (see
`functions/restore-scanner/miura.yaml` and the `backup-stack-tests` harness). The CSI reconciler goes one step further and
records no history at all for a claim an enabled backup job does not select, so an unbacked claim is admitted as fresh
rather than refused; a claim that *is* enrolled is recorded as soon as it is observed, before its first backup completes,
so recreating it while that backup is still missing is refused instead of provisioned empty.

### Overriding

```yaml
longhornRecurringJobs:
  enabled: true          # false removes both jobs from the cluster
  namespace: longhorn-system
  groups:
    standard:
      enabled: false     # drop just this group
    frequent:
      cron: "0 */6 * * *"
      retain: 7
      parameters:
        full-backup-interval: "7" # a full backup every 7 increments
```

Group names are the label values, so renaming one (`standard` -> `daily`) means relabelling every opted-in PVC. Keep
`standard` as the daily group: `backup-stack-tests` defaults to `--job-group standard`.

### Render check

`bash tests/render.sh` (Helm only, no cluster) asserts the parts of this contract a values or template edit can quietly
break: both planes serving the environment root, the backup plane creating the root plus its buckets below it and the data
plane NOT doing so (bucket init is backup-plane only), bucket init rendering nothing at all when `bucketInit.enabled` is
false, no post-sync hook Job left in the release, an omitted, empty, traversal or multi-component root failing the render
(see "The environment root" above), one `RecurringJob` per enabled group, each named `longhorn-backup-<group>` in both
`metadata.name` and `spec.name`, each `task: backup` selecting its own group and running `concurrency: 1`, the chart's
default cron and retention, a disabled group dropping only its own job, `longhornRecurringJobs.enabled: false` rendering
none, and **no claim in the render carrying a recurring-job label**. It cannot check what Longhorn does with a claim's
labels at runtime - the claim-to-volume sync marker is the README's and the claim author's business, not a template's.

## Runbook notes

- **Killed uploads leave `.rclone_temp_*` objects behind, and they are hidden from listings.** rclone streams a write to a
  temporary object and renames it when it completes; an interrupted write leaves that temporary object in the Drive
  directory, where it is invisible to `ls`/`lsjson` but still consumes quota. Clean them up deliberately, by hand, with a
  dry run first:

  ```sh
  rclone --config rclone.conf delete gdrive:staging-cluster/longhorn-backups --min-age 7d --include ".rclone_temp_*" --dry-run

  (Paths are `<remote>:<root>/<bucket>` - see "The environment root", and substitute this cluster's root.)
  ```

  This is deliberately **not** automated anywhere: a `.rclone_temp_*` object younger than the longest upload in flight may
  still be one, so the age window is a judgement call for whoever runs it.
- **Data-plane cache directories are per pod and outlive the pod.** Each replica caches under `/cache/<pod name>` (rclone's
  VFS cache is not safe to share between processes), so a rollout leaves the old pod's directory behind on the cache PVC.
  It is inert but takes space: check `du -sh /cache/*` from a pod mounting the cache PVC before deleting one, and only
  delete a directory whose pod no longer exists - never a live one, which may be holding an un-uploaded object.
- **A stalled bridge shows up as failed Longhorn/CNPG backups, not as a crash.** Check the plane that consumer uses:
  `kubectl -n backup logs deploy/rclone-bridge-backup`.
- **A backup plane stuck in `Init:0/2` or `Init:CrashLoopBackOff` is bucket init failing.** `bucket-init` runs before
  the plane's own container, so a remote it cannot reach holds the whole plane down - by design, since the consumers'
  buckets have to exist before the plane's answers are useful. Read the init container's log rather than the plane's:
  `kubectl -n backup logs deploy/rclone-bridge-backup -c bucket-init`. See "Bucket init" for the retry behaviour.
