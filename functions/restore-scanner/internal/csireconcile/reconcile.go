// Package csireconcile keeps an environment's restore index and prepares the
// pre-provisioned CSI snapshot objects a restoration of a claim is admitted from.
//
// The scanner runs this package only when its deployment enables it. Nothing here
// admits a claim: no policy is installed by it.
//
// One run does two things in order: it grows the environment's restore index from
// what the cluster and the backup plane currently show, then reconciles the
// VolumeSnapshotContent/VolumeSnapshot pairs the index's recorded references are
// restored through.
//
// The index grows only for claims an enabled Longhorn backup RecurringJob selects. A
// claim no job backs up is not recorded, because it has no backup to restore from and
// a record of it would refuse a later re-creation a fresh start; an enrolled claim is
// recorded as soon as it is observed, before its first backup completes, which is what
// refuses that same re-creation an empty provisioning. Nothing ever removes a record,
// so a claim that stops being enrolled keeps the history it accumulated, and a
// deliberately fresh environment needs the index object deleted - a reset that
// discards every claim's history for the environment, not one claim's.
//
// Superseded pairs stay on the cluster and cleanup is deferred. Deleting a wrapper
// needs a design that proves the backup behind it survives, and a content's
// deletionPolicy can change between any read of it and the delete that follows, so
// no run of this package deletes a snapshot object at all.
//
// Run serialization is best effort and nothing more. The index object is written
// unconditionally because the backup plane ignores conditional puts, so a Lease in
// the function's namespace keeps overlapping runs apart but cannot fence a writer
// that pauses past its lease duration: that writer can be overtaken and can still
// overwrite a newer index when it resumes. No safety claim is made beyond that, and
// the residual stale-writer overwrite is accepted.
package csireconcile

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"sync"
	"time"

	"k8s.io/client-go/dynamic"
	coordinationclient "k8s.io/client-go/kubernetes/typed/coordination/v1"
	corev1client "k8s.io/client-go/kubernetes/typed/core/v1"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restorestore"
)

// Outcome is how a run ended.
type Outcome string

const (
	// OutcomeCompleted means the run did all of its work.
	OutcomeCompleted Outcome = "completed"
	// OutcomeBusy means a run of this process was already in progress, so this
	// request did nothing.
	OutcomeBusy Outcome = "busy"
	// OutcomeLeaseHeld means another run owns the lease, so this request did
	// nothing.
	OutcomeLeaseHeld Outcome = "lease-held-elsewhere"
	// OutcomeLeaseLost means this run lost its ownership before finishing, so it
	// wrote nothing further.
	OutcomeLeaseLost Outcome = "lease-lost"
	// OutcomeFailed means the run stopped on an error.
	OutcomeFailed Outcome = "failed"
)

// PresenceProbe answers whether one backup's metadata object exists.
// restorestore.Backend implements it.
type PresenceProbe interface {
	// BackupPresence reports whether one backup's metadata object exists, with an
	// error whenever the answer is not unambiguous.
	BackupPresence(ctx context.Context, ref restorestore.BackupRef) (restorestore.Presence, error)
}

// ClaimReadiness is what one claim's retained history currently offers a read-only
// admission decision. It is the read-only view this package exposes: reading it
// changes nothing, and nothing here acts on it.
type ClaimReadiness struct {
	// Namespace and Claim identify the claim the history belongs to.
	Namespace string
	Claim     string
	// Ready is true when a retained reference has a validated snapshot pair, in
	// which case SnapshotName is what an admission decision would name.
	Ready bool
	// Backup is the reference admission would restore from, nil when none is
	// available.
	Backup *restoreindex.Backup
	// SnapshotName and ContentName are the objects prepared for Backup, empty when
	// none is.
	SnapshotName string
	ContentName  string
	// Reason explains why the claim has nothing usable, empty when Ready.
	Reason string
}

