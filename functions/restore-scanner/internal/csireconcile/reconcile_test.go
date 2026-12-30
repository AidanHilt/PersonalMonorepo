package csireconcile

import (
	"context"
	"errors"
	"testing"
	"time"

	coordinationv1 "k8s.io/api/coordination/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	k8stesting "k8s.io/client-go/testing"
)

// stagedCluster is one namespace, volume and claim, plus the completed backup of
// that volume and the job and volume CR that enrol the claim in it.
func stagedCluster(t *testing.T) (kubeObjects, dynamicObjects []runtime.Object) {
	t.Helper()

	dynamicObjects = append([]runtime.Object{
		testBackupObject(t, testBackupName, testVolume, backupStateCompleted, testTime(3)),
	}, testEnrollment(t, testVolume)...)
	return []runtime.Object{
		testNamespaceObject(testNamespace),
		testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
		testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
	}, dynamicObjects
}

// heldLease is a lease another run of another pod holds.
func heldLease(holder string, renewed time.Time) *coordinationv1.Lease {
	return &coordinationv1.Lease{
		ObjectMeta: metav1.ObjectMeta{Name: "restore-csi-reconcile", Namespace: testNamespace},
		Spec: coordinationv1.LeaseSpec{
			HolderIdentity:       ptrTo(holder),
			LeaseDurationSeconds: ptrTo(int32(120)),
			RenewTime:            microTime(renewed),
		},
	}
}

func TestRunRecordsHistoryAndPreparesSnapshots(t *testing.T) {
	kubeObjects, dynamicObjects := stagedCluster(t)
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    kubeObjects,
		dynamicObjects: dynamicObjects,
	})
	h.presence.present(testVolume, testBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.Outcome != OutcomeCompleted {
		t.Fatalf("Outcome = %q, want %q", report.Outcome, OutcomeCompleted)
	}
	if !report.LeaseAcquired || !report.IndexWritten {
		t.Fatalf("report = %+v, want the lease acquired and the index written", report)
	}
	if report.Claims != 1 || report.Observations != 1 {
		t.Fatalf("report = %+v, want one claim and one observation", report)
	}
	if report.WrappersCreated != 2 {
		t.Fatalf("WrappersCreated = %d, want 2", report.WrappersCreated)
	}
	if report.ClaimsReady != 0 || report.ClaimsBlocked != 1 {
		t.Fatalf("report = %+v, want the claim blocked until its snapshot is ready", report)
	}

	index := decodeStored(t, store)
	if len(index.Claims) != 1 {
		t.Fatalf("the written index holds %d claim(s), want 1", len(index.Claims))
	}
	record := index.Claims[0]
	if record.Namespace != testNamespace || record.Claim != "data" {
		t.Fatalf("record = %+v, want the bound claim", record)
	}
	if record.SourceVolume != testVolume || record.UID != testClaimUID {
		t.Fatalf("record = %+v, want the claim's current generation and identity", record)
	}
	if len(record.Backups) != 1 || record.Backups[0].BackupName != testBackupName {
		t.Fatalf("record = %+v, want the completed backup", record)
	}

	claim := claimRef{namespace: testNamespace, name: "data"}
	snapshotName, contentName := SnapshotNames(
		testEnvironment, claim.namespace, claim.name, testBackup(testVolume, testBackupName, 3),
	)
	content := getObject(t, h, VolumeSnapshotContentGVR(), "", contentName)
	handle, _, _ := unstructured.NestedString(content.Object, "spec", "source", "snapshotHandle")
	if handle != SnapshotHandle(testVolume, testBackupName) {
		t.Errorf("snapshot handle = %q, want %q", handle, SnapshotHandle(testVolume, testBackupName))
	}
	driver, _, _ := unstructured.NestedString(content.Object, "spec", "driver")
	if driver != LonghornDriver {
		t.Errorf("driver = %q, want %q", driver, LonghornDriver)
	}
	policy, _, _ := unstructured.NestedString(content.Object, "spec", "deletionPolicy")
	if policy != SnapshotRetainPolicy {
		t.Errorf("deletion policy = %q, want %q", policy, SnapshotRetainPolicy)
	}
	class, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotClassName")
	if class != testClass {
		t.Errorf("snapshot class = %q, want %q", class, testClass)
	}
	namespace, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotRef", "namespace")
	name, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotRef", "name")
	if namespace != testNamespace || name != snapshotName {
		t.Errorf("content references snapshot %s/%s, want %s/%s",
			namespace, name, testNamespace, snapshotName)
	}

	snapshot := getObject(t, h, VolumeSnapshotGVR(), testNamespace, snapshotName)
	source, _, _ := unstructured.NestedString(snapshot.Object, "spec", "source", "volumeSnapshotContentName")
	if source != contentName {
		t.Errorf("snapshot source = %q, want %q", source, contentName)
	}
	wantObjects(t, h, VolumeSnapshotGVR(), 1)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 1)

	if holder := leaseRead(t, h).Spec.HolderIdentity; holder == nil || *holder != "" {
		t.Errorf("lease holder = %v, want it released", holder)
	}
}

