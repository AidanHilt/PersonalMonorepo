package ledger_test

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/chain"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/fsx"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/ledger"
)

const (
	maxData  = 64 << 10
	maxAudit = 1 << 20
)

// fixture is one claim's two mounts: the log directory (DATA_DIR, the claim's
// own mount) and the audit directory (AUDIT_DIR, the host path).
type fixture struct {
	logDir   string
	auditDir string
	log      *chain.Log
	store    *ledger.Store
	state    *ledger.Ledger
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	root := t.TempDir()
	f := &fixture{
		logDir:   filepath.Join(root, "data"),
		auditDir: filepath.Join(root, "audit"),
	}
	log, err := chain.Open(f.logDir, chain.Limits{TotalBytes: maxData})
	if err != nil {
		t.Fatalf("open chain: %v", err)
	}
	t.Cleanup(func() { _ = log.Close() })
	f.log = log
	return f
}

// seed writes one epoch-init record and materializes the ledger.
func (f *fixture) seed(t *testing.T, volume string) {
	t.Helper()
	store, err := ledger.Load(f.auditDir, maxAudit)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	payload := ledger.EpochInitPayload{
		Epoch:             1,
		Reason:            "first-boot",
		PVC:               chain.Ident{Namespace: "staging", Name: "data", UID: "uid-1"},
		Volume:            volume,
		LonghornNamespace: "longhorn-system",
		RecurringJob:      "longhorn-backup-frequent",
		Baseline: &ledger.Association{
			Snapshot: "snap-baseline", Backup: "backup-baseline", Volume: volume,
			State: "Completed", Epoch: 1,
		},
	}
	record, err := f.log.Append(chain.KindEpochInit, 1, &payload.PVC, payload)
	if err != nil {
		t.Fatalf("append epoch-init: %v", err)
	}
	state, err := ledger.Replay(f.log, record.Seq)
	if err != nil {
		t.Fatalf("replay: %v", err)
	}
	if err := store.Save(state); err != nil {
		t.Fatalf("save ledger: %v", err)
	}
	f.store, f.state = store, state
}

// reload re-reads the audit directory after a mutation.
func (f *fixture) reload(t *testing.T) *ledger.Store {
	t.Helper()
	store, err := ledger.Load(f.auditDir, maxAudit)
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	return store
}

func (f *fixture) appendAndPersist(t *testing.T, kind chain.Kind, payload any) *ledger.Ledger {
	t.Helper()
	record, err := f.log.Append(kind, f.state.Epoch, &f.state.PVC, payload)
	if err != nil {
		t.Fatalf("append %s: %v", kind, err)
	}
	state, err := ledger.Replay(f.log, record.Seq)
	if err != nil {
		t.Fatalf("replay: %v", err)
	}
	if err := f.store.Save(state); err != nil {
		t.Fatalf("save: %v", err)
	}
	f.state = state
	return state
}

// ledgerPath is the materialized ledger inside the host-path audit directory.
func (f *fixture) ledgerPath() string {
	return filepath.Join(f.auditDir, ledger.FileName)
}

func TestLoadEmptyDataDirectory(t *testing.T) {
	store, err := ledger.Load(filepath.Join(t.TempDir(), "data"), maxData)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	if store.Ledger != nil || store.Block != nil {
		t.Fatalf("empty directory reported state: %+v", store)
	}
	if store.Digest() != "" {
		t.Fatalf("empty store has digest %q", store.Digest())
	}
}

func TestLoadRejectsCorruptLedger(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "data")
	if err := os.MkdirAll(dir, 0o750); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, ledger.FileName), []byte("{not json"), 0o600); err != nil {
		t.Fatalf("seed: %v", err)
	}
	_, err := ledger.Load(dir, maxData)
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("load returned %v; want an integrity error", err)
	}
}

func TestLoadRejectsOversizedLedger(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "data")
	if err := os.MkdirAll(dir, 0o750); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	blob := `{"version":1,"epoch":1,"pvc":{"namespace":"ns","name":"n"},"longhornNamespace":"lh",` +
		`"recurringJob":"j","auditSeq":1,"auditHead":"h","padding":"` + strings.Repeat("x", 4096) + `"}`
	if err := os.WriteFile(filepath.Join(dir, ledger.FileName), []byte(blob), 0o600); err != nil {
		t.Fatalf("seed: %v", err)
	}
	_, err := ledger.Load(dir, 1024)
	if !errors.Is(err, fsx.ErrCapacity) {
		t.Fatalf("load returned %v; want a capacity error", err)
	}
}

