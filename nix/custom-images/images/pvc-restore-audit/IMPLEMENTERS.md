# pvc-restore-audit — Implementers

See [README.md](README.md) for what the audit does and how to operate it. This
file is about changing it.

## Why it has no dependencies

The program, its tests and its image build use nothing outside the Go standard
library. That is deliberate:

- the flake builds it with `pkgs.buildGoModule { vendorHash = null; }`, which
  needs no module proxy, no vendor hash to refresh, and no network;
- the image is reproducible from a clean store;
- the test suite runs as part of the flake's `checks.<system>.agent-validate`
  aggregate (the Linux tier builds the package, and `buildGoModule`'s
  checkPhase is `go test ./...`).

Adding a dependency means adding a vendor hash to `flake.nix` and giving up the
offline test run, so prefer the standard library. The cluster client
(`internal/kube`) is a small `net/http` REST client for exactly this reason: it
needs single-object GETs, one list, and one watch stream.

## Layout

| Path | What lives there |
| --- | --- |
| `main.go` | CLI: `serve`, `verify`, exit codes, the human-readable reports |
| `internal/config` | environment parsing and the two required values |
| `internal/fsx` | atomic replace, ordered append, directory fsync, digests |
| `internal/chain` | the append-only hash-chained journal, used for both copies |
| `internal/ledger` | `ledger.json`, `block.json`, the audit directory, startup decisions, replay, recovery |
| `internal/kube` | the read-only API client and its object types |
| `internal/kube/apitest` | the in-memory API the tests run against |
| `internal/restore` | dataSource → `VolumeSnapshot` → content → handle → outcome |
| `internal/witness` | startup actions, the two journals, checkpoint, watch loop, associations |

The two mounts are not interchangeable, and they now hold the *same journal* at
different lengths. `AUDIT_DIR/witness/` is the authoritative copy and never
stops growing. `DATA_DIR` holds a mirror of it: the identical record stream, the
identical hashes, the identical segment names, appended only after the witness
has it durably. A snapshot of the volume freezes that mirror at a record
boundary, which is what makes it checkable against the whole. `witness.Runner.open`
is the only place that pairing is written down, and the two are opened read-only
for `verify`.

## Invariants

These are the properties the tests exist to protect. Change them only on
purpose.

1. **The witness journal is written before the state it describes, and the
   mirror after it.** Every transition is a record on the host path, fsynced,
   then the same record on the claim's mount, then the ledger. A crash after the
   first leaves the mirror a strict prefix, which is the state a restore
   expects; a crash after the second leaves the ledger one record behind, which
   `ledger.Replay` rebuilds. A ledger can never claim something the journal does
   not say, and the mirror can never hold something the journal does not.
2. **The mirror is read-only until the claim it belongs to is proved.**
   `Runner.mirroring` starts false, and `takeOwnership` is the only thing that
   turns it on: a first boot over two empty mounts, a routine restart of the claim
   the ledger already describes, an operator-authorized recovery, or a restore that
   has both passed verification and had its next epoch recorded. A restore is
   decided against the prefix the volume arrived with, so mirroring before that
   would overwrite the evidence the verdict rests on -- including the torn tail a
   snapshot captured mid-write.
3. **A restore is a two-sided decision and neither side may be skipped.** The data
   side is `chain.Log.FirstMismatch` (`prefixProblem`), proved before anything is
   decided. The source side is `restore.Verify` against the state the witness
   journal implies at its head (`Runner.currentState`), which is the same state and
   the same call `verify` reports through, so the two commands cannot disagree.
4. **The epoch transition is durable before the mirror moves.** `reverify` writes
   `verification`, then `epoch-init`, then the ledger, and only then calls
   `takeOwnership`. A crash before the `epoch-init` leaves the volume untouched and
   the verdict durable, and `pendingVerification` reuses that verdict instead of
   re-deciding the restore: same audit id, same recorded checkpoint.
