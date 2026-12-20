package csireconcile

import (
	"context"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
)

func TestSnapshotHandle(t *testing.T) {
	got := SnapshotHandle(testVolume, testBackupName)
	want := "bak://" + testVolume + "/" + testBackupName
	if got != want {
		t.Fatalf("SnapshotHandle() = %q, want %q", got, want)
	}
}

func TestSnapshotNames(t *testing.T) {
	backup := testBackup(testVolume, testBackupName, 3)
	snapshotName, contentName := SnapshotNames(testEnvironment, testNamespace, "data", backup)

	if snapshotName == contentName {
		t.Fatalf("snapshot and content share the name %q", snapshotName)
	}
	if contentName != snapshotName+"-content" {
		t.Fatalf("content name = %q, want it derived from %q", contentName, snapshotName)
	}
	again, againContent := SnapshotNames(testEnvironment, testNamespace, "data", backup)
	if again != snapshotName || againContent != contentName {
		t.Fatalf("SnapshotNames() is not stable: %q/%q then %q/%q",
			snapshotName, contentName, again, againContent)
	}

	// Every part of the identity has to move the name, or two different backups
	// would share one pair of objects.
	names := func(environment, namespace, claim string, ref restoreindex.Backup) [2]string {
		snapshot, content := SnapshotNames(environment, namespace, claim, ref)
		return [2]string{snapshot, content}
	}
	different := map[string][2]string{
		"environment": names("production", testNamespace, "data", backup),
		"namespace":   names(testEnvironment, "media", "data", backup),
		"claim":       names(testEnvironment, testNamespace, "other", backup),
		"volume":      names(testEnvironment, testNamespace, "data", testBackup(olderVolume, testBackupName, 3)),
		"backup":      names(testEnvironment, testNamespace, "data", testBackup(testVolume, olderBackupName, 3)),
	}
	for part, names := range different {
		if names[0] == snapshotName {
			t.Errorf("changing the %s kept the snapshot name %q", part, snapshotName)
		}
	}

	// A long, oddly cased claim name still yields a name a resource can carry.
	long := "a-very-long-claim-name-that-goes-on-and-on-forever-and-ever"
	longSnapshot, longContent := SnapshotNames(testEnvironment, testNamespace, long, backup)
	for _, name := range []string{longSnapshot, longContent} {
		if len(name) > 253 {
			t.Errorf("generated name %q is longer than 253 characters", name)
		}
		if name[0] != 'r' {
			t.Errorf("generated name %q does not start with a letter", name)
		}
	}
}

func TestVolumeSnapshotContentObject(t *testing.T) {
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshotName, contentName := SnapshotNames(testEnvironment, claim.namespace, claim.name, backup)
	content := volumeSnapshotContent(testConfig(), claim, backup, snapshotName, contentName)

	if content.GetName() != contentName || content.GetNamespace() != "" {
		t.Fatalf("content = %s/%s, want the cluster-scoped object named %q",
			content.GetNamespace(), content.GetName(), contentName)
	}
	if content.GetKind() != "VolumeSnapshotContent" {
		t.Fatalf("kind = %q", content.GetKind())
	}
	handle, _, _ := unstructured.NestedString(content.Object, "spec", "source", "snapshotHandle")
	if handle != SnapshotHandle(testVolume, testBackupName) {
		t.Fatalf("snapshot handle = %q", handle)
	}
	policy, _, _ := unstructured.NestedString(content.Object, "spec", "deletionPolicy")
	if policy != SnapshotRetainPolicy {
		t.Fatalf("deletion policy = %q", policy)
	}
	class, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotClassName")
	if class != testClass {
		t.Fatalf("snapshot class = %q, want %q", class, testClass)
	}
	namespace, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotRef", "namespace")
	name, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotRef", "name")
	if namespace != claim.namespace || name != snapshotName {
		t.Fatalf("content references %s/%s, want %s/%s", namespace, name, claim.namespace, snapshotName)
	}
	if want := backup.CreatedAt.Format("2006-01-02T15:04:05Z07:00"); content.GetAnnotations()[BackupCreatedAtAnnotation] != want {
		t.Fatalf("backup creation annotation = %q, want %q",
			content.GetAnnotations()[BackupCreatedAtAnnotation], want)
	}
}