func TestLoadIgnoresInterruptedTemporaryFile(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	tmp := filepath.Join(f.auditDir, ledger.FileName+fsx.TempSuffix)
	if err := os.WriteFile(tmp, []byte("half written"), 0o600); err != nil {
		t.Fatalf("seed temp: %v", err)
	}
	store := f.reload(t)
	if store.Ledger == nil {
		t.Fatalf("an interrupted write hid the ledger")
	}
	// A leftover temporary file is never read as state.
	if store.Ledger.Volume != "vol-1" {
		t.Fatalf("ledger volume %q", store.Ledger.Volume)
	}
}

func TestDecideFreshDirectoryInitializes(t *testing.T) {
	f := newFixture(t)
	store, err := ledger.Load(f.auditDir, maxAudit)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	decision, err := ledger.Decide(store, f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionInit {
		t.Fatalf("action %q; want init", decision.Action)
	}
}

func TestDecideLedgerWithoutWitnessJournalRequiresFreshStart(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	// The witness journal is gone: the ledger's history is gone with it, and a
	// witness journal is never inferred from a ledger.
	if err := os.RemoveAll(f.logDir); err != nil {
		t.Fatalf("clear log dir: %v", err)
	}
	log, err := chain.Open(f.logDir, chain.Limits{TotalBytes: maxData})
	if err != nil {
		t.Fatalf("reopen chain: %v", err)
	}
	defer func() { _ = log.Close() }()

	decision, err := ledger.Decide(f.reload(t), log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionFreshStart || decision.Outcome != ledger.OutcomeFail {
		t.Fatalf("decision %+v; want fresh-start/FAIL", decision)
	}
	if !strings.Contains(decision.Reason, ledger.WitnessDirName) {
		t.Fatalf("reason %q does not name the missing witness journal", decision.Reason)
	}
}

func TestDecideAuditLogWithoutLedgerRefuses(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	if err := os.Remove(f.ledgerPath()); err != nil {
		t.Fatalf("remove ledger: %v", err)
	}
	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionRefuse || decision.Outcome != ledger.OutcomeFail {
		t.Fatalf("decision %+v; want refuse/FAIL", decision)
	}
	if !strings.Contains(decision.Reason, "no archive authorizes recovery") {
		t.Fatalf("reason %q does not explain the refusal", decision.Reason)
	}
}

func TestDecideResumesMatchingLedger(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionResume {
		t.Fatalf("action %q; want resume (%s)", decision.Action, decision.Reason)
	}
}

func TestDecideRefusesRolledBackLedger(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	store := f.reload(t)
	store.Ledger.AuditHead = strings.Repeat("a", 64)
	if err := store.Save(store.Ledger); err != nil {
		t.Fatalf("save: %v", err)
	}
	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionRefuse || decision.Outcome != ledger.OutcomeFail {
		t.Fatalf("decision %+v; want refuse/FAIL", decision)
	}
	if !strings.Contains(decision.Reason, "rolled back") {
		t.Fatalf("reason %q does not name the rollback", decision.Reason)
	}
}

func TestDecideRefusesBlockForAnotherLedger(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	store := f.reload(t)
	if err := store.SaveBlock(&ledger.Block{
		Version: ledger.Version, AuditID: "abc123abc123", Outcome: ledger.OutcomeFail,
		Reason: "stale restore", Epoch: 1, PVC: store.Ledger.PVC,
		LedgerDigest: strings.Repeat("0", 64), Archive: ledger.ArchiveName("abc123abc123"),
		Seq: 1,
	}); err != nil {
		t.Fatalf("save block: %v", err)
	}
	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionRefuse || !strings.Contains(decision.Reason, "does not cover") {
		t.Fatalf("decision %+v; want a refusal about the digest", decision)
	}
}

// blockNow writes a block record, the archive directory and the marker the way
// a refusing run does.
func (f *fixture) blockNow(t *testing.T, auditID string) {
	t.Helper()
	store := f.reload(t)
	payload := ledger.BlockPayload{
		AuditID: auditID, Outcome: ledger.OutcomeFail, Reason: "stale restore",
		Archive: ledger.ArchiveName(auditID), Digest: store.Digest(), FromSeq: f.log.Head().Seq,
	}
	record, err := f.log.Append(chain.KindBlock, store.Ledger.Epoch, &store.Ledger.PVC, payload)
	if err != nil {
		t.Fatalf("append block: %v", err)
	}
	if _, err := store.EnsureArchiveDir(auditID); err != nil {
		t.Fatalf("archive dir: %v", err)
	}
	if err := store.SaveBlock(&ledger.Block{
		Version: ledger.Version, AuditID: auditID, Outcome: ledger.OutcomeFail,
		Reason: "stale restore", Epoch: store.Ledger.Epoch, PVC: store.Ledger.PVC,
		LedgerDigest: store.Digest(), Archive: ledger.ArchiveName(auditID), Seq: record.Seq,
	}); err != nil {
		t.Fatalf("save block: %v", err)
	}
}

func TestDecideBlockedLedgerRefusesWithSameAudit(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	f.blockNow(t, "abc123abc123")

	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionRefuse || decision.AuditID != "abc123abc123" {
		t.Fatalf("decision %+v; want a refusal naming the blocked audit", decision)
	}
}

func TestDecideRecoveryRequiresTheArchive(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	f.blockNow(t, "abc123abc123")

	if err := os.Remove(f.ledgerPath()); err != nil {
		t.Fatalf("remove ledger: %v", err)
	}
	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionRefuse || decision.AuditID != "abc123abc123" {
		t.Fatalf("decision %+v; want a refusal until the rename is done", decision)
	}
	if !strings.Contains(decision.Reason, "has not been created") {
		t.Fatalf("reason %q does not tell the operator to rename", decision.Reason)
	}
}

func TestDecideRecoveryRejectsMismatchedArchive(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	f.blockNow(t, "abc123abc123")
	ledgerPath := f.ledgerPath()
	original, err := os.ReadFile(ledgerPath)
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}
	archived := ledger.ArchivePath(f.auditDir, "abc123abc123")
	if err := os.WriteFile(archived, append(original, []byte(" ")...), 0o600); err != nil {
		t.Fatalf("write archive: %v", err)
	}
	if err := os.Remove(ledgerPath); err != nil {
		t.Fatalf("remove ledger: %v", err)
	}

	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionRefuse || decision.Outcome != ledger.OutcomeFail {
		t.Fatalf("decision %+v; want refuse/FAIL for a digest mismatch", decision)
	}
}

func TestDecideRecoveryAuthorizesOnce(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	f.blockNow(t, "abc123abc123")

	ledgerPath := f.ledgerPath()
	original, err := os.ReadFile(ledgerPath)
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}
	if err := os.WriteFile(ledger.ArchivePath(f.auditDir, "abc123abc123"), original, 0o600); err != nil {
		t.Fatalf("write archive: %v", err)
	}
	if err := os.Remove(ledgerPath); err != nil {
		t.Fatalf("remove ledger: %v", err)
	}

	decision, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if decision.Action != ledger.ActionRecover {
		t.Fatalf("action %q; want recover (%s)", decision.Action, decision.Reason)
	}
	if decision.ArchivedLedger == nil || decision.ArchivedDigest == "" {
		t.Fatalf("recovery did not load the archived ledger: %+v", decision)
	}

	// Consume the authorization, then lose the ledger again: the same archive
	// must not authorize a second recovery.
	if _, err := f.log.Append(chain.KindRecovery, 1, nil, map[string]any{
		"auditId": "abc123abc123", "archive": ledger.ArchiveName("abc123abc123"),
		"ledgerDigest": decision.ArchivedDigest, "epoch": 1,
	}); err != nil {
		t.Fatalf("append recovery: %v", err)
	}
	second, err := ledger.Decide(f.reload(t), f.log)
	if err != nil {
		t.Fatalf("decide: %v", err)
	}
	if second.Action != ledger.ActionRefuse || !strings.Contains(second.Reason, "already recovered") {
		t.Fatalf("second decision %+v; want a spent-archive refusal", second)
	}
}

