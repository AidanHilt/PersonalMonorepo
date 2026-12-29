package decision

import (
	"context"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

func TestLivePairsReadsAReadyManagedPair(t *testing.T) {
	reference := backup(testBackup, testNow)
	snapshot, content := managedPair(t, testClaim, reference)
	reader := livePairReader(snapshot, content)

	name, err := reader.ReadyPair(context.Background(), testNamespace, testClaim, reference)
	if err != nil {
		t.Fatalf("ReadyPair = %v, want the ready pair accepted", err)
	}
	if name != snapshot.GetName() {
		t.Fatalf("snapshot = %q, want %q", name, snapshot.GetName())
	}
}

func TestLivePairsRefusesAMissingPair(t *testing.T) {
	reference := backup(testBackup, testNow)
	_, content := managedPair(t, testClaim, reference)

	// The content is there, the snapshot is not.
	if _, err := livePairReader(content).ReadyPair(
		context.Background(), testNamespace, testClaim, reference,
	); err == nil {
		t.Fatal("ReadyPair accepted a pair whose snapshot does not exist")
	} else if !strings.Contains(err.Error(), "does not exist") {
		t.Errorf("error %q does not name the missing object", err)
	}
}

func TestLivePairsRefusesAPairUnderAnotherClass(t *testing.T) {
	reference := backup(testBackup, testNow)
	snapshot, content := managedPair(t, testClaim, reference)
	reader := livePairReader(snapshot, content)
	reader.snapshotClass = "another-class"

	if _, err := reader.ReadyPair(
		context.Background(), testNamespace, testClaim, reference,
	); err == nil {
		t.Fatal("ReadyPair accepted a pair under another snapshot class")
	}
}

func TestLivePairsRefusesAnotherClaimsPair(t *testing.T) {
	reference := backup(testBackup, testNow)
	snapshot, content := managedPair(t, "another-claim", reference)

	if _, err := livePairReader(snapshot, content).ReadyPair(
		context.Background(), testNamespace, testClaim, reference,
	); err == nil {
		t.Fatal("ReadyPair accepted a pair prepared for another claim")
	}
}

func TestLivePairsRefusesAnUnreadyPair(t *testing.T) {
	reference := backup(testBackup, testNow)
	snapshot, content := managedPair(t, testClaim, reference)
	if err := unstructured.SetNestedField(snapshot.Object, false, "status", "readyToUse"); err != nil {
		t.Fatalf("marking the snapshot unready: %v", err)
	}

	if _, err := livePairReader(snapshot, content).ReadyPair(
		context.Background(), testNamespace, testClaim, reference,
	); err == nil {
		t.Fatal("ReadyPair accepted an unready pair")
	}
}

func TestLivePairsRefusesAContentNamingAnotherBackup(t *testing.T) {
	reference := backup(testBackup, testNow)
	snapshot, content := managedPair(t, testClaim, reference)
	if err := unstructured.SetNestedField(
		content.Object, "bak://"+testVolume+"/"+olderBackup, "spec", "source", "snapshotHandle",
	); err != nil {
		t.Fatalf("changing the snapshot handle: %v", err)
	}

	if _, err := livePairReader(snapshot, content).ReadyPair(
		context.Background(), testNamespace, testClaim, reference,
	); err == nil {
		t.Fatal("ReadyPair accepted a content naming another backup")
	}
}
