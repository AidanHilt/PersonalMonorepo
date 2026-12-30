package witness_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/chain"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/config"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/fsx"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube/apitest"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/ledger"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/restore"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/witness"
)

const (
	namespace      = "staging"
	claimName      = "data"
	longhornSource = "longhorn-system"
	job            = "longhorn-backup-frequent"
	runFor         = 120 * time.Millisecond
	settle         = 2 * time.Second
)

type harness struct {
	t       *testing.T
	cfg     config.Config
	cluster *apitest.Cluster
	client  *kube.Client
	tick    time.Duration
	logger  *slog.Logger
	err     error
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	root := t.TempDir()
	cluster := apitest.New()
	return &harness{
		t: t,
		cfg: config.Config{
			PodNamespace:      namespace,
			PVCName:           claimName,
			LonghornNamespace: longhornSource,
			RecurringJob:      job,
			DataDir:           filepath.Join(root, "data"),
			AuditDir:          filepath.Join(root, "audit"),
			MaxDataBytes:      1 << 20,
			MaxAuditBytes:     1 << 20,
		},
		cluster: cluster,
		client:  cluster.Client(t),
		tick:    2 * time.Millisecond,
	}
}

func (h *harness) runner() *witness.Runner {
	logger := h.logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return witness.New(witness.Options{
		Config:       h.cfg,
		API:          h.client,
		Logger:       logger,
		Tick:         h.tick,
		WatchTimeout: time.Hour,
	})
}

// serve runs one Serve call for at most duration. A nil return means it ran
// until the deadline without a finding.
func (h *harness) serve(duration time.Duration) error {
	h.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), duration)
	defer cancel()
	return h.runner().Serve(ctx)
}

// serveHandle tracks one background Serve call.
type serveHandle struct {
	done chan error
}

// serveInBackground starts a Serve call that ends at the deadline or with a
// finding. The handle is waited on at test cleanup, so a run never outlives its
// temporary directory.
func (h *harness) serveInBackground(duration time.Duration) *serveHandle {
	handle := &serveHandle{done: make(chan error, 1)}
	go func() { handle.done <- h.serve(duration) }()
	h.t.Cleanup(func() {
		select {
		case <-handle.done:
		case <-time.After(5 * time.Second):
		}
	})
	return handle
}

// wait blocks until the run ends and returns its error.
func (h *harness) wait(handle *serveHandle) error {
	select {
	case err := <-handle.done:
		return err
	case <-time.After(10 * time.Second):
		h.t.Fatalf("the audit run did not finish")
		return nil
	}
}

// settleWait gives the audit a few ticks to act, for assertions that expect
// nothing to happen.
func (h *harness) settleWait() {
	time.Sleep(10*h.tick + 20*time.Millisecond)
}

// serveUntilFinding runs Serve and requires it to stop with a finding.
func (h *harness) serveUntilFinding(duration time.Duration) *witness.Finding {
	h.t.Helper()
	err := h.serve(duration)
	if err == nil {
		h.t.Fatalf("expected a finding, but the audit ran to the deadline")
	}
	finding, ok := witness.IsFinding(err)
	if !ok {
		h.t.Fatalf("expected a finding, got %v", err)
	}
	return finding
}

func (h *harness) verifyOnce() restore.Result {
	h.t.Helper()
	result, err := h.runner().VerifyOnce(context.Background())
	if err != nil {
		h.t.Fatalf("verify: %v", err)
	}
	return result
}

// waitFor polls until cond holds, which is how the tests wait for the audit to
// observe something instead of sleeping a fixed time.
func (h *harness) waitFor(what string, cond func() bool) {
	h.t.Helper()
	deadline := time.Now().Add(settle)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(time.Millisecond)
	}
	h.t.Fatalf("timed out waiting for %s", what)
}

func (h *harness) waitForWatcher() {
	h.t.Helper()
	h.waitFor("the audit to open a watch", func() bool { return h.cluster.Watchers() > 0 })
}

func (h *harness) waitForBackupReads() {
	h.t.Helper()
	before := h.cluster.Reads()
	h.waitFor("the audit to read the API again", func() bool { return h.cluster.Reads() > before })
}

func (h *harness) state() *ledger.Ledger {
	h.t.Helper()
	store, err := ledger.Load(h.cfg.AuditDir, h.cfg.MaxAuditBytes)
	if err != nil {
		h.t.Fatalf("load ledger: %v", err)
	}
	return store.Ledger
}

func (h *harness) blockMarker() *ledger.Block {
	h.t.Helper()
	store, err := ledger.Load(h.cfg.AuditDir, h.cfg.MaxAuditBytes)
	if err != nil {
		h.t.Fatalf("load ledger: %v", err)
	}
	return store.Block
}

// witnessDir is the authoritative journal's directory inside the host path.
func (h *harness) witnessDir() string {
	return filepath.Join(h.cfg.AuditDir, ledger.WitnessDirName)
}

// logLimits is the byte budget the witness journal is opened with.
func (h *harness) logLimits() chain.Limits {
	return chain.Limits{TotalBytes: h.cfg.MaxAuditBytes}
}

// claimLimits is the byte budget the claim's mirror journal is opened with.
func (h *harness) claimLimits() chain.Limits {
	return chain.Limits{TotalBytes: h.cfg.MaxDataBytes}
}

func (h *harness) records() []chain.Record {
	h.t.Helper()
	log, err := chain.Open(h.witnessDir(), h.logLimits())
	if err != nil {
		h.t.Fatalf("open witness journal: %v", err)
	}
	defer func() { _ = log.Close() }()
	return log.Records()
}

// claimRecords is the journal mirrored onto the claim's own mount.
func (h *harness) claimRecords() []chain.Record {
	h.t.Helper()
	log, err := chain.Open(h.cfg.DataDir, h.claimLimits())
	if err != nil {
		h.t.Fatalf("open claim journal: %v", err)
	}
	defer func() { _ = log.Close() }()
	return log.Records()
}

// ledgerPath is where the materialized ledger lives: the host-path audit
// directory, not the claim's own mount.
func (h *harness) ledgerPath() string {
	return filepath.Join(h.cfg.AuditDir, ledger.FileName)
}

func (h *harness) kinds() []chain.Kind {
	h.t.Helper()
	var kinds []chain.Kind
	for _, record := range h.records() {
		kinds = append(kinds, record.Kind)
	}
	return kinds
}

func (h *harness) countKind(kind chain.Kind) int {
	count := 0
	for _, observed := range h.kinds() {
		if observed == kind {
			count++
		}
	}
	return count
}

// seedClaim installs a claim with no restore source.
func (h *harness) seedClaim(uid, volume string) {
	h.cluster.PutPVC(kube.PVC{
		Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName, UID: uid},
		Spec:     kube.PVCSpec{VolumeName: volume},
	})
}

// seedRestoredClaim installs a claim restored from one backup.
func (h *harness) seedRestoredClaim(uid, volume, backupVolume, backup string) {
	h.cluster.PutPVC(kube.PVC{
		Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName, UID: uid},
		Spec: kube.PVCSpec{
			VolumeName: volume,
			DataSource: &kube.TypeRef{
				APIGroup: restore.SnapshotAPIGroup, Kind: "VolumeSnapshot", Name: claimName + "-snap",
			},
		},
	})
	h.cluster.PutSnapshot(kube.VolumeSnapshot{
		Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName + "-snap", UID: "vs-uid"},
		Status:   kube.VolumeSnapshotStatus{BoundVolumeSnapshotContentName: claimName + "-content"},
	})
	h.cluster.PutContent(kube.VolumeSnapshotContent{
		Metadata: kube.ObjectMeta{Name: claimName + "-content"},
		Spec: kube.VolumeSnapshotContentSpec{
			Driver:            restore.LonghornDriver,
			VolumeSnapshotRef: kube.SnapshotRef{Namespace: namespace, Name: claimName + "-snap", UID: "vs-uid"},
			Source: kube.SnapshotContent{
				SnapshotHandle: handle(backupVolume, backup),
			},
		},
	})
}

func handle(volume, backup string) *string {
	value := restore.HandleScheme + volume + "/" + backup
	return &value
}

// seedSnapshot stores a recurring snapshot without streaming an event, which is
// what a snapshot created while the audit was not watching looks like.
func (h *harness) seedSnapshot(name, volume string) {
	h.cluster.AddLonghornSnapshot(kube.LonghornSnapshot{
		Metadata: kube.ObjectMeta{Namespace: longhornSource, Name: name, UID: "snapuid-" + name},
		Spec:     kube.LonghornSnapshotSpec{Volume: volume, CreateSnapshot: true},
		Status:   kube.LonghornSnapshotStatus{ReadyToUse: true},
	})
}

func (h *harness) seedBackup(name, volume, snapshot, state string) {
	h.cluster.AddBackup(kube.LonghornBackup{
		Metadata: kube.ObjectMeta{Namespace: longhornSource, Name: name},
		Status: kube.LonghornBackupStatus{
			VolumeName: volume, SnapshotName: snapshot, State: state,
			Labels: map[string]string{"RecurringJob": job},
		},
	})
}

