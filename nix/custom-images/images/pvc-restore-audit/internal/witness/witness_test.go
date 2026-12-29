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

// logLimits is the byte budget the audit log is opened with.
func (h *harness) logLimits() chain.Limits {
	return chain.Limits{TotalBytes: h.cfg.MaxDataBytes}
}

func (h *harness) records() []chain.Record {
	h.t.Helper()
	log, err := chain.Open(h.cfg.DataDir, h.logLimits())
	if err != nil {
		h.t.Fatalf("open chain: %v", err)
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
	if !strings.Contains(finding.Reason, "does not match the audit log") {
		t.Fatalf("reason %q does not name the mismatch", finding.Reason)
	}
}

func TestLedgerWithoutAuditLogIsRefused(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("first serve: %v", err)
	}
	// The claim's mount is gone, so the ledger's history went with it while the
	// host-path ledger survived.
	if err := os.RemoveAll(h.cfg.DataDir); err != nil {
		t.Fatalf("remove log dir: %v", err)
	}
	finding := h.serveUntilFinding(runFor)
	if finding.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL (%s)", finding.Outcome, finding.Reason)
	}
	if finding.ArchiveDir == "" {
		t.Fatalf("a finding with a ledger did not offer an archive directory")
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
		t.Fatalf("the ledger was not materialized from the audit log")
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
	entries, err := os.ReadDir(h.cfg.DataDir)
	if err != nil {
		t.Fatalf("read log dir: %v", err)
	}
	if len(entries) == 0 {
		t.Fatalf("no audit segment was written")
	}
	segment := filepath.Join(h.cfg.DataDir, entries[len(entries)-1].Name())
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
			DroppedBytes int64 `json:"droppedBytes"`
		}
		if err := json.Unmarshal(record.Payload, &payload); err != nil {
			t.Fatalf("decode repair payload: %v", err)
		}
		if payload.DroppedBytes <= 0 {
			t.Fatalf("repair record names %d dropped bytes", payload.DroppedBytes)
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
		t.Fatalf("ledger is at audit position %d, the log ends at %d", state.AuditSeq, head[len(head)-1].Seq)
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
		t.Fatalf("the marker was not rewritten from the audit log")
	}
}

func TestAuditLogStaysWithinItsCapAndStillRotates(t *testing.T) {
	h := newHarness(t)
	h.cfg.MaxDataBytes = 4 << 10
	h.seedClaim("uid-1", "pvc-1")

	h.serveInBackground(20 * runFor)
	h.waitForWatcher()
	for i := 0; i < 6; i++ {
		name := "snap-" + string(rune('a'+i))
		h.seedSnapshot(name, "pvc-1")
	}
	h.waitFor("several candidate records", func() bool {
		state := h.state()
		return state != nil && len(state.Candidates) >= 4
	})

	entries, err := os.ReadDir(h.cfg.DataDir)
	if err != nil {
		t.Fatalf("read log dir: %v", err)
	}
	if len(entries) < 2 {
		t.Fatalf("audit log did not rotate (%d segments)", len(entries))
	}
	var total int64
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			t.Fatalf("stat: %v", err)
		}
		total += info.Size()
		if info.Size() > h.cfg.MaxDataBytes {
			t.Fatalf("segment %s is %d bytes, cap is %d", entry.Name(), info.Size(), h.cfg.MaxDataBytes)
		}
	}
	if total > h.cfg.MaxDataBytes {
		t.Fatalf("the log holds %d bytes, cap is %d", total, h.cfg.MaxDataBytes)
	}
	// The chain must still verify end to end.
	if len(h.records()) < 5 {
		t.Fatalf("rotated chain holds %d records", len(h.records()))
	}
}

func TestLedgerCapStopsTheAuditWithoutDeletingEvidence(t *testing.T) {
	h := newHarness(t)
	// A first-boot ledger does not fit, so the very first materialization is
	// refused rather than shrinking the ledger to fit.
	h.cfg.MaxAuditBytes = 200
	h.seedClaim("uid-1", "pvc-1")

	err := h.serve(runFor)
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

	// Nothing was thrown away to make room: the log still verifies end to end
	// and the ledger, if it exists, is one the log accounts for.
	if len(h.records()) == 0 {
		t.Fatalf("no evidence was written at all")
	}
	if state := h.state(); state != nil {
		if state.AuditSeq > h.records()[len(h.records())-1].Seq {
			t.Fatalf("the ledger is ahead of the log")
		}
	}
}

func TestLogCapStopsTheAuditWithoutDeletingEvidence(t *testing.T) {
	h := newHarness(t)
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
		t.Fatalf("measure the log: %v", err)
	}
	if used > h.cfg.MaxDataBytes {
		t.Fatalf("the log holds %d bytes, cap is %d", used, h.cfg.MaxDataBytes)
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
	h.sameTree("log directory", beforeLog, treeState(t, h.cfg.DataDir))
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
	h.sameTree("log directory", map[string]int64{}, treeState(t, h.cfg.DataDir))
	h.sameTree("audit directory", map[string]int64{}, treeState(t, h.cfg.AuditDir))
}

func TestVerifyOnceLeavesACrashedLogAlone(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	// A crash mid-append leaves a partial record. verify opens the log, so it
	// must report the tail without dropping it: only serve repairs.
	entries, err := os.ReadDir(h.cfg.DataDir)
	if err != nil {
		t.Fatalf("read log dir: %v", err)
	}
	segment := filepath.Join(h.cfg.DataDir, entries[len(entries)-1].Name())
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
	h.sameTree("log directory", beforeLog, treeState(t, h.cfg.DataDir))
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
	h.sameTree("log directory", beforeLog, treeState(t, h.cfg.DataDir))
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

func TestLedgerBehindTheAuditLogIsReplayed(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}
	state := h.state()

	// A crash between the journal write and the ledger write leaves the ledger
	// one record behind. The next start must replay it, not refuse.
	log, err := chain.Open(h.cfg.DataDir, h.logLimits())
	if err != nil {
		t.Fatalf("open chain: %v", err)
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
		t.Fatalf("the ledger did not catch up with the audit log: %+v", h.state().Candidates)
	}
	if h.blockMarker() != nil {
		t.Fatalf("an interrupted write produced a block marker")
	}
}

func TestCorruptAuditLogIsNotACleanRun(t *testing.T) {
	h := newHarness(t)
	h.seedClaim("uid-1", "pvc-1")
	if err := h.serve(runFor); err != nil {
		t.Fatalf("serve: %v", err)
	}

	// Rewrite a complete record's payload: a hash mismatch, not a torn tail.
	entries, err := os.ReadDir(h.cfg.DataDir)
	if err != nil {
		t.Fatalf("read log dir: %v", err)
	}
	segment := filepath.Join(h.cfg.DataDir, entries[0].Name())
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
		t.Fatalf("a corrupt audit log produced a clean run")
	}
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("error %v does not report an integrity failure", err)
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