// Report summarizes one run. It is meaningful whatever the outcome: everything the
// run did before it stopped is counted.
type Report struct {
	// Outcome is how the run ended.
	Outcome Outcome
	// Holder is this run's identity in the lease.
	Holder string
	// LeaseAcquired is true once this run owned the lease.
	LeaseAcquired bool
	// IndexWritten is true once this run persisted the index.
	IndexWritten bool
	// Claims is how many claim records the merged index holds.
	Claims int
	// Observations is how many claims discovery built an observation for.
	Observations int
	// WrappersCreated is how many snapshot objects this run created.
	WrappersCreated int
	// ClaimsReady and ClaimsBlocked are how many claims do and do not currently
	// have a restorable representation.
	ClaimsReady   int
	ClaimsBlocked int
	// Readiness is the per-claim result.
	Readiness []ClaimReadiness
}

// String renders the report for logging.
func (r Report) String() string {
	return fmt.Sprintf(
		"outcome=%s holder=%q lease=%t index=%t claims=%d observations=%d wrappers=%d ready=%d blocked=%d",
		r.Outcome, r.Holder, r.LeaseAcquired, r.IndexWritten,
		r.Claims, r.Observations, r.WrappersCreated, r.ClaimsReady, r.ClaimsBlocked,
	)
}

// Deps are the clients one Reconciler works through.
type Deps struct {
	// Core reads namespaces, claims and volumes.
	Core corev1client.CoreV1Interface
	// Coordination holds the lease that serializes runs.
	Coordination coordinationclient.CoordinationV1Interface
	// Dynamic reads and creates the CSI snapshot CRs.
	Dynamic dynamic.Interface
	// Index is the backup-plane object the environment's history is kept in.
	Index restoreindex.Store
	// Presence answers whether a backup's metadata object exists.
	Presence PresenceProbe
}

// Reconciler performs one bounded reconciliation per Run. It keeps no state
// between runs: the index in the backup plane is the state, which is what makes a
// cold start harmless.
type Reconciler struct {
	cfg          Config
	core         corev1client.CoreV1Interface
	coordination coordinationclient.CoordinationV1Interface
	dynamic      dynamic.Interface
	repository   *restoreindex.Repository
	presence     PresenceProbe
	// running excludes overlapping runs of this process before any of them
	// touches the lease.
	running sync.Mutex
}

// New builds a Reconciler over deps.
func New(cfg Config, deps Deps) (*Reconciler, error) {
	cfg, err := cfg.withDefaults()
	if err != nil {
		return nil, err
	}
	switch {
	case deps.Core == nil:
		return nil, errors.New("core client is required")
	case deps.Coordination == nil:
		return nil, errors.New("coordination client is required")
	case deps.Dynamic == nil:
		return nil, errors.New("dynamic client is required")
	case deps.Presence == nil:
		return nil, errors.New("backup presence probe is required")
	}
	repository, err := restoreindex.New(deps.Index, cfg.Environment, cfg.Logf)
	if err != nil {
		return nil, err
	}
	return &Reconciler{
		cfg:          cfg,
		core:         deps.Core,
		coordination: deps.Coordination,
		dynamic:      deps.Dynamic,
		repository:   repository,
		presence:     deps.Presence,
	}, nil
}

