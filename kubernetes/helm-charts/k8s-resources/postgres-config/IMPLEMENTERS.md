# postgres-config — Implementers

Renders the Postgres data plane for one Kubernetes cluster:

- exactly one CNPG `Cluster` (`postgres-cluster`, namespace `postgres`);
- one CNPG managed role per **enabled** application in the catalog, each logging in
  with the `<role>-postgres-user` Secret that `vault-config` syncs out of Vault into
  namespace `postgres`;
- one `Database` CR per database those enabled applications declare;
- optionally, CNPG-owned backups (`ScheduledBackup` + `barmanObjectStore`).

The chart is **environment-independent**. `values.yaml` describes the cluster once and
lists the application catalog once; what differs per environment is a short override
file, not a copy of the whole thing (see "Environment overrides").

## Layout

- `values.yaml` — the `cluster` block plus the top-level application catalog.
- `templates/_helpers.tpl` — `postgres-config.mergeRequirements` (the requirement
  merge) and `postgres-config.effectiveCluster` (the `cluster` block with every enabled
  application's requirements merged in).
- `templates/main.yaml` — collects roles and Database CRs from the catalog, then renders
  the `Cluster`, the `ScheduledBackup` and the `Database` objects.

## Schema

### `cluster`

| Key | Meaning |
| --- | --- |
| `enabled` | Renders anything at all. `true` by default; an environment file sets `false` to render nothing. |
| `storage` | `spec.storage.size`. Longhorn and CNPG both grow a bound PVC in place, so raising it expands on sync without deleting the volume. |
| `replicas` | `spec.instances`, defaulting to 1. |
| `image` | `spec.imageName`. Empty means the CNPG operator's own default image. |
| `postgresql` | Free-form `spec.postgresql` block (`shared_preload_libraries`, `parameters`, ...). Application requirements merge into it. |
| `backup.enabled` | Renders the `ScheduledBackup` and `barmanObjectStore` blocks. Off by default. |
| `backup.schedule` | Six-field cron (seconds first), e.g. `0 30 2 * * *` for 02:30 daily. |
| `backup.retention` | Barman `<n><unit>` form; used for both `retentionPolicy` and `wal.retention`. |

The backup endpoint, destination, credentials Secret and its two keys are hardcoded in
`templates/main.yaml`: they are a fixed contract with the rclone backup-plane bridge, not
a per-environment knob. WAL encryption stays off by *omitting* `wal.encryption` — this
CNPG version's Cluster validation rejects `""`.

### Application catalog

One top-level entry per master-stack application that owns a Postgres role, keyed by the
**master-stack app name**. Entries are disabled by default, so the thing that turns a
role and its databases on is enabling the application in the environment.

| Key | Meaning |
| --- | --- |
| `role` | **The marker that makes a top-level key a catalog entry**: a map without it is ignored. It names the managed role to create — `""` means "databases only, through another app's role". Its login Secret is `<role>-postgres-user`. |
| `enabled` | Default `false`. |
| `groupName` | Optional, and honoured by `common.isItemEnabled`: the entry is also enabled when `.Values.<groupName>.enabled` is true. |
| `databases` | Map of Database CR name → `{ dbName, owner, extensions }`. `dbName` is the SQL name and defaults to the CR name; `owner` defaults to the CR name. |
| `cluster` | Cluster requirements this application imposes while it is enabled: any subset of the `cluster` block. |

## How rendering works

1. `postgres-config.effectiveCluster` deep-copies the `cluster` block and, for every
   **enabled** catalog entry, merges that entry's `cluster` requirements into it.
2. `templates/main.yaml` walks the catalog again for roles and databases, failing if two
   applications declare the same Database CR name.
3. Everything is gated on the effective `cluster.enabled`.

Enablement is `lib/k8s-resources-common`'s `common.isItemEnabled`, so a catalog entry is
enabled by its own flag or by the flag of the app named in its `groupName`. A top-level
key only counts as a catalog entry when it declares `role`, which is what keeps the keys
master-stack mirrors in out of the catalog: master-stack mirrors *every* enabled app with
a `destinationNamespace`, one `{enabled: true}` each, including apps that have no Postgres
role. The same rule makes a leftover per-environment key inert instead of turning it into
a role.

### Requirement merge rules

`postgres-config.mergeRequirements` merges one application's `cluster` block into the
effective one, one application at a time in sorted key order (Go templates range map keys
sorted), so the result is deterministic:

- **maps** are merged recursively (`postgresql.parameters.*`);
- **lists** are unioned, deduplicated and sorted, so two applications can each require a
  preload library or an extension without conflicting;
- **scalars** must agree. A requirement that contradicts an already-resolved value —
  from the chart defaults, an environment override, or an earlier application — calls
  `fail`, so `helm template`/`helm lint`/ArgoCD abort with a message naming the
  application, the key path and both values instead of silently picking one.

That is what makes an image requirement safe: `immich` requires the VectorChord image
and its `vchord.so` preload library, so enabling immich selects that image, and an
environment that pins `cluster.image` to something else fails to render. Changing the
image means changing the requirement in `values.yaml`, in one place.

## Environment overrides

An environment overrides only what genuinely differs — `cluster.storage`,
`cluster.replicas`, `cluster.backup.enabled` — from its `configuration-data/<cluster>/`
file for this app. Everything else stays shared, and requirements still apply to the
merged result: an override cannot quietly contradict an enabled application.

## Adding an application

`app-creator-add-postgres-config` writes catalog entries:

```
app-creator-add-postgres-config --application paperless --database paperless paperless
```

which produces a disabled `paperless` entry with the `paperless` role and database. The
script never flips `enabled`: whether an application runs in an environment is decided by
master-stack.

## CSI restore opt-out on the generated PVCs

CNPG's per-instance PVCs are intended to carry `miura.io/auto-restore: "false"`, set
through the Cluster's `spec.inheritedMetadata.labels`: CNPG documents copying inherited
metadata onto every object it generates, PVCs included. `miura.io/auto-restore` is the
agreed opt-out for the CSI restore path, and nothing running today reads it. The legacy
scanner still deployed (`functions/restore-scanner`, `AutoRestoreLabel` in
`internal/scanner/scanner.go`) matches its retired `backup.aidanhilt.com/auto-restore`
spelling and not this label; it keeps that spelling until the cutover, and new code does
not carry it. Until then the label protects nothing, so a Postgres volume depends on
CNPG's own barman archive (`cluster.backup`) and never on a CSI volume backup.

Neither the label nor its propagation is tested against a live cluster —
`agent-validate` only lints and renders. After a sync, confirm it actually lands on the
claims (`kubectl get pvc -n postgres --show-labels`) and check the same object the
scanner reads (the per-instance PVC, not only the pod template) before relying on the
label for anything.

## Migration and live-cluster safety

- **Per-environment keys are gone.** `qa-cluster:`/`staging-cluster:`/`prod-cluster:` as
  top-level keys no longer exist, and a leftover one is ignored (it declares `roles`, not
  `role`), so an environment that still sets one renders an empty catalog instead of
  erroring. Storage, replicas and backup opt-in move to the environment file.
- **Wiring it up is part of the environment change.** The chart expects master-stack to
  mirror the enabled apps into its values and the environment file to carry
  `cluster.storage`/`cluster.replicas`/`cluster.backup.enabled`. Until both land, this
  chart alone renders one cluster with no roles or databases and its own `storage`/
  `replicas` defaults, which is not what an existing environment is running.
- **Databases survive their CR.** `spec.databaseReclaimPolicy: retain` is set explicitly,
  and no `Prune=false` annotation is added: ArgoCD prunes the Database CR of an
  application that is no longer enabled, while the database and its contents stay on the
  cluster. Dropping one is a deliberate act, done by hand.
- **Roles can go stale.** A role that leaves `managed.roles` is no longer reconciled, and
  the operator may leave it in place rather than drop it. A stale role is harmless, but it
  may own objects; inspect with `\du` after the first sync of a removed entry and drop it
  by hand once it owns nothing.
- **`firefly`'s owner changed.** The Database CR keeps its name (`firefly`, the app's
  `DB_DATABASE`) but is now owned by the app's own `firefly-iii` role instead of a role
  named `firefly` that nothing referenced. The operator reconciles `owner` on a Database
  CR it manages, so a live database keeps its desired owner from then on — but objects
  already inside it stay owned by the role that created them. A cluster that already had
  that database therefore needs `ALTER DATABASE firefly OWNER TO "firefly-iii"` and a
  `REASSIGN OWNED BY firefly TO "firefly-iii"` (or equivalent grants) before firefly-iii
  can manage the existing data.
- **Image major versions do not move in place.** The immich requirement pins a PostgreSQL
  16 VectorChord image. A cluster running a different PostgreSQL major version cannot use
  it, and changing `imageName` across majors needs a dump/restore or an `pg_upgrade` flow —
  never just a chart edit. The image tag must also match the extensions the databases
  declare.
- **Nothing here is verified against a live cluster by the chart's checks.** `agent-validate`
  runs `helm lint`, which renders the chart defaults (cluster on, catalog dark). Conflicts,
  enabled applications and backup rendering are worth a `helm template` pass with an
  environment's overrides before a sync.
