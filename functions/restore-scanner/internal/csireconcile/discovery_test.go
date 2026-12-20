package csireconcile

import (
	"context"
	"errors"
	"testing"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	k8stesting "k8s.io/client-go/testing"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
)

func TestBackupRecordOf(t *testing.T) {
	record := backupRecordOf(testBackupObject(t, testBackupName, testVolume, backupStateCompleted, testTime(3)))
	if record.Name != testBackupName {
		t.Errorf("Name = %q, want %q", record.Name, testBackupName)
	}
	if record.BackupName != testBackupName {
		t.Errorf("BackupName = %q, want the backup-name label", record.BackupName)
	}
	if record.VolumeName != testVolume || record.VolumeLabel != testVolume {
		t.Errorf("volume = %q/%q, want both %q", record.VolumeName, record.VolumeLabel, testVolume)
	}
	if record.State != backupStateCompleted {
		t.Errorf("State = %q, want %q", record.State, backupStateCompleted)
	}
	if !record.CreatedAt.Equal(testTime(3)) {
		t.Errorf("CreatedAt = %s, want %s", record.CreatedAt, testTime(3))
	}

	// A CR with no labels at all still yields a usable record whose names fall
	// back to the CR's own name.
	sparse := backupRecordOf(&unstructured.Unstructured{Object: map[string]any{
		"metadata": map[string]any{"name": testBackupName},
	}})
	if sparse.backupName() != testBackupName {
		t.Errorf("backupName() = %q, want the CR's name", sparse.backupName())
	}
	if !sparse.CreatedAt.IsZero() {
		t.Errorf("CreatedAt = %s, want zero for a CR with no timestamp", sparse.CreatedAt)
	}
	if _, err := sparse.volume(); err == nil {
		t.Error("volume() = nil, want an error for a CR that names no volume")
	}
}