func (h *harness) associations() []ledger.Association {
	state := h.state()
	if state == nil {
		return nil
	}
	return state.Associations
}

func TestFirstBootInitializesWithoutRestoreSource(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	state := h.state()
	if state == nil {
		t.Fatalf("no ledger was written")
	}
	if state.Epoch != 1 || state.PVC.UID != "uid-1" || state.Volume != "pvc-1" {
		t.Fatalf("ledger %s", state.Describe())
	}
	if !state.NoRestore || state.Baseline != nil {
		t.Fatalf("ledger recorded a restore source: %+v", state.Baseline)
	}
	if state.Checkpoint == nil || state.Checkpoint.Volume != "pvc-1" {
		t.Fatalf("no checkpoint was taken: %+v", state.Checkpoint)
	}
	if h.countKind(chain.KindEpochInit) != 1 {
		t.Fatalf("epoch-init count %d; want 1", h.countKind(chain.KindEpochInit))
	}
	if h.blockMarker() != nil {
		t.Fatalf("a healthy run wrote a block marker")
	}
}

func TestFirstBootAdoptsTheRestoreSourceAsBaseline(t *testing.T) {
	h := newHarness(t)
	h.seedRestoredClaim("uid-1", "pvc-1", "pvc-0", "backup-0")

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	state := h.state()
	if state.Baseline == nil {
		t.Fatalf("no baseline was adopted")
	}
	if state.Baseline.Volume != "pvc-0" || state.Baseline.Backup != "backup-0" {
		t.Fatalf("baseline %+v", state.Baseline)
	}
	if len(state.Associations) != 0 {
		t.Fatalf("a baseline was recorded as a proved association")
	}
}

func TestFirstBootWithUnreadableAPIBlocks(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	h.cluster.Deny(true)

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE", finding.Outcome)
	}
	if finding.AuditID == "" {
		t.Fatalf("the finding has no audit id")
	}
	if finding.Rename(finding.ArchiveDir) != "" {
		t.Fatalf("a finding with no ledger printed a rename")
	}
	if h.state() != nil {
		t.Fatalf("a failed first boot wrote a ledger")
	}
}

func TestWatchedSnapshotAndCompletedBackupAreAssociated(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(10 * runFor)
	h.waitForWatcher()

	h.seedSnapshot("snap-new", "pvc-1")
	h.waitFor("the snapshot to become a candidate", func() bool {
		state := h.state()
		return state != nil && len(state.Candidates) == 1
	})
	if candidates := h.state().Candidates; candidates[0].State != ledger.CandidatePending {
		t.Fatalf("candidate state %q; want pending", candidates[0].State)
	}

	h.seedBackup("backup-1", "pvc-1", "snap-new", kube.BackupStateCompleted)
	h.waitFor("the completed backup to be associated", func() bool {
		return len(h.associations()) == 1
	})

	state := h.state()
	association := state.Associations[0]
	if association.Volume != "pvc-1" || association.Backup != "backup-1" || association.Snapshot != "snap-new" {
		t.Fatalf("association %+v", association)
	}
	if state.Candidates[0].State != ledger.CandidateAssociated {
		t.Fatalf("candidate state %q after association", state.Candidates[0].State)
	}

	// The association must be in the chain as well as the ledger, and the
	// candidate must precede it.
	kinds := h.kinds()
	candidateAt, associationAt := -1, -1
	for i, kind := range kinds {
		switch kind {
		case chain.KindCandidate:
			candidateAt = i
		case chain.KindAssociation:
			associationAt = i
		}
	}
	if candidateAt < 0 || associationAt < 0 || candidateAt > associationAt {
		t.Fatalf("record order %v", kinds)
	}
}

func TestPreexistingSnapshotIsNeverEvidence(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	h.seedSnapshot("snap-old", "pvc-1")
	h.seedBackup("backup-old", "pvc-1", "snap-old", kube.BackupStateCompleted)

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	if len(h.associations()) != 0 {
		t.Fatalf("a snapshot present at the checkpoint was associated: %+v", h.associations())
	}
	if candidates := h.state().Candidates; len(candidates) != 0 {
		t.Fatalf("a pre-existing snapshot became a candidate: %+v", candidates)
	}
}

func TestIncompleteBackupIsNotAssociated(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(10 * runFor)
	h.waitForWatcher()
	h.seedSnapshot("snap-new", "pvc-1")
	h.seedBackup("backup-1", "pvc-1", "snap-new", "InProgress")
	h.waitForBackupReads()
	if len(h.associations()) != 0 {
		t.Fatalf("an in-progress backup was associated")
	}

	h.seedBackup("backup-1", "pvc-1", "snap-new", kube.BackupStateCompleted)
	h.waitFor("the completed backup to be associated", func() bool {
		return len(h.associations()) == 1
	})
}

func TestBackupForAnotherRecurringJobIsIgnored(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(10 * runFor)
	h.waitForWatcher()
	h.seedSnapshot("snap-new", "pvc-1")
	h.cluster.AddBackup(kube.LonghornBackup{
		Metadata: kube.ObjectMeta{Namespace: longhornSource, Name: "backup-other"},
		Status: kube.LonghornBackupStatus{
			VolumeName: "pvc-1", SnapshotName: "snap-new", State: kube.BackupStateCompleted,
			Labels: map[string]string{"RecurringJob": "another-job"},
		},
	})
	h.waitForBackupReads()
	if len(h.associations()) != 0 {
		t.Fatalf("a backup of another recurring job was associated")
	}
}

func TestDuplicateEventsRecordOneCandidate(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(10 * runFor)
	h.waitForWatcher()
	h.seedSnapshot("snap-new", "pvc-1")
	h.seedSnapshot("snap-new", "pvc-1")
	h.waitForBackupReads()
	if candidates := h.state().Candidates; len(candidates) != 1 {
		t.Fatalf("duplicate events produced %d candidates", len(candidates))
	}
}

func TestSnapshotDeletedBeforeBackupExpires(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(10 * runFor)
	h.waitForWatcher()
	h.seedSnapshot("snap-new", "pvc-1")
	h.waitFor("the candidate", func() bool {
		state := h.state()
		return state != nil && len(state.Candidates) == 1
	})
	h.cluster.RemoveLonghornSnapshot(longhornSource, "snap-new")
	h.waitFor("the candidate to expire", func() bool {
		state := h.state()
		return state != nil && state.Candidates[0].State == ledger.CandidateExpired
	})

	// A late completed backup cannot revive a snapshot the audit no longer saw.
	h.seedBackup("backup-late", "pvc-1", "snap-new", kube.BackupStateCompleted)
	h.settleWait()
	if len(h.associations()) != 0 {
		t.Fatalf("an expired candidate was associated anyway")
	}
}

func TestWatchResumeReplaysEventsMissedWhileStopped(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(20 * runFor)
	h.waitForWatcher()

	h.cluster.StopWatches()
	h.seedSnapshot("snap-downtime", "pvc-1")
	h.seedBackup("backup-1", "pvc-1", "snap-downtime", kube.BackupStateCompleted)

	h.waitFor("the missed event to be replayed and associated", func() bool {
		return len(h.associations()) == 1
	})
	if h.state().Checkpoint == nil || len(h.state().Checkpoint.GapSnapshots) != 0 {
		t.Fatalf("a resumable watch produced a gap: %+v", h.state().Checkpoint)
	}
}

func TestExpiredResourceVersionMarksUnseenSnapshotsAmbiguous(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(20 * runFor)
	h.waitForWatcher()

	// The watch stops serving, a snapshot is created while it is down, and the
	// history the audit would resume from is compacted away: the audit can only
	// re-list, so anything it did not see is ambiguous.
	h.cluster.StopWatches()
	h.seedSnapshot("snap-hidden", "pvc-1")
	h.cluster.Expire()

	h.waitFor("the audit to re-list and record a gap", func() bool {
		state := h.state()
		return state != nil && state.Checkpoint != nil &&
			len(state.Checkpoint.GapSnapshots) > 0
	})
	state := h.state()
	if !contains(state.Checkpoint.GapSnapshots, "snap-hidden") {
		t.Fatalf("gap set %v does not name the snapshot the watch missed", state.Checkpoint.GapSnapshots)
	}
	for _, candidate := range state.Candidates {
		if candidate.Snapshot == "snap-hidden" {
			t.Fatalf("a snapshot hidden by the gap became a candidate")
		}
	}

	// A backup of the ambiguous snapshot must never be associated.
	h.seedBackup("backup-hidden", "pvc-1", "snap-hidden", kube.BackupStateCompleted)
	h.seedSnapshot("snap-later", "pvc-1")
	h.waitFor("a later snapshot to become a candidate", func() bool {
		for _, candidate := range h.state().Candidates {
			if candidate.Snapshot == "snap-later" {
				return true
			}
		}
		return false
	})
	h.settleWait()
	for _, association := range h.associations() {
		if association.Backup == "backup-hidden" {
			t.Fatalf("a backup of an ambiguous snapshot was associated")
		}
	}
}

