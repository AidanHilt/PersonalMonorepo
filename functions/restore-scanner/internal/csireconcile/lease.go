package csireconcile

import (
	"context"
	"errors"
	"fmt"
	"time"

	coordinationv1 "k8s.io/api/coordination/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

const (
	// leaseHolderIdentityLimit is the API server's bound on holderIdentity.
	leaseHolderIdentityLimit = 128
)

// errLeaseLost reports that a run no longer owns the lease it took, so nothing it
// was about to write may be written.
var errLeaseLost = errors.New("this run no longer owns the reconcile lease")

// ownership is one run's identity in the lease: the process's stable holder
// identity plus a token unique to the run.
//
// Two runs of one pod share the holder identity, so only the full string tells
// them apart. A run only ever renews or releases a lease carrying exactly its
// own, which is what keeps overlapping requests from releasing each other's
// ownership.
type ownership string

// String renders the ownership for logs and for the lease's holderIdentity.
func (o ownership) String() string {
	return string(o)
}

// newOwnership builds this run's identity.
func (r *Reconciler) newOwnership() (ownership, error) {
	token, err := r.cfg.RunToken()
	if err != nil {
		return "", fmt.Errorf("generating a run token: %w", err)
	}
	if token == "" {
		return "", errors.New("run token is empty, so runs of this process could not be told apart")
	}
	identity := r.cfg.HolderIdentity + "-" + token
	if len(identity) > leaseHolderIdentityLimit {
		return "", fmt.Errorf(
			"lease holder identity %q is longer than %d characters",
			identity, leaseHolderIdentityLimit,
		)
	}
	return ownership(identity), nil
}

// acquire takes the lease for owner, reporting whether owner may proceed.
//
// The lease is best-effort serialization and nothing more. The index object is
// written unconditionally and the backup plane ignores conditional puts, so a run
// that pauses past its lease duration can be overtaken and can still overwrite
// the newer index when it resumes. Nothing here fences that off; it narrows the
// window and is documented as narrow.
func (r *Reconciler) acquire(ctx context.Context, owner ownership) (bool, error) {
	lease, found, err := r.readLease(ctx)
	if err != nil {
		return false, err
	}
	if !found {
		return r.createLease(ctx, owner)
	}

	current := leaseHolder(lease)
	expired := leaseExpired(lease, r.now().UTC(), r.cfg.LeaseDuration)
	if current != "" && current != string(owner) && !expired {
		r.logf(
			"lease %s/%s is held by %s until it renews; skipping this run",
			r.cfg.Namespace, r.cfg.LeaseName, current,
		)
		return false, nil
	}

	now := metav1.NewMicroTime(r.now().UTC())
	duration := r.leaseSeconds()
	if current != string(owner) {
		lease.Spec.AcquireTime = &now
	}
	lease.Spec.HolderIdentity = holderPointer(owner)
	lease.Spec.LeaseDurationSeconds = &duration
	lease.Spec.RenewTime = &now
	if _, err := r.coordination.Leases(r.cfg.Namespace).Update(ctx, lease, metav1.UpdateOptions{}); err != nil {
		if apierrors.IsConflict(err) {
			// Another run changed the lease between the read and the write, so this
			// run never took it. The next scheduled run tries again.
			r.logf("lease %s/%s changed while it was being taken; skipping this run",
				r.cfg.Namespace, r.cfg.LeaseName,
			)
			return false, nil
		}
		return false, fmt.Errorf("updating lease %s/%s: %w", r.cfg.Namespace, r.cfg.LeaseName, err)
	}
	return true, nil
}

// createLease creates the lease on a run that found none, reporting whether the
// creation happened here.
func (r *Reconciler) createLease(ctx context.Context, owner ownership) (bool, error) {
	now := metav1.NewMicroTime(r.now().UTC())
	duration := r.leaseSeconds()
	lease := &coordinationv1.Lease{
		ObjectMeta: metav1.ObjectMeta{Name: r.cfg.LeaseName, Namespace: r.cfg.Namespace},
		Spec: coordinationv1.LeaseSpec{
			HolderIdentity:       holderPointer(owner),
			LeaseDurationSeconds: &duration,
			AcquireTime:          &now,
			RenewTime:            &now,
		},
	}
	if _, err := r.coordination.Leases(r.cfg.Namespace).Create(ctx, lease, metav1.CreateOptions{}); err != nil {
		if apierrors.IsAlreadyExists(err) {
			// Another run created it first, so this one waits for its own turn.
			r.logf("lease %s/%s was created by another run; skipping this run",
				r.cfg.Namespace, r.cfg.LeaseName,
			)
			return false, nil
		}
		return false, fmt.Errorf("creating lease %s/%s: %w", r.cfg.Namespace, r.cfg.LeaseName, err)
	}
	return true, nil
}

// requireHeld confirms the run still owns the lease it took, so no write happens
// under an ownership that was lost, expired or taken over while the run worked.
func (r *Reconciler) requireHeld(ctx context.Context, owner ownership) error {
	lease, found, err := r.readLease(ctx)
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("%w: lease %s/%s is gone", errLeaseLost, r.cfg.Namespace, r.cfg.LeaseName)
	}
	if leaseHolder(lease) != string(owner) {
		return fmt.Errorf(
			"%w: lease %s/%s is held by %q",
			errLeaseLost, r.cfg.Namespace, r.cfg.LeaseName, leaseHolder(lease),
		)
	}
	if leaseExpired(lease, r.now().UTC(), r.cfg.LeaseDuration) {
		return fmt.Errorf("%w: lease %s/%s expired", errLeaseLost, r.cfg.Namespace, r.cfg.LeaseName)
	}
	return nil
}