func TestReplayReproducesTheMaterializedLedger(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	f.appendAndPersist(t, chain.KindCandidate, ledger.Candidate{
		Snapshot: "snap-1", SnapshotUID: "suid-1", State: ledger.CandidatePending,
	})
	f.appendAndPersist(t, chain.KindAssociation, ledger.Association{
		Snapshot: "snap-1", Backup: "backup-1", Volume: "vol-1", State: "Completed", Epoch: 1,
	})

	store := f.reload(t)
	matches, head, err := store.MatchesJournal(f.log)
	if err != nil {
		t.Fatalf("matches: %v", err)
	}
	if !matches {
		t.Fatalf("the materialized ledger does not match its own audit position")
	}
	if head == nil || len(head.Associations) != 1 {
		t.Fatalf("replayed head has %+v associations", head)
	}
}

func TestMatchesJournalDetectsAnEditedLedger(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	f.appendAndPersist(t, chain.KindAssociation, ledger.Association{
		Snapshot: "snap-1", Backup: "backup-1", Volume: "vol-1", State: "Completed", Epoch: 1,
	})

	path := f.ledgerPath()
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("decode: %v", err)
	}
	decoded["volume"] = "some-other-volume"
	edited, err := json.Marshal(decoded)
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	if err := os.WriteFile(path, edited, 0o600); err != nil {
		t.Fatalf("write: %v", err)
	}

	matches, _, err := f.reload(t).MatchesJournal(f.log)
	if err != nil {
		t.Fatalf("matches: %v", err)
	}
	if matches {
		t.Fatalf("an edited ledger matched the chain")
	}
}

