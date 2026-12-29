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
| `internal/chain` | the append-only hash-chained record log |
| `internal/ledger` | `ledger.json`, `block.json`, startup decisions, replay, recovery |
| `internal/kube` | the read-only API client and its object types |
| `internal/kube/apitest` | the in-memory API the tests run against |
| `internal/restore` | dataSource → `VolumeSnapshot` → content → handle → outcome |
| `internal/witness` | startup actions, checkpoint, watch loop, associations |

The two mounts are not interchangeable: `chain` owns `DATA_DIR` and `ledger`
owns `AUDIT_DIR`. `witness.Runner.open` is the only place that pairing is
written down, and the two are opened read-only for `verify`.

## Invariants

These are the properties the tests exist to protect. Change them only on
purpose.

1. **The journal is written before the state it describes.** Every transition
   is a chain record, fsynced, before the ledger is written. A crash between
   the two leaves the ledger one record behind, and `ledger.Replay` rebuilds it
   from the chain, so a ledger can never claim something the chain does not say.
2. **The ledger is a pure function of the chain.** Startup replays the chain up
   to the ledger's own audit position and compares the bytes. A difference is a
   `FAIL`, not something to reconcile. Because of this, adopting a new claim
   identity is an `epoch-init` record, not a mutation of a field.
3. **The two mounts fail independently.** The chain lives in `DATA_DIR` (the
   claim's own mount, so it is restored and lost with the data it describes) and
   the ledger, marker and archives live in `AUDIT_DIR` (the host path, so they
   survive teardown). Crossing one against the other is the whole check, which
   is why neither may be derived from the other and why they must differ.
4. **Nothing is ordering proof unless a watch saw it.** A snapshot that is in
   the checkpoint list, or in the gap set, can never become a candidate. Only
   an `ADDED` event after the checkpoint's `resourceVersion` can.
5. **The claim is read before anything is written about it.** Every startup
   action resolves the claim first; a failed read stops the run with no
   checkpoint written.
6. **A finding is durable and blocking.** It is a chain record, an archive
   directory and a block marker, in that order. The marker records the digest of
   the ledger it blocks, so it cannot be paired with a different ledger, and a
   block record without a marker still blocks the next start.
7. **Recovery is one explicit rename, spent once.** An archive is only accepted
   when the block record names that audit id, the digest matches, and no
   recovery record has consumed it already.
8. **`verify` writes nothing at all.** It opens both mounts read-only
   (`chain.OpenReadOnly`, `ledger.LoadReadOnly`), so it creates no directory, no
   first segment, no ledger, no marker and no repair, whether the state is
   healthy, partial or absent. That is what lets an operator run it while
   something is already wrong.
9. **A cap is never paid for with evidence.** No list is truncated to fit and
   nothing is deleted to make room; a write that would cross a cap is refused.

## The record kinds

`chain.Kind` is a closed set; an unknown kind is an integrity failure rather
than something to ignore. The ones with state effects, all applied by
`ledger.apply`:

| Kind | Effect |
| --- | --- |
| `epoch-init` | replaces the whole in-memory ledger from its payload (the only way an epoch begins) |
| `baseline` | records the unproved first-boot restore source |
| `verification` | records one restore verification outcome |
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
so reading the log leaves the bytes a crash left behind untouched. The first
`Append` truncates them (fsynced) and the runner writes a `torn-tail-repair`
record naming the segment, the dropped byte count and the lost sequence before
the run does anything else.

## Bounds

Each mount has one recursive budget over the bytes the audit itself owns; files
that merely share the mount are not counted, so a cap can never fire on the
claim's own data:

- `MAX_DATA_BYTES` bounds `DATA_DIR`: every `records-*.log` segment plus the
temporary file of an interrupted write. `chain.Limits` carries it, and
`chain.Open` refuses an append that would cross it.
- `MAX_AUDIT_BYTES` bounds `AUDIT_DIR`: `ledger.json`, `block.json`, every
`archive-<audit-id>/` tree and the `.tmp` files of atomic writes.
`ledger.Store.check` measures it before every ledger and marker write, so an
archive an operator kept counts against the cap.

`fsx.OwnedBytes` does the measuring and `fsx.Check` produces the
`*fsx.CapacityError` both packages return. `witness.Runner.capacity` turns that
into a `*CapacityStop` naming the environment variable and the operator's
options; `main.printCapacity` prints it and exits `1`.

Segments rotate at `MAX_DATA_BYTES/4` (never below 1 KiB, never above the cap)
so the log is a handful of files. A rotation is itself a `segment-start`
record, so no boundary is invisible to replay, and the rotation's bytes are
budgeted before either record is written. A record larger than the segment
target is written whole into a fresh segment; one larger than the whole cap is
`ErrRecordTooLarge`.

Nothing is compacted, rotated away or truncated by count. There is no headroom
reserved for a block record either: at capacity the audit stops with nothing
written, because the alternative is spending evidence to describe the refusal.

## Testing

Tests use `internal/kube/apitest`, an in-memory API server that implements
list/watch with a replayable event history and a compaction point, wired into
the client through an in-process transport — no sockets, so the suite runs in a
sandboxed build. The witness tests drive real `Serve` calls against it, wait for
observable state rather than sleeping, and assert on the files on disk and the
records in the chain.

Crash behaviour is tested by writing the intermediate on-disk states a crash
would leave (a partial final record, a block record with no marker, a ledger
behind the log, a missing ledger) and asserting how startup settles them.

## Gotchas

- `verify` must stay read-only, and staying read-only is not just "does not
  append": it must not call `os.MkdirAll`, must not create the first segment and
  must not truncate a torn tail. That is what `chain.OpenReadOnly` and
  `ledger.LoadReadOnly` are for, and why the read-only path takes no writable
  mount. It still reports a torn tail it finds, because `Open` reports
  `Repair()` without acting on it; only `serve` writes the `torn-tail-repair`
  record and drops the bytes.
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
