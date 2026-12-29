# pvc-restore-audit

A cross-cluster PVC restore audit for Longhorn volumes. It runs next to one
claim, keeps a durable record of the backups it *proved* were created after it
started watching, and refuses to continue when a new claim's data cannot be
shown to come from one of them.

Its evidence is split across two independent mounts on purpose: the hash-chained
log lives on the claim's own mount and travels with the data it describes, while
the ledger, the block marker and the archives live on the host path and survive a
cluster teardown. A restore is verified by checking one against the other.

It does not take snapshots or backups. It observes the frequent recurring
backup job that already exists and adds nothing to it.

- Image: `ghcr.io/aidanhilt/pvc-restore-audit:0.1.0`
- Executable: `/bin/pvc-restore-audit`, subcommands `serve` and `verify`
- Runs as uid/gid `20001`

## What it proves

A restore in this cluster is expressed as a claim whose `dataSource` names a
`VolumeSnapshot`, whose `VolumeSnapshotContent` carries a Longhorn handle
`bak://<volume>/<backup>`. That handle is the only thing that says where the
data came from.

The audit proves the opposite direction: which backups actually exist.

1. `serve` lists the volume's Longhorn snapshots and records that list, with
   the list's `resourceVersion`, as a checkpoint.
2. It then watches Longhorn snapshots from that `resourceVersion`. A snapshot
   that appears there with `spec.createSnapshot: true`, on the audited volume,
   and not in the checkpoint was created *after* the checkpoint — that is the
   ordering proof, and it comes from the watch, never from a timestamp.
3. When a `Backup` CR reaches `Completed` and names that exact volume and
   snapshot, the audit records an association: this backup provably covers data
   that existed after the checkpoint.

Only associations can make a restore verification pass.

## Commands

### `serve`

Run as the workload. It verifies the claim, takes the checkpoint, then watches
and records. On a clean shutdown (`SIGTERM`) it exits `0`. When it finds
something that stops it, it writes the finding, prints an audit id, the outcome
(`FAIL` or `INCONCLUSIVE`) and the exact host rename that authorizes recovery,
then exits nonzero.

Exit codes: `0` pass, `1` fail, `2` inconclusive, `64` usage, `78` unusable
configuration.

### `verify`

Report the current restore verification without writing anything: no audit
record, no ledger write, no block marker, no directory and no first segment,
whether the state is healthy, partial or absent. Use it to inspect a claim; run
`serve` to record a finding. It prints the resolution chain (claim →
dataSource → `VolumeSnapshot` → `VolumeSnapshotContent` → handle) followed by
the outcome and reason, and exits with the same codes as `serve`.

Both mounts may be mounted read-only for `verify`: it never creates, repairs,
truncates or replaces a file, so running it while something is already wrong
cannot change what the next `serve` does.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `POD_NAMESPACE` | *required* | namespace of the audited claim |
| `PVC_NAME` | *required* | name of the audited claim |
| `LONGHORN_NAMESPACE` | `longhorn-system` | namespace of the Longhorn CRs |
| `RECURRING_JOB` | `longhorn-backup-frequent` | recurring job whose backups count |
| `DATA_DIR` | `/data` | the claim's own mount: the hash-chained log lives here |
| `AUDIT_DIR` | `/audit` | the host path: the ledger, the block marker and the archives |
| `MAX_DATA_BYTES` | `67108864` | cap on every byte the audit occupies in `DATA_DIR` |
| `MAX_AUDIT_BYTES` | `16777216` | cap on every byte the audit occupies in `AUDIT_DIR` |

`DATA_DIR` and `AUDIT_DIR` must differ: the two are meant to be lost
independently. The log travels with the claim's own data, so it is restored or
lost with it; the ledger, the marker and the archives live on the host path, so
they survive a teardown and are what a restore is checked against.

## Files

`DATA_DIR` — the claim's own mount:

| File | Meaning |
| --- | --- |
| `records-000001.log`, `records-000002.log`, … | the append-only, hash-chained record log; each line carries the hash of the line before it |

`AUDIT_DIR` — the host path:

| File | Meaning |
| --- | --- |
| `ledger.json` | the materialized checkpoint: claim, volume, checkpoint, candidates, proved associations, last verification, archived predecessors |
| `block.json` | the block marker: the finding that stops all writes, with the digest of the ledger it blocks |
| `archive-<audit-id>/` | where the blocked ledger goes when an operator authorizes recovery; an archive is evidence and is never removed by the audit |

The ledger is a cache of the log, never an authority of its own: startup
rebuilds the same bytes from the log and refuses when they disagree. The log is
written and fsynced before the ledger, so a crash leaves a ledger that is at
most one record behind, which the next start replays.

## Recovery

Every finding prints the one command that moves the audit forward. For a blocked
epoch it is a rename of the on-host ledger into the archive directory the
finding names:

```
recovery: mv /audit/ledger.json /audit/archive-<audit id>/ledger.json
```

That rename is the authorization. On the next start the audit:

1. checks the archived ledger's digest against the digest the block recorded,
2. records the recovery and the archive in the audit log,
3. starts a new epoch, keeping the archived epoch's proved associations
   (marked as inherited) and every audit record,