5. **The ledger is a pure function of the witness journal.** Startup replays the
   journal up to the ledger's own audit position and compares the bytes. A
   difference is a `FAIL`, not something to reconcile. Because of this, adopting
   a new claim identity is an `epoch-init` record, not a mutation of a field.
6. **The mirror may be shorter, never different.** `chain.Log.FirstMismatch`
   compares the two record streams by hash; anything but a clean prefix is a
   refusal that writes nothing, because repairing it would mean discarding
   evidence. This is the check a restore is: the claim's journal proves the
   restored volume descends from the history the host recorded.
7. **The two mounts fail independently.** The witness journal, the ledger, the
   marker and the archives live in `AUDIT_DIR` (the host path, so they survive
   teardown); the mirror lives in `DATA_DIR` (the claim's own mount, so it is
   restored and lost with the data it describes). Crossing one against the other
   is the whole check, which is why neither may be derived from the other and why
   they must differ.
8. **Nothing is ordering proof unless a watch saw it.** A snapshot that is in
   the checkpoint list, or in the gap set, can never become a candidate. Only
   an `ADDED` event after the checkpoint's `resourceVersion` can.
9. **The claim is read before anything is written about it.** Every startup
   action resolves the claim first; a failed read stops the run with no
   checkpoint written. `resumeEpoch` resolves it before clearing a resolved block
   marker, for the same reason.
10. **A finding is durable and blocking.** It is a journal record, an archive
    directory and a block marker, in that order. The marker records the digest of
    the ledger it blocks, so it cannot be paired with a different ledger, and a
    block record without a marker still blocks the next start. A finding about a
    restore is written to the host path only.
11. **Recovery is one explicit rename, spent once.** An archive is only accepted
    when the block record names that audit id, the digest matches, and no
    recovery record has consumed it already.
12. **`verify` writes nothing at all.** It opens both journals read-only
    (`chain.OpenReadOnly`, `ledger.LoadReadOnly`), so it creates no directory, no
    first segment, no ledger, no marker, no repair and no mirror catch-up, whether
    the state is healthy, partial or absent. That is what lets an operator run it
    while something is already wrong.
13. **Legacy evidence is refused, never migrated.** A host path with a ledger or
    a marker but no witness journal is a refusal with fresh-start advice and no
    writes (`ledger.ActionFreshStart`). Inferring a witness journal from a ledger
    is the migration this audit does not do.
14. **A cap is never paid for with evidence.** No list is truncated to fit and
    nothing is deleted to make room; a write that would cross a cap is refused.

## The record kinds

`chain.Kind` is a closed set; an unknown kind is an integrity failure rather
than something to ignore. The ones with state effects, all applied by
`ledger.apply`:

| Kind | Effect |
| --- | --- |
| `epoch-init` | replaces the whole in-memory ledger from its payload (the only way an epoch begins) |
| `baseline` | records the unproved first-boot restore source |
| `verification` | records one restore verification outcome, with the claim uid it decided and the checkpoint that claim's journal was captured at |
| `checkpoint` | replaces the snapshot list, readiness list and `resourceVersion` |
| `candidate` | records a snapshot that was provably created after the checkpoint |
| `gap` | merges snapshots that were unseen by the watch into the ambiguous set |
| `association` | appends a proved backup and marks its candidate associated |
| `candidate-expired` | records that a candidate can never be associated |
| `block` / `recovery` / `block-cleared` | the finding, the authorization and the marker removal |
| `torn-tail-repair` / `segment-start` | bookkeeping; no state effect |
| `ledger-compaction` | historical only: an older build wrote it when it shrank the ledger. The audit no longer compacts; the kind is still recognised so such a chain replays. |

`ledger.Replay` finds the newest `epoch-init` at or before the requested
position, builds the ledger from its payload, then folds every later record.
Every payload is therefore the complete state of its transition, and replay of
the same position always produces the same bytes.