func TestRunInitializesAMissingIndexWithAWarning(t *testing.T) {
	kubeObjects, dynamicObjects := stagedCluster(t)
	store := &fakeIndexStore{found: false}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    kubeObjects,
		dynamicObjects: dynamicObjects,
	})

	if _, err := h.reconciler.Run(context.Background()); err != nil {
		t.Fatalf("Run: %v", err)
	}
	index := decodeStored(t, store)
	if len(index.Claims) != 1 {
		t.Fatalf("the written index holds %d claim(s), want 1", len(index.Claims))
	}
	wantContains(t, h.logs.text(), "WARNING")
	wantContains(t, h.logs.text(), "empty index")
}

func TestRunWaitsForTheNamespaceBeforePreparingSnapshots(t *testing.T) {
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			testBackup(testVolume, testBackupName, 3),
		)),
		found: true,
	}
	// The claim and its volume exist; the namespace they live in does not.
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: testEnrollment(t, testVolume),
	})
	h.presence.present(testVolume, testBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.IndexWritten {
		t.Fatal("the run wrote an index it had not changed")
	}
	if report.WrappersCreated != 0 {
		t.Fatalf("WrappersCreated = %d, want none without a namespace", report.WrappersCreated)
	}
	if report.ClaimsBlocked != 1 || report.ClaimsReady != 0 {
		t.Fatalf("report = %+v, want the claim blocked", report)
	}
	if len(report.Readiness) != 1 {
		t.Fatalf("Readiness = %+v, want one entry", report.Readiness)
	}
	wantContains(t, report.Readiness[0].Reason, "does not exist yet")
	wantObjects(t, h, VolumeSnapshotGVR(), 0)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestRunRefusesToWriteAmbiguousHistory(t *testing.T) {
	// Two claims bound through the same volume handle: nothing can say whose
	// backups that volume's are.
	h := newHarness(t, options{
		kubeObjects: []runtime.Object{
			testVolumeObject("pv-one", testVolume, "media", "one", "uid-one"),
			testVolumeObject("pv-two", testVolume, "media", "two", "uid-two"),
			testClaimObject("media", "one", "uid-one", "pv-one"),
			testClaimObject("media", "two", "uid-two", "pv-two"),
		},
		dynamicObjects: testEnrollment(t, testVolume),
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want an ambiguous mapping to stop the run", report)
	}
	wantContains(t, err.Error(), "cannot be attributed")
	if report.Outcome != OutcomeFailed {
		t.Fatalf("Outcome = %q, want %q", report.Outcome, OutcomeFailed)
	}
	wantNoWrite(t, h.store.(*fakeIndexStore))
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestRunRefusesToWriteACorruptIndex(t *testing.T) {
	kubeObjects, dynamicObjects := stagedCluster(t)
	store := &fakeIndexStore{object: []byte(`{"version":1,`), found: true}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    kubeObjects,
		dynamicObjects: dynamicObjects,
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want a corrupt index to stop the run", report)
	}
	wantContains(t, err.Error(), "parsing")
	wantNoWrite(t, store)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestRunRefusesToWriteAnUnreadableIndex(t *testing.T) {
	kubeObjects, dynamicObjects := stagedCluster(t)
	store := &fakeIndexStore{getErr: errors.New("backup plane unavailable")}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    kubeObjects,
		dynamicObjects: dynamicObjects,
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want an unreadable index to stop the run", report)
	}
	wantContains(t, err.Error(), "backup plane unavailable")
	wantNoWrite(t, store)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestRunRecordsABackupDiscoveredOnASupersededGeneration(t *testing.T) {
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{olderVolume, testVolume},
			testBackup(testVolume, testBackupName, 3),
		)),
		found: true,
	}
	// The claim itself is gone; only the backup discovered late on its superseded
	// generation is left.
	h := newHarness(t, options{
		store:       store,
		kubeObjects: []runtime.Object{testNamespaceObject(testNamespace)},
		dynamicObjects: []runtime.Object{
			testBackupObject(t, olderBackupName, olderVolume, backupStateCompleted, testTime(1)),
		},
	})
	h.presence.present(testVolume, testBackupName)
	h.presence.present(olderVolume, olderBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !report.IndexWritten {
		t.Fatalf("report = %+v, want the discovered backup written", report)
	}
	index := decodeStored(t, store)
	record := index.Claims[0]
	if len(record.Backups) != 2 {
		t.Fatalf("record = %+v, want both generations' backups retained", record)
	}
	if record.Backups[0].BackupName != testBackupName || record.Backups[1].BackupName != olderBackupName {
		t.Fatalf("record = %+v, want the newest backup first", record)
	}
	if len(record.SourceVolumes) != 2 {
		t.Fatalf("record = %+v, want both generations retained", record)
	}
}

func TestRunRefusesAVolumeTheIndexRecordsForAnotherClaim(t *testing.T) {
	// The index attributes the volume to a claim that is gone; the cluster has the
	// volume bound to a claim the index has never seen. Neither read can say whose
	// backups those are, and the newer claim's appearance does not settle it.
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			testBackup(testVolume, testBackupName, 3),
		)),
		found: true,
	}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-other", testVolume, "media", "other", "uid-other"),
			testClaimObject("media", "other", "uid-other", "pv-other"),
		},
		dynamicObjects: []runtime.Object{
			testBackupObject(t, testBackupName, testVolume, backupStateCompleted, testTime(3)),
			testRecurringJobObject(t, testJob, backupTask, true, testGroup),
			testLonghornVolumeObject(t, testVolume, testEnrolledVolumeLabels()),
		},
	})
	h.presence.present(testVolume, testBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want the conflicting attribution to stop the run", report)
	}
	if report.Outcome != OutcomeFailed {
		t.Fatalf("Outcome = %q, want %q", report.Outcome, OutcomeFailed)
	}
	wantContains(t, err.Error(), "bound to media/other")
	wantContains(t, err.Error(), "cannot be attributed")
	wantNoWrite(t, store)
	if len(report.Readiness) != 0 {
		t.Fatalf("Readiness = %+v, want no claim offered a restore source", report.Readiness)
	}
	wantObjects(t, h, VolumeSnapshotGVR(), 0)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestRunKeepsARecreatedClaimsSupersededGeneration(t *testing.T) {
	// The claim name was recreated on a new generation, so the record's generation
	// is bound to nobody and is still the claim's own history.
	const recreatedVolume = "pvc-9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", "uid-previous", testVolume, []string{testVolume},
			testBackup(testVolume, testBackupName, 3),
		)),
		found: true,
	}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", recreatedVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: testEnrollment(t, recreatedVolume),
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !report.IndexWritten {
		t.Fatalf("report = %+v, want the recreated claim's binding written", report)
	}
	record := decodeStored(t, store).Claims[0]
	if record.UID != testClaimUID || record.SourceVolume != recreatedVolume {
		t.Fatalf("record = %+v, want the claim's current binding", record)
	}
	if len(record.SourceVolumes) != 2 {
		t.Fatalf("record = %+v, want both generations retained", record)
	}
}

