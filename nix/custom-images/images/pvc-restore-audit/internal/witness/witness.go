// Package witness is the audit itself: it decides what the evidence on disk
// allows at startup, verifies the restore before it adopts a claim, and then
// watches Longhorn for the next backup it can prove was created.
//
// The invariants this package enforces, in order:
//
//  1. The claim is read before any checkpoint is written. A restore is never
//     assumed, and a failed read always stops the run.
//  2. The authoritative witness journal is written before the claim's mirror
//     journal, and both before the ledger. A crash therefore leaves a mirror
//     that is an exact prefix and a ledger at most one record behind.
//  3. The claim's journal may be shorter than the witness journal but never
//     different. A divergence is a refusal, never a repair: rewriting it would
//     discard evidence to make the audit continue.
//  4. The claim's journal is read-only until the claim it belongs to is proved. A
//     restore is decided against the prefix the volume was captured at, so
//     nothing is mirrored into it -- not one record, not a torn tail -- before
//     the verdict is durable. It only receives the suffix once the claim is one
//     the ledger already describes, or a restore that has both passed
//     verification and had its next epoch recorded.
//  5. Nothing is accepted as ordering proof unless it was observed through a
//     watch that started at a recorded resourceVersion. Snapshots that were
//     already listed, or that a gap hid, can never become candidates.
//  6. A finding is durable: it is recorded in the journal and materialized in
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
	"path/filepath"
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
	// Advice is what an operator can do when no archive rename moves the audit
	// forward, which is the case for evidence this build cannot continue from:
	// the only way out is a new environment, and nothing on disk is touched.
	Advice []string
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

	// witness is the authoritative journal on the host path; claim is its
	// mirror on the claim's own mount, which a snapshot cuts back to the prefix
	// that existed when it was taken.
	witness *chain.Log
	claim   *chain.Log
	store   *ledger.Store
	state   *ledger.Ledger
	// mirroring is whether the claim's journal may be written. It starts false and
	// is only turned on once the claim that journal belongs to is proved: a first
	// boot over an empty mount, a routine restart of the claim the ledger already
	// describes, an operator-authorized recovery, or a restore whose verdict is
	// durable and whose next epoch is recorded.
	mirroring bool
	// taken is what the two journals held when this run opened them, before
	// anything was written: the checkpoint the volume's data was captured at, and
	// the evidence recorded since.
	taken checkpoint
}

// checkpoint is the pair of journal positions a run found when it opened its
// mounts. The claim's count is the pre-snapshot checkpoint of the volume it
// reads; the witness count is how much evidence exists now.
type checkpoint struct {
	ClaimRecords   int
	WitnessRecords int
}

// prefix is the pre-restore checkpoint of the claim's journal, as the record a
// verification carries.
func (c checkpoint) prefix(claimHead string) ledger.Prefix {
	return ledger.Prefix{Records: c.ClaimRecords, Head: claimHead}
}

