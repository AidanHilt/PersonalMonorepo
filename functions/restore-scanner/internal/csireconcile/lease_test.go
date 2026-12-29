package csireconcile

import (
	"context"
	"errors"
	"testing"
	"time"

	coordinationv1 "k8s.io/api/coordination/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	k8stesting "k8s.io/client-go/testing"
)

func TestLeaseExpired(t *testing.T) {
	fallback := 2 * time.Minute
	longDuration := int32(3600)
	tests := []struct {
		name  string
		lease *coordinationv1.Lease
		want  bool
	}{
		{
			name:  "renewed just now is live",
			lease: heldLease("pod-b", testNow),
			want:  false,
		},
		{
			name:  "renewed inside its duration is live",
			lease: heldLease("pod-b", testNow.Add(-time.Minute)),
			want:  false,
		},
		{
			name:  "renewed past its duration has expired",
			lease: heldLease("pod-b", testNow.Add(-3*time.Minute)),
			want:  true,
		},
		{
			name:  "a lease with no timestamp cannot be trusted to be live",
			lease: &coordinationv1.Lease{},
			want:  true,
		},
		{
			name: "acquire time stands in for a missing renew time",
			lease: &coordinationv1.Lease{Spec: coordinationv1.LeaseSpec{
				AcquireTime: microTime(testNow.Add(-time.Hour)),
			}},
			want: true,
		},
		{
			name: "the duration the lease records wins over the configured one",
			lease: &coordinationv1.Lease{Spec: coordinationv1.LeaseSpec{
				RenewTime:            microTime(testNow.Add(-10 * time.Minute)),
				LeaseDurationSeconds: &longDuration,
			}},
			want: false,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := leaseExpired(tc.lease, testNow, fallback); got != tc.want {
				t.Fatalf("leaseExpired() = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestAcquireCreatesTheLease(t *testing.T) {
	h := newHarness(t, options{})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}

	acquired, err := h.reconciler.acquire(context.Background(), owner)
	if err != nil {
		t.Fatalf("acquire: %v", err)
	}
	if !acquired {
		t.Fatal("acquire = false, want the lease taken")
	}
	lease := leaseRead(t, h)
	if holder := lease.Spec.HolderIdentity; holder == nil || *holder != owner.String() {
		t.Fatalf("lease holder = %v, want %q", lease.Spec.HolderIdentity, owner.String())
	}
	if lease.Spec.LeaseDurationSeconds == nil ||
		*lease.Spec.LeaseDurationSeconds != int32(h.reconciler.cfg.LeaseDuration/time.Second) {
		t.Fatalf("lease duration = %v, want the configured one", lease.Spec.LeaseDurationSeconds)
	}
}

func TestAcquireRenewsItsOwnLease(t *testing.T) {
	h := newHarness(t, options{})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}
	if _, err := h.reconciler.acquire(context.Background(), owner); err != nil {
		t.Fatalf("the first acquire: %v", err)
	}

	acquired, err := h.reconciler.acquire(context.Background(), owner)
	if err != nil {
		t.Fatalf("acquire: %v", err)
	}
	if !acquired {
		t.Fatal("acquire = false, want the run's own lease renewed")
	}
}

func TestAcquireSkipsALiveOwnershipOfAnotherRun(t *testing.T) {
	other := heldLease("pod-a-othertoken", testNow)
	h := newHarness(t, options{kubeObjects: []runtime.Object{other}})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}

	acquired, err := h.reconciler.acquire(context.Background(), owner)
	if err != nil {
		t.Fatalf("acquire: %v", err)
	}
	if acquired {
		t.Fatal("acquire = true, want another live ownership left alone")
	}
	if holder := leaseRead(t, h).Spec.HolderIdentity; holder == nil || *holder != "pod-a-othertoken" {
		t.Fatalf("lease holder = %v, want the other run's ownership kept", holder)
	}
}

func TestAcquireLeavesALeaseAnotherRunCreatedFirst(t *testing.T) {
	h := newHarness(t, options{})
	h.kube.PrependReactor("create", "leases", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewAlreadyExists(
			schema.GroupResource{Group: "coordination.k8s.io", Resource: "leases"},
			"restore-csi-reconcile",
		)
	})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}

	acquired, err := h.reconciler.acquire(context.Background(), owner)
	if err != nil {
		t.Fatalf("acquire: %v", err)
	}
	if acquired {
		t.Fatal("acquire = true, want a lease created by another run to be left to it")
	}
}

func TestAcquireLeavesAConflictingUpdateAlone(t *testing.T) {
	h := newHarness(t, options{kubeObjects: []runtime.Object{heldLease("pod-b", testNow.Add(-time.Hour))}})
	h.kube.PrependReactor("update", "leases", func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewConflict(
			schema.GroupResource{Group: "coordination.k8s.io", Resource: "leases"},
			"restore-csi-reconcile",
			errors.New("the lease changed"),
		)
	})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}

	acquired, err := h.reconciler.acquire(context.Background(), owner)
	if err != nil {
		t.Fatalf("acquire: %v", err)
	}
	if acquired {
		t.Fatal("acquire = true, want a conflicting update to leave the lease alone")
	}
}

func TestRequireHeldRejectsAnOwnershipTakenOver(t *testing.T) {
	h := newHarness(t, options{kubeObjects: []runtime.Object{heldLease("pod-b", testNow)}})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}

	err = h.reconciler.requireHeld(context.Background(), owner)
	if err == nil || !errors.Is(err, errLeaseLost) {
		t.Fatalf("requireHeld = %v, want a lost lease", err)
	}
}

func TestRequireHeldRejectsAMissingLease(t *testing.T) {
	h := newHarness(t, options{})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}

	err = h.reconciler.requireHeld(context.Background(), owner)
	if err == nil || !errors.Is(err, errLeaseLost) {
		t.Fatalf("requireHeld = %v, want a lost lease", err)
	}
}

func TestRequireHeldRejectsAnExpiredOwnership(t *testing.T) {
	h := newHarness(t, options{})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}
	stale := heldLease(owner.String(), testNow.Add(-time.Hour))
	if _, err := h.kube.CoordinationV1().Leases(testNamespace).
		Create(context.Background(), stale, metav1.CreateOptions{}); err != nil {
		t.Fatalf("creating the stale lease: %v", err)
	}

	err = h.reconciler.requireHeld(context.Background(), owner)
	if err == nil || !errors.Is(err, errLeaseLost) {
		t.Fatalf("requireHeld = %v, want an expired ownership to count as lost", err)
	}
}

func TestReleaseOnlyClearsItsOwnLease(t *testing.T) {
	h := newHarness(t, options{kubeObjects: []runtime.Object{heldLease("pod-b", testNow)}})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}

	h.reconciler.release(owner)
	if holder := leaseRead(t, h).Spec.HolderIdentity; holder == nil || *holder != "pod-b" {
		t.Fatalf("lease holder = %v, want another run's ownership left alone", holder)
	}
}

func TestReleaseClearsItsOwnLease(t *testing.T) {
	h := newHarness(t, options{})
	owner, err := h.reconciler.newOwnership()
	if err != nil {
		t.Fatalf("newOwnership: %v", err)
	}
	if _, err := h.reconciler.acquire(context.Background(), owner); err != nil {
		t.Fatalf("acquire: %v", err)
	}

	h.reconciler.release(owner)
	if holder := leaseRead(t, h).Spec.HolderIdentity; holder == nil || *holder != "" {
		t.Fatalf("lease holder = %v, want it released", holder)
	}
}
