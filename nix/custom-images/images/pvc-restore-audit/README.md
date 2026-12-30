# pvc-restore-audit

A cross-cluster PVC restore audit for Longhorn volumes. It runs next to one
claim, keeps a durable record of the backups it *proved* were created after it
started watching, and refuses to continue when a new claim's data cannot be
shown to come from one of them.

Its evidence is split across two independent mounts on purpose. The host path
holds an authoritative, hash-chained *witness journal*: every transition the
audit ever recorded, and the only copy that survives a teardown. The claim's own
mount holds a *mirror* of that same journal, written record for record, so a
snapshot of the volume carries the prefix of the evidence that existed when it
was taken. A restore is verified by checking one against the other: the data-side
journal must be an intact prefix of the host witness, and the exact backup the
claim was restored from must be one the witness proved and is still the newest
it proved.

The mirror is expected to be *shorter* than the witness after a restore. The
association that proves a backup is recorded after the snapshot, so the restored
volume cannot contain it; that expected absence is not a rollback. `serve` does
not write to the restored volume at all until the verdict is in: a restore that
fails or cannot be decided leaves its journal exactly as the snapshot cut it.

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

Only associations can make a restore verification pass. An association lives in
the host witness journal, which is why it survives the teardown that took the
claim's own mount with it.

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
whether the state is healthy, partial or absent. It also does not mirror a
missing suffix into the claim's journal — that is `serve`'s job, and doing it
here would change what the next `serve` reads. Use it to inspect a claim; run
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
| `DATA_DIR` | `/data` | the claim's own mount: the mirror of the witness journal |
| `AUDIT_DIR` | `/audit` | the host path: the witness journal, the ledger, the marker and the archives |
| `MAX_DATA_BYTES` | `67108864` | cap on every byte the audit occupies in `DATA_DIR` |
| `MAX_AUDIT_BYTES` | `100663296` | cap on every byte the audit occupies in `AUDIT_DIR` |

`DATA_DIR` and `AUDIT_DIR` must differ: the two are meant to be lost
independently. The witness journal lives on the host path, so it survives a
teardown and is what a restore is checked against; its mirror travels with the
claim's own data, so a snapshot of the volume carries it. `MAX_AUDIT_BYTES` is
the larger of the two defaults because the host path now holds a full copy of the
journal the claim's mount mirrors, plus the ledger and one archive per recovery.

## Files

`AUDIT_DIR` — the host path:

| File | Meaning |
| --- | --- |
| `witness/records-000001.log`, `…-000002.log`, … | the **authoritative** append-only, hash-chained journal: every transition the audit ever recorded |
| `ledger.json` | the materialized checkpoint: claim, volume, checkpoint, candidates, proved associations, last verification (with the checkpoint the restored volume was captured at), archived predecessors |
| `block.json` | the block marker: the finding that stops all writes, with the digest of the ledger it blocks |
| `archive-<audit-id>/` | where the blocked ledger goes when an operator authorizes recovery; an archive is evidence and is never removed by the audit |

`DATA_DIR` — the claim's own mount:

| File | Meaning |
| --- | --- |
| `records-000001.log`, `records-000002.log`, … | the **mirror** of the witness journal: the same records, the same hashes, the same segment names |

The ledger is a cache of the witness journal, never an authority of its own:
startup rebuilds the same bytes from the journal and refuses when they disagree.
The mirror is an exact prefix of the witness journal — nothing else is ever
written to it — so a snapshot of the volume freezes it at a record boundary and
a restore can compare it against the whole.

## Write ordering and crash recovery

Every transition is written in this order, each step fsynced before the next
begins:

1. the record is appended to the witness journal on the host path;
2. the same record, byte for byte, is appended to the mirror on the claim's
   mount;
3. the ledger is rebuilt from the witness journal and replaced atomically.

Step 2 is skipped entirely while the claim's journal is not yet the audit's to
write. Nothing reaches it — not one record, and not the removal of a torn tail a
snapshot captured mid-write — until the claim is one the ledger already
describes, or a restore has both passed verification and had its next epoch
recorded on the host path. That is what keeps a failed restore readable: the
volume still holds the exact prefix the verdict was reached against, byte for
byte.

A restore therefore runs in this order, with only the host path written until
the last steps:

1. the claim's journal is checked to be an exact prefix of the witness journal
   (`chain.Log.FirstMismatch`), which is the data-side half of the verdict;
2. the restore itself is decided from the witness journal's proved associations,
   its baseline, and a re-read of the backup object — the source-side half;
3. the `verification` record is appended to the witness journal, carrying the
   audit id, the claim uid it decided about, and the checkpoint the volume's data
   was captured at;
4. on `PASS` only, the `epoch-init` that adopts the new claim is appended and the
   ledger rebuilt from it;
5. on `PASS` only, the mirror is taken over and the suffix copied across.

A `FAIL` or `INCONCLUSIVE` stops after step 3. The block record, the archive
directory and the block marker are all written on the host path, and the claim's
journal is left exactly as it arrived.

A crash anywhere therefore leaves a state startup can name and settle:

| Crash point | What the next start does |
| --- | --- |
| before step 1 of a transition finishes | the partial line is a torn tail; it is dropped, and a `torn-tail-repair` record names the journal, the segment and the bytes first |
| between steps 1 and 2 | the mirror is one record short: it is still an exact prefix, so the missing record is mirrored across and nothing is refused |
| between steps 2 and 3 | the ledger is one record behind: it is replayed from the witness journal |
| during the mirror's catch-up after a restore | nothing special: the mirror is still a prefix, so the remaining records are copied again |
| after a restore's `verification` record, before its `epoch-init` | the volume is untouched and the verdict is durable, so the retry reuses that verdict — same audit id, same recorded checkpoint — instead of re-deciding the restore |
| after a restore's `epoch-init`, before the mirror moves | the ledger already describes the new claim, so the retry takes the routine-restart path and only finishes copying the suffix |

The catch-up and the epoch transition are idempotent: the mirror's head is
compared against the witness journal before anything is copied, a verdict the
journal already holds is reused rather than re-decided, and a chain that
disagrees is refused rather than overwritten.

## Recovery

Every finding prints the one command that moves the audit forward. For a blocked
epoch it is a rename of the on-host ledger into the archive directory the
finding names:

```
recovery: mv /audit/ledger.json /audit/archive-<audit id>/ledger.json
```

That rename is the authorization. On the next start the audit:

1. checks the archived ledger's digest against the digest the block recorded,
2. records the recovery and the archive in the witness journal,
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
| new claim UID restored from the newest proved backup, with its journal an intact prefix of the witness journal | `PASS` |
| new claim UID restored from an older proved backup | `FAIL` |
| new claim UID restored from the unproved first-boot baseline, or from a backup the audit never proved, or with no `dataSource` | `INCONCLUSIVE` |
| a restore that does not pass | the finding, the block record, the archive directory and the marker are written on the host path only; the claim's journal is left byte for byte as it arrived, torn tail included |
| the restored claim's journal is shorter than the witness journal but matches it record for record | not a rollback: verification proceeds, and the missing suffix is mirrored across only once the verdict is `PASS` and the next epoch is recorded |
| the restored claim's journal diverges from the witness journal, or is empty while the witness is not, or the witness is empty while it is not | `FAIL` with fresh-start advice; nothing is rewritten |
| either journal does not verify | the process stops with an integrity error; neither mount is written |
| the host path holds a ledger or a block marker but no witness journal | `FAIL` with fresh-start advice; nothing is migrated, rewritten or deleted |
| the API cannot be read | `INCONCLUSIVE` |
| the ledger and the witness journal disagree, or one is missing without an authorizing archive | `FAIL` |
| a write would cross `MAX_DATA_BYTES` or `MAX_AUDIT_BYTES` | the process exits `1` with the cap, the footprint and the ways forward; nothing is written or deleted |

A routine restart of the same claim UID (same `metadata.uid`) resumes without
re-verifying: the ledger already describes it. A different UID is a restore and
must be verified before the audit writes anything about it.

### Starting over

The audit never migrates legacy evidence. A host path written by a build whose
only journal lived on the claim's mount — including a ledger and block marker
with no `witness/` directory — is refused with advice rather than treated as
verified, because inferring a witness journal from a ledger is exactly the
migration this audit does not do. Nothing on disk is deleted or rewritten; the
way forward is a new environment:

```
audit id: <id>
outcome:  FAIL
reason:   ledger.json is present but the witness journal under /audit/witness/ holds no record: ...
advice:   this build keeps the authoritative witness journal under /audit/witness and will not infer one from ledger.json, a block marker or an archive
advice:   start fresh: move /audit aside by hand, create the claim's volume again and let the audit record a new baseline
advice:   nothing was deleted or rewritten: the ledger, marker, archives and original backups are exactly as they were
```

## Trust model and its limitations

What a `PASS` proves: the claim's dataSource resolves to a Longhorn snapshot
whose content handle names a backup, that exact backup has an association in the
host witness journal, that association is the newest one the journal proved for
that volume, the still-present backup object still agrees with it, and the
claim's own journal is an intact prefix of the witness journal — so the restored
volume descends from the history this audit recorded rather than from a foreign
one.

What it does not prove:

- Nothing here validates application data. A `PASS` says where the data came
  from and that the journal it carries is a genuine prefix of the recorded
  evidence; it says nothing about whether the data is correct, complete or usable.
- The witness journal is only as good as the host path. An operator who edits a
  host journal, or who replaces it wholesale with a re-chained copy, defeats it;
  the audit detects divergence between the two journals and accidental
  corruption, not deliberate forgery by someone with write access to both.
- A journal that was truncated at a record boundary is still a valid prefix and
  is accepted as the checkpoint the volume was captured at. The restore decision
  depends on the host's associations, not on how long that prefix is. The length
  and last hash of that prefix are recorded with the verdict, so the checkpoint a
  restore was decided against is evidence rather than something a later run
  infers.
- The mirror records only what this audit observed. A backup created and
  completed entirely while the audit was not watching is never proved, and a
  restore from it is `INCONCLUSIVE`.

## Limits

Both caps measure what the audit itself occupies, never anybody else's files
that happen to share a mount: every `records-*.log` segment and its temporary
files under `DATA_DIR`, and the whole `witness/` tree, `ledger.json`,
`block.json`, every `archive-<audit-id>/` and their temporary files under
`AUDIT_DIR`.

- `MAX_DATA_BYTES` bounds the mirror on the claim's mount. It is written second,
  so it is the cap that refuses first: the witness journal never grows past it
  except for the single record the refusal left behind.
- `MAX_AUDIT_BYTES` bounds the whole host path, including the witness journal and
  the archived ledgers of earlier epochs. Recovery keeps an archive, so a
  recovery does not give the bytes back.
- Segments rotate at a quarter of `MAX_AUDIT_BYTES` (never below 1 KiB) so the
  witness journal is a handful of files rather than one that grows without bound.
  The mirror does not decide boundaries of its own: it follows the segment-start
  records it receives, so both mounts end up with the same segment names, and no
  segment is ever deleted.
- Neither cap is enforced by deleting evidence. A record that would cross
  `MAX_DATA_BYTES`, or any write that would cross `MAX_AUDIT_BYTES`, stops the run
  (see below). There is no compaction, no rotation into oblivion and no
  fixed-size truncation of any list: candidates, associations, prior claim UIDs,
  archived epochs and checkpoint names are all kept.
- The host path survives cluster teardown. Losing the host loses the witness
  journal, the ledger and the archives: there is no remote copy, and a restore
  after that loss cannot be proven.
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
option:   the claim's journal is append-only evidence, so removing part of it by hand breaks the hash chain: the audit offers no way to reclaim its bytes
```

A capacity stop is not a finding: there is no audit id, because recording one
would need the bytes that are missing. The evidence on disk stays exactly as the
last successful write left it, the audit resumes as soon as the cap is raised,
and the ways to reclaim space deliberately are:

- **`DATA_DIR`**: raise `MAX_DATA_BYTES`. The mirror is a hash chain, so removing
  a segment or trimming a record invalidates every later one — the audit offers
  no supported way to reclaim its bytes, and doing it by hand is the same as
  discarding the evidence.
- **`AUDIT_DIR`**: raise `MAX_AUDIT_BYTES`, or copy an `archive-<audit id>/`
  directory off the host path and then remove it there yourself. An archive stops
  counting against the cap once it is gone; nothing in the audit removes one,
  because an archive is the evidence that an epoch was ended deliberately. The
  witness journal itself is never trimmed: removing a record from it invalidates
  every later one, and the mirror would then diverge from it.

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