func TestVolumeSnapshotObject(t *testing.T) {
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshotName, contentName := SnapshotNames(testEnvironment, claim.namespace, claim.name, backup)
	snapshot := volumeSnapshot(testConfig(), claim, backup, snapshotName, contentName)

	if snapshot.GetName() != snapshotName || snapshot.GetNamespace() != claim.namespace {
		t.Fatalf("snapshot = %s/%s, want %s/%s",
			snapshot.GetNamespace(), snapshot.GetName(), claim.namespace, snapshotName)
	}
	source, _, _ := unstructured.NestedString(snapshot.Object, "spec", "source", "volumeSnapshotContentName")
	if source != contentName {
		t.Fatalf("snapshot source = %q, want %q", source, contentName)
	}
	class, _, _ := unstructured.NestedString(snapshot.Object, "spec", "volumeSnapshotClassName")
	if class != testClass {
		t.Fatalf("snapshot class = %q, want %q", class, testClass)
	}
	if _, found, _ := unstructured.NestedMap(snapshot.Object, "spec", "source", "persistentVolumeClaimName"); found {
		t.Fatal("snapshot names a claim as its source, want pre-provisioned content only")
	}
}

func TestContentMismatch(t *testing.T) {
	cfg := testConfig()
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshotName, contentName := SnapshotNames(cfg.Environment, claim.namespace, claim.name, backup)
	valid := volumeSnapshotContent(cfg, claim, backup, snapshotName, contentName)

	tests := []struct {
		name   string
		mutate func(object *unstructured.Unstructured)
		want   string
	}{
		{name: "a valid object", mutate: func(*unstructured.Unstructured) {}},
		{
			name: "another environment's object",
			mutate: func(object *unstructured.Unstructured) {
				object.SetLabels(withLabel(object.GetLabels(), EnvironmentLabel, "production"))
			},
			want: "label " + EnvironmentLabel,
		},
		{
			name: "another claim's object",
			mutate: func(object *unstructured.Unstructured) {
				object.SetLabels(withLabel(object.GetLabels(), ClaimLabel, "other"))
			},
			want: "label " + ClaimLabel,
		},
		{
			name: "another backup's object",
			mutate: func(object *unstructured.Unstructured) {
				object.SetLabels(withLabel(object.GetLabels(), BackupLabel, olderBackupName))
			},
			want: "label " + BackupLabel,
		},
		{
			name: "not marked as managed",
			mutate: func(object *unstructured.Unstructured) {
				object.SetLabels(withLabel(object.GetLabels(), ManagedLabel, ""))
			},
			want: "label " + ManagedLabel,
		},
		{
			name: "another source volume",
			mutate: func(object *unstructured.Unstructured) {
				object.SetAnnotations(map[string]string{
					SourceVolumeAnnotation: olderVolume,
				})
			},
			want: SourceVolumeAnnotation,
		},
		{
			name: "another driver",
			mutate: func(object *unstructured.Unstructured) {
				setField(object, "ebs.csi.aws.com", "spec", "driver")
			},
			want: "driver",
		},
		{
			name: "a deletion policy that would delete the backup",
			mutate: func(object *unstructured.Unstructured) {
				setField(object, "Delete", "spec", "deletionPolicy")
			},
			want: "deletion policy",
		},
		{
			name: "another snapshot handle",
			mutate: func(object *unstructured.Unstructured) {
				setField(object, SnapshotHandle(olderVolume, olderBackupName), "spec", "source", "snapshotHandle")
			},
			want: "snapshot handle",
		},
		{
			name: "another snapshot reference",
			mutate: func(object *unstructured.Unstructured) {
				setField(object, "elsewhere", "spec", "volumeSnapshotRef", "name")
			},
			want: "references snapshot",
		},
		{
			name: "another snapshot class",
			mutate: func(object *unstructured.Unstructured) {
				setField(object, "other-class", "spec", "volumeSnapshotClassName")
			},
			want: "snapshot class",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			object := valid.DeepCopy()
			tc.mutate(object)
			got := contentMismatch(cfg, claim, backup, snapshotName, object)
			if tc.want == "" {
				if got != "" {
					t.Fatalf("contentMismatch() = %q, want it accepted", got)
				}
				return
			}
			wantContains(t, got, tc.want)
		})
	}
}