func TestSameClaimUIDSkipsReverification(t *testing.T) {
	h := newHarness(t)
	h.seedRestoredClaim("uid-1", "pvc-1", "pvc-0", "backup-0")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	baseline := h.state().Baseline
	if baseline == nil {
		t.Fatalf("no baseline after first boot")
	}
	before := len(h.records())

	if err := h.serve(runFor); err != nil {
		t.Fatalf("second serve: %v", err)
	}
	if h.countKind(chain.KindVerification) != 0 {
		t.Fatalf("a routine restart verified the claim again")
	}
	if h.countKind(chain.KindEpochInit) != 1 {
		t.Fatalf("a routine restart started a new epoch")
	}
	if len(h.records()) < before {
		t.Fatalf("records disappeared across a restart")
	}
	if h.state().Baseline.Backup != baseline.Backup {
		t.Fatalf("the baseline changed across a restart")
	}
}

func TestNewClaimUIDVerifiesAndStartsTheNextEpoch(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedSnapshot("snap-1", "pvc-1")
	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	if len(h.associations()) != 1 {
		t.Fatalf("no association to restore from: %+v", h.associations())
	}

	// Teardown and restore into a new claim and a new volume from that backup.
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after restore: %v", err)
	}

	state := h.state()
	if state.Epoch != 2 {
		t.Fatalf("epoch %d; want 2 (%s)", state.Epoch, state.Describe())
	}
	if state.PVC.UID != "uid-2" || state.Volume != "pvc-2" {
		t.Fatalf("ledger still describes %s", state.PVC.String())
	}
	if state.Verified == nil || state.Verified.Outcome != ledger.OutcomePass {
		t.Fatalf("verification %+v", state.Verified)
	}
	if !contains(state.PriorUIDs, "uid-1") {
		t.Fatalf("the replaced claim uid was not kept: %v", state.PriorUIDs)
	}
	if len(state.Associations) != 1 || !state.Associations[0].Inherited {
		t.Fatalf("associations were not carried into the new epoch: %+v", state.Associations)
	}
	if state.Checkpoint == nil || state.Checkpoint.Volume != "pvc-2" {
		t.Fatalf("the checkpoint was not retaken for the new volume: %+v", state.Checkpoint)
	}
	if h.blockMarker() != nil {
		t.Fatalf("a passing restore left a block marker")
	}
}

func TestNewClaimUIDFromAnOlderBackupFails(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedSnapshot("snap-1", "pvc-1")
	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	h.seedSnapshot("snap-2", "pvc-1")
	h.seedBackup("backup-2", "pvc-1", "snap-2", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	if len(h.associations()) != 2 {
		t.Fatalf("expected two associations, have %+v", h.associations())
	}

	// The restore went back to the older backup: a proven rollback.
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-1")
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if finding.AuditID == "" {
		t.Fatalf("no audit id")
	}
	if rename := finding.Rename(finding.ArchiveDir); rename == "" || !strings.Contains(rename, "archive-"+finding.AuditID) {
		t.Fatalf("rename instruction %q does not name archive-%s", rename, finding.AuditID)
	}

	marker := h.blockMarker()
	if marker == nil {
		t.Fatalf("no block marker was written")
	}
	if marker.AuditID != finding.AuditID || marker.Outcome != ledger.OutcomeFail {
		t.Fatalf("marker %+v does not match the finding", marker)
	}
	if h.state().Epoch != 1 {
		t.Fatalf("a failed verification started a new epoch")
	}
	// No checkpoint may be recorded for the failed claim: the run stopped
	// before it wrote anything about the new volume.
	for _, record := range h.records() {
		if record.Kind != chain.KindCheckpoint {
			continue
		}
		var checkpoint ledger.Checkpoint
		if err := json.Unmarshal(record.Payload, &checkpoint); err != nil {
			t.Fatalf("decode checkpoint: %v", err)
		}
		if checkpoint.Volume == "pvc-2" {
			t.Fatalf("a checkpoint was written for a claim that failed verification")
		}
	}
}

func TestNewClaimUIDFromAnUnknownBackupIsInconclusive(t *testing.T) {
	h := newHarness(t)
	h.seedRestoredClaim("uid-1", "pvc-1", "pvc-0", "backup-0")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-9", "backup-unknown")
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE (%s)", finding.Outcome, finding.Reason)
	}

	// A second start must re-issue the same finding and the same rename, not a
	// new one: the marker is authoritative until the rename happens.
	again := h.serveUntilFinding(runFor)
	if again.AuditID != finding.AuditID {
		t.Fatalf("second refusal used audit %s; want %s", again.AuditID, finding.AuditID)
	}
	if h.countKind(chain.KindBlock) != 1 {
		t.Fatalf("block records %d; want 1", h.countKind(chain.KindBlock))
	}
}

func TestNewClaimUIDWithoutRestoreSourceIsInconclusive(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedClaim("uid-2", "pvc-2")
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE (%s)", finding.Outcome, finding.Reason)
	}
	if !strings.Contains(finding.Reason, "no dataSource") {
		t.Fatalf("reason %q does not name the missing restore source", finding.Reason)
	}
}

func TestNewClaimUIDWithDeniedAPIIsInconclusive(t *testing.T) {
	h := newHarness(t)
	h.seedRestoredClaim("uid-1", "pvc-1", "pvc-0", "backup-0")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	// Keep serving the same claim but deny further reads: the restart cannot
	// read anything, so it must refuse. Use a new uid so verification runs.
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-0", "backup-0")
	h.cluster.Deny(true)
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE (%s)", finding.Outcome, finding.Reason)
	}
}

func TestTamperedLedgerIsRefused(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}

	path := h.ledgerPath()
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("decode: %v", err)
	}
	decoded["volume"] = "pvc-tampered"
	edited, err := json.Marshal(decoded)
	if err != nil {
		t.Fatalf("encode: %v", err)
	}
	if err := os.WriteFile(path, edited, 0o600); err != nil {
		t.Fatalf("write: %v", err)
	}

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if !strings.Contains(finding.Reason, "does not match the witness journal") {
		t.Fatalf("reason %q does not name the mismatch", finding.Reason)
	}
}

func TestMissingClaimJournalRequiresFreshStart(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	before, err := os.ReadFile(h.ledgerPath())
	if err != nil {
		t.Fatalf("read ledger: %v", err)
	}

	// The claim's own mount is empty while the host path still holds the whole
	// witness journal: nothing says this volume descends from the audited one.
	if err := os.RemoveAll(h.cfg.DataDir); err != nil {
		t.Fatalf("remove claim journal: %v", err)
	}
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if finding.Rename(finding.ArchiveDir) != "" {
		t.Fatalf("a fresh-start refusal printed a rename it cannot honour")
	}
	if len(finding.Advice) == 0 {
		t.Fatalf("the finding offers the operator no way forward")
	}
	// Nothing was rewritten and nothing was invented to explain the gap away.
	after, err := os.ReadFile(h.ledgerPath())
	if err != nil {
		t.Fatalf("read ledger after the refusal: %v", err)
	}
	if string(after) != string(before) {
		t.Fatalf("a fresh-start refusal rewrote the ledger")
	}
	if h.countKind(chain.KindBlock) != 0 {
		t.Fatalf("a fresh-start refusal wrote a block record")
	}
}

func TestMissingLedgerIsMaterializedThenRefused(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	if err := os.Remove(h.ledgerPath()); err != nil {
		t.Fatalf("remove ledger: %v", err)
	}

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if h.state() == nil {
		t.Fatalf("the ledger was not materialized from the witness journal")
	}
	if finding.Rename(finding.ArchiveDir) == "" {
		t.Fatalf("no rename was offered for the materialized ledger")
	}
}

func TestRecoveryFromAnAuthorizedArchive(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedSnapshot("snap-1", "pvc-1")
	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-9", "backup-unknown")
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE", finding.Outcome)
	}

	// The operator performs exactly the rename the finding printed.
	ledgerPath := h.ledgerPath()
	if err := os.Rename(ledgerPath, filepath.Join(finding.ArchiveDir, ledger.FileName)); err != nil {
		t.Fatalf("rename ledger into the archive: %v", err)
	}

	// The archived claim is still unproven, so serve refuses once more unless
	// the restore is now proven. Prove it from the inherited association.
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after recovery: %v", err)
	}

	state := h.state()
	if state == nil {
		t.Fatalf("no ledger after recovery")
	}
	if state.Epoch != 2 {
		t.Fatalf("epoch %d; want 2", state.Epoch)
	}
	if len(state.Archived) != 1 || state.Archived[0].AuditID != finding.AuditID {
		t.Fatalf("archived epochs %+v", state.Archived)
	}
	if h.blockMarker() != nil {
		t.Fatalf("the block marker survived a recovery")
	}
	if h.countKind(chain.KindRecovery) != 1 {
		t.Fatalf("recovery records %d; want 1", h.countKind(chain.KindRecovery))
	}
	// All evidence is preserved.
	archivedBody, err := os.ReadFile(filepath.Join(finding.ArchiveDir, ledger.FileName))
	if err != nil {
		t.Fatalf("read archived ledger: %v", err)
	}
	if len(archivedBody) == 0 {
		t.Fatalf("the archived ledger is empty")
	}
	for _, association := range state.Associations {
		if association.Backup == "backup-1" && !association.Inherited {
			t.Fatalf("the pre-recovery association was not marked inherited")
		}
	}
	// The rename is also what makes the claim's journal the audit's to write: the volume
	// adopted by the recovered epoch catches up with the evidence the host recorded.
	claim, witness := h.claimRecords(), h.records()
	if len(claim) != len(witness) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(claim), len(witness))
	}
	for i := range claim {
		if claim[i].Hash != witness[i].Hash {
			t.Fatalf("the two journals diverge at record %d", i+1)
		}
	}
}