// Run performs one bounded reconciliation.
//
// The index is read, grown and persisted under the lease, and the snapshot work
// that depends on it happens only after the write: a run that could not persist
// what it discovered leaves the cluster's snapshot objects exactly as they were.
// Every failure short of the snapshot phase stops the run before it writes, so a
// read that failed, a discovery that is ambiguous and an index that will not parse
// all leave the stored history untouched.
func (r *Reconciler) Run(ctx context.Context) (Report, error) {
	if !r.running.TryLock() {
		return Report{Outcome: OutcomeBusy}, nil
	}
	defer r.running.Unlock()

	owner, err := r.newOwnership()
	if err != nil {
		return Report{Outcome: OutcomeFailed}, err
	}
	report := Report{Holder: owner.String()}

	runCtx, cancel := context.WithTimeout(ctx, r.cfg.RunTimeout)
	defer cancel()

	acquired, err := r.acquire(runCtx, owner)
	if err != nil {
		report.Outcome = OutcomeFailed
		return report, err
	}
	if !acquired {
		report.Outcome = OutcomeLeaseHeld
		return report, nil
	}
	report.LeaseAcquired = true
	defer r.release(owner)

	index, err := r.repository.Load(runCtx)
	if err != nil {
		report.Outcome = OutcomeFailed
		return report, err
	}

	observations, err := r.observe(runCtx, index)
	if err != nil {
		report.Outcome = OutcomeFailed
		return report, err
	}
	report.Observations = len(observations)

	merged, err := restoreindex.Merge(index, observations)
	if err != nil {
		report.Outcome = OutcomeFailed
		return report, fmt.Errorf("merging discovered history: %w", err)
	}
	report.Claims = len(merged.Claims)

	// The merge decides which claim a generation's backups are attributed to, so the
	// document that would be written is what is checked: an observation can make a
	// conflict visible that the stored history alone does not show.
	if err := recordedGenerations(merged); err != nil {
		report.Outcome = OutcomeFailed
		return report, fmt.Errorf("merged history is ambiguous: %w", err)
	}

	changed, err := indexChanged(index, merged)
	if err != nil {
		report.Outcome = OutcomeFailed
		return report, err
	}
	if changed {
		if err := r.requireHeld(runCtx, owner); err != nil {
			return failed(report, err)
		}
		if err := r.repository.Save(runCtx, merged); err != nil {
			report.Outcome = OutcomeFailed
			return report, err
		}
		report.IndexWritten = true
	}

	if err := r.requireHeld(runCtx, owner); err != nil {
		return failed(report, err)
	}
	if err := r.prepareSnapshots(runCtx, merged, &report); err != nil {
		report.Outcome = OutcomeFailed
		return report, err
	}
	report.Outcome = OutcomeCompleted
	return report, nil
}

// failed records how a run that stopped on err ended.
func failed(report Report, err error) (Report, error) {
	if errors.Is(err, errLeaseLost) {
		report.Outcome = OutcomeLeaseLost
	} else {
		report.Outcome = OutcomeFailed
	}
	return report, err
}

// prepareSnapshots makes a pre-provisioned pair exist for every reference the
// index records, and reports what each claim currently offers.
func (r *Reconciler) prepareSnapshots(
	ctx context.Context, index restoreindex.Index, report *Report,
) error {
	var errs []error
	for _, record := range index.Claims {
		claim := claimRef{namespace: record.Namespace, name: record.Claim}
		readiness := ClaimReadiness{Namespace: record.Namespace, Claim: record.Claim}

		present, err := r.namespaceExists(ctx, record.Namespace)
		switch {
		case err != nil:
			errs = append(errs, err)
			readiness.Reason = fmt.Sprintf("namespace %s could not be read", record.Namespace)
			report.ClaimsBlocked++
		case !present:
			readiness.Reason = fmt.Sprintf("namespace %s does not exist yet", record.Namespace)
			report.ClaimsBlocked++
			r.logf("claim %s: no restore source yet: %s", claim, readiness.Reason)
		default:
			prepared, err := r.ensureWrappers(ctx, claim, record)
			if err != nil {
				errs = append(errs, err)
			}
			report.WrappersCreated += prepared.created
			selected, reason := r.selectRestorable(ctx, record, prepared.ready)
			if selected != nil {
				readiness.Ready = true
				readiness.Backup = selected
				readiness.SnapshotName, readiness.ContentName = SnapshotNames(
					r.cfg.Environment, record.Namespace, record.Claim, *selected,
				)
				report.ClaimsReady++
			} else {
				readiness.Reason = reason
				report.ClaimsBlocked++
				r.logf("claim %s: no restore source yet: %s", claim, reason)
			}
		}
		report.Readiness = append(report.Readiness, readiness)
	}
	return errors.Join(errs...)
}

// indexChanged reports whether a merge produced a document worth writing.// indexChanged reports whether a merge produced a document worth writing.
func indexChanged(before, after restoreindex.Index) (bool, error) {
	previous, err := restoreindex.Encode(before)
	if err != nil {
		return false, err
	}
	merged, err := restoreindex.Encode(after)
	if err != nil {
		return false, err
	}
	return !bytes.Equal(previous, merged), nil
}

// request bounds one request end to end.
func (r *Reconciler) request(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(ctx, r.cfg.RequestTimeout)
}

// now is the run's clock.
func (r *Reconciler) now() time.Time {
	return r.cfg.Now()
}

// logf reports one line to the run's log.
func (r *Reconciler) logf(format string, args ...any) {
	r.cfg.Logf(format, args...)
}