// describe renders the checkpoint for a report. Serve and verify print the same
// line, so an operator sees the same boundary whichever command they ran.
func (c checkpoint) describe() string {
	return fmt.Sprintf("pre-restore checkpoint: the claim's journal held %d of the %d records in the witness journal; %d were recorded after the volume was captured",
		c.ClaimRecords, c.WitnessRecords, c.WitnessRecords-c.ClaimRecords)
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
	defer r.closeJournals()

	// Before anything is written: the claim's journal has to be an intact prefix of the
	// witness journal. A journal that disagrees is refused here, so the classification below
	// never has to explain away a divergence.
	if problem := r.prefixProblem(); problem != "" {
		return r.freshStart(ledger.OutcomeFail, problem)
	}

	decision, err := ledger.Decide(r.store, r.witness)
	if err != nil {
		return err
	}
	r.logger.Info("startup", "decision", string(decision.Action), "reason", decision.Reason,
		"epoch", r.epochOf(decision), "witness_records", r.witness.Len(),
		"claim_records", r.claim.Len())

	// A fresh start writes nothing at all, so it is settled before any repair record. Every
	// other action appends to the witness journal, and the first such append is what drops a
	// tail an interrupted one left behind: it is named before that happens, never silently.
	if decision.Action == ledger.ActionFreshStart {
		return r.freshStart(decision.Outcome, decision.Reason)
	}
	if err := r.recordWitnessRepair(); err != nil {
		return err
	}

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
// journal record, no ledger write, no block marker, no directory and no first
// segment, whether the state is healthy, partial or absent. It is the read-only
// diagnostic, so running it can never change what the audit will do -- not even
// by mirroring the witness suffix into the claim's journal.
func (r *Runner) VerifyOnce(ctx context.Context) (restore.Result, error) {
	result, err := r.verifyOnce(ctx)
	return result, r.capacity(err)
}

// verifyOnce is the read-only diagnostic.
func (r *Runner) verifyOnce(ctx context.Context) (restore.Result, error) {
	if err := r.open(true); err != nil {
		return restore.Result{}, err
	}
	defer r.closeJournals()

	if problem := r.prefixProblem(); problem != "" {
		result := restore.Result{Outcome: ledger.OutcomeFail, Reason: problem}
		result.Details = append(result.Details, r.freshStartAdvice()...)
		return result, nil
	}

	decision, err := ledger.Decide(r.store, r.witness)
	if err != nil {
		return restore.Result{}, err
	}
	switch decision.Action {
	case ledger.ActionFreshStart:
		result := restore.Result{Outcome: decision.Outcome, Reason: decision.Reason}
		result.Details = append(result.Details, r.freshStartAdvice()...)
		return result, nil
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

	current, err := r.currentState()
	if err != nil {
		return restore.Result{}, err
	}
	result, err := restore.Verify(ctx, r.api, current, r.cfg.PodNamespace, r.cfg.PVCName)
	if err != nil {
		return restore.Result{}, err
	}
	if r.taken.ClaimRecords < r.taken.WitnessRecords {
		result.Details = append(result.Details, r.taken.describe())
	}
	if result.Outcome != ledger.OutcomePass {
		result.Details = append(result.Details, fmt.Sprintf(
			"serve will record this finding and leave the claim's journal exactly as it arrived; it then requires: mv %s %s",
			r.ledgerPath(), ledger.ArchivePath(r.cfg.AuditDir, "<audit id>")))
	}
	return result, nil
}

// currentState is the ledger the witness journal says exists now, which is the
// newest evidence rather than the materialized cache: a crash between a journal
// record and the ledger leaves the cache behind, and neither command may report
// against it.
func (r *Runner) currentState() (*ledger.Ledger, error) {
	if r.witness.Empty() {
		return r.store.Ledger, nil
	}
	return ledger.Replay(r.witness, r.witness.Head().Seq)
}

// open loads the authoritative witness journal from the host path and its
// mirror from the claim's own mount. Neither directory is created unless the
// caller may write: verify passes readOnly and leaves the filesystem untouched.
func (r *Runner) open(readOnly bool) error {
	openLog, loadStore := chain.Open, ledger.Load
	if readOnly {
		openLog, loadStore = chain.OpenReadOnly, ledger.LoadReadOnly
	}

	witness, err := openLog(r.witnessPath(), chain.Limits{TotalBytes: r.cfg.MaxAuditBytes})
	if err != nil {
		return err
	}
	witness.SetClock(r.now)
	claim, err := openLog(r.cfg.DataDir, chain.Limits{TotalBytes: r.cfg.MaxDataBytes})
	if err != nil {
		_ = witness.Close()
		return err
	}
	claim.SetClock(r.now)

	store, err := loadStore(r.cfg.AuditDir, r.cfg.MaxAuditBytes)
	if err != nil {
		_ = witness.Close()
		_ = claim.Close()
		return err
	}
	r.witness, r.claim, r.store = witness, claim, store
	r.state = store.Ledger
	r.taken = checkpoint{ClaimRecords: claim.Len(), WitnessRecords: witness.Len()}
	for _, entry := range []struct {
		journal string
		log     *chain.Log
	}{
		{ledger.WitnessDirName, witness},
		{"claim", claim},
	} {
		repair := entry.log.Repair()
		if repair == nil {
			continue
		}
		r.logger.Warn("journal ends in an interrupted append; the partial record is dropped and recorded before the next write",
			"journal", entry.journal, "segment", repair.Segment, "dropped_bytes", repair.DroppedBytes,
			"dropped_seq", repair.DroppedSeq)
	}
	return nil
}

// closeJournals releases both journals.
func (r *Runner) closeJournals() {
	if r.claim != nil {
		_ = r.claim.Close()
	}
	if r.witness != nil {
		_ = r.witness.Close()
	}
}

// witnessPath is the authoritative journal's directory inside the host path.
func (r *Runner) witnessPath() string {
	return filepath.Join(r.cfg.AuditDir, ledger.WitnessDirName)
}

// append writes one record to the authoritative witness journal and, once the
// claim's journal is writable, mirrors the suffix into it. The witness journal is
// always written first: a crash between the two leaves the mirror an exact
// prefix of it, which is what a restore checks. Nothing ever reaches the mirror
// that the witness journal does not hold.
//
// The mirror receives the whole suffix rather than only the record just built,
// because an append that crosses a segment target writes a segment-start record
// first: the mirror has to follow that boundary too, or its own chain would skip
// a record and stop being a prefix.
func (r *Runner) append(kind chain.Kind, epoch int, id *chain.Ident, payload any) (chain.Record, error) {
	record, err := r.witness.Append(kind, epoch, id, payload)
	if err != nil {
		return chain.Record{}, err
	}
	if err := r.mirrorSuffix(); err != nil {
		return chain.Record{}, err
	}
	return record, nil
}

// takeOwnership makes the claim's journal writable and catches it up. It is only
// called once the claim that journal belongs to is proved, because a restore is
// decided against the prefix the volume was captured at and mirroring first
// would overwrite it -- leaving a failed restore unreadable and a passing one
// uncheckable.
func (r *Runner) takeOwnership() error {
	r.mirroring = true
	if err := r.mirrorSuffix(); err != nil {
		return err
	}
	if err := r.recordClaimRepair(); err != nil {
		return err
	}
	// A repair record is evidence like any other, so the run never ends with a ledger that is
	// behind the journal it describes.
	return r.catchUpLedger()
}

// catchUpLedger materializes the state the witness journal implies at its head. It is a no-op
// when the ledger already agrees, when there is no journal to replay yet, and when there is no
// ledger at all: materializing one beside a block marker would break the digest binding the
// marker holds, and refusing is what brings a missing ledger back, not this.
func (r *Runner) catchUpLedger() error {
	if r.witness.Empty() || r.store.Ledger == nil {
		return nil
	}
	head, err := ledger.Replay(r.witness, r.witness.Head().Seq)
	if err != nil {
		return err
	}
	if head.AuditSeq == r.store.Ledger.AuditSeq {
		r.state = head
		return nil
	}
	return r.persist(head)
}

// mirrorSuffix copies every witness record the claim's journal has not seen, and
// does nothing while the claim's journal is held read-only. It is deliberately not
// where repairs are recorded: a repair record is itself an append, so recording it
// from here would recurse.
//
// It is idempotent: the claim's head decides where the copy starts, so a run that
// was interrupted mid-catch-up simply resumes.
func (r *Runner) mirrorSuffix() error {
	if !r.mirroring {
		return nil
	}
	for _, record := range r.witness.After(r.claim.Head().Seq) {
		if err := r.claim.AppendRecord(record); err != nil {
			return err
		}
	}
	return nil
}

// prefixProblem reports why the claim's own journal cannot serve as the
// data-side prefix of the witness journal, or the empty string when it can. The
// witness journal is authoritative and the claim's journal is its mirror, so a
// snapshot may leave the claim shorter but never different.
func (r *Runner) prefixProblem() string {
	switch {
	case r.witness.Empty() && r.claim.Empty():
		return ""
	case r.witness.Empty():
		return fmt.Sprintf("the witness journal %s holds no record but the claim's journal %s holds %d: the history the audit proved is gone",
			r.witnessPath(), r.cfg.DataDir, r.claim.Len())
	case r.claim.Empty():
		return fmt.Sprintf("the claim's journal %s holds no record but the witness journal holds %d: the data carries none of the history the audit proved",
			r.cfg.DataDir, r.witness.Len())
	}
	if seq := r.claim.FirstMismatch(r.witness); seq != 0 {
		return fmt.Sprintf("the claim's journal %s stops matching the witness journal at record %d of %d: the two do not describe one history",
			r.cfg.DataDir, seq, r.witness.Len())
	}
	return ""
}

// freshStart stops without writing anything. The evidence on disk does not
// describe one continuous history and this build cannot turn it into a witness
// journal: repairing it would mean discarding evidence, so the only documented
// way forward is a new environment.
func (r *Runner) freshStart(outcome, reason string) error {
	if outcome == "" {
		outcome = ledger.OutcomeFail
	}
	r.logger.Error("audit stopped", "outcome", outcome, "reason", reason)
	return &Finding{
		AuditID: r.newAuditID(outcome, reason),
		Outcome: outcome,
		Reason:  reason,
		Advice:  r.freshStartAdvice(),
	}
}

// freshStartAdvice is how an operator starts over when the evidence on disk
// cannot be turned into one continuous history.
func (r *Runner) freshStartAdvice() []string {
	return []string{
		fmt.Sprintf("this build keeps the authoritative witness journal under %s and will not infer one from %s, a block marker or an archive",
			r.witnessPath(), ledger.FileName),
		fmt.Sprintf("start fresh: move %s aside by hand, create the claim's volume again and let the audit record a new baseline",
			r.cfg.AuditDir),
		"nothing was deleted or rewritten: the ledger, marker, archives and original backups are exactly as they were",
	}
}

// capacity turns a byte-cap refusal into the report an operator acts on,
// naming the setting and the ways forward.
func (r *Runner) capacity(err error) error {
	var refused *fsx.CapacityError
	if !errors.As(err, &refused) {
		return err
	}
	mount, capName, options := r.capacityAdvice(refused.Dir)
	return &CapacityStop{
		Cap:     capName,
		Dir:     mount,
		Budget:  refused.Budget,
		Used:    refused.Used,
		Need:    refused.Need,
		What:    refused.What,
		Options: options,
	}
}

// capacityAdvice names the mount dir belongs to, the setting that bounds it and
// the ways an operator can make room deliberately. The audit itself never
// reclaims space.
func (r *Runner) capacityAdvice(dir string) (string, string, []string) {
	if dir == r.cfg.AuditDir || dir == r.witnessPath() {
		return r.cfg.AuditDir, config.EnvMaxAuditBytes, []string{
			"raise " + config.EnvMaxAuditBytes + " in the workload's values and restart",
			"copy an " + ledger.ArchivePrefix + "<audit id> directory off the host path and then remove it there yourself; it stops counting against the cap once it is gone, and nothing else in the audit removes an archive",
		}
	}
	return r.cfg.DataDir, config.EnvMaxDataBytes, []string{
		"raise " + config.EnvMaxDataBytes + " in the workload's values and restart",
		"the claim's journal is append-only evidence, so removing part of it by hand breaks the hash chain: the audit offers no way to reclaim its bytes",
	}
}

// recordWitnessRepair turns an interrupted append into evidence: the bytes the
// next append is about to drop are named in the witness journal, and therefore
// mirrored into the claim's journal, so a repair is never a silent truncation.
//
// The two journals are handled separately because they are writable at different
// times. The witness tail is named before any action appends anything, since the
// very next append drops it. The claim's tail is only named once the claim's
// journal is this run's to write: dropping it is a write, and a restore has to
// keep the bytes it arrived with.
func (r *Runner) recordWitnessRepair() error {
	return r.recordRepair(ledger.WitnessDirName, r.witness)
}

// recordClaimRepair names an interrupted append in the claim's journal, once that
// journal is this run's to write.
func (r *Runner) recordClaimRepair() error {
	return r.recordRepair("claim", r.claim)
}

// recordRepair names one journal's interrupted append and then drops it. Nothing is
// recorded while the journal holds no record at all, because a repair record would
// then be the only record and there is no epoch to attach it to.
func (r *Runner) recordRepair(journal string, log *chain.Log) error {
	repair := log.Repair()
	if repair == nil {
		return nil
	}
	if r.witness.Empty() {
		r.logger.Warn("interrupted first append is dropped without a repair record: the witness journal holds no record to attach one to",
			"journal", journal)
		return nil
	}

	payload := tornTailRepair{
		Journal:      journal,
		Segment:      repair.Segment,
		DroppedBytes: repair.DroppedBytes,
		DroppedSeq:   repair.DroppedSeq,
	}
	// The truncation is durable before the record that describes it.
	if err := log.DropRepair(); err != nil {
		return err
	}
	record, err := r.append(chain.KindTornTailRepair, r.witness.Head().Epoch, nil, payload)
	if err != nil {
		return err
	}
	r.logger.Warn("torn tail recorded", "journal", journal, "seq", record.Seq,
		"segment", payload.Segment, "dropped_bytes", payload.DroppedBytes,
		"dropped_seq", payload.DroppedSeq)
	return nil
}

// tornTailRepair is the payload of a torn-tail-repair record. Journal names
// which of the two journals lost the bytes: a torn witness tail is this process
// crashing mid-append, while a torn claim tail is a mirror a snapshot captured
// mid-write, or a mirror whose whole record the witness journal still holds.
type tornTailRepair struct {
	Journal      string `json:"journal"`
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
	// Both mounts are empty, so this run owns the claim's journal from its first
	// record. Taking ownership before the epoch-init keeps the first record on the
	// host path first, and leaves the claim's mount untouched when the claim cannot
	// be read.
	if err := r.takeOwnership(); err != nil {
		return err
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

	record, err := r.append(chain.KindEpochInit, 1, &payload.PVC, payload)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.witness, record.Seq)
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
// against the associations the chain proved, before its journal is written.
func (r *Runner) resumeEpoch(ctx context.Context, decision ledger.Decision) error {
	matches, head, err := r.store.MatchesJournal(r.witness)
	switch {
	case err != nil:
		return err
	case !matches:
		return r.refuse(ctx, ledger.OutcomeFail,
			fmt.Sprintf("%s does not match the witness journal at position %d: the ledger content was changed outside this process",
				ledger.FileName, r.store.Ledger.AuditSeq), "", nil)
	case head != nil && (head.Epoch != r.store.Ledger.Epoch || head.AuditSeq != r.store.Ledger.AuditSeq):
		r.logger.Info("resume", "note", "ledger is behind the witness journal; replaying the missing records",
			"ledger_seq", r.store.Ledger.AuditSeq, "audit_seq", head.AuditSeq)
		if err := r.persist(head); err != nil {
			return err
		}
	}

	// The claim is resolved before anything is written about it, and before its own
	// journal becomes writable: whether this is the claim the ledger describes or a
	// restore decides whether that journal may be touched at all.
	claim, problem := restore.ResolveClaim(ctx, r.api, r.cfg.PodNamespace, r.cfg.PVCName)
	if problem != nil {
		return r.refuse(ctx, problem.Outcome, problem.Reason, "", problem.Details)
	}

	if claim.PVCUID != r.state.PVC.UID {
		return r.reverify(ctx, claim)
	}

	if err := r.takeOwnership(); err != nil {
		return err
	}
	if decision.ResolvedBlock && r.store.Block != nil {
		staleAuditID := r.store.Block.AuditID
		if _, err := r.append(chain.KindBlockCleared, r.state.Epoch, nil,
			map[string]string{"auditId": staleAuditID}); err != nil {
			return err
		}
		if err := r.store.ClearBlock(); err != nil {
			return err
		}
		r.logger.Info("block", "note", "cleared the block marker of an already recovered audit",
			"audit_id", staleAuditID)
	}

	r.logger.Info("resume", "epoch", r.state.Epoch, "claim", r.state.PVC.String(),
		"note", "same claim uid as the ledger; no re-verification required", "ledger", r.state.Describe())
	return r.watch(ctx)
}

// reverify verifies a claim whose UID is new to the ledger, then adopts it as
// the next epoch. Adopting through an epoch-init record is what keeps the
// ledger a pure function of the journal: the new claim identity is evidence,
// not a mutable field.
//
// The restore is decided from two independent things: the associations the
// witness journal proved and re-reads through the API, and the claim's own
// journal, which serve proved to be an intact prefix of the witness journal
// before anything was decided. The volume's data was captured at that prefix's
// last record -- which is why the association the host recorded after the
// snapshot is expected to be missing from the restored volume, and why that
// expected absence is not a rollback.
//
// Nothing is written to the claim's journal until both hold and the next epoch is
// durable: mirroring the suffix first would overwrite the prefix the verdict is
// decided against, and would leave a failed restore unreadable.
func (r *Runner) reverify(ctx context.Context, claim *restore.Claim) error {
	verification, err := r.pendingVerification(claim)
	if err != nil {
		return err
	}
	var details []string
	if verification == nil {
		result, err := r.verifyRestore(ctx)
		if err != nil {
			return err
		}
		details = append([]string(nil), result.Details...)
		if result.Source != nil {
			details = append(details, "restore source "+result.Source.Handle)
		}
		if r.taken.ClaimRecords < r.taken.WitnessRecords {
			details = append(details, r.taken.describe())
		}
		prefix := r.taken.prefix(r.claim.Head().Hash)
		verification = &ledger.Verification{
			AuditID: r.newAuditID(result.Outcome, result.Reason),
			Outcome: result.Outcome,
			Reason:  result.Reason,
			Epoch:   r.state.Epoch,
			Claim:   claim.PVCUID,
			Prefix:  &prefix,
		}
		if result.Source != nil {
			verification.Volume = result.Source.BackupVolume
			verification.Backup = result.Source.BackupName
		}
		// The verdict is durable before anything else, and before a byte reaches the
		// claim's journal, so the failure paths below never have to undo a write.
		record, err := r.append(chain.KindVerification, r.state.Epoch, &r.state.PVC, verification)
		if err != nil {
			return err
		}
		verification.Seq = record.Seq
	}

	if verification.Outcome != ledger.OutcomePass {
		return r.refuse(ctx, verification.Outcome, verification.Reason, verification.AuditID, details)
	}

	// The epoch transition is durable before the mirror moves, so a crash before it
	// leaves the volume exactly as it arrived: the retry records the same prefix,
	// reuses this verdict, and never moves the boundary.
	payload := ledger.EpochInitPayload{
		Epoch:             r.state.Epoch + 1,
		Reason:            "restore-verified",
		PVC:               identOf(claim),
		PriorUIDs:         append(append([]string(nil), r.state.PriorUIDs...), r.state.PVC.UID),
		Volume:            claim.VolumeName,
		LonghornNamespace: r.cfg.LonghornNamespace,
		RecurringJob:      r.cfg.RecurringJob,
		NoRestore:         claim.Source == nil,
		Verified:          verification,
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

	initRecord, err := r.append(chain.KindEpochInit, payload.Epoch, &payload.PVC, payload)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.witness, initRecord.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}

	// Both halves are proved and the epoch that expects this volume is durable, so the
	// suffix is the transition itself rather than a repair: the volume catches up with
	// the history the host never stopped recording.
	if err := r.takeOwnership(); err != nil {
		return err
	}
	r.logger.Info("verification", "outcome", verification.Outcome, "audit_id", verification.AuditID,
		"epoch", state.Epoch, "claim", state.PVC.String(), "volume", state.Volume,
		"reason", verification.Reason, "pre_restore_prefix", prefixOf(verification))
	return r.watch(ctx)
}

// verifyRestore decides the restore from the newest evidence the witness journal
// holds. verify reports against the same state through the same function, so the
// two commands cannot reach different verdicts.
func (r *Runner) verifyRestore(ctx context.Context) (restore.Result, error) {
	current, err := r.currentState()
	if err != nil {
		return restore.Result{}, err
	}
	return restore.Verify(ctx, r.api, current, r.cfg.PodNamespace, r.cfg.PVCName)
}

// pendingVerification is the PASS verdict this claim already has, left behind by
// a crash after the verification record and before the epoch that consumes it.
// Reusing it is what makes the transition resumable instead of re-decided: the
// verdict, its audit id and the pre-restore checkpoint it names all stay exactly
// where the crashed run put them. A record that is not the journal's head, names
// another epoch, names another claim, or was decided against a different prefix
// does not match, so a later restore cannot borrow an earlier verdict.
func (r *Runner) pendingVerification(claim *restore.Claim) (*ledger.Verification, error) {
	record, found := r.witness.Last(chain.KindVerification)
	if !found || record.Seq != r.witness.Head().Seq {
		return nil, nil
	}
	var verification ledger.Verification
	if err := record.PayloadAs(&verification); err != nil {
		return nil, err
	}
	switch {
	case verification.Outcome != ledger.OutcomePass:
		return nil, nil
	case verification.Epoch != r.state.Epoch:
		return nil, nil
	case verification.Claim != claim.PVCUID:
		return nil, nil
	case verification.Prefix == nil:
		return nil, nil
	case verification.Prefix.Records != r.claim.Len():
		return nil, nil
	case verification.Prefix.Head != r.claim.Head().Hash:
		return nil, nil
	}
	r.logger.Info("verification", "note", "reusing the verdict a previous run recorded before it stopped",
		"audit_id", verification.AuditID, "pre_restore_prefix", verification.Prefix.String())
	return &verification, nil
}

// prefixOf renders the pre-restore checkpoint a verification names.
func prefixOf(verification *ledger.Verification) string {
	if verification.Prefix == nil {
		return "unrecorded"
	}
	return verification.Prefix.String()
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
	// The rename is the operator saying this epoch is over and the claim in front of
	// the audit is the one to continue with, which is what makes its journal writable.
	// The archive keeps the evidence the epoch was ended on.
	if err := r.takeOwnership(); err != nil {
		return err
	}

	archived := decision.ArchivedLedger
	epoch := archived.Epoch + 1

	recoveryRecord, err := r.append(chain.KindRecovery, archived.Epoch, nil, map[string]any{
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

	initRecord, err := r.append(chain.KindEpochInit, epoch, &payload.PVC, payload)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.witness, initRecord.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	// Journal first: the clearing record precedes the removal, so a crash in
	// between leaves a marker the next start can settle.
	if _, err := r.append(chain.KindBlockCleared, epoch, nil,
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
//
// It writes to the host path only while the claim's journal is read-only, which
// is the case whenever the finding is about a restore: the volume keeps the
// prefix the verdict was reached against, byte for byte, so the failure stays
// readable and the next attempt is decided on the same evidence.
func (r *Runner) refuse(ctx context.Context, outcome, reason, auditID string, details []string) error {
	if outcome == "" {
		outcome = ledger.OutcomeFail
	}

	// Materialize the ledger the journal already implies. This invents nothing:
	// it makes the evidence an operator has to archive exist on disk, and the
	// run still refuses afterwards.
	if r.store.Ledger == nil && !r.witness.Empty() {
		state, err := ledger.Replay(r.witness, r.witness.Head().Seq)
		if err != nil {
			return err
		}
		if err := r.persist(state); err != nil {
			return err
		}
		r.logger.Warn("ledger", "note", "ledger was missing; materialized it from the witness journal before refusing")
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
	record, found, err := ledger.BlockRecord(r.witness, auditID)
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
			FromSeq: r.witness.Head().Seq,
			Volume:  r.store.Ledger.Volume,
			Backup:  backupOf(r.store.Ledger),
		}
		record, err = r.append(chain.KindBlock, r.store.Ledger.Epoch, &r.store.Ledger.PVC, payload)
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
	if head := r.witness.Head(); head.Hash != "" {
		parts = append(parts, fmt.Sprint(head.Seq), head.Hash)
	}
	sum := sha256.Sum256([]byte(strings.Join(parts, "\x00")))
	return hex.EncodeToString(sum[:])[:auditIDLength]
}