func TestRunDeniesANewestPairWithoutABinding(t *testing.T) {
	newest := testBackup(testVolume, testBackupName, 3)
	older := testBackup(testVolume, olderBackupName, 1)
	claim := claimRef{namespace: testNamespace, name: "data"}
	newestSnapshot, newestContent := readyPair(t, claim, newest, "new")
	olderSnapshot, olderContent := readyPair(t, claim, older, "older")
	// The controller reported the pair ready but never recorded what the snapshot
	// is bound to, which leaves nothing admission could name.
	unstructured.RemoveNestedField(newestSnapshot.Object, "status", "boundVolumeSnapshotContentName")
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			newest, older,
		)),
		found: true,
	}
	h := newHarness(t, options{
		store:       store,
		kubeObjects: []runtime.Object{testNamespaceObject(testNamespace)},
		dynamicObjects: []runtime.Object{
			newestSnapshot, newestContent, olderSnapshot, olderContent,
		},
	})
	h.presence.present(testVolume, testBackupName)
	h.presence.present(testVolume, olderBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if len(report.Readiness) != 1 || report.Readiness[0].Ready {
		t.Fatalf("Readiness = %+v, want the claim denied", report.Readiness)
	}
	wantContains(t, report.Readiness[0].Reason, "no ready snapshot")
	// An unready newest never falls back to one that is ready.
	if report.Readiness[0].SnapshotName != "" || report.Readiness[0].ContentName != "" {
		t.Fatalf("Readiness = %+v, want no pair offered", report.Readiness[0])
	}
}