func TestSnapshotMismatch(t *testing.T) {
	cfg := testConfig()
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshotName, contentName := SnapshotNames(cfg.Environment, claim.namespace, claim.name, backup)
	valid := volumeSnapshot(cfg, claim, backup, snapshotName, contentName)

	tests := []struct {
		name   string
		mutate func(object *unstructured.Unstructured)
		want   string
	}{
		{name: "a valid object", mutate: func(*unstructured.Unstructured) {}},
		{
			name: "bound to another content",
			mutate: func(object *unstructured.Unstructured) {
				setField(object, "other-content", "spec", "source", "volumeSnapshotContentName")
			},
			want: "bound to content",
		},
		{
			name: "another snapshot class",
			mutate: func(object *unstructured.Unstructured) {
				setField(object, "other-class", "spec", "volumeSnapshotClassName")
			},
			want: "snapshot class",
		},
		{
			name: "another claim's object",
			mutate: func(object *unstructured.Unstructured) {
				object.SetLabels(withLabel(object.GetLabels(), ClaimLabel, "other"))
			},
			want: "label " + ClaimLabel,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			object := valid.DeepCopy()
			tc.mutate(object)
			got := snapshotMismatch(cfg, claim, backup, contentName, object)
			if tc.want == "" {
				if got != "" {
					t.Fatalf("snapshotMismatch() = %q, want it accepted", got)
				}
				return
			}
			wantContains(t, got, tc.want)
		})
	}
}

func TestPairReadiness(t *testing.T) {
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshot, content := readyPair(t, claim, backup, "one")

	if ready, reason := pairReadiness(snapshot, content); !ready {
		t.Fatalf("pairReadiness() = %v (%s), want the ready pair accepted", ready, reason)
	}

	unreadyContent := content.DeepCopy()
	setField(unreadyContent, false, "status", "readyToUse")
	if ready, reason := pairReadiness(snapshot, unreadyContent); ready {
		t.Fatalf("pairReadiness() = true, want %q", reason)
	}

	unreadySnapshot := snapshot.DeepCopy()
	setField(unreadySnapshot, false, "status", "readyToUse")
	if ready, reason := pairReadiness(unreadySnapshot, content); ready {
		t.Fatalf("pairReadiness() = true, want %q", reason)
	}

	misbound := snapshot.DeepCopy()
	setField(misbound, "other-content", "status", "boundVolumeSnapshotContentName")
	if ready, reason := pairReadiness(misbound, content); ready {
		t.Fatalf("pairReadiness() = true, want %q", reason)
	}

	// The snapshot's own binding is what admission leans on, so a pair whose
	// binding says nothing is not ready.
	denied := func(pair, content *unstructured.Unstructured, want string) {
		t.Helper()
		ready, reason := pairReadiness(pair, content)
		if ready {
			t.Fatalf("pairReadiness() = true (%s), want the pair denied", reason)
		}
		wantContains(t, reason, want)
	}

	unbound := snapshot.DeepCopy()
	unstructured.RemoveNestedField(unbound.Object, "status", "boundVolumeSnapshotContentName")
	denied(unbound, content, "bound to no content")

	empty := snapshot.DeepCopy()
	setField(empty, "", "status", "boundVolumeSnapshotContentName")
	denied(empty, content, "bound to no content")

	// A binding that is not a name at all is reported rather than read as absent.
	malformed := snapshot.DeepCopy()
	setField(malformed, []any{"other-content"}, "status", "boundVolumeSnapshotContentName")
	denied(malformed, content, "cannot be read")

	noStatus := snapshot.DeepCopy()
	unstructured.RemoveNestedField(noStatus.Object, "status")
	denied(noStatus, content, "bound to no content")
}

func TestEnsurePairCreatesBothObjects(t *testing.T) {
	h := newHarness(t, options{})
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshotName, contentName := SnapshotNames(testEnvironment, claim.namespace, claim.name, backup)

	created, ready, reason, err := h.reconciler.ensurePair(
		context.Background(), claim, backup, snapshotName, contentName,
	)
	if err != nil {
		t.Fatalf("ensurePair: %v", err)
	}
	if created != 2 {
		t.Fatalf("created = %d, want both objects", created)
	}
	if ready {
		t.Fatal("ready = true, want a fresh pair waiting for the snapshot controller")
	}
	wantContains(t, reason, "not reported it ready")
	getObject(t, h, VolumeSnapshotGVR(), claim.namespace, snapshotName)
	getObject(t, h, VolumeSnapshotContentGVR(), "", contentName)
}

func TestEnsurePairKeepsAValidPair(t *testing.T) {
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshot, content := readyPair(t, claim, backup, "one")
	h := newHarness(t, options{dynamicObjects: []runtime.Object{snapshot, content}})

	created, ready, reason, err := h.reconciler.ensurePair(
		context.Background(), claim, backup, snapshot.GetName(), content.GetName(),
	)
	if err != nil {
		t.Fatalf("ensurePair: %v", err)
	}
	if created != 0 {
		t.Fatalf("created = %d, want an existing pair left alone", created)
	}
	if !ready {
		t.Fatalf("ready = false (%s), want the ready pair reused", reason)
	}
}