func TestBackupRecordVolume(t *testing.T) {
	tests := []struct {
		name   string
		record backupRecord
		want   string
		wantOK bool
	}{
		{
			name:   "status wins when it is the only one",
			record: backupRecord{VolumeName: testVolume},
			want:   testVolume,
			wantOK: true,
		},
		{
			name:   "the label stands in for a missing status",
			record: backupRecord{VolumeLabel: testVolume},
			want:   testVolume,
			wantOK: true,
		},
		{
			name:   "two agreeing identities are one identity",
			record: backupRecord{VolumeName: testVolume, VolumeLabel: testVolume},
			want:   testVolume,
			wantOK: true,
		},
		{
			name:   "two contradicting identities are ambiguous",
			record: backupRecord{VolumeName: testVolume, VolumeLabel: olderVolume},
		},
		{
			name:   "no identity at all",
			record: backupRecord{},
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, err := tc.record.volume()
			if tc.wantOK && err != nil {
				t.Fatalf("volume() = %v, want %q", err, tc.want)
			}
			if !tc.wantOK && err == nil {
				t.Fatalf("volume() = %q, want an error", got)
			}
			if got != tc.want {
				t.Fatalf("volume() = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestGroupBackups(t *testing.T) {
	records := []backupRecord{
		{
			Name:       testBackupName,
			VolumeName: testVolume,
			State:      backupStateCompleted,
			CreatedAt:  testTime(3),
		},
		{
			// The same reference seen twice adds nothing.
			Name:       testBackupName,
			VolumeName: testVolume,
			State:      backupStateCompleted,
			CreatedAt:  testTime(3),
		},
		{
			// An in-flight backup is never a restore source.
			Name:       "backup-inflight",
			VolumeName: testVolume,
			State:      "InProgress",
			CreatedAt:  testTime(4),
		},
		{
			Name:        olderBackupName,
			VolumeLabel: olderVolume,
			State:       backupStateCompleted,
			CreatedAt:   testTime(1),
		},
	}

	byVolume, err := groupBackups(records)
	if err != nil {
		t.Fatalf("groupBackups: %v", err)
	}
	if len(byVolume[testVolume]) != 1 {
		t.Fatalf("volumes[%s] = %+v, want only the completed backup", testVolume, byVolume[testVolume])
	}
	if byVolume[testVolume][0].BackupName != testBackupName {
		t.Fatalf("volume %s = %+v, want %s", testVolume, byVolume[testVolume], testBackupName)
	}
	if len(byVolume[olderVolume]) != 1 || byVolume[olderVolume][0].VolumeName != olderVolume {
		t.Fatalf("volume %s = %+v, want the label's volume used", olderVolume, byVolume[olderVolume])
	}
}

func TestGroupBackupsReportsACompletedBackupItCannotRead(t *testing.T) {
	tests := []struct {
		name   string
		record backupRecord
		want   string
	}{
		{
			name:   "no volume",
			record: backupRecord{Name: testBackupName, State: backupStateCompleted, CreatedAt: testTime(1)},
			want:   "no volume",
		},
		{
			name: "contradicting volumes",
			record: backupRecord{
				Name:        testBackupName,
				VolumeName:  testVolume,
				VolumeLabel: olderVolume,
				State:       backupStateCompleted,
				CreatedAt:   testTime(1),
			},
			want: "names volume",
		},
		{
			name:   "no creation time",
			record: backupRecord{Name: testBackupName, VolumeName: testVolume, State: backupStateCompleted},
			want:   "creation time",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, err := groupBackups([]backupRecord{tc.record})
			if err == nil {
				t.Fatal("groupBackups = nil, want the unreadable record reported")
			}
			wantContains(t, err.Error(), tc.want)
		})
	}
}

func TestObservationsRetainEveryGeneration(t *testing.T) {
	index, err := restoreindex.Merge(restoreindex.Empty(testEnvironment), []restoreindex.Observation{
		claimObservation(testNamespace, "data", testClaimUID, testVolume, []string{olderVolume, testVolume},
			testBackup(testVolume, testBackupName, 3)),
	})
	if err != nil {
		t.Fatalf("staging the index: %v", err)
	}
	h := newHarness(t, options{})

	// Nothing is bound any more, so every generation comes from the record.
	observations, err := h.reconciler.observations(index, nil, []backupRecord{{
		Name:       olderBackupName,
		VolumeName: olderVolume,
		State:      backupStateCompleted,
		CreatedAt:  testTime(1),
	}})
	if err != nil {
		t.Fatalf("observations: %v", err)
	}
	if len(observations) != 1 {
		t.Fatalf("observations = %+v, want one", observations)
	}
	if len(observations[0].Volumes) != 2 {
		t.Fatalf("observation = %+v, want both generations", observations[0])
	}
	if observations[0].SourceVolume != testVolume {
		t.Fatalf("SourceVolume = %q, want the record's current generation kept",
			observations[0].SourceVolume)
	}
	if len(observations[0].Backups) != 1 || observations[0].Backups[0].BackupName != olderBackupName {
		t.Fatalf("observation = %+v, want the backup of the superseded generation", observations[0])
	}
}

func TestObservationsRejectAGenerationAnotherClaimIsBoundTo(t *testing.T) {
	index, err := restoreindex.Merge(restoreindex.Empty(testEnvironment), []restoreindex.Observation{
		claimObservation(testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			testBackup(testVolume, testBackupName, 3)),
	})
	if err != nil {
		t.Fatalf("staging the index: %v", err)
	}
	h := newHarness(t, options{})
	// The volume that record names is bound by a different claim now.
	claims := []boundClaim{{
		namespace: "media", name: "other", uid: "uid-other", volume: testVolume,
	}}

	observations, err := h.reconciler.observations(index, claims, []backupRecord{{
		Name:       olderBackupName,
		VolumeName: testVolume,
		State:      backupStateCompleted,
		CreatedAt:  testTime(1),
	}})
	if err == nil {
		t.Fatalf("observations = %+v, want the recorded generation's new owner reported", observations)
	}
	wantContains(t, err.Error(), "bound to media/other")
	wantContains(t, err.Error(), "cannot be attributed")
}

func TestRecordedGenerationsRejectsAConflictOnlyTheMergeShows(t *testing.T) {
	// Two observations that each look attributable on their own still cannot both
	// name one generation, so the document a merge produces is what is checked.
	merged, err := restoreindex.Merge(restoreindex.Empty(testEnvironment), []restoreindex.Observation{
		claimObservation(testNamespace, "data", testClaimUID, testVolume, []string{testVolume}),
		claimObservation(testNamespace, "archive", "uid-archive", testVolume, []string{testVolume}),
	})
	if err != nil {
		t.Fatalf("merging the observations: %v", err)
	}

	err = recordedGenerations(merged)
	if err == nil {
		t.Fatal("recordedGenerations = nil, want the merged document's shared generation reported")
	}
	wantContains(t, err.Error(), "recorded for 2 claims")
	wantContains(t, err.Error(), "cannot be attributed")
}

func TestObservationsReportAnAmbiguousVolume(t *testing.T) {
	h := newHarness(t, options{})
	claims := []boundClaim{
		{namespace: "media", name: "one", uid: "uid-one", volume: testVolume},
		{namespace: "media", name: "two", uid: "uid-two", volume: testVolume},
	}

	_, err := h.reconciler.observations(restoreindex.Empty(testEnvironment), claims, nil)
	if err == nil {
		t.Fatal("observations = nil, want an ambiguous volume reported")
	}
	wantContains(t, err.Error(), "cannot be attributed")
}

func TestDiscoverBackupsFallsBackToTheNextAPIVersion(t *testing.T) {
	backup := testBackupObject(t, testBackupName, testVolume, backupStateCompleted, testTime(3))
	backup.SetAPIVersion(longhornGroup + "/v1beta1")
	h := newHarness(t, options{dynamicObjects: []runtime.Object{backup}})
	h.dynamic.PrependReactor("list", backupsResource, func(action k8stesting.Action) (bool, runtime.Object, error) {
		if action.GetResource().Version != "v1beta2" {
			return false, nil, nil
		}
		return true, nil, errors.New("the v1beta2 CRD is not served")
	})

	records, err := h.reconciler.discoverBackups(context.Background())
	if err != nil {
		t.Fatalf("discoverBackups: %v", err)
	}
	if len(records) != 1 || records[0].Name != testBackupName {
		t.Fatalf("records = %+v, want the backup served under v1beta1", records)
	}
}

func TestDiscoverClaimsSkipsWhatIsNotBoundThroughLonghorn(t *testing.T) {
	h := newHarness(t, options{
		kubeObjects: []runtime.Object{
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
			testClaimObject(testNamespace, "unbound", "uid-unbound", ""),
		},
	})

	claims, err := h.reconciler.discoverClaims(context.Background())
	if err != nil {
		t.Fatalf("discoverClaims: %v", err)
	}
	if len(claims) != 1 {
		t.Fatalf("claims = %+v, want only the bound claim", claims)
	}
	if claims[0].uid != testClaimUID || claims[0].volume != testVolume {
		t.Fatalf("claim = %+v, want the claim's identity and generation", claims[0])
	}
}

func TestGroupBackupsReportsAConflictingDuplicate(t *testing.T) {
	records := []backupRecord{
		{
			Name:       testBackupName,
			VolumeName: testVolume,
			State:      backupStateCompleted,
			CreatedAt:  testTime(3),
		},
		{
			// A second CR for the same backupstore reference, dated differently: the
			// two cannot both be the backup's creation time.
			Name:       "backup-other",
			BackupName: testBackupName,
			VolumeName: testVolume,
			State:      backupStateCompleted,
			CreatedAt:  testTime(1),
		},
	}

	byVolume, err := groupBackups(records)
	if err == nil {
		t.Fatalf("groupBackups = %+v, want the conflicting duplicate reported", byVolume)
	}
	wantContains(t, err.Error(), "is recorded at both")
	if len(byVolume[testVolume]) != 1 {
		t.Fatalf("volume %s = %+v, want one reference kept", testVolume, byVolume[testVolume])
	}
}

func TestDiscoverClaimsSkipsAClaimBoundThroughAnotherDriver(t *testing.T) {
	h := newHarness(t, options{
		kubeObjects: []runtime.Object{
			testOtherVolumeObject("pv-other", "ebs.csi.aws.com"),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-other"),
		},
	})

	claims, err := h.reconciler.discoverClaims(context.Background())
	if err != nil {
		t.Fatalf("discoverClaims: %v", err)
	}
	if len(claims) != 0 {
		t.Fatalf("claims = %+v, want a volume carrying no Longhorn backup skipped", claims)
	}
}

func TestDiscoverClaimsReportsWhatItCannotMatch(t *testing.T) {
	tests := []struct {
		name    string
		objects func() []runtime.Object
		want    string
	}{
		{
			name: "a claim naming a volume the volume list does not hold",
			objects: func() []runtime.Object {
				return []runtime.Object{
					testClaimObject(testNamespace, "data", testClaimUID, "pv-gone"),
				}
			},
			want: "the volume list does not hold",
		},
		{
			name: "a volume bound to another creation of the claim's name",
			objects: func() []runtime.Object {
				return []runtime.Object{
					testVolumeObject("pv-data", testVolume, testNamespace, "data", "uid-previous"),
					testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
				}
			},
			want: "is bound to",
		},
		{
			name: "a volume bound to another claim",
			objects: func() []runtime.Object {
				return []runtime.Object{
					testVolumeObject("pv-data", testVolume, "media", "other", "uid-other"),
					testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
				}
			},
			want: "is bound to",
		},
		{
			name: "a volume that records no claim",
			objects: func() []runtime.Object {
				volume := testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID)
				volume.Spec.ClaimRef = nil
				return []runtime.Object{
					volume,
					testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
				}
			},
			want: "records no claim reference",
		},
		{
			name: "a claim that names a volume without being bound",
			objects: func() []runtime.Object {
				claim := testClaimObject(testNamespace, "data", testClaimUID, "pv-data")
				claim.Status.Phase = corev1.ClaimPending
				return []runtime.Object{
					testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
					claim,
				}
			},
			want: "its binding cannot be read",
		},
		{
			name: "a claim the cluster gave no uid",
			objects: func() []runtime.Object {
				return []runtime.Object{
					testVolumeObject("pv-data", testVolume, testNamespace, "data", ""),
					testClaimObject(testNamespace, "data", "", "pv-data"),
				}
			},
			want: "carries no uid",
		},
		{
			name: "a Longhorn volume with no volume handle",
			objects: func() []runtime.Object {
				return []runtime.Object{
					testVolumeObject("pv-data", "", testNamespace, "data", testClaimUID),
					testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
				}
			},
			want: "records no CSI volume handle",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t, options{kubeObjects: tc.objects()})

			claims, err := h.reconciler.discoverClaims(context.Background())
			if err == nil {
				t.Fatalf("discoverClaims = %+v, want the mismatch reported", claims)
			}
			wantContains(t, err.Error(), tc.want)
			if len(claims) != 0 {
				t.Fatalf("claims = %+v, want nothing bound on an inconsistent read", claims)
			}
		})
	}
}