An interrupted append is the one write the audit discards, and it is never
discarded silently: `chain.Open` only reports the tail through `Log.Repair()`,
so reading a journal leaves the bytes a crash left behind untouched. The first
append truncates them (fsynced) and the runner writes a `torn-tail-repair` record
naming the journal (`witness` or `claim`), the segment, the dropped byte count
and the lost sequence. A torn mirror tail is redundant rather than lost — the
witness journal holds the whole record — and the catch-up writes it straight
afterwards.

## How the mirror stays identical

`chain.Log.AppendRecord` is the only way a record reaches the claim's journal. It
refuses a record whose hash does not cover it, one that does not link to the
journal's head, and one whose sequence is not the next; it never rebuilds a
record, timestamp included, because a rebuilt record hashes differently. A
`segment-start` record opens the next segment in the mirror too, so the mirror
decides no boundaries of its own and both mounts end up with the same segment
names. `witness.Runner.append` is the single place that writes both journals, in
that order.

`witness.Runner.mirroring` is what decides whether the second write happens at
all. It starts false, and `takeOwnership` turns it on — the only place that does
— immediately before the run owns the claim's journal: a first boot over two empty
mounts, a routine restart of the claim the ledger describes, an authorized
recovery, or a restore whose verdict and next epoch are already durable. While it
is false, `append` writes the witness journal only, and not even a torn tail is
dropped from the claim's mount. That is what keeps a failed restore's evidence
readable; see the invariants above.

`takeOwnership` finishes by materializing the ledger at the witness journal's head
(`catchUpLedger`), so a run never ends with the ledger behind the journal a
`torn-tail-repair` record just moved.

## Bounds

Each mount has one recursive budget over the bytes the audit itself owns; files
that merely share the mount are not counted, so a cap can never fire on the
claim's own data:

- `MAX_DATA_BYTES` bounds `DATA_DIR`: every `records-*.log` segment plus the
temporary file of an interrupted write. `chain.Limits` carries it, and
`chain.Open` refuses an append that would cross it.
- `MAX_AUDIT_BYTES` bounds `AUDIT_DIR`: the whole `witness/` tree, `ledger.json`,
`block.json`, every `archive-<audit-id>/` tree and the `.tmp` files of atomic
writes. `ledger.Store.check` measures it before every ledger and marker write,
so an archive an operator kept — and the witness journal itself — counts against
the cap. The witness journal is opened with `Limits{TotalBytes: MaxAuditBytes}`
as well, so it refuses an append that would fill the whole directory.

The mirror is written after the witness journal, so `MAX_DATA_BYTES` is the cap
that fires first and the witness journal grows past it by at most the one record
the refused mirror append left behind. A restart re-runs the catch-up, which
fails on the same cap before any new record is built, so that drift does not
accumulate.

`fsx.OwnedBytes` does the measuring and `fsx.Check` produces the
`*fsx.CapacityError` both packages return. `witness.Runner.capacity` turns that
into a `*CapacityStop` naming the environment variable and the operator's
options; `main.printCapacity` prints it and exits `1`.

Segments rotate at `MAX_AUDIT_BYTES/4` (never below 1 KiB, never above the cap)
so the witness journal is a handful of files. A rotation is itself a
`segment-start` record, so no boundary is invisible to replay, and the rotation's
bytes are budgeted before either record is written. A record larger than the
segment target is written whole into a fresh segment; one larger than the whole
cap is `ErrRecordTooLarge`. The mirror never rotates by size: it follows the
`segment-start` records it receives (`chain.Log.AppendRecord` → `rotateToNext`),
so both journals keep the same boundaries and the same segment names.

Nothing is compacted, rotated away or truncated by count. There is no headroom
reserved for a block record either: at capacity the audit stops with nothing
written, because the alternative is spending evidence to describe the refusal.

## Testing