4. removes the block marker.

The authorization is spent once: the same archive cannot authorize a second
recovery, and a ledger that disappears again needs a new finding and a new
rename.

Nothing else recovers the audit. Restoring the ledger from a host backup is not
supported; a finding means the evidence no longer supports continuing, and the
rename is how an operator says "I have looked, archive this epoch".

## What it refuses

| Situation | Outcome |
| --- | --- |
| new claim UID restored from the newest proved backup | `PASS` |
| new claim UID restored from an older proved backup | `FAIL` |
| new claim UID restored from the unproved first-boot baseline, or from a backup the audit never proved, or with no `dataSource` | `INCONCLUSIVE` |
| the API cannot be read | `INCONCLUSIVE` |
| the ledger and the audit log disagree, or one is missing without an authorizing archive | `FAIL` |
| the audit log does not verify | the process stops with an integrity error |
| a write would cross `MAX_DATA_BYTES` or `MAX_AUDIT_BYTES` | the process exits `1` with the cap, the footprint and the ways forward; nothing is written or deleted |

A routine restart of the same claim UID (same `metadata.uid`) resumes without
re-verifying: the ledger already describes it. A different UID is a restore and
must be verified before the audit writes anything about it.

## Limits

Both caps measure what the audit itself occupies, never anybody else's files
that happen to share a mount: every `records-*.log` segment and its temporary
files under `DATA_DIR`, and `ledger.json`, `block.json`, every
`archive-<audit-id>/` and their temporary files under `AUDIT_DIR`.

- `MAX_DATA_BYTES` bounds the whole log directory. Segments rotate at a quarter
  of that cap (never below 1 KiB) so the log is a handful of files rather than
  one that grows without bound, and no segment is ever deleted.
- `MAX_AUDIT_BYTES` bounds the whole audit directory, including the archived
  ledgers of earlier epochs. Recovery keeps an archive, so a recovery does not
  give the bytes back.
- Neither cap is enforced by deleting evidence. A log record that would cross
  `MAX_DATA_BYTES`, or a ledger write that would cross `MAX_AUDIT_BYTES`, stops
  the run (see below). There is no compaction, no rotation into oblivion and no
  fixed-size truncation of any list: candidates, associations, prior claim UIDs,
  archived epochs and checkpoint names are all kept.
- The ledger's host path survives cluster teardown. Losing the host loses the
  ledger and the archives: there is no remote copy.
- A snapshot the watch never saw — created while the watch was down with the
  requested `resourceVersion` already compacted away — is recorded as ambiguous
  and can never become evidence. It cannot be associated, and a restore from its
  backup is `INCONCLUSIVE`.
- The audit follows one claim and one volume at a time.
- The recurring job is enforced on the backup's own `status.labels.RecurringJob`
  when the API reports it; a snapshot CR that carries a job label is filtered by
  it. Which labels a live Longhorn snapshot CR carries varies by version, so the
  snapshot's job label is treated as a filter when present and as unproven when
  absent — the volume and snapshot identity plus the backup's job label carry the
  proof.
- Ordering never uses wall-clock time. Records carry a timestamp for humans;
  ordering is the hash chain and the watch position.

### At capacity

The audit never makes room by destroying evidence. When a write would cross a
cap it writes nothing, prints the cap, the directory, the bytes already in use
and the bytes the refused write needed, and exits `1`:

```
outcome:  FAIL
capacity: MAX_DATA_BYTES bounds /data at 67108864 bytes; 67108700 bytes are in use and the checkpoint record needs 620 more. The audit does not delete evidence to make room.
note:     nothing was written: every piece of evidence is still in place
option:   raise MAX_DATA_BYTES in the workload's values and restart
option:   the log is append-only evidence, so removing part of it by hand breaks the hash chain: the audit offers no way to reclaim its bytes
```

A capacity stop is not a finding: there is no audit id, because recording one
would need the bytes that are missing. The evidence on disk stays exactly as the
last successful write left it, the audit resumes as soon as the cap is raised,
and the ways to reclaim space deliberately are:

- **`DATA_DIR`**: raise `MAX_DATA_BYTES`. The log is a hash chain, so removing a
  segment or trimming a record invalidates every later one — the audit offers no
  supported way to reclaim its bytes, and doing it by hand is the same as
  discarding the evidence.
- **`AUDIT_DIR`**: raise `MAX_AUDIT_BYTES`, or copy an `archive-<audit id>/`
  directory off the host path and then remove it there yourself. An archive stops
  counting against the cap once it is gone; nothing in the audit removes one,
  because an archive is the evidence that an epoch was ended deliberately.

## Building

The image is built by this flake with nix2container:

```sh
nix run ./nix/custom-images#pvc-restore-audit.copyToDockerDaemon
```

The Go program has no module dependencies, so its tests run wherever Go is:

```sh
cd nix/custom-images/images/pvc-restore-audit && go test ./...
```

See [IMPLEMENTERS.md](IMPLEMENTERS.md) for how the package is laid out.