func TestRunSkipsWhileAnotherRunHoldsTheLease(t *testing.T) {
	kubeObjects, dynamicObjects := stagedCluster(t)
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    append(kubeObjects, heldLease("pod-b-other", testNow)),
		dynamicObjects: dynamicObjects,
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.Outcome != OutcomeLeaseHeld {
		t.Fatalf("Outcome = %q, want %q", report.Outcome, OutcomeLeaseHeld)
	}
	if store.gets != 0 {
		t.Fatalf("the run read the index %d time(s) without the lease", store.gets)
	}
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestRunTakesOverAnExpiredLease(t *testing.T) {
	kubeObjects, dynamicObjects := stagedCluster(t)
	h := newHarness(t, options{
		kubeObjects:    append(kubeObjects, heldLease("pod-b-other", testNow.Add(-10*time.Minute))),
		dynamicObjects: dynamicObjects,
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.Outcome != OutcomeCompleted {
		t.Fatalf("Outcome = %q, want %q", report.Outcome, OutcomeCompleted)
	}
	if !report.LeaseAcquired {
		t.Fatalf("report = %+v, want the expired lease taken over", report)
	}
	if holder := leaseRead(t, h).Spec.HolderIdentity; holder == nil || *holder != "" {
		t.Errorf("lease holder = %v, want the expired ownership replaced and then released", holder)
	}
}

func TestRunStopsWhenTheLeaseIsLost(t *testing.T) {
	kubeObjects, dynamicObjects := stagedCluster(t)
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    kubeObjects,
		dynamicObjects: dynamicObjects,
	})
	h.presence.present(testVolume, testBackupName)

	other := heldLease("pod-b-other", testNow)
	reads := 0
	h.kube.PrependReactor("get", "leases", func(k8stesting.Action) (bool, runtime.Object, error) {
		reads++
		if reads == 1 {
			// The run finds no lease and creates one; every read after that shows
			// another writer's ownership.
			return true, nil, apierrors.NewNotFound(
				schema.GroupResource{Group: "coordination.k8s.io", Resource: "leases"},
				"restore-csi-reconcile",
			)
		}
		return true, other, nil
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil || !errors.Is(err, errLeaseLost) {
		t.Fatalf("Run = %+v, %v, want a lost lease", report, err)
	}
	if report.Outcome != OutcomeLeaseLost {
		t.Fatalf("Outcome = %q, want %q", report.Outcome, OutcomeLeaseLost)
	}
	if !report.LeaseAcquired {
		t.Fatalf("report = %+v, want the lease to have been acquired first", report)
	}
	wantNoWrite(t, store)
}

func TestRunIsBusyWhileThisProcessIsAlreadyRunning(t *testing.T) {
	store := newBlockingIndexStore()
	h := newHarness(t, options{
		store:       store,
		kubeObjects: []runtime.Object{testNamespaceObject(testNamespace)},
	})

	done := make(chan struct{})
	var (
		first    Report
		firstErr error
	)
	go func() {
		defer close(done)
		first, firstErr = h.reconciler.Run(context.Background())
	}()
	<-store.entered

	second, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("the overlapping Run: %v", err)
	}
	if second.Outcome != OutcomeBusy {
		t.Fatalf("Outcome = %q, want %q", second.Outcome, OutcomeBusy)
	}
	if second.LeaseAcquired {
		t.Fatal("the overlapping Run took the lease")
	}

	close(store.release)
	<-done
	if firstErr != nil {
		t.Fatalf("the first Run: %v", firstErr)
	}
	if first.Outcome != OutcomeCompleted {
		t.Fatalf("the first Run's Outcome = %q, want %q", first.Outcome, OutcomeCompleted)
	}
}

func TestTwoRunsOfOnePodCannotBothHoldTheLease(t *testing.T) {
	holding := newBlockingIndexStore()
	first := newHarness(t, options{
		store:       holding,
		kubeObjects: []runtime.Object{testNamespaceObject(testNamespace)},
	})
	secondStore := &fakeIndexStore{}
	secondCfg := testConfig()
	secondCfg.Logf = first.logs.logf
	secondCfg.Now = func() time.Time { return testNow }
	secondCfg.RunToken = nextRunToken
	second, err := New(secondCfg, Deps{
		Core:         first.kube.CoreV1(),
		Coordination: first.kube.CoordinationV1(),
		Dynamic:      first.dynamic,
		Index:        secondStore,
		Presence:     first.presence,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	done := make(chan struct{})
	var (
		firstReport Report
		firstErr    error
	)
	go func() {
		defer close(done)
		firstReport, firstErr = first.reconciler.Run(context.Background())
	}()
	<-holding.entered

	overlapping, err := second.Run(context.Background())
	if err != nil {
		t.Fatalf("the overlapping Run: %v", err)
	}
	if overlapping.Outcome != OutcomeLeaseHeld {
		t.Fatalf("Outcome = %q, want %q", overlapping.Outcome, OutcomeLeaseHeld)
	}
	if secondStore.gets != 0 {
		t.Fatalf("the overlapping Run read the index %d time(s)", secondStore.gets)
	}
	if overlapping.Holder == firstReport.Holder {
		t.Fatalf("both runs report the ownership %q, want one identity per run", overlapping.Holder)
	}

	close(holding.release)
	<-done
	if firstErr != nil {
		t.Fatalf("the first Run: %v", firstErr)
	}
}

func TestRunDeniesAnUnreadyNewestBackup(t *testing.T) {
	newest := testBackup(testVolume, testBackupName, 3)
	older := testBackup(testVolume, olderBackupName, 1)
	claim := claimRef{namespace: testNamespace, name: "data"}
	olderSnapshot, olderContent := readyPair(t, claim, older, "older")
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			newest, older,
		)),
		found: true,
	}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    []runtime.Object{testNamespaceObject(testNamespace)},
		dynamicObjects: []runtime.Object{olderSnapshot, olderContent},
	})
	h.presence.present(testVolume, testBackupName)
	h.presence.present(testVolume, olderBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.ClaimsReady != 0 || report.ClaimsBlocked != 1 {
		t.Fatalf("report = %+v, want the claim denied while the newest backup is unready", report)
	}
	if len(report.Readiness) != 1 {
		t.Fatalf("Readiness = %+v, want one entry", report.Readiness)
	}
	wantContains(t, report.Readiness[0].Reason, "no ready snapshot")
	// A newer backup that is not ready yet never displaces one that is.
	getObject(t, h, VolumeSnapshotGVR(), testNamespace, olderSnapshot.GetName())
	getObject(t, h, VolumeSnapshotContentGVR(), "", olderContent.GetName())
}