Tests use `internal/kube/apitest`, an in-memory API server that implements
list/watch with a replayable event history and a compaction point, wired into
the client through an in-process transport — no sockets, so the suite runs in a
sandboxed build. The witness tests drive real `Serve` calls against it, wait for
observable state rather than sleeping, and assert on the files on disk and the
records in both journals.

The restore test is the one to read: `captureSnapshotBoundary` runs the audit
until a candidate is recorded and copies `DATA_DIR` aside, which is exactly what
a `VolumeSnapshot` of the volume holds. The backup then completes and the host
witnesses it, the copy is restored as a new claim, and the test asserts both that
`verify` reports `PASS` without touching either mount and that `serve` mirrors
the missing suffix, adopts the next epoch and leaves the mirror equal to the
witness journal again.

Its counterparts are the ones to keep: `TestStaleRestoreLeavesTheRestoredJournalByteForByte`,
`TestUnknownRestoreSourceLeavesTheRestoredJournalByteForByte` and
`TestFailedRestoreKeepsTheTornTailItArrivedWith` snapshot both trees with
`treeDigests` before and after a non-`PASS` restore and require every entry to be
byte-identical, so any write to the volume — a mirrored record, a record appended
to it, a torn tail dropped — fails the test. The two crash-window tests build the
state a stopped process leaves by hand (`appendVerification`, `appendEpochInit`)
and assert that the retry reuses the verdict rather than re-deciding it, and that
an interrupted catch-up resumes.

Crash behaviour is tested by writing the intermediate on-disk states a crash
would leave (a partial final record in either journal, a block record with no
marker, a ledger behind the journal, a missing ledger, a mirror one record short,
a self-consistent foreign mirror) and asserting how startup settles them.

## Gotchas

- **The witness journal is the authority, the claim's journal is its mirror.**
  Every write goes `witness` → `claim` → `ledger`, through
  `witness.Runner.append`. Writing the mirror first would make a crash leave a
  record the witness lacks, which is a divergence, not a prefix.
- **Never mirror before the claim is proved.** `takeOwnership` is the only way to
  turn `mirroring` on. Calling it before a restore's verdict is durable rewrites
  the prefix the verdict was decided on, and the failure tests above will say so.
- **A record reaching the mirror must be the same bytes.** Use
  `chain.Log.AppendRecord`, never `Append` on the claim's journal: `Append`
  builds a record from the local clock, so its hash would differ and the two
  journals would stop being prefixes of each other.
- `verify` must stay read-only, and staying read-only is not just "does not
  append": it must not call `os.MkdirAll`, must not create the first segment,
  must not truncate a torn tail and must not mirror a missing suffix into the
  claim's journal. That is what `chain.OpenReadOnly` and `ledger.LoadReadOnly`
  are for, and why the read-only path takes no writable mount. It still reports a
  torn tail it finds, because `Open` reports `Repair()` without acting on it;
  only `serve` writes the `torn-tail-repair` record and drops the bytes.
- A clean watch timeout (`io.EOF`) is *not* a gap: the audit resumes from the
  last `resourceVersion` and an API server replays what it missed. A
  mid-stream error or an expired `resourceVersion` is a gap, and everything the
  re-list shows that the watch did not see becomes ambiguous.
- The ledger's `LonghornNamespace` is what `restore.checkBackupObject` uses to
  re-read a matched backup; leaving it empty silently skips that cross-check.
- `default.nix` must not force its `tag` argument: the flake overrides it, and
  Nix argument passing is lazy so a package-versioned image has no `tag` at all.
  The binary's own version comes from `-X main.version`, which this flake sets
  from `values.nix`.
- The image root is a `runCommand`, not a `buildEnv`: `buildEnv` symlinks its
  top-level entries into the store, which left `/etc` (and the `passwd` and
  `group` under it) as absolute symlinks out of the rootfs, and containerd's
  `openat("etc/passwd")` then fails with a path escape before the process
  starts. The derivation copies fakeNss with `cp -L` and asserts a real `/etc`,
  regular `passwd`/`group` files and no symlink at all.