func TestRecoveryIsSpentOnce(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-9", "backup-unknown")
	finding := h.serveUntilFinding(runFor)

	ledgerPath := h.ledgerPath()
	if err := os.Rename(ledgerPath, filepath.Join(finding.ArchiveDir, ledger.FileName)); err != nil {
		t.Fatalf("rename: %v", err)
	}
	// Recover, then lose the ledger again; the spent archive must not
	// authorize a second recovery.
	h.seedClaim("uid-2", "pvc-2")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after recovery: %v", err)
	}
	if err := os.Remove(h.ledgerPath()); err != nil {
		t.Fatalf("remove ledger: %v", err)
	}
	// Remove the marker so the spent-archive path is the one under test.
	if err := os.Remove(filepath.Join(h.cfg.AuditDir, ledger.BlockFileName)); err != nil &&
		!os.IsNotExist(err) {
		t.Fatalf("remove marker: %v", err)
	}
	finding = h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL once the archive is spent (%s)", finding.Outcome, finding.Reason)
	}
}

func TestInterruptedAppendIsRepairedOnStartup(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}

	// Simulate a crash mid-append: a partial record at the end of the segment.
	entries, err := os.ReadDir(h.witnessDir())
	if err != nil {
		t.Fatalf("read journal dir: %v", err)
	}
	if len(entries) == 0 {
		t.Fatalf("no witness segment was written")
	}
	segment := filepath.Join(h.witnessDir(), entries[len(entries)-1].Name())
	file, err := os.OpenFile(segment, os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open segment: %v", err)
	}
	if _, err := file.WriteString(`{"seq":99,"prev":"deadbeef"`); err != nil {
		t.Fatalf("write torn tail: %v", err)
	}
	if err := file.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after a torn append: %v", err)
	}
	// The dropped bytes are recorded before they go, so a repair is evidence
	// and not a silent truncation.
	repairs := 0
	for _, record := range h.records() {
		if record.Kind != chain.KindTornTailRepair {
			continue
		}
		repairs++
		var payload struct {
			Journal      string `json:"journal"`
			DroppedBytes int64  `json:"droppedBytes"`
		}
		if err := json.Unmarshal(record.Payload, &payload); err != nil {
			t.Fatalf("decode repair payload: %v", err)
		}
		if payload.DroppedBytes <= 0 {
			t.Fatalf("repair record names %d dropped bytes", payload.DroppedBytes)
		}
		if payload.Journal != ledger.WitnessDirName {
			t.Fatalf("repair record names journal %q; want %q", payload.Journal, ledger.WitnessDirName)
		}
	}
	if repairs != 1 {
		t.Fatalf("repair records %d; want 1", repairs)
	}
	state := h.state()
	if state == nil {
		t.Fatalf("no ledger after repair")
	}
	if head := h.records(); state.AuditSeq != head[len(head)-1].Seq {
		t.Fatalf("ledger is at journal position %d, the journal ends at %d", state.AuditSeq, head[len(head)-1].Seq)
	}
}

func TestBlockRecordWithoutMarkerStillBlocks(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-9", "backup-unknown")
	finding := h.serveUntilFinding(runFor)

	// A crash between the chain record and the marker leaves only the record.
	if err := os.Remove(filepath.Join(h.cfg.AuditDir, ledger.BlockFileName)); err != nil {
		t.Fatalf("remove marker: %v", err)
	}
	again := h.serveUntilFinding(runFor)
	if again.AuditID != finding.AuditID {
		t.Fatalf("the recovered finding used audit %s; want %s", again.AuditID, finding.AuditID)
	}
	if h.blockMarker() == nil {
		t.Fatalf("the marker was not rewritten from the witness journal")
	}
}

func TestJournalStaysWithinItsCapAndStillRotates(t *testing.T) {
	h := newHarness(t)
	// The witness journal decides its own boundaries; the claim's mirror follows
	// the segment-start records it receives, so both mounts end up with the same
	// segment names.
	h.cfg.MaxAuditBytes = 32 << 10
	h.seedClaim("uid-1", "pvc-1")

	running := h.serveInBackground(60 * runFor)
	h.waitForWatcher()
	for i := 0; i < 24; i++ {
		name := "snap-" + string(rune('a'+i))
		h.seedSnapshot(name, "pvc-1")
	}
	h.waitFor("several candidate records", func() bool {
		state := h.state()
		return state != nil && len(state.Candidates) >= 20
	})
	// The two journals are only comparable once nothing is writing them: a record reaches the
	// witness journal and the mirror a moment apart, so reading them under a live writer would
	// compare an append against its own mirror in flight. The run ends at its deadline either
	// way, which leaves whatever it recorded in both journals.
	if err := h.wait(running); err != nil {
		t.Fatalf("serve: %v", err)
	}

	for _, journal := range []struct {
		name string
		dir  string
		cap  int64
	}{
		{ledger.WitnessDirName, h.witnessDir(), h.cfg.MaxAuditBytes},
		{"claim", h.cfg.DataDir, h.cfg.MaxDataBytes},
	} {
		entries, err := os.ReadDir(journal.dir)
		if err != nil {
			t.Fatalf("read %s dir: %v", journal.name, err)
		}
		if len(entries) < 2 {
			t.Fatalf("the %s journal did not rotate (%d segments)", journal.name, len(entries))
		}
		var total int64
		for _, entry := range entries {
			info, err := entry.Info()
			if err != nil {
				t.Fatalf("stat: %v", err)
			}
			total += info.Size()
			if info.Size() > journal.cap {
				t.Fatalf("segment %s/%s is %d bytes, cap is %d", journal.name, entry.Name(), info.Size(), journal.cap)
			}
		}
		if total > journal.cap {
			t.Fatalf("the %s journal holds %d bytes, cap is %d", journal.name, total, journal.cap)
		}
	}
	// Both journals hold the same records and both verify end to end.
	witness, claim := h.records(), h.claimRecords()
	if len(witness) < 5 {
		t.Fatalf("the rotated journal holds %d records", len(witness))
	}
	if len(claim) != len(witness) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(claim), len(witness))
	}
	for i := range claim {
		if claim[i].Hash != witness[i].Hash {
			t.Fatalf("the two journals diverge at record %d", i+1)
		}
	}
}

func TestAuditCapStopsTheLedgerWithoutDeletingEvidence(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	// Build a ledger large enough that a later journal record fits but the ledger
	// that would describe it does not: one candidate is smaller than a ledger
	// listing a dozen of them.
	handle := h.serveInBackground(20 * runFor)
	h.waitForWatcher()
	for i := 0; i < 12; i++ {
		h.seedSnapshot("snap-"+string(rune('a'+i)), "pvc-1")
	}
	h.waitFor("several candidate records", func() bool {
		state := h.state()
		return state != nil && len(state.Candidates) >= 10
	})
	if err := h.wait(handle); err != nil {
		t.Fatalf("serve before the cap change: %v", err)
	}
	ledgerBytes, err := os.Stat(h.ledgerPath())
	if err != nil {
		t.Fatalf("stat ledger: %v", err)
	}

	// One byte short of the journal plus the ledger: the next journal record
	// fits, the materialization it forces does not. The audit refuses rather
	// than shrinking the ledger to fit.
	h.cfg.MaxAuditBytes = treeBytes(t, h.witnessDir()) + ledgerBytes.Size() - 1

	handle = h.serveInBackground(20 * runFor)
	h.waitForWatcher()
	h.seedSnapshot("snap-cap", "pvc-1")
	err = h.wait(handle)
	stop, ok := err.(*witness.CapacityStop)
	if !ok {
		t.Fatalf("serve returned %v; want a capacity stop", err)
	}
	if stop.Cap != config.EnvMaxAuditBytes {
		t.Fatalf("the stop names %s; want %s", stop.Cap, config.EnvMaxAuditBytes)
	}
	if stop.Dir != h.cfg.AuditDir {
		t.Fatalf("the stop names %s; want the audit directory", stop.Dir)
	}
	if len(stop.Options) == 0 {
		t.Fatalf("the stop offers the operator no way forward")
	}

	// Nothing was thrown away to make room: the journal still verifies end to end
	// and the ledger, if it exists, is one the journal accounts for.
	if len(h.records()) == 0 {
		t.Fatalf("no evidence was written at all")
	}
	if state := h.state(); state != nil {
		if state.AuditSeq > h.records()[len(h.records())-1].Seq {
			t.Fatalf("the ledger is ahead of the journal")
		}
	}
}

