// Package witness is the audit itself: it decides what the evidence on disk
// allows at startup, verifies the restore before it writes anything, and then
// watches Longhorn for the next backup it can prove was created.
//
// The invariants this package enforces, in order:
//
//  1. The claim is read before any checkpoint is written. A restore is never
//     assumed, and a failed read always stops the run.
//  2. The chain is written before the ledger. A crash therefore leaves a
//     ledger that is at most one record behind, which replay repairs.
//  3. Nothing is accepted as ordering proof unless it was observed through a
//     watch that started at a recorded resourceVersion. Snapshots that were
//     already listed, or that a gap hid, can never become candidates.
//  4. A finding is durable: it is recorded in the chain and materialized in
//     the block marker before the process exits, and only the exact archive
//     rename it printed lets the audit continue.
package witness

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/chain"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/config"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/fsx"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/ledger"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/restore"
)

// Defaults for the watch loop.
const (
	// DefaultTick is how often pending candidates are re-checked against the
	// backup list. Backups complete between snapshot events, so a poll keeps
	// the association prompt without a second watch.
	DefaultTick = 30 * time.Second
	// DefaultWatchTimeout bounds one watch request so a silent stream is
	// reopened from the last resourceVersion instead of hanging forever.
	DefaultWatchTimeout = 5 * time.Minute
	// auditIDLength is how much of the digest an audit id shows.
	auditIDLength = 12
)

// API is the reader and watcher the audit needs.
type API interface {
	restore.Reader
	Watch(ctx context.Context, path, resourceVersion string, timeout time.Duration) (io.ReadCloser, error)
}

// Options configures a Runner.
type Options struct {
	Config       config.Config
	API          API
	Logger       *slog.Logger
	Tick         time.Duration
	WatchTimeout time.Duration
	Now          func() time.Time
}

// Finding is a non-passing audit outcome. It carries everything the operator
// needs to act: the audit id, the outcome, the reason, and, when a ledger
// exists, the exact rename that authorizes recovery.
type Finding struct {
	AuditID string
	Outcome string
	Reason  string
	Details []string
	// Archive is the absolute path of the ledger file an operator must rename
	// into the archive directory; empty when no ledger exists to archive.
	Archive    string
	ArchiveDir string
}

// CapacityStop is the audit refusing a write that one of its byte caps
// forbids. Nothing is written: the evidence on disk stays exactly as the last
// successful write left it, and the operator decides whether to raise the cap
// or archive by hand.
type CapacityStop struct {
	// Cap is the environment variable that sets the crossed cap.
	Cap string
	// Dir is the directory that cap bounds.
	Dir string
	// Budget, Used and Need are the cap, the current footprint and the refused
	// write.
	Budget int64
	Used   int64
	Need   int64
	// What names the refused write.
	What string
	// Options are the deliberate ways forward.
	Options []string
}

// Error renders the cap, the footprint and the refused write.
func (e *CapacityStop) Error() string {
	return fmt.Sprintf("%s bounds %s at %d bytes; %d bytes are in use and %s needs %d more. "+
		"The audit does not delete evidence to make room.",
		e.Cap, e.Dir, e.Budget, e.Used, e.What, e.Need)
}

// Error renders the finding as one line.
func (f *Finding) Error() string {
	return fmt.Sprintf("audit %s: %s: %s", f.AuditID, f.Outcome, f.Reason)
}

// IsFinding reports whether err is a finding and returns it.
func IsFinding(err error) (*Finding, bool) {
	var finding *Finding
	if errors.As(err, &finding) {
		return finding, true
	}
	return nil, false
}

// Runner performs one audit.
type Runner struct {
	cfg          config.Config
	api          API
	logger       *slog.Logger
	now          func() time.Time
	tick         time.Duration
	watchTimeout time.Duration

	log   *chain.Log
	store *ledger.Store
	state *ledger.Ledger
}