func TestRunSelectsAnOlderBackupOnlyWhenTheNewerIsMissing(t *testing.T) {
	newest := testBackup(testVolume, testBackupName, 3)
	older := testBackup(testVolume, olderBackupName, 1)
	claim := claimRef{namespace: testNamespace, name: "data"}
	olderSnapshot, olderContent := readyPair(t, claim, older, "older")
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			newest, older,
		)),
		found: true,
	}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    []runtime.Object{testNamespaceObject(testNamespace)},
		dynamicObjects: []runtime.Object{olderSnapshot, olderContent},
	})
	h.presence.missing(testVolume, testBackupName)
	h.presence.present(testVolume, olderBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if len(report.Readiness) != 1 || !report.Readiness[0].Ready {
		t.Fatalf("Readiness = %+v, want the older backup selected", report.Readiness)
	}
	selected := report.Readiness[0].Backup
	if selected == nil || selected.BackupName != olderBackupName {
		t.Fatalf("selected = %+v, want %s", selected, olderBackupName)
	}
	if report.Readiness[0].SnapshotName != olderSnapshot.GetName() {
		t.Fatalf("Readiness = %+v, want the ready snapshot named", report.Readiness[0])
	}
	if report.Readiness[0].ContentName != olderContent.GetName() {
		t.Fatalf("Readiness = %+v, want the ready content named", report.Readiness[0])
	}
}

func TestRunDeniesAClaimWhosePresenceIsUnknown(t *testing.T) {
	newest := testBackup(testVolume, testBackupName, 3)
	older := testBackup(testVolume, olderBackupName, 1)
	claim := claimRef{namespace: testNamespace, name: "data"}
	olderSnapshot, olderContent := readyPair(t, claim, older, "older")
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			newest, older,
		)),
		found: true,
	}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    []runtime.Object{testNamespaceObject(testNamespace)},
		dynamicObjects: []runtime.Object{olderSnapshot, olderContent},
	})
	h.presence.unknown(testVolume, testBackupName)
	h.presence.present(testVolume, olderBackupName)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if len(report.Readiness) != 1 || report.Readiness[0].Ready {
		t.Fatalf("Readiness = %+v, want an unresolved presence to deny the claim", report.Readiness)
	}
	wantContains(t, report.Readiness[0].Reason, "presence is unknown")
}

func TestReportStringNamesHowTheRunEnded(t *testing.T) {
	report := Report{Outcome: OutcomeLeaseHeld, Holder: "pod-a-token1"}

	wantContains(t, report.String(), "outcome=lease-held-elsewhere")
	wantContains(t, report.String(), "lease=false")
	wantContains(t, report.String(), "index=false")
}