// release gives the lease back so a following run does not wait out the whole
// duration. It only ever clears ownership this run still holds: a lease another
// run took in the meantime is left alone, and the update carries the
// resourceVersion it read so it cannot clobber that run's ownership.
//
// The release runs on its own bounded context, because a run that was cancelled
// or timed out still has to give its lease back rather than hold it for the rest
// of the duration.
func (r *Reconciler) release(owner ownership) {
	ctx, cancel := context.WithTimeout(context.Background(), r.cfg.RequestTimeout)
	defer cancel()

	lease, found, err := r.readLease(ctx)
	if err != nil || !found {
		if err != nil {
			r.logf("releasing lease %s/%s: %v", r.cfg.Namespace, r.cfg.LeaseName, err)
		}
		return
	}
	if leaseHolder(lease) != string(owner) {
		return
	}
	released := ""
	now := metav1.NewMicroTime(r.now().UTC())
	lease.Spec.HolderIdentity = &released
	lease.Spec.RenewTime = &now
	if _, err := r.coordination.Leases(r.cfg.Namespace).Update(ctx, lease, metav1.UpdateOptions{}); err != nil {
		r.logf("releasing lease %s/%s: %v", r.cfg.Namespace, r.cfg.LeaseName, err)
	}
}

// readLease reads the lease, reporting a missing one as found=false.
func (r *Reconciler) readLease(ctx context.Context) (*coordinationv1.Lease, bool, error) {
	requestCtx, cancel := r.request(ctx)
	defer cancel()

	lease, err := r.coordination.Leases(r.cfg.Namespace).Get(requestCtx, r.cfg.LeaseName, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, fmt.Errorf("reading lease %s/%s: %w", r.cfg.Namespace, r.cfg.LeaseName, err)
	}
	return lease, true, nil
}

// leaseSeconds is the lease duration the API takes, in whole seconds.
func (r *Reconciler) leaseSeconds() int32 {
	return int32(r.cfg.LeaseDuration / time.Second)
}

// leaseHolder is the identity currently holding a lease, empty when it holds none.
func leaseHolder(lease *coordinationv1.Lease) string {
	if lease.Spec.HolderIdentity == nil {
		return ""
	}
	return *lease.Spec.HolderIdentity
}

// holderPointer renders an ownership as a lease field.
func holderPointer(owner ownership) *string {
	value := owner.String()
	return &value
}

// leaseExpired reports whether a lease's holder has stopped renewing it. A lease
// carrying no timestamp at all cannot be trusted to be live, so it counts as
// expired; the duration it records wins over the configured one, so a lease
// another implementation wrote with a longer duration is not taken from under it.
func leaseExpired(lease *coordinationv1.Lease, now time.Time, fallback time.Duration) bool {
	renewed := lease.Spec.RenewTime
	if renewed == nil || renewed.Time.IsZero() {
		renewed = lease.Spec.AcquireTime
	}
	if renewed == nil || renewed.Time.IsZero() {
		return true
	}
	duration := fallback
	if lease.Spec.LeaseDurationSeconds != nil && *lease.Spec.LeaseDurationSeconds > 0 {
		duration = time.Duration(*lease.Spec.LeaseDurationSeconds) * time.Second
	}
	return !now.Before(renewed.Time.Add(duration))
}