func TestClaimJournalCapStopsTheAuditWithoutDeletingEvidence(t *testing.T) {
	h := newHarness(t)
	// The witness journal is written first and the mirror second, so a cap the
	// mirror cannot pay stops the run with the witness record already durable.
	h.cfg.MaxDataBytes = 700
	h.seedClaim("uid-1", "pvc-1")

	err := h.serve(runFor)
	stop, ok := err.(*witness.CapacityStop)
	if !ok {
		t.Fatalf("serve returned %v; want a capacity stop", err)
	}
	if stop.Cap != config.EnvMaxDataBytes {
		t.Fatalf("the stop names %s; want %s", stop.Cap, config.EnvMaxDataBytes)
	}
	if stop.Dir != h.cfg.DataDir {
		t.Fatalf("the stop names %s; want the claim's mount", stop.Dir)
	}

	// Every record the audit managed to write is still there and still links.
	if len(h.records()) == 0 {
		t.Fatalf("no evidence was written at all")
	}
	used, err := fsx.OwnedBytes(h.cfg.DataDir, func(string) bool { return true })
	if err != nil {
		t.Fatalf("measure the claim journal: %v", err)
	}
	if used > h.cfg.MaxDataBytes {
		t.Fatalf("the claim journal holds %d bytes, cap is %d", used, h.cfg.MaxDataBytes)
	}
}

// treeBytes is every byte dir holds, recursively.
func treeBytes(t *testing.T, dir string) int64 {
	t.Helper()
	var total int64
	err := filepath.WalkDir(dir, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		total += info.Size()
		return nil
	})
	if err != nil && !os.IsNotExist(err) {
		t.Fatalf("walk %s: %v", dir, err)
	}
	return total
}

// copyTree copies every file below src into dst, which it creates.
func copyTree(t *testing.T, src, dst string) {
	t.Helper()
	err := filepath.WalkDir(src, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		target := filepath.Join(dst, rel)
		if entry.IsDir() {
			return os.MkdirAll(target, 0o750)
		}
		body, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		return os.WriteFile(target, body, 0o640)
	})
	if err != nil {
		t.Fatalf("copy %s to %s: %v", src, dst, err)
	}
}

// treeState is every entry in dir with its size, so a test can assert that a
// run changed nothing at all.
func treeState(t *testing.T, dir string) map[string]int64 {
	t.Helper()
	state := map[string]int64{}
	err := filepath.WalkDir(dir, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		if entry.IsDir() {
			state[rel+"/"] = 0
			return nil
		}
		state[rel] = info.Size()
		return nil
	})
	if err != nil && !os.IsNotExist(err) {
		t.Fatalf("walk %s: %v", dir, err)
	}
	return state
}

// sameTree fails when either directory changed between the two snapshots.
func (h *harness) sameTree(what string, before, after map[string]int64) {
	h.t.Helper()
	for name, size := range before {
		if after[name] != size {
			h.t.Fatalf("%s: %s changed (%d -> %d bytes)", what, name, size, after[name])
		}
	}
	for name := range after {
		if _, ok := before[name]; !ok {
			h.t.Fatalf("%s: %s appeared", what, name)
		}
	}
}

// treeDigests is every entry in dir with a digest of its bytes, so a test can
// assert that a run changed nothing at all -- not a name, not a size, not one
// byte -- rather than only that the sizes line up.
func treeDigests(t *testing.T, dir string) map[string]string {
	t.Helper()
	state := map[string]string{}
	err := filepath.WalkDir(dir, func(path string, entry os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		if entry.IsDir() {
			state[rel+"/"] = ""
			return nil
		}
		body, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		state[rel] = fsx.Digest(body)
		return nil
	})
	if err != nil && !os.IsNotExist(err) {
		t.Fatalf("walk %s: %v", dir, err)
	}
	return state
}

// sameBytes fails when either directory changed between the two snapshots.
func (h *harness) sameBytes(what string, before, after map[string]string) {
	h.t.Helper()
	for name, digest := range before {
		if after[name] != digest {
			h.t.Fatalf("%s: %s changed", what, name)
		}
	}
	for name := range after {
		if _, ok := before[name]; !ok {
			h.t.Fatalf("%s: %s appeared", what, name)
		}
	}
}

func TestVerifyOnceWritesNothing(t *testing.T) {
	h := newHarness(t)
	h.seedRestoredClaim("uid-1", "pvc-1", "pvc-0", "backup-0")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	beforeLog, beforeAudit := treeState(t, h.cfg.DataDir), treeState(t, h.cfg.AuditDir)

	result := h.verifyOnce()
	if result.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE for a baseline-only restore", result.Outcome)
	}
	h.sameTree("claim journal", beforeLog, treeState(t, h.cfg.DataDir))
	h.sameTree("audit directory", beforeAudit, treeState(t, h.cfg.AuditDir))
}

func TestVerifyOnceCreatesNothingWhenThereIsNoState(t *testing.T) {
	h := newHarness(t)
	h.seedRestoredClaim("uid-1", "pvc-1", "pvc-0", "backup-0")

	// Both mounts are empty: verify must report, and must not create the
	// directories, a first segment, a ledger or a marker while doing so.
	result := h.verifyOnce()
	if result.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE", result.Outcome)
	}
	h.sameTree("claim journal", map[string]int64{}, treeState(t, h.cfg.DataDir))
	h.sameTree("audit directory", map[string]int64{}, treeState(t, h.cfg.AuditDir))
}

func TestVerifyOnceLeavesACrashedLogAlone(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	// A crash mid-append leaves a partial record. verify opens the journal, so it
	// must report the tail without dropping it: only serve repairs.
	entries, err := os.ReadDir(h.witnessDir())
	if err != nil {
		t.Fatalf("read journal dir: %v", err)
	}
	segment := filepath.Join(h.witnessDir(), entries[len(entries)-1].Name())
	file, err := os.OpenFile(segment, os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open segment: %v", err)
	}
	if _, err := file.WriteString(`{"seq":99,"prev":"deadbeef"`); err != nil {
		t.Fatalf("write torn tail: %v", err)
	}
	if err := file.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	beforeLog, beforeAudit := treeState(t, h.cfg.DataDir), treeState(t, h.cfg.AuditDir)
	_ = h.verifyOnce()
	h.sameTree("claim journal", beforeLog, treeState(t, h.cfg.DataDir))
	h.sameTree("audit directory", beforeAudit, treeState(t, h.cfg.AuditDir))

	// Only serve records the repair, and it records it before the bytes go.
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after the read-only check: %v", err)
	}
	if h.countKind(chain.KindTornTailRepair) != 1 {
		t.Fatalf("serve did not record exactly one repair")
	}
}

func TestVerifyOncePassesOnTheNewestProvedBackup(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	h.seedSnapshot("snap-1", "pvc-1")
	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	// The same claim, now restored from the proved backup: verify reports PASS
	// without touching the state on disk.
	h.seedRestoredClaim("uid-1", "pvc-1", "pvc-1", "backup-1")
	beforeLog, beforeAudit := treeState(t, h.cfg.DataDir), treeState(t, h.cfg.AuditDir)
	result := h.verifyOnce()
	if result.Outcome != ledger.OutcomePass {
		t.Fatalf("outcome %q; want PASS (%s)", result.Outcome, result.Reason)
	}
	h.sameTree("claim journal", beforeLog, treeState(t, h.cfg.DataDir))
	h.sameTree("audit directory", beforeAudit, treeState(t, h.cfg.AuditDir))
}

func TestVerifyOnceReportsAnUnusableState(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-9", "backup-unknown")
	finding := h.serveUntilFinding(runFor)
	_ = finding

	result := h.verifyOnce()
	if result.Outcome == ledger.OutcomePass {
		t.Fatalf("verify passed while the audit is blocked")
	}
	if len(result.Details) == 0 {
		t.Fatalf("verify reported no details while blocked")
	}
}

func TestLedgerBehindTheJournalIsReplayed(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	state := h.state()

	// A crash between the witness append and the mirror append leaves the claim's
	// journal one record short. The next start must replay the record and mirror
	// it, not refuse.
	log, err := chain.Open(h.witnessDir(), h.logLimits())
	if err != nil {
		t.Fatalf("open witness journal: %v", err)
	}
	candidate := ledger.Candidate{Snapshot: "snap-replayed", State: ledger.CandidatePending}
	if _, err := log.Append(chain.KindCandidate, state.Epoch, &state.PVC, candidate); err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := log.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after an interrupted write: %v", err)
	}
	found := false
	for _, recorded := range h.state().Candidates {
		if recorded.Snapshot == "snap-replayed" {
			found = true
		}
	}
	if !found {
		t.Fatalf("the ledger did not catch up with the witness journal: %+v", h.state().Candidates)
	}
	if h.blockMarker() != nil {
		t.Fatalf("an interrupted write produced a block marker")
	}
	if claim := h.claimRecords(); len(claim) != len(h.records()) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(claim), len(h.records()))
	}
}