func TestRunRefusesToWriteAStaleBinding(t *testing.T) {
	// Two reads that are not atomic: the claim list holds a claim bound through
	// pv-data, while the volume list still names another creation of that name.
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testVolumeObject("pv-data", testVolume, testNamespace, "data", "uid-previous"),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want the mismatch to stop the run", report)
	}
	wantContains(t, err.Error(), "is bound to")
	wantNoWrite(t, store)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestObservationsReportAGenerationRecordedForTwoClaims(t *testing.T) {
	index, err := restoreindex.Merge(restoreindex.Empty(testEnvironment), []restoreindex.Observation{
		claimObservation(testNamespace, "data", testClaimUID, testVolume, []string{testVolume}),
		claimObservation(testNamespace, "archive", "uid-archive", testVolume, []string{testVolume}),
	})
	if err != nil {
		t.Fatalf("staging the index: %v", err)
	}
	h := newHarness(t, options{})

	// No PersistentVolume names the generation any more, so the records are all that
	// says whose data its backups are.
	_, err = h.reconciler.observations(index, nil, nil)
	if err == nil {
		t.Fatal("observations = nil, want the two records' shared generation reported")
	}
	wantContains(t, err.Error(), "recorded for 2 claims")
	wantContains(t, err.Error(), "cannot be attributed")
}

func TestRunRefusesToWriteAGenerationTwoClaimsRecord(t *testing.T) {
	store := &fakeIndexStore{
		object: stagedIndex(t,
			claimObservation(testNamespace, "data", testClaimUID, testVolume, []string{testVolume}),
			claimObservation(testNamespace, "archive", "uid-archive", testVolume, []string{testVolume}),
		),
		found: true,
	}
	h := newHarness(t, options{
		store:       store,
		kubeObjects: []runtime.Object{testNamespaceObject(testNamespace)},
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want the ambiguous history to stop the run", report)
	}
	wantContains(t, err.Error(), "cannot be attributed")
	wantNoWrite(t, store)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestDiscoverBackupsReportsAnUnreadableCRD(t *testing.T) {
	h := newHarness(t, options{})
	h.dynamic.PrependReactor("list", backupsResource, func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("longhorn is unreachable")
	})

	_, err := h.reconciler.discoverBackups(context.Background())
	if err == nil {
		t.Fatal("discoverBackups = nil, want an unreadable CRD reported")
	}
	wantContains(t, err.Error(), "longhorn is unreachable")
}