func TestSaveRefusesPastTheDirectoryCap(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	before, err := os.ReadFile(f.ledgerPath())
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}

	// A cap the current ledger already fills: the next write is refused rather
	// than bought by dropping an association.
	store, err := ledger.Load(f.auditDir, int64(len(before)))
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	state := *store.Ledger
	state.Associations = append(state.Associations, ledger.Association{
		Snapshot: "snap-1", Backup: "backup-1", Volume: "vol-1", State: "Completed", Epoch: 1,
	})
	if err := store.Save(&state); !errors.Is(err, fsx.ErrCapacity) {
		t.Fatalf("save returned %v; want a capacity error", err)
	}
	after, err := os.ReadFile(f.ledgerPath())
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}
	if string(after) != string(before) {
		t.Fatalf("a refused save changed the ledger on disk")
	}
	if len(state.Associations) != 1 {
		t.Fatalf("a refused save dropped %d associations", 1-len(state.Associations))
	}
}

func TestSaveCountsArchivedEpochs(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	body, err := os.ReadFile(f.ledgerPath())
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}

	// An archive as large as the live ledger fills half of a cap set to twice
	// the ledger's size, so the next write has no room even though ledger.json
	// on its own would fit.
	archive := filepath.Join(f.auditDir, ledger.ArchiveName("abc123abc123"))
	if err := os.MkdirAll(archive, 0o750); err != nil {
		t.Fatalf("mkdir archive: %v", err)
	}
	if err := os.WriteFile(filepath.Join(archive, ledger.FileName), body, 0o600); err != nil {
		t.Fatalf("write archive: %v", err)
	}
	store, err := ledger.Load(f.auditDir, int64(2*len(body)))
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	state := *store.Ledger
	state.Associations = append(state.Associations, ledger.Association{
		Snapshot: "snap-1", Backup: "backup-1", Volume: "vol-1", State: "Completed", Epoch: 1,
	})
	if err := store.Save(&state); !errors.Is(err, fsx.ErrCapacity) {
		t.Fatalf("save returned %v; want a capacity error that counts the archive", err)
	}

	// The archive is the only thing in the way, and removing it is the
	// operator's decision, not the audit's.
	if err := os.RemoveAll(archive); err != nil {
		t.Fatalf("remove archive: %v", err)
	}
	if err := store.Save(&state); err != nil {
		t.Fatalf("save after the operator removed the archive: %v", err)
	}
}

func TestSaveCountsTheWitnessJournal(t *testing.T) {
	f := newFixture(t)
	f.seed(t, "vol-1")
	body, err := os.ReadFile(f.ledgerPath())
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}

	// The witness journal's whole tree sits inside the audit directory, so its
	// bytes count against that directory's cap like any other evidence. A cap of
	// twice the ledger leaves room for the ledger itself but not for a journal
	// tree of the same size beside it.
	witness := filepath.Join(f.auditDir, ledger.WitnessDirName)
	if err := os.MkdirAll(witness, 0o750); err != nil {
		t.Fatalf("mkdir witness: %v", err)
	}
	if err := os.WriteFile(filepath.Join(witness, "records-000001.log"), body, 0o600); err != nil {
		t.Fatalf("write witness segment: %v", err)
	}
	store, err := ledger.Load(f.auditDir, int64(2*len(body)))
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	state := *store.Ledger
	state.Associations = append(state.Associations, ledger.Association{
		Snapshot: "snap-1", Backup: "backup-1", Volume: "vol-1", State: "Completed", Epoch: 1,
	})
	if err := store.Save(&state); !errors.Is(err, fsx.ErrCapacity) {
		t.Fatalf("save returned %v; want a capacity error that counts the witness journal", err)
	}

	// The cap is the operator's to raise; the journal is not the audit's to drop.
	if err := os.RemoveAll(witness); err != nil {
		t.Fatalf("remove witness: %v", err)
	}
	if err := store.Save(&state); err != nil {
		t.Fatalf("save after the operator moved the witness journal aside: %v", err)
	}
}

