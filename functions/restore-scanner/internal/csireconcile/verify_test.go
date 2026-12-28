package csireconcile

import (
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

// verifyClaim is the claim every verification fixture belongs to.
var verifyClaim = claimRef{namespace: testNamespace, name: "data"}

// verifyBackup is the reference every verification fixture restores from.
var verifyBackup = testBackup(testVolume, testBackupName, 12)

// verifySource is RestoreSource with the standard fixture's environment and class.
func verifySource(snapshot, content *unstructured.Unstructured) error {
	return RestoreSource(
		testEnvironment, testClass, verifyClaim.namespace, verifyClaim.name,
		verifyBackup, snapshot, content,
	)
}

func TestRestoreSourceAcceptsTheReadyManagedPair(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	if err := verifySource(snapshot, content); err != nil {
		t.Fatalf("RestoreSource = %v, want the ready managed pair accepted", err)
	}
}

func TestRestoreSourceRejectsAPairUnderOtherNames(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	snapshot.SetName(snapshot.GetName() + "-copy")
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a pair stored under other names")
	} else if !strings.Contains(err.Error(), "want") {
		t.Errorf("error %q does not name the expected pair", err)
	}
}

func TestRestoreSourceRejectsANilPair(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	for _, testCase := range []struct {
		name     string
		snapshot *unstructured.Unstructured
		content  *unstructured.Unstructured
	}{
		{"no snapshot", nil, content},
		{"no content", snapshot, nil},
	} {
		if err := verifySource(testCase.snapshot, testCase.content); err == nil {
			t.Errorf("%s: RestoreSource accepted an incomplete pair", testCase.name)
		}
	}
}

func TestRestoreSourceRejectsAnotherEnvironmentsPair(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	content.SetLabels(map[string]string{EnvironmentLabel: "other"})
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a content prepared for another environment")
	}
}

func TestRestoreSourceRejectsAnotherClaimsPair(t *testing.T) {
	other := claimRef{namespace: testNamespace, name: "other"}
	snapshot, content := readyPair(t, other, verifyBackup, "verify")
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a pair prepared for another claim")
	}
}

func TestRestoreSourceRejectsAContentThatIsNotRetained(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	if err := unstructured.SetNestedField(
		content.Object, "Delete", "spec", "deletionPolicy",
	); err != nil {
		t.Fatalf("changing the deletion policy: %v", err)
	}
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a content whose deletion policy is not Retain")
	}
}

func TestRestoreSourceRejectsAnotherDriversContent(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	if err := unstructured.SetNestedField(content.Object, "other.csi.example", "spec", "driver"); err != nil {
		t.Fatalf("changing the driver: %v", err)
	}
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a content another driver would serve")
	}
}

func TestRestoreSourceRejectsAnotherBackupsContent(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	other := SnapshotHandle(verifyBackup.VolumeName, "backup-22222222")
	if err := unstructured.SetNestedField(content.Object, other, "spec", "source", "snapshotHandle"); err != nil {
		t.Fatalf("changing the snapshot handle: %v", err)
	}
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a content naming another backup")
	}
}

func TestRestoreSourceRejectsAnotherClass(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	for _, object := range []*unstructured.Unstructured{snapshot, content} {
		if err := unstructured.SetNestedField(
			object.Object, "another-class", "spec", "volumeSnapshotClassName",
		); err != nil {
			t.Fatalf("changing the class on %s: %v", object.GetName(), err)
		}
	}
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a pair under another snapshot class")
	}
}

func TestRestoreSourceRejectsAnUnboundSnapshot(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	unstructured.RemoveNestedField(snapshot.Object, "status", "boundVolumeSnapshotContentName")
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a snapshot bound to no content")
	}
}

func TestRestoreSourceRejectsASnapshotBoundElsewhere(t *testing.T) {
	snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
	if err := unstructured.SetNestedField(
		snapshot.Object, "some-other-content", "status", "boundVolumeSnapshotContentName",
	); err != nil {
		t.Fatalf("rebinding the snapshot: %v", err)
	}
	if err := verifySource(snapshot, content); err == nil {
		t.Fatal("RestoreSource accepted a snapshot bound to another content")
	}
}

func TestRestoreSourceRejectsAnUnreadyPair(t *testing.T) {
	for _, testCase := range []struct {
		name   string
		marker func(*unstructured.Unstructured)
	}{
		{"content not ready", func(content *unstructured.Unstructured) {
			_ = unstructured.SetNestedField(content.Object, false, "status", "readyToUse")
		}},
		{"snapshot not ready", func(*unstructured.Unstructured) {}},
	} {
		snapshot, content := readyPair(t, verifyClaim, verifyBackup, "verify")
		if testCase.name == "snapshot not ready" {
			if err := unstructured.SetNestedField(snapshot.Object, false, "status", "readyToUse"); err != nil {
				t.Fatalf("marking the snapshot unready: %v", err)
			}
		} else {
			testCase.marker(content)
		}
		if err := verifySource(snapshot, content); err == nil {
			t.Errorf("%s: RestoreSource accepted an unready pair", testCase.name)
		}
	}
}