func TestCorruptWitnessJournalIsNotACleanRun(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	// Rewrite a complete record's payload: a hash mismatch, not a torn tail.
	entries, err := os.ReadDir(h.witnessDir())
	if err != nil {
		t.Fatalf("read journal dir: %v", err)
	}
	segment := filepath.Join(h.witnessDir(), entries[0].Name())
	body, err := os.ReadFile(segment)
	if err != nil {
		t.Fatalf("read segment: %v", err)
	}
	tampered := strings.Replace(string(body), `"epoch":1`, `"epoch":2`, 1)
	if err := os.WriteFile(segment, []byte(tampered), 0o600); err != nil {
		t.Fatalf("write segment: %v", err)
	}

	err = h.serve(runFor)
	if err == nil {
		t.Fatalf("a corrupt witness journal produced a clean run")
	}
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("error %v does not report an integrity failure", err)
	}
}

// captureSnapshotBoundary runs the audit until a candidate snapshot is recorded
// and then copies the claim's own journal aside. That copy is what a
// VolumeSnapshot of the volume holds: every record up to the boundary, and
// nothing recorded after the data was captured.
func (h *harness) captureSnapshotBoundary(snapshot string) string {
	h.t.Helper()
	handle := h.serveInBackground(20 * runFor)
	h.waitForWatcher()
	h.seedSnapshot(snapshot, "pvc-1")
	h.waitFor("the snapshot to become a candidate", func() bool {
		state := h.state()
		return state != nil && len(state.Candidates) == 1
	})
	if err := h.wait(handle); err != nil {
		h.t.Fatalf("serve before the snapshot boundary: %v", err)
	}
	boundary := h.t.TempDir()
	copyTree(h.t, h.cfg.DataDir, boundary)
	return boundary
}

// restoreAtBoundary replaces the claim's own mount with the copy a snapshot of
// the audited volume holds, which is what a Longhorn restore of that snapshot
// produces: the journal as of the capture, and nothing recorded since.
func (h *harness) restoreAtBoundary(boundary string) {
	h.t.Helper()
	if err := os.RemoveAll(h.cfg.DataDir); err != nil {
		h.t.Fatalf("remove claim journal: %v", err)
	}
	copyTree(h.t, boundary, h.cfg.DataDir)
}

func TestRestoreFromTheSnapshotBoundaryPassesWithTheNewEpoch(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	// Snapshot the audited volume: the copy carries the journal as of the
	// snapshot, when no backup had completed yet.
	boundary := h.captureSnapshotBoundary("snap-1")
	boundaryRecords := h.claimRecords()

	// The backup of that snapshot completes and the host witnesses it after the
	// volume was captured, so the association cannot be in the copy.
	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve to record the association: %v", err)
	}
	if len(h.associations()) != 1 {
		t.Fatalf("no association was witnessed: %+v", h.associations())
	}
	witnessRecords := h.records()
	if len(witnessRecords) <= len(boundaryRecords) {
		t.Fatalf("the witness journal holds %d records, the snapshot copy %d",
			len(witnessRecords), len(boundaryRecords))
	}

	// Teardown and restore: the new claim's volume holds the journal as of the
	// snapshot, so it is missing exactly the evidence recorded afterwards.
	h.restoreAtBoundary(boundary)
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-1")

	// verify reports the pass without mirroring a single byte into the volume.
	beforeLog, beforeAudit := treeDigests(t, h.cfg.DataDir), treeState(t, h.cfg.AuditDir)
	result := h.verifyOnce()
	if result.Outcome != ledger.OutcomePass {
		t.Fatalf("outcome %q; want PASS (%s)", result.Outcome, result.Reason)
	}
	h.sameBytes("claim journal", beforeLog, treeDigests(t, h.cfg.DataDir))
	h.sameTree("audit directory", beforeAudit, treeState(t, h.cfg.AuditDir))

	// serve mirrors the missing suffix, adopts the new epoch and passes.
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after the restore: %v", err)
	}
	state := h.state()
	if state == nil {
		t.Fatalf("no ledger after the restore")
	}
	if state.Epoch != 2 {
		t.Fatalf("epoch %d; want 2 (%s)", state.Epoch, state.Describe())
	}
	if state.PVC.UID != "uid-2" || state.Volume != "pvc-2" {
		t.Fatalf("the ledger still describes %s", state.PVC.String())
	}
	if state.Verified == nil || state.Verified.Outcome != ledger.OutcomePass {
		t.Fatalf("verification %+v", state.Verified)
	}
	// The verdict names the boundary it was decided against, which is the last
	// record the snapshot captured and not one the host recorded afterwards.
	if state.Verified.Prefix == nil {
		t.Fatalf("the verification recorded no pre-restore checkpoint: %+v", state.Verified)
	}
	if state.Verified.Prefix.Records != len(boundaryRecords) {
		t.Fatalf("the recorded checkpoint is record %d; the snapshot captured %d",
			state.Verified.Prefix.Records, len(boundaryRecords))
	}
	if want := boundaryRecords[len(boundaryRecords)-1].Hash; state.Verified.Prefix.Head != want {
		t.Fatalf("the recorded checkpoint names record %s; want %s", state.Verified.Prefix.Head, want)
	}
	if state.Verified.Claim != "uid-2" {
		t.Fatalf("the verification names claim %q; want the restored uid", state.Verified.Claim)
	}
	if !contains(state.PriorUIDs, "uid-1") {
		t.Fatalf("the replaced claim uid was not kept: %v", state.PriorUIDs)
	}
	if h.blockMarker() != nil {
		t.Fatalf("a passing restore left a block marker")
	}

	// The restored volume now carries the evidence the host witnessed after the
	// snapshot: the mirror is an exact prefix no longer truncated.
	claim, witness := h.claimRecords(), h.records()
	if len(claim) != len(witness) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(claim), len(witness))
	}
	for i := range claim {
		if claim[i].Hash != witness[i].Hash {
			t.Fatalf("the two journals diverge at record %d", i+1)
		}
	}
}

func TestRestoreFromAnotherVolumeIsInconclusive(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedSnapshot("snap-1", "pvc-1")
	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	// The handle names a volume this audit never proved, so nothing about its
	// freshness can be shown even though the claim uid is new.
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-other", "backup-1")
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE (%s)", finding.Outcome, finding.Reason)
	}
}

func TestDivergentClaimJournalIsRefused(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	before := h.records()

	// A self-consistent journal that is not the witness's: same shape, another
	// history. It verifies on its own and is still refused, because a chain that
	// disagrees is never rewritten.
	if err := os.RemoveAll(h.cfg.DataDir); err != nil {
		t.Fatalf("remove claim journal: %v", err)
	}
	ident := chain.Ident{Namespace: namespace, Name: claimName, UID: "uid-foreign"}
	foreign, err := chain.Open(h.cfg.DataDir, h.claimLimits())
	if err != nil {
		t.Fatalf("open claim journal: %v", err)
	}
	if _, err := foreign.Append(chain.KindEpochInit, 1, &ident, ledger.EpochInitPayload{
		Epoch: 1, Reason: "first-boot", PVC: ident, Volume: "pvc-foreign",
		LonghornNamespace: longhornSource, RecurringJob: job,
	}); err != nil {
		t.Fatalf("append foreign record: %v", err)
	}
	if err := foreign.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if !strings.Contains(finding.Reason, "stops matching") {
		t.Fatalf("reason %q does not name the divergence", finding.Reason)
	}
	if len(finding.Advice) == 0 {
		t.Fatalf("the finding offers the operator no way forward")
	}
	if after := h.records(); len(after) != len(before) {
		t.Fatalf("a divergence rewrote the witness journal (%d -> %d records)", len(before), len(after))
	}
}

func TestInterruptedMirrorWriteIsRecordedAndRepaired(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	state := h.state()

	// A crash between the witness append and the mirror append leaves the claim's
	// journal one record short plus a partial copy of it. The witness holds the
	// whole record, so the partial bytes are redundant rather than lost -- but
	// dropping them is still recorded.
	witness, err := chain.Open(h.witnessDir(), h.logLimits())
	if err != nil {
		t.Fatalf("open witness journal: %v", err)
	}
	if _, err := witness.Append(chain.KindCandidate, state.Epoch, &state.PVC,
		ledger.Candidate{Snapshot: "snap-mirrored", State: ledger.CandidatePending}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := witness.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	entries, err := os.ReadDir(h.cfg.DataDir)
	if err != nil {
		t.Fatalf("read claim journal dir: %v", err)
	}
	segment := filepath.Join(h.cfg.DataDir, entries[len(entries)-1].Name())
	file, err := os.OpenFile(segment, os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open claim segment: %v", err)
	}
	if _, err := file.WriteString(`{"seq":99,"prev":"deadbeef"`); err != nil {
		t.Fatalf("write torn tail: %v", err)
	}
	if err := file.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after an interrupted mirror write: %v", err)
	}

	repairs := 0
	for _, record := range h.records() {
		if record.Kind != chain.KindTornTailRepair {
			continue
		}
		var payload struct {
			Journal string `json:"journal"`
		}
		if err := json.Unmarshal(record.Payload, &payload); err != nil {
			t.Fatalf("decode repair payload: %v", err)
		}
		if payload.Journal == "claim" {
			repairs++
		}
	}
	if repairs != 1 {
		t.Fatalf("the interrupted mirror write produced %d repair records; want 1", repairs)
	}
	claim, witnessRecords := h.claimRecords(), h.records()
	if len(claim) != len(witnessRecords) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(claim), len(witnessRecords))
	}
	for i := range claim {
		if claim[i].Hash != witnessRecords[i].Hash {
			t.Fatalf("the two journals diverge at record %d", i+1)
		}
	}
}