func TestLoadReadOnlyCreatesNothing(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "audit")
	store, err := ledger.LoadReadOnly(dir, maxAudit)
	if err != nil {
		t.Fatalf("load read-only: %v", err)
	}
	if store.Ledger != nil || store.Block != nil {
		t.Fatalf("a missing directory reported state")
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("a read-only load created %s", dir)
	}
}

func TestLoadReadOnlyLeavesPartialStateAlone(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "audit")
	if err := os.MkdirAll(dir, 0o750); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	// A partial ledger is an integrity failure, and reading it must not repair,
	// clear or replace anything.
	partial := filepath.Join(dir, ledger.FileName)
	if err := os.WriteFile(partial, []byte(`{"version":1,`), 0o600); err != nil {
		t.Fatalf("seed: %v", err)
	}
	if _, err := ledger.LoadReadOnly(dir, maxAudit); !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("load returned %v; want an integrity error", err)
	}
	body, err := os.ReadFile(partial)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if string(body) != `{"version":1,` {
		t.Fatalf("a read-only load changed the ledger to %q", body)
	}
}

func TestCheckpointContainsAndMerges(t *testing.T) {
	checkpoint := &ledger.Checkpoint{
		Volume: "vol-1", ResourceVersion: "7",
		Snapshots: []string{"snap-a"}, GapSnapshots: []string{"snap-z"},
	}
	if !checkpoint.Contains("snap-a") || !checkpoint.Contains("snap-z") {
		t.Fatalf("Contains missed a known snapshot")
	}
	if checkpoint.Contains("snap-new") {
		t.Fatalf("Contains accepted an unknown snapshot")
	}
	merged := ledger.MergeSnapshotNames([]string{"b", "a"}, []string{"a", "c"})
	if strings.Join(merged, ",") != "a,b,c" {
		t.Fatalf("merged names %v", merged)
	}
}

func TestMatchFollowsVolumeAndRollback(t *testing.T) {
	state := &ledger.Ledger{
		Baseline: &ledger.Association{Volume: "vol-1", Backup: "backup-0"},
		Associations: []ledger.Association{
			{Volume: "vol-1", Backup: "backup-1"},
			{Volume: "vol-1", Backup: "backup-2"},
			{Volume: "vol-2", Backup: "backup-3"},
		},
	}
	if latest := state.LatestFor("vol-1"); latest == nil || latest.Backup != "backup-2" {
		t.Fatalf("LatestFor(vol-1) = %+v", latest)
	}
	if latest := state.LatestFor("vol-9"); latest != nil {
		t.Fatalf("LatestFor(vol-9) = %+v; want none", latest)
	}
	if match, ok := state.Match("vol-1", "backup-1"); !ok || match.Backup != "backup-1" {
		t.Fatalf("Match(vol-1, backup-1) = %+v, %v", match, ok)
	}
	if _, ok := state.Match("vol-2", "backup-1"); ok {
		t.Fatalf("Match paired a backup with the wrong volume")
	}
	if !state.MatchesBaseline("vol-1", "backup-0") {
		t.Fatalf("MatchesBaseline missed the baseline")
	}
}

func TestAddPriorUIDKeepsEveryUID(t *testing.T) {
	state := &ledger.Ledger{PVC: chain.Ident{Namespace: "ns", Name: "n", UID: "current"}}
	for i := 0; i < 20; i++ {
		state.AddPriorUID("uid-" + string(rune('a'+i)))
	}
	state.AddPriorUID("current")
	state.AddPriorUID("uid-a")
	if len(state.PriorUIDs) != 20 {
		t.Fatalf("prior uid list has %d entries; want all 20", len(state.PriorUIDs))
	}
	for _, uid := range state.PriorUIDs {
		if uid == "current" {
			t.Fatalf("the current uid was recorded as prior")
		}
	}
}