func TestEnsurePairRefusesAForeignObject(t *testing.T) {
	claim := claimRef{namespace: testNamespace, name: "data"}
	backup := testBackup(testVolume, testBackupName, 3)
	snapshotName, contentName := SnapshotNames(testEnvironment, claim.namespace, claim.name, backup)

	foreign := volumeSnapshotContent(testConfig(), claim, backup, snapshotName, contentName)
	setField(foreign, "Delete", "spec", "deletionPolicy")
	h := newHarness(t, options{dynamicObjects: []runtime.Object{foreign}})

	created, ready, reason, err := h.reconciler.ensurePair(
		context.Background(), claim, backup, snapshotName, contentName,
	)
	if err != nil {
		t.Fatalf("ensurePair: %v", err)
	}
	if created != 0 || ready {
		t.Fatalf("created = %d, ready = %v, want the foreign object left alone", created, ready)
	}
	wantContains(t, reason, "is not this backup's managed object")
	wantContains(t, reason, "deletion policy")

	// The object it refused to adopt is untouched, and nothing was pointed at it.
	policy, _, _ := unstructured.NestedString(
		getObject(t, h, VolumeSnapshotContentGVR(), "", contentName).Object,
		"spec", "deletionPolicy",
	)
	if policy != "Delete" {
		t.Fatalf("deletion policy = %q, want the foreign object unmodified", policy)
	}
	wantObjects(t, h, VolumeSnapshotGVR(), 0)
}

func TestSelectRestorable(t *testing.T) {
	newest := testBackup(testVolume, testBackupName, 3)
	older := testBackup(testVolume, olderBackupName, 1)
	bothReady := map[backupID]bool{backupIDOf(newest): true, backupIDOf(older): true}

	tests := []struct {
		name     string
		backups  []restoreindex.Backup
		ready    map[backupID]bool
		presence func(*fakePresence)
		want     string
		wantWhy  string
	}{
		{
			name:     "the newest present and ready backup is selected",
			backups:  []restoreindex.Backup{newest, older},
			ready:    bothReady,
			presence: func(p *fakePresence) { p.present(testVolume, testBackupName) },
			want:     testBackupName,
		},
		{
			name:     "an unready newest denies rather than falling back",
			backups:  []restoreindex.Backup{newest, older},
			ready:    map[backupID]bool{backupIDOf(older): true},
			presence: func(p *fakePresence) { p.present(testVolume, testBackupName) },
			wantWhy:  "no ready snapshot",
		},
		{
			name:     "an unreachable newest denies",
			backups:  []restoreindex.Backup{newest, older},
			ready:    bothReady,
			presence: func(p *fakePresence) { p.unknown(testVolume, testBackupName) },
			wantWhy:  "presence is unknown",
		},
		{
			name:     "a missing newest falls back to an older one",
			backups:  []restoreindex.Backup{newest, older},
			ready:    bothReady,
			presence: func(p *fakePresence) { p.present(testVolume, olderBackupName) },
			want:     olderBackupName,
		},
		{
			name:     "every candidate missing denies",
			backups:  []restoreindex.Backup{newest, older},
			ready:    bothReady,
			presence: func(*fakePresence) {},
			wantWhy:  "no metadata",
		},
		{
			name:    "no recorded backup denies",
			backups: nil,
			wantWhy: "records no completed backup",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t, options{})
			if tc.presence != nil {
				tc.presence(h.presence)
			}
			record := restoreindex.ClaimRecord{
				Namespace:     testNamespace,
				Claim:         "data",
				SourceVolumes: []string{testVolume},
				Backups:       tc.backups,
			}
			selected, reason := h.reconciler.selectRestorable(context.Background(), record, tc.ready)
			if tc.want == "" {
				if selected != nil {
					t.Fatalf("selected = %+v, want the claim denied", selected)
				}
				wantContains(t, reason, tc.wantWhy)
				return
			}
			if selected == nil {
				t.Fatalf("selected = nil (%s), want %s", reason, tc.want)
			}
			if selected.BackupName != tc.want {
				t.Fatalf("selected = %s, want %s", selected.BackupName, tc.want)
			}
		})
	}
}

// setField sets one field of an unstructured object, failing the test when it
// cannot.
func setField(object *unstructured.Unstructured, value any, fields ...string) {
	if err := unstructured.SetNestedField(object.Object, value, fields...); err != nil {
		panic(err)
	}
}

// withLabel is labels with one value set.
func withLabel(labels map[string]string, name, value string) map[string]string {
	out := make(map[string]string, len(labels)+1)
	for key, current := range labels {
		out[key] = current
	}
	out[name] = value
	return out
}