func TestLegacyHostStateRequiresFreshStart(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")

	// The host path as the previous build left it: a materialized ledger and a
	// block marker, and no witness journal at all. It is evidence, and this build
	// neither migrates it nor treats it as verified.
	if err := os.MkdirAll(h.cfg.AuditDir, 0o750); err != nil {
		t.Fatalf("mkdir audit dir: %v", err)
	}
	legacyLedger := []byte(`{"version":1,"epoch":1,"pvc":{"namespace":"staging","name":"data","uid":"uid-legacy"},` +
		`"longhornNamespace":"longhorn-system","recurringJob":"longhorn-backup-frequent",` +
		`"auditSeq":7,"auditHead":"deadbeef"}`)
	if err := os.WriteFile(h.ledgerPath(), legacyLedger, 0o600); err != nil {
		t.Fatalf("write legacy ledger: %v", err)
	}
	legacyBlock := []byte(`{"version":1,"auditId":"legacy000001","outcome":"FAIL","reason":"stale restore",` +
		`"epoch":1,"pvc":{"namespace":"staging","name":"data","uid":"uid-legacy"},` +
		`"ledgerDigest":"deadbeef","archive":"archive-legacy000001","seq":7}`)
	markerPath := filepath.Join(h.cfg.AuditDir, ledger.BlockFileName)
	if err := os.WriteFile(markerPath, legacyBlock, 0o600); err != nil {
		t.Fatalf("write legacy marker: %v", err)
	}

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if finding.Rename(finding.ArchiveDir) != "" {
		t.Fatalf("a legacy state printed a rename into an archive that would not authorize anything")
	}
	if len(finding.Advice) == 0 {
		t.Fatalf("the finding does not say how to start over")
	}

	// Nothing was migrated, rewritten or invented: the two artifacts are exactly
	// what the previous build left, and no witness journal was inferred from them.
	if body, err := os.ReadFile(h.ledgerPath()); err != nil {
		t.Fatalf("read ledger: %v", err)
	} else if string(body) != string(legacyLedger) {
		t.Fatalf("the legacy ledger was rewritten")
	}
	if body, err := os.ReadFile(markerPath); err != nil {
		t.Fatalf("read marker: %v", err)
	} else if string(body) != string(legacyBlock) {
		t.Fatalf("the legacy block marker was rewritten")
	}
	if len(h.records()) != 0 {
		t.Fatalf("a witness journal was inferred from a legacy ledger")
	}
}

// restoredFromAnOlderBackup leaves the harness holding a claim restored at the
// snapshot boundary from its own older backup, with two proved associations so
// the restore is a proven rollback. It returns the boundary's records.
func (h *harness) restoredFromAnOlderBackup() []chain.Record {
	h.t.Helper()
	h.seedClaim("uid-1", "pvc-1")
	boundary := h.captureSnapshotBoundary("snap-1")
	boundaryRecords := h.claimRecords()

	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		h.t.Fatalf("serve to record the first association: %v", err)
	}
	h.seedSnapshot("snap-2", "pvc-1")
	h.seedBackup("backup-2", "pvc-1", "snap-2", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		h.t.Fatalf("serve to record the second association: %v", err)
	}
	if len(h.associations()) != 2 {
		h.t.Fatalf("expected two associations, have %+v", h.associations())
	}

	h.restoreAtBoundary(boundary)
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-1")
	return boundaryRecords
}

func TestStaleRestoreLeavesTheRestoredJournalByteForByte(t *testing.T) {
	h := newHarness(t)
	h.restoredFromAnOlderBackup()
	restored := treeDigests(t, h.cfg.DataDir)

	// verify reaches the verdict without writing anywhere, and so does serve: the
	// failure is a finding on the host path, and the volume keeps exactly the prefix
	// the snapshot captured -- which is the evidence the verdict was reached on.
	result := h.verifyOnce()
	if result.Outcome != ledger.OutcomeFail {
		t.Fatalf("verify reported %q; want FAIL (%s)", result.Outcome, result.Reason)
	}
	h.sameBytes("restored claim journal", restored, treeDigests(t, h.cfg.DataDir))

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if !strings.Contains(finding.Reason, "older than the newest proved backup") {
		t.Fatalf("reason %q does not name the rollback", finding.Reason)
	}
	if finding.Rename(finding.ArchiveDir) == "" {
		t.Fatalf("the finding printed no rename for the ledger it blocks")
	}

	h.sameBytes("restored claim journal", restored, treeDigests(t, h.cfg.DataDir))
	if h.blockMarker() == nil {
		t.Fatalf("no block marker was written on the host path")
	}
	if h.countKind(chain.KindVerification) != 1 || h.countKind(chain.KindBlock) != 1 {
		t.Fatalf("kinds %v; want one verification and one block", h.kinds())
	}
	if state := h.state(); state.Epoch != 1 || state.PVC.UID != "uid-1" {
		t.Fatalf("a failed restore adopted a new epoch: %s", state.Describe())
	}
}

func TestUnknownRestoreSourceLeavesTheRestoredJournalByteForByte(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	boundary := h.captureSnapshotBoundary("snap-1")
	h.restoreAtBoundary(boundary)
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-never-proved")
	restored := treeDigests(t, h.cfg.DataDir)

	result := h.verifyOnce()
	if result.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("verify reported %q; want INCONCLUSIVE (%s)", result.Outcome, result.Reason)
	}

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE (%s)", finding.Outcome, finding.Reason)
	}
	h.sameBytes("restored claim journal", restored, treeDigests(t, h.cfg.DataDir))
	if h.blockMarker() == nil {
		t.Fatalf("no block marker was written on the host path")
	}
	if h.countKind(chain.KindVerification) != 1 {
		t.Fatalf("kinds %v; want exactly one verification", h.kinds())
	}
}

func TestFailedRestoreKeepsTheTornTailItArrivedWith(t *testing.T) {
	h := newHarness(t)
	h.restoredFromAnOlderBackup()

	// A snapshot can capture a mirror mid-write, so the restored volume can arrive
	// holding a partial record. Dropping it is a write, and this run decides nothing
	// that would authorize one: the bytes have to survive untouched.
	entries, err := os.ReadDir(h.cfg.DataDir)
	if err != nil {
		t.Fatalf("read claim journal dir: %v", err)
	}
	if len(entries) == 0 {
		t.Fatalf("the restored volume carries no journal")
	}
	segment := filepath.Join(h.cfg.DataDir, entries[len(entries)-1].Name())
	file, err := os.OpenFile(segment, os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open claim segment: %v", err)
	}
	if _, err := file.WriteString(`{"seq":99,"prev":"deadbeef"`); err != nil {
		t.Fatalf("write torn tail: %v", err)
	}
	if err := file.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	restored := treeDigests(t, h.cfg.DataDir)

	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	h.sameBytes("restored claim journal", restored, treeDigests(t, h.cfg.DataDir))
	for _, record := range h.records() {
		if record.Kind == chain.KindTornTailRepair {
			t.Fatalf("a failed restore dropped the tail the volume arrived with: %+v", record.Payload)
		}
	}
}

func TestCorruptRestoredJournalIsRefusedWithoutTouchingTheHostPath(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-1")

	// A restored volume whose own journal does not verify: a record was edited, so
	// nothing on that mount describes the history the host proved.
	entries, err := os.ReadDir(h.cfg.DataDir)
	if err != nil {
		t.Fatalf("read claim journal dir: %v", err)
	}
	segment := filepath.Join(h.cfg.DataDir, entries[0].Name())
	body, err := os.ReadFile(segment)
	if err != nil {
		t.Fatalf("read claim segment: %v", err)
	}
	tampered := strings.Replace(string(body), `"epoch":1`, `"epoch":2`, 1)
	if err := os.WriteFile(segment, []byte(tampered), 0o600); err != nil {
		t.Fatalf("write claim segment: %v", err)
	}
	corrupt := treeDigests(t, h.cfg.DataDir)
	hostBefore := treeDigests(t, h.cfg.AuditDir)

	err = h.serve(runFor)
	if err == nil {
		t.Fatalf("a corrupt restored journal produced a clean run")
	}
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("error %v does not report an integrity failure", err)
	}
	h.sameBytes("restored claim journal", corrupt, treeDigests(t, h.cfg.DataDir))
	h.sameBytes("audit directory", hostBefore, treeDigests(t, h.cfg.AuditDir))
}