// New builds a Runner.
func New(opts Options) *Runner {
	runner := &Runner{
		cfg:          opts.Config,
		api:          opts.API,
		logger:       opts.Logger,
		now:          opts.Now,
		tick:         opts.Tick,
		watchTimeout: opts.WatchTimeout,
	}
	if runner.logger == nil {
		runner.logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	if runner.now == nil {
		runner.now = time.Now
	}
	if runner.tick <= 0 {
		runner.tick = DefaultTick
	}
	if runner.watchTimeout <= 0 {
		runner.watchTimeout = DefaultWatchTimeout
	}
	return runner
}

// Serve runs the audit until ctx is cancelled, or returns a *Finding once the
// evidence stops permitting writes.
func (r *Runner) Serve(ctx context.Context) error {
	return r.capacity(r.serve(ctx))
}

// serve is one audit run.
func (r *Runner) serve(ctx context.Context) error {
	if err := r.open(false); err != nil {
		return err
	}
	defer func() { _ = r.log.Close() }()

	if err := r.recordRepair(); err != nil {
		return err
	}

	decision, err := ledger.Decide(r.store, r.log)
	if err != nil {
		return err
	}
	r.logger.Info("startup", "decision", string(decision.Action), "reason", decision.Reason,
		"epoch", r.epochOf(decision), "audit_records", r.log.Len())

	switch decision.Action {
	case ledger.ActionInit:
		return r.startEpoch(ctx)
	case ledger.ActionResume:
		return r.resumeEpoch(ctx, decision)
	case ledger.ActionRecover:
		return r.recoverEpoch(ctx, decision)
	case ledger.ActionRefuse:
		return r.refuse(ctx, decision.Outcome, decision.Reason, decision.AuditID, nil)
	default:
		return fmt.Errorf("witness: unhandled startup decision %q", decision.Action)
	}
}

// VerifyOnce reports the restore verification without writing anything: no
// chain record, no ledger write, no block marker, no directory and no first
// segment, whether the state is healthy, partial or absent. It is the read-only
// diagnostic, so running it can never change what the audit will do.
func (r *Runner) VerifyOnce(ctx context.Context) (restore.Result, error) {
	result, err := r.verifyOnce(ctx)
	return result, r.capacity(err)
}

// verifyOnce is the read-only diagnostic.
func (r *Runner) verifyOnce(ctx context.Context) (restore.Result, error) {
	if err := r.open(true); err != nil {
		return restore.Result{}, err
	}
	defer func() { _ = r.log.Close() }()

	decision, err := ledger.Decide(r.store, r.log)
	if err != nil {
		return restore.Result{}, err
	}
	switch decision.Action {
	case ledger.ActionRefuse:
		result := restore.Result{Outcome: decision.Outcome, Reason: decision.Reason}
		if decision.AuditID != "" {
			result.Details = append(result.Details, "blocked audit id: "+decision.AuditID)
		}
		if r.store.Ledger != nil {
			result.Details = append(result.Details, "ledger: "+r.store.Ledger.Describe())
		}
		return result, nil
	case ledger.ActionRecover:
		result := restore.Result{Outcome: decision.Outcome, Reason: decision.Reason}
		result.Details = append(result.Details,
			"an archive rename is pending: run serve to consume it and start the next epoch")
		return result, nil
	}
	if decision.ResolvedBlock {
		r.logger.Info("startup", "note", "a stale block marker is present and will be cleared by serve",
			"audit_id", r.store.Block.AuditID)
	}

	result, err := restore.Verify(ctx, r.api, r.store.Ledger, r.cfg.PodNamespace, r.cfg.PVCName)
	if err != nil {
		return restore.Result{}, err
	}
	if result.Outcome != ledger.OutcomePass {
		result.Details = append(result.Details, fmt.Sprintf(
			"serve will record this finding and require: mv %s %s",
			r.ledgerPath(), ledger.ArchivePath(r.cfg.AuditDir, "<audit id>")))
	}
	return result, nil
}

// open loads the chain from the claim's own mount and the ledger, marker and
// archives from the host path. Neither directory is created unless the caller
// may write: verify passes readOnly and leaves the filesystem untouched.
func (r *Runner) open(readOnly bool) error {
	openLog, loadStore := chain.Open, ledger.Load
	if readOnly {
		openLog, loadStore = chain.OpenReadOnly, ledger.LoadReadOnly
	}

	log, err := openLog(r.cfg.DataDir, chain.Limits{TotalBytes: r.cfg.MaxDataBytes})
	if err != nil {
		return err
	}
	r.log = log
	r.log.SetClock(r.now)
	if repair := log.Repair(); repair != nil {
		r.logger.Warn("audit log ends in an interrupted append; the partial record is dropped and recorded before the next write",
			"segment", repair.Segment, "dropped_bytes", repair.DroppedBytes,
			"dropped_seq", repair.DroppedSeq)
	}

	store, err := loadStore(r.cfg.AuditDir, r.cfg.MaxAuditBytes)
	if err != nil {
		return err
	}
	r.store = store
	r.state = store.Ledger
	return nil
}

// capacity turns a byte-cap refusal into the report an operator acts on,
// naming the setting and the ways forward.
func (r *Runner) capacity(err error) error {
	var refused *fsx.CapacityError
	if !errors.As(err, &refused) {
		return err
	}
	capName, options := r.capacityAdvice(refused.Dir)
	return &CapacityStop{
		Cap:     capName,
		Dir:     refused.Dir,
		Budget:  refused.Budget,
		Used:    refused.Used,
		Need:    refused.Need,
		What:    refused.What,
		Options: options,
	}
}

// capacityAdvice names the setting that bounds dir and the ways an operator can
// make room deliberately. The audit itself never reclaims space.
func (r *Runner) capacityAdvice(dir string) (string, []string) {
	if dir == r.cfg.AuditDir {
		return config.EnvMaxAuditBytes, []string{
			"raise " + config.EnvMaxAuditBytes + " in the workload's values and restart",
			"copy an " + ledger.ArchivePrefix + "<audit id> directory off the host path and then remove it there yourself; it stops counting against the cap once it is gone, and nothing else in the audit removes an archive",
		}
	}
	return config.EnvMaxDataBytes, []string{
		"raise " + config.EnvMaxDataBytes + " in the workload's values and restart",
		"the log is append-only evidence, so removing part of it by hand breaks the hash chain: the audit offers no way to reclaim its bytes",
	}
}

// recordRepair turns a torn tail into evidence: the bytes the first append is
// about to drop are named in the log before they go, so a repair is never a
// silent truncation. It is a no-op when no tail was interrupted, and it is
// skipped while the log holds no record at all, because a `repair` record would
// then be the only record and there is no epoch to attach it to.
func (r *Runner) recordRepair() error {
	repair := r.log.Repair()
	if repair == nil || r.log.Empty() {
		return nil
	}

	payload := tornTailRepair{
		Segment:      repair.Segment,
		DroppedBytes: repair.DroppedBytes,
		DroppedSeq:   repair.DroppedSeq,
	}
	record, err := r.log.Append(chain.KindTornTailRepair, r.log.Head().Epoch, nil, payload)
	if err != nil {
		return err
	}
	r.logger.Warn("torn tail recorded", "seq", record.Seq, "segment", payload.Segment,
		"dropped_bytes", payload.DroppedBytes, "dropped_seq", payload.DroppedSeq)
	return nil
}

// tornTailRepair is the payload of a torn-tail-repair record.
type tornTailRepair struct {
	Segment      string `json:"segment"`
	DroppedBytes int64  `json:"droppedBytes"`
	DroppedSeq   uint64 `json:"droppedSeq"`
}

func (r *Runner) epochOf(decision ledger.Decision) int {
	if decision.ArchivedLedger != nil {
		return decision.ArchivedLedger.Epoch + 1
	}
	if r.store.Ledger != nil {
		return r.store.Ledger.Epoch
	}
	return 1
}

// startEpoch begins the first epoch of an empty data directory. The claim is
// read first: the epoch records what the claim is and, when it was restored
// from a backup, adopts that backup as an unproved baseline.
func (r *Runner) startEpoch(ctx context.Context) error {
	claim, problem := restore.ResolveClaim(ctx, r.api, r.cfg.PodNamespace, r.cfg.PVCName)
	if problem != nil {
		return r.refuse(ctx, problem.Outcome, problem.Reason, "", problem.Details)
	}

	payload := ledger.EpochInitPayload{
		Epoch:             1,
		Reason:            "first-boot",
		PVC:               identOf(claim),
		Volume:            claim.VolumeName,
		LonghornNamespace: r.cfg.LonghornNamespace,
		RecurringJob:      r.cfg.RecurringJob,
	}
	if claim.Source != nil {
		payload.Baseline = &ledger.Association{
			Snapshot: claim.Source.SnapshotName,
			Backup:   claim.Source.BackupName,
			Volume:   claim.Source.BackupVolume,
			State:    kube.BackupStateCompleted,
			Epoch:    1,
		}
	} else {
		payload.NoRestore = true
		r.logger.Info("baseline", "note", claim.NoSourceReason)
	}

	record, err := r.log.Append(chain.KindEpochInit, 1, &payload.PVC, payload)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.log, record.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	r.logger.Info("epoch", "epoch", state.Epoch, "reason", payload.Reason,
		"claim", state.PVC.String(), "volume", state.Volume, "baseline", baselineOf(state))
	return r.watch(ctx)
}

// resumeEpoch continues the current epoch. A claim whose UID the ledger already
// knows resumes without re-verification; a different UID must be verified
// against the associations the chain proved.
func (r *Runner) resumeEpoch(ctx context.Context, decision ledger.Decision) error {
	matches, head, err := r.store.MatchesChain(r.log)
	switch {
	case err != nil:
		return err
	case !matches:
		return r.refuse(ctx, ledger.OutcomeFail,
			fmt.Sprintf("%s does not match the audit log at position %d: the ledger content was changed outside this process",
				ledger.FileName, r.store.Ledger.AuditSeq), "", nil)
	case head != nil && (head.Epoch != r.store.Ledger.Epoch || head.AuditSeq != r.store.Ledger.AuditSeq):
		r.logger.Info("resume", "note", "ledger is behind the audit log; replaying the missing records",
			"ledger_seq", r.store.Ledger.AuditSeq, "audit_seq", head.AuditSeq)
		if err := r.persist(head); err != nil {
			return err
		}
	}

	if decision.ResolvedBlock && r.store.Block != nil {
		staleAuditID := r.store.Block.AuditID
		if _, err := r.log.Append(chain.KindBlockCleared, r.state.Epoch, nil,
			map[string]string{"auditId": staleAuditID}); err != nil {
			return err
		}
		if err := r.store.ClearBlock(); err != nil {
			return err
		}
		r.logger.Info("block", "note", "cleared the block marker of an already recovered audit",
			"audit_id", staleAuditID)
	}

	claim, problem := restore.ResolveClaim(ctx, r.api, r.cfg.PodNamespace, r.cfg.PVCName)
	if problem != nil {
		return r.refuse(ctx, problem.Outcome, problem.Reason, "", problem.Details)
	}

	if claim.PVCUID == r.state.PVC.UID {
		r.logger.Info("resume", "epoch", r.state.Epoch, "claim", r.state.PVC.String(),
			"note", "same claim uid as the ledger; no re-verification required", "ledger", r.state.Describe())
		return r.watch(ctx)
	}

	return r.reverify(ctx, claim)
}

// reverify verifies a claim whose UID is new to the ledger, then adopts it as
// the next epoch. Adopting through an epoch-init record is what keeps the
// ledger a pure function of the chain: the new claim identity is evidence, not
// a mutable field.
func (r *Runner) reverify(ctx context.Context, claim *restore.Claim) error {
	result, err := restore.Verify(ctx, r.api, r.state, r.cfg.PodNamespace, r.cfg.PVCName)
	if err != nil {
		return err
	}
	verification := ledger.Verification{
		AuditID: r.newAuditID(result.Outcome, result.Reason),
		Outcome: result.Outcome,
		Reason:  result.Reason,
		Epoch:   r.state.Epoch,
	}
	if result.Source != nil {
		verification.Volume = result.Source.BackupVolume
		verification.Backup = result.Source.BackupName
	}

	record, err := r.log.Append(chain.KindVerification, r.state.Epoch, &r.state.PVC, verification)
	if err != nil {
		return err
	}

	if result.Outcome != ledger.OutcomePass {
		details := append([]string{}, result.Details...)
		if result.Source != nil {
			details = append(details, "restore source "+result.Source.Handle)
		}
		return r.refuse(ctx, result.Outcome, result.Reason, verification.AuditID, details)
	}

	// Catch the materialized ledger up to the verification record before
	// adopting the new epoch, so both records are in the chain in order.
	if _, err := ledger.Replay(r.log, record.Seq); err != nil {
		return err
	}

	payload := ledger.EpochInitPayload{
		Epoch:             r.state.Epoch + 1,
		Reason:            "restore-verified",
		PVC:               identOf(claim),
		PriorUIDs:         append(append([]string(nil), r.state.PriorUIDs...), r.state.PVC.UID),
		Volume:            claim.VolumeName,
		LonghornNamespace: r.cfg.LonghornNamespace,
		RecurringJob:      r.cfg.RecurringJob,
		NoRestore:         claim.Source == nil,
		Verified:          &verification,
	}
	if claim.Source != nil {
		payload.Baseline = &ledger.Association{
			Snapshot: claim.Source.SnapshotName,
			Backup:   claim.Source.BackupName,
			Volume:   claim.Source.BackupVolume,
			State:    kube.BackupStateCompleted,
			Epoch:    payload.Epoch,
		}
	}
	for _, association := range r.state.Associations {
		inherited := association
		inherited.Inherited = true
		payload.Associations = append(payload.Associations, inherited)
	}
	payload.Archived = r.state.Archived

	initRecord, err := r.log.Append(chain.KindEpochInit, payload.Epoch, &payload.PVC, payload)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.log, initRecord.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	r.logger.Info("verification", "outcome", result.Outcome, "audit_id", verification.AuditID,
		"epoch", state.Epoch, "claim", state.PVC.String(), "volume", state.Volume,
		"reason", result.Reason)
	return r.watch(ctx)
}

// recoverEpoch consumes an authorized archive rename: it records the recovery,
// starts the next epoch, inherits the associations the archived epoch proved,
// and only then clears the block marker. The claim is read first, so a failed
// read leaves the archive unconsumed.
func (r *Runner) recoverEpoch(ctx context.Context, decision ledger.Decision) error {
	claim, problem := restore.ResolveClaim(ctx, r.api, r.cfg.PodNamespace, r.cfg.PVCName)
	if problem != nil {
		return r.refuse(ctx, problem.Outcome, problem.Reason, decision.AuditID, problem.Details)
	}

	archived := decision.ArchivedLedger
	epoch := archived.Epoch + 1

	recoveryRecord, err := r.log.Append(chain.KindRecovery, archived.Epoch, nil, map[string]any{
		"auditId":      decision.AuditID,
		"archive":      decision.Archive,
		"ledgerDigest": decision.ArchivedDigest,
		"epoch":        archived.Epoch,
	})
	if err != nil {
		return err
	}

	payload := ledger.EpochInitPayload{
		Epoch:             epoch,
		Reason:            "recovery",
		PVC:               identOf(claim),
		Volume:            claim.VolumeName,
		LonghornNamespace: r.cfg.LonghornNamespace,
		RecurringJob:      r.cfg.RecurringJob,
		Archived: append(append([]ledger.ArchivedEpoch(nil), archived.Archived...), ledger.ArchivedEpoch{
			Archive: decision.Archive,
			AuditID: decision.AuditID,
			Epoch:   archived.Epoch,
			PVC:     archived.PVC,
			Digest:  decision.ArchivedDigest,
			Seq:     recoveryRecord.Seq,
		}),
		NoRestore: claim.Source == nil,
	}
	if claim.Source != nil {
		payload.Baseline = &ledger.Association{
			Snapshot: claim.Source.SnapshotName,
			Backup:   claim.Source.BackupName,
			Volume:   claim.Source.BackupVolume,
			State:    kube.BackupStateCompleted,
			Epoch:    epoch,
		}
	}
	// The archived epoch's associations stay matchable: they were proved before
	// the recovery, so a later restore from one of them is still not stale.
	for _, association := range archived.Associations {
		inherited := association
		inherited.Inherited = true
		inherited.Epoch = archived.Epoch
		payload.Associations = append(payload.Associations, inherited)
	}

	initRecord, err := r.log.Append(chain.KindEpochInit, epoch, &payload.PVC, payload)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.log, initRecord.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	// Journal first: the clearing record precedes the removal, so a crash in
	// between leaves a marker the next start can settle.
	if _, err := r.log.Append(chain.KindBlockCleared, epoch, nil,
		map[string]string{"auditId": decision.AuditID}); err != nil {
		return err
	}
	if err := r.store.ClearBlock(); err != nil {
		return err
	}
	r.logger.Info("recovery", "epoch", epoch, "audit_id", decision.AuditID,
		"archive", decision.Archive, "inherited_associations", len(payload.Associations),
		"claim", state.PVC.String(), "volume", state.Volume)
	return r.watch(ctx)
}

// refuse records a finding and stops. The block marker is written only when a
// ledger exists, because the archive rename it prints is the only documented
// way forward -- a finding with nothing to archive is reported without one.
func (r *Runner) refuse(ctx context.Context, outcome, reason, auditID string, details []string) error {
	if outcome == "" {
		outcome = ledger.OutcomeFail
	}

	// Materialize the ledger the chain already implies. This invents nothing:
	// it makes the evidence an operator has to archive exist on disk, and the
	// run still refuses afterwards.
	if r.store.Ledger == nil && !r.log.Empty() {
		state, err := ledger.Replay(r.log, r.log.Head().Seq)
		if err != nil {
			return err
		}
		if err := r.persist(state); err != nil {
			return err
		}
		r.logger.Warn("ledger", "note", "ledger was missing; materialized it from the audit log before refusing")
	}
	if r.store.Ledger == nil {
		if auditID == "" {
			auditID = r.newAuditID(outcome, reason)
		}
		r.logger.Error("audit blocked", "audit_id", auditID, "outcome", outcome, "reason", reason)
		return &Finding{AuditID: auditID, Outcome: outcome, Reason: reason, Details: details}
	}

	if auditID == "" {
		auditID = r.newAuditID(outcome, reason)
	}
	record, found, err := ledger.BlockRecord(r.log, auditID)
	if err != nil {
		return err
	}
	archive := ledger.ArchiveName(auditID)
	if !found {
		payload := ledger.BlockPayload{
			AuditID: auditID,
			Outcome: outcome,
			Reason:  reason,
			Archive: archive,
			Digest:  r.store.Digest(),
			FromSeq: r.log.Head().Seq,
			Volume:  r.store.Ledger.Volume,
			Backup:  backupOf(r.store.Ledger),
		}
		record, err = r.log.Append(chain.KindBlock, r.store.Ledger.Epoch, &r.store.Ledger.PVC, payload)
		if err != nil {
			return err
		}
	}

	archiveDir, err := r.store.EnsureArchiveDir(auditID)
	if err != nil {
		return err
	}
	marker := ledger.Block{
		Version:      ledger.Version,
		AuditID:      auditID,
		Outcome:      outcome,
		Reason:       reason,
		Epoch:        r.store.Ledger.Epoch,
		PVC:          r.store.Ledger.PVC,
		LedgerDigest: r.store.Digest(),
		Archive:      archive,
		Seq:          record.Seq,
	}
	if err := r.store.SaveBlock(&marker); err != nil {
		return err
	}

	r.logger.Error("audit blocked", "audit_id", auditID, "outcome", outcome, "reason", reason,
		"epoch", marker.Epoch, "claim", marker.PVC.String(), "ledger", r.ledgerPath(),
		"archive_dir", archiveDir)
	return &Finding{
		AuditID:    auditID,
		Outcome:    outcome,
		Reason:     reason,
		Details:    details,
		Archive:    r.ledgerPath(),
		ArchiveDir: archiveDir,
	}
}

// Rename is the exact host command a finding requires.
func (f *Finding) Rename(archiveDir string) string {
	if f.Archive == "" || archiveDir == "" {
		return ""
	}
	return fmt.Sprintf("mv %s %s", f.Archive, archiveDir+"/"+ledger.FileName)
}

// persist materializes state durably. Nothing is dropped: state that no longer
// fits the audit directory's cap stops the run instead.
func (r *Runner) persist(state *ledger.Ledger) error {
	if err := r.store.Save(state); err != nil {
		return err
	}
	r.state = state
	return nil
}

func (r *Runner) ledgerPath() string {
	return r.cfg.AuditDir + "/" + ledger.FileName
}

func identOf(claim *restore.Claim) chain.Ident {
	return chain.Ident{Namespace: claim.Namespace, Name: claim.PVCName, UID: claim.PVCUID}
}

func baselineOf(state *ledger.Ledger) string {
	if state.Baseline == nil {
		return ""
	}
	return state.Baseline.Volume + "/" + state.Baseline.Backup
}

func backupOf(state *ledger.Ledger) string {
	if latest := state.Latest(); latest != nil {
		return latest.Backup
	}
	return ""
}

// deriveAuditID names one finding. It covers the evidence that produced it, so
// replaying the same refusal under the same evidence yields the same id and the
// same rename instruction. A finding that happens before any ledger exists is
// still named.
func (r *Runner) newAuditID(outcome, reason string) string {
	parts := []string{r.cfg.PodNamespace, r.cfg.PVCName, outcome, reason}
	if state := r.state; state != nil {
		parts = append(parts,
			fmt.Sprint(state.Epoch), state.PVC.Namespace, state.PVC.Name, state.PVC.UID,
			state.Volume, state.AuditHead)
	}
	if head := r.log.Head(); head.Hash != "" {
		parts = append(parts, fmt.Sprint(head.Seq), head.Hash)
	}
	sum := sha256.Sum256([]byte(strings.Join(parts, "\x00")))
	return hex.EncodeToString(sum[:])[:auditIDLength]
}
