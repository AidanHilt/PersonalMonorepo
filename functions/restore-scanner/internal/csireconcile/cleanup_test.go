package csireconcile

import (
	"context"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	k8stesting "k8s.io/client-go/testing"
)

// olderPairNames is the pair this package derives for the superseded reference.
func olderPairNames(t *testing.T) (snapshotName, contentName string) {
	t.Helper()

	return SnapshotNames(
		testEnvironment, testNamespace, "data",
		testBackup(testVolume, olderBackupName, 1),
	)
}

// newestPairNames is the pair this package derives for the retained reference.
func newestPairNames(t *testing.T) (snapshotName, contentName string) {
	t.Helper()

	return SnapshotNames(
		testEnvironment, testNamespace, "data",
		testBackup(testVolume, testBackupName, 3),
	)
}

// supersedableHarness is a claim whose retained history holds only the newest
// backup, with a ready pair for it and an older pair the history no longer keeps.
func supersedableHarness(t *testing.T, mangle func(objects []runtime.Object)) *harness {
	t.Helper()

	newest := testBackup(testVolume, testBackupName, 3)
	older := testBackup(testVolume, olderBackupName, 1)
	claim := claimRef{namespace: testNamespace, name: "data"}
	keepSnapshot, keepContent := readyPair(t, claim, newest, "new")
	oldSnapshot, oldContent := readyPair(t, claim, older, "old")

	objects := []runtime.Object{keepSnapshot, keepContent, oldSnapshot, oldContent}
	if mangle != nil {
		mangle(objects)
	}
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			newest,
		)),
		found: true,
	}
	h := newHarness(t, options{
		store:          store,
		kubeObjects:    []runtime.Object{testNamespaceObject(testNamespace)},
		dynamicObjects: objects,
	})
	h.presence.present(testVolume, testBackupName)
	return h
}

// deleteActions is every delete the run issued against the fake cluster.
func deleteActions(h *harness) []k8stesting.DeleteAction {
	var out []k8stesting.DeleteAction
	for _, action := range h.dynamic.Actions() {
		if deleteAction, ok := action.(k8stesting.DeleteAction); ok {
			out = append(out, deleteAction)
		}
	}
	return out
}

// wantNoDeletes fails when the run deleted anything at all.
func wantNoDeletes(t *testing.T, h *harness) {
	t.Helper()

	deletes := deleteActions(h)
	if len(deletes) != 0 {
		t.Fatalf("the run deleted %d object(s), want none", len(deletes))
	}
}

// wantNewestReady fails unless the claim is offered its retained pair.
func wantNewestReady(t *testing.T, report Report) {
	t.Helper()

	if len(report.Readiness) != 1 {
		t.Fatalf("Readiness = %+v, want one entry", report.Readiness)
	}
	readiness := report.Readiness[0]
	if !readiness.Ready || readiness.Backup == nil || readiness.Backup.BackupName != testBackupName {
		t.Fatalf("Readiness = %+v, want the retained backup offered", readiness)
	}
	snapshotName, contentName := newestPairNames(t)
	if readiness.SnapshotName != snapshotName || readiness.ContentName != contentName {
		t.Fatalf("Readiness = %+v, want the retained backup's own pair", readiness)
	}
}

// objectNamed is the fixture object with that name, failing the test when the
// fixture holds none.
func objectNamed(t *testing.T, objects []runtime.Object, name string) *unstructured.Unstructured {
	t.Helper()

	for _, object := range objects {
		content, ok := object.(*unstructured.Unstructured)
		if ok && content.GetName() == name {
			return content
		}
	}
	t.Fatalf("the fixture holds no object named %q", name)
	return nil
}

func TestRunRetainsASupersededPair(t *testing.T) {
	h := supersedableHarness(t, nil)

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	wantNewestReady(t, report)
	wantNoDeletes(t, h)
	// Both pairs survive: cleanup is deferred, and nothing a claim no longer
	// retains is removed on its behalf.
	wantObjects(t, h, VolumeSnapshotGVR(), 2)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 2)
}

func TestRunRetainsASupersededPairOfAnotherClaim(t *testing.T) {
	_, contentName := olderPairNames(t)
	h := supersedableHarness(t, func(objects []runtime.Object) {
		content := objectNamed(t, objects, contentName)
		content.SetLabels(withLabel(content.GetLabels(), ClaimLabel, "other"))
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	wantNewestReady(t, report)
	wantNoDeletes(t, h)
	wantObjects(t, h, VolumeSnapshotGVR(), 2)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 2)
}

func TestRunRetainsATamperedSupersededPair(t *testing.T) {
	tests := []struct {
		name   string
		mangle func(*unstructured.Unstructured)
	}{
		{
			name: "a deletion policy that would delete the backup",
			mangle: func(content *unstructured.Unstructured) {
				setField(content, "Delete", "spec", "deletionPolicy")
			},
		},
		{
			name: "a snapshot handle for another backup",
			mangle: func(content *unstructured.Unstructured) {
				setField(content, SnapshotHandle(olderVolume, olderBackupName), "spec", "source", "snapshotHandle")
			},
		},
		{
			name: "no uid",
			mangle: func(content *unstructured.Unstructured) {
				content.SetUID("")
			},
		},
		{
			name: "no resourceVersion",
			mangle: func(content *unstructured.Unstructured) {
				content.SetResourceVersion("")
			},
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, contentName := olderPairNames(t)
			h := supersedableHarness(t, func(objects []runtime.Object) {
				tc.mangle(objectNamed(t, objects, contentName))
			})

			report, err := h.reconciler.Run(context.Background())
			if err != nil {
				t.Fatalf("Run: %v", err)
			}
			wantNewestReady(t, report)
			wantNoDeletes(t, h)
			// The tampered wrapper is left exactly as it was found.
			getObject(t, h, VolumeSnapshotContentGVR(), "", contentName)
			wantObjects(t, h, VolumeSnapshotGVR(), 2)
			wantObjects(t, h, VolumeSnapshotContentGVR(), 2)
		})
	}
}

func TestRunRetainsASupersededPairWhenNothingIsReady(t *testing.T) {
	// The retained pair exists but the snapshot controller has not reported it
	// ready, so the claim has nothing usable and the superseded pair is all that
	// is left on the cluster.
	h := supersedableHarness(t, func(objects []runtime.Object) {
		snapshotName, _ := newestPairNames(t)
		unready := objectNamed(t, objects, snapshotName)
		setField(unready, false, "status", "readyToUse")
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if len(report.Readiness) != 1 || report.Readiness[0].Ready {
		t.Fatalf("Readiness = %+v, want the claim blocked without a ready pair", report.Readiness)
	}
	wantContains(t, report.Readiness[0].Reason, "no ready snapshot")
	wantNoDeletes(t, h)
	wantObjects(t, h, VolumeSnapshotGVR(), 2)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 2)
}