// appendVerification writes the verdict a run leaves behind when it stops between
// recording it and adopting the epoch that consumes it. It is written straight into
// the witness journal, the way the audit writes it, because that intermediate state
// is exactly what a crash produces.
func (h *harness) appendVerification(epoch int, uid string, prefix ledger.Prefix) ledger.Verification {
	h.t.Helper()
	state := h.state()
	verification := ledger.Verification{
		AuditID: "crash0000001",
		Outcome: ledger.OutcomePass,
		Reason:  "restore source pvc-1/backup-1 is the newest backup the audit proved was created",
		Volume:  "pvc-1",
		Backup:  "backup-1",
		Epoch:   epoch,
		Claim:   uid,
		Prefix:  &prefix,
	}
	log, err := chain.Open(h.witnessDir(), h.logLimits())
	if err != nil {
		h.t.Fatalf("open witness journal: %v", err)
	}
	defer func() { _ = log.Close() }()
	record, err := log.Append(chain.KindVerification, epoch, &state.PVC, verification)
	if err != nil {
		h.t.Fatalf("append verification: %v", err)
	}
	verification.Seq = record.Seq
	return verification
}

// appendEpochInit writes the epoch-init record a run leaves behind when it stops
// after the verdict and before the mirror catches up.
func (h *harness) appendEpochInit(prior *ledger.Ledger, verification ledger.Verification, uid, volume string) {
	h.t.Helper()
	ident := chain.Ident{Namespace: namespace, Name: claimName, UID: uid}
	payload := ledger.EpochInitPayload{
		Epoch:             prior.Epoch + 1,
		Reason:            "restore-verified",
		PVC:               ident,
		PriorUIDs:         append(append([]string(nil), prior.PriorUIDs...), prior.PVC.UID),
		Volume:            volume,
		LonghornNamespace: longhornSource,
		RecurringJob:      job,
		Verified:          &verification,
		Baseline: &ledger.Association{
			Snapshot: claimName + "-snap",
			Backup:   verification.Backup,
			Volume:   verification.Volume,
			State:    kube.BackupStateCompleted,
			Epoch:    prior.Epoch + 1,
		},
	}
	for _, association := range prior.Associations {
		inherited := association
		inherited.Inherited = true
		payload.Associations = append(payload.Associations, inherited)
	}
	payload.Archived = prior.Archived

	log, err := chain.Open(h.witnessDir(), h.logLimits())
	if err != nil {
		h.t.Fatalf("open witness journal: %v", err)
	}
	defer func() { _ = log.Close() }()
	if _, err := log.Append(chain.KindEpochInit, payload.Epoch, &ident, payload); err != nil {
		h.t.Fatalf("append epoch-init: %v", err)
	}
}

// passAcrossTheBoundary leaves the harness holding a claim restored at the snapshot
// boundary from the newest proved backup, which verification passes, and returns the
// boundary's records and the pre-restore ledger.
func (h *harness) passAcrossTheBoundary() ([]chain.Record, *ledger.Ledger) {
	h.t.Helper()
	h.seedClaim("uid-1", "pvc-1")
	boundary := h.captureSnapshotBoundary("snap-1")
	boundaryRecords := h.claimRecords()
	h.seedBackup("backup-1", "pvc-1", "snap-1", kube.BackupStateCompleted)
	if err := h.serve(runFor); err != nil {
		h.t.Fatalf("serve to record the association: %v", err)
	}
	prior := h.state()
	if len(prior.Associations) != 1 {
		h.t.Fatalf("expected one association, have %+v", prior.Associations)
	}
	h.restoreAtBoundary(boundary)
	h.seedRestoredClaim("uid-2", "pvc-2", "pvc-1", "backup-1")
	return boundaryRecords, prior
}

// prefixOfBoundary is the pre-restore checkpoint the boundary's records describe.
func prefixOfBoundary(records []chain.Record) ledger.Prefix {
	return ledger.Prefix{Records: len(records), Head: records[len(records)-1].Hash}
}

func TestRestoreResumesTheVerdictRecordedBeforeACrash(t *testing.T) {
	h := newHarness(t)
	boundaryRecords, prior := h.passAcrossTheBoundary()

	// The crash state: the verdict is in the witness journal and the epoch that would
	// consume it is not, so the volume still carries exactly the prefix it arrived with.
	verification := h.appendVerification(prior.Epoch, "uid-2", prefixOfBoundary(boundaryRecords))

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after the crash: %v", err)
	}

	state := h.state()
	if state.Epoch != 2 {
		t.Fatalf("epoch %d; want 2 (%s)", state.Epoch, state.Describe())
	}
	if state.Verified == nil || state.Verified.AuditID != verification.AuditID {
		t.Fatalf("the retry re-decided the restore: %+v", state.Verified)
	}
	if h.countKind(chain.KindVerification) != 1 {
		t.Fatalf("verification records %d; want the single one the stopped run left",
			h.countKind(chain.KindVerification))
	}
	if state.Verified.Prefix == nil || state.Verified.Prefix.Records != len(boundaryRecords) {
		t.Fatalf("the retry moved the pre-restore checkpoint: %+v", state.Verified.Prefix)
	}
	if h.blockMarker() != nil {
		t.Fatalf("resuming a passing restore left a block marker")
	}
	// The volume catches up with the history the host never stopped recording.
	claim, witness := h.claimRecords(), h.records()
	if len(claim) != len(witness) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(claim), len(witness))
	}
	for i := range claim {
		if claim[i].Hash != witness[i].Hash {
			t.Fatalf("the two journals diverge at record %d", i+1)
		}
	}
}

func TestRestoreResumesAfterACrashFollowingTheEpochTransition(t *testing.T) {
	h := newHarness(t)
	boundaryRecords, prior := h.passAcrossTheBoundary()
	restored := treeDigests(t, h.cfg.DataDir)

	verification := h.appendVerification(prior.Epoch, "uid-2", prefixOfBoundary(boundaryRecords))
	h.appendEpochInit(prior, verification, "uid-2", "pvc-2")

	// Nothing has reached the volume yet: the epoch is durable on the host path and the
	// mirror still holds the prefix the snapshot captured.
	h.sameBytes("restored claim journal", restored, treeDigests(t, h.cfg.DataDir))

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after the crash: %v", err)
	}

	state := h.state()
	if state.Epoch != 2 || state.PVC.UID != "uid-2" {
		t.Fatalf("the recorded epoch was not adopted: %s", state.Describe())
	}
	if h.countKind(chain.KindEpochInit) != 2 {
		t.Fatalf("epoch-init records %d; want the two the journal already held",
			h.countKind(chain.KindEpochInit))
	}
	if h.countKind(chain.KindVerification) != 1 {
		t.Fatalf("verification records %d; want 1", h.countKind(chain.KindVerification))
	}
	claim, witness := h.claimRecords(), h.records()
	if len(claim) != len(witness) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(claim), len(witness))
	}
	for i := range claim {
		if claim[i].Hash != witness[i].Hash {
			t.Fatalf("the two journals diverge at record %d", i+1)
		}
	}
}

func TestRestoreResumesACatchUpItWasInterruptedPartWayThrough(t *testing.T) {
	h := newHarness(t)
	boundaryRecords, prior := h.passAcrossTheBoundary()

	verification := h.appendVerification(prior.Epoch, "uid-2", prefixOfBoundary(boundaryRecords))
	h.appendEpochInit(prior, verification, "uid-2", "pvc-2")

	// A crash part way through the catch-up: the volume holds the prefix plus the
	// first record of the suffix. That is still an exact prefix, so the next start
	// resumes the copy instead of refusing or repeating the epoch transition.
	claim, err := chain.Open(h.cfg.DataDir, h.claimLimits())
	if err != nil {
		t.Fatalf("open claim journal: %v", err)
	}
	witnessLog, err := chain.Open(h.witnessDir(), h.logLimits())
	if err != nil {
		t.Fatalf("open witness journal: %v", err)
	}
	for _, record := range witnessLog.After(uint64(claim.Len())) {
		if err := claim.AppendRecord(record); err != nil {
			t.Fatalf("mirror one record: %v", err)
		}
		break
	}
	if err := witnessLog.Close(); err != nil {
		t.Fatalf("close witness journal: %v", err)
	}
	if err := claim.Close(); err != nil {
		t.Fatalf("close claim journal: %v", err)
	}
	partway := h.claimRecords()
	if len(partway) != len(boundaryRecords)+1 {
		t.Fatalf("the interrupted catch-up left %d records; want %d",
			len(partway), len(boundaryRecords)+1)
	}

	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve after the interrupted catch-up: %v", err)
	}
	if h.countKind(chain.KindEpochInit) != 2 {
		t.Fatalf("epoch-init records %d; want 2", h.countKind(chain.KindEpochInit))
	}
	mirror, witness := h.claimRecords(), h.records()
	if len(mirror) != len(witness) {
		t.Fatalf("the mirror holds %d records, the witness %d", len(mirror), len(witness))
	}
	for i := range mirror {
		if mirror[i].Hash != witness[i].Hash {
			t.Fatalf("the two journals diverge at record %d", i+1)
		}
	}
}

func contains(values []string, want string) bool {
	for _, value := range values {
		if value == want {
			return true
		}
	}
	return false
}

var errNoFinding = errors.New("no finding")
