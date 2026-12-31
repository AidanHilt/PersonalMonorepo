package csireconcile

import (
	"context"
	"errors"
	"slices"
	"testing"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	k8stesting "k8s.io/client-go/testing"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
)

// otherJob is a second enabled backup job, in a group of its own.
const otherJob = "longhorn-backup-frequent"

// secondGroup is the group otherJob selects.
const secondGroup = "frequent"

// backupJob is one enabled backup job selecting the given groups.
func backupJob(name string, groups ...string) recurringJobRecord {
	return recurringJobRecord{Name: name, Task: backupTask, Enabled: true, Groups: groups}
}

func TestEnrollmentOf(t *testing.T) {
	standardJob := map[string]recurringJobRecord{testJob: backupJob(testJob, testGroup)}
	twoGroups := map[string]recurringJobRecord{
		testJob:  backupJob(testJob, testGroup),
		otherJob: backupJob(otherJob, secondGroup),
	}

	tests := []struct {
		name       string
		labels     map[string]string
		jobs       map[string]recurringJobRecord
		wantJobs   []string
		wantReason string
		wantErr    string
	}{
		{
			name:     "a group label selects the job in that group",
			labels:   map[string]string{groupLabelPrefix + "/" + testGroup: labelEnabled},
			jobs:     standardJob,
			wantJobs: []string{testJob},
		},
		{
			name:     "a per-job label selects that job",
			labels:   map[string]string{jobLabelPrefix + "/" + testJob: labelEnabled},
			jobs:     standardJob,
			wantJobs: []string{testJob},
		},
		{
			name: "a group and a per-job label naming one job are one enrollment",
			labels: map[string]string{
				groupLabelPrefix + "/" + testGroup:    labelEnabled,
				jobLabelPrefix + "/" + testJob:        labelEnabled,
				jobLabelPrefix + "/" + jobSourceLabel: labelEnabled,
			},
			jobs:     standardJob,
			wantJobs: []string{testJob},
		},
		{
			name: "two selecting jobs leave the volume unresolved",
			labels: map[string]string{
				groupLabelPrefix + "/" + testGroup:   labelEnabled,
				groupLabelPrefix + "/" + secondGroup: labelEnabled,
			},
			jobs:    twoGroups,
			wantErr: "enrolled in 2 backup jobs",
		},
		{
			name:    "a group no enabled backup job holds is unresolved",
			labels:  map[string]string{groupLabelPrefix + "/" + secondGroup: labelEnabled},
			jobs:    standardJob,
			wantErr: "holds no enabled backup RecurringJob",
		},
		{
			name:    "a pinned job that is gone is unresolved",
			labels:  map[string]string{jobLabelPrefix + "/" + otherJob: labelEnabled},
			jobs:    standardJob,
			wantErr: "is not in longhorn-system",
		},
		{
			name:    "a pinned snapshot job selects nothing",
			labels:  map[string]string{jobLabelPrefix + "/snapshot-job": labelEnabled},
			jobs:    map[string]recurringJobRecord{"snapshot-job": {Name: "snapshot-job", Task: "snapshot", Enabled: true}},
			wantErr: `which is task "snapshot", not "backup"`,
		},
		{
			name:    "a pinned disabled job selects nothing",
			labels:  map[string]string{jobLabelPrefix + "/" + testJob: labelEnabled},
			jobs:    map[string]recurringJobRecord{testJob: {Name: testJob, Task: backupTask, Groups: []string{testGroup}}},
			wantErr: "which is disabled",
		},
		{
			name:       "a disabled group label is an opt-out",
			labels:     map[string]string{groupLabelPrefix + "/" + testGroup: "disabled"},
			jobs:       standardJob,
			wantReason: "every recurring-job label on its volume is disabled (standard=disabled)",
		},
		{
			name:       "the automatic default group is never enrollment",
			labels:     map[string]string{groupLabelPrefix + "/" + defaultJobGroup: labelEnabled},
			jobs:       standardJob,
			wantReason: "carries only the default recurring-job group",
		},
		{
			name:       "a volume with no recurring-job label is unenrolled",
			jobs:       standardJob,
			wantReason: "carries no recurring-job label",
		},
		{
			name:       "the source marker alone selects nothing",
			labels:     map[string]string{jobLabelPrefix + "/" + jobSourceLabel: labelEnabled},
			jobs:       standardJob,
			wantReason: "carries no recurring-job label",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			decision, err := enrollmentOf(tc.labels, tc.jobs, "longhorn-system")
			if tc.wantErr != "" {
				if err == nil {
					t.Fatalf("enrollmentOf = %+v, want the unresolved enrollment reported", decision)
				}
				wantContains(t, err.Error(), tc.wantErr)
				return
			}
			if err != nil {
				t.Fatalf("enrollmentOf: %v", err)
			}
			if !slices.Equal(decision.jobs, tc.wantJobs) {
				t.Fatalf("jobs = %v, want %v", decision.jobs, tc.wantJobs)
			}
			if tc.wantReason == "" {
				if !decision.enrolled() {
					t.Fatalf("enrollment = %+v, want the volume enrolled", decision)
				}
				return
			}
			if decision.enrolled() {
				t.Fatalf("enrollment = %+v, want no job selected", decision)
			}
			wantContains(t, decision.reason, tc.wantReason)
		})
	}
}

func TestJobSetProblemsReportsABackupJobInTheDefaultGroup(t *testing.T) {
	err := jobSetProblems(map[string]recurringJobRecord{
		"longhorn-backup-default": backupJob("longhorn-backup-default", defaultJobGroup),
	}, "longhorn-system")
	if err == nil {
		t.Fatal("jobSetProblems = nil, want a backup job in the default group reported")
	}
	wantContains(t, err.Error(), "no volume can be shown unenrolled")
}

func TestJobSetProblemsAcceptsASnapshotJobInTheDefaultGroup(t *testing.T) {
	// A default-group job that takes snapshots only selects no volume for backup, so
	// it leaves "no label means no backup" standing.
	err := jobSetProblems(map[string]recurringJobRecord{
		"snapshot-job": {Name: "snapshot-job", Task: "snapshot", Enabled: true, Groups: []string{defaultJobGroup}},
	}, "longhorn-system")
	if err != nil {
		t.Fatalf("jobSetProblems: %v", err)
	}
}

func TestResolveEnrollmentKeepsOnlyEnrolledClaims(t *testing.T) {
	h := newHarness(t, options{})
	claims := []boundClaim{
		{namespace: testNamespace, name: "data", uid: testClaimUID, volume: testVolume},
		{namespace: testNamespace, name: "cache", uid: "uid-cache", volume: olderVolume},
	}

	enrolled, err := h.reconciler.resolveEnrollment(
		claims,
		map[string]recurringJobRecord{testJob: backupJob(testJob, testGroup)},
		map[string]map[string]string{
			testVolume:  testEnrolledVolumeLabels(),
			olderVolume: {},
		},
	)
	if err != nil {
		t.Fatalf("resolveEnrollment: %v", err)
	}
	if len(enrolled) != 1 || enrolled[0].name != "data" {
		t.Fatalf("enrolled = %+v, want only the claim a job selects", enrolled)
	}
	wantContains(t, h.logs.text(), "no history is recorded for it")
}

func TestResolveEnrollmentReportsAVolumeTwoClaimsAreBoundTo(t *testing.T) {
	h := newHarness(t, options{})
	claims := []boundClaim{
		{namespace: "media", name: "one", uid: "uid-one", volume: testVolume},
		{namespace: "media", name: "two", uid: "uid-two", volume: testVolume},
	}

	_, err := h.reconciler.resolveEnrollment(
		claims,
		map[string]recurringJobRecord{testJob: backupJob(testJob, testGroup)},
		map[string]map[string]string{testVolume: testEnrolledVolumeLabels()},
	)
	if err == nil {
		t.Fatal("resolveEnrollment = nil, want the shared volume reported")
	}
	wantContains(t, err.Error(), "cannot be attributed")
}

func TestResolveEnrollmentReportsAVolumeTheClusterDoesNotHold(t *testing.T) {
	h := newHarness(t, options{})
	claims := []boundClaim{{namespace: testNamespace, name: "data", uid: testClaimUID, volume: testVolume}}

	_, err := h.reconciler.resolveEnrollment(
		claims,
		map[string]recurringJobRecord{testJob: backupJob(testJob, testGroup)},
		map[string]map[string]string{},
	)
	if err == nil {
		t.Fatal("resolveEnrollment = nil, want the missing volume reported")
	}
	wantContains(t, err.Error(), "is not in longhorn-system, so what selects it cannot be read")
}

func TestRunRecordsAnEnrolledClaimBeforeItsFirstBackup(t *testing.T) {
	// The claim is enrolled and has no completed backup yet. Recording it with no
	// reference is what makes the admission decision deny a later re-creation of the
	// name instead of provisioning it empty.
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: testEnrollment(t, testVolume),
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.Observations != 1 || !report.IndexWritten {
		t.Fatalf("report = %+v, want the enrolled claim observed and written", report)
	}
	record := decodeStored(t, store).Claims[0]
	if record.UID != testClaimUID || len(record.SourceVolumes) != 1 || record.SourceVolumes[0] != testVolume {
		t.Fatalf("record = %+v, want the enrolled claim's generation", record)
	}
	if len(record.Backups) != 0 {
		t.Fatalf("record = %+v, want no backup recorded before the first one completes", record)
	}
}

func TestRunDoesNotRecordAClaimNoBackupJobSelects(t *testing.T) {
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: []runtime.Object{
			testRecurringJobObject(t, testJob, backupTask, true, testGroup),
			testLonghornVolumeObject(t, testVolume, nil),
		},
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.Observations != 0 {
		t.Fatalf("Observations = %d, want no observation for a claim no job selects", report.Observations)
	}
	wantNoWrite(t, store)
	wantContains(t, h.logs.text(), "carries no recurring-job label")
}

func TestRunDoesNotRecordAClaimWhoseLabelsNeverReachedItsVolume(t *testing.T) {
	// The claim carries the group label but not the source marker, so Longhorn never
	// carried it onto the volume: no job selects the volume the claim is bound through.
	claim := testClaimObject(testNamespace, "data", testClaimUID, "pv-data")
	claim.Labels = map[string]string{groupLabelPrefix + "/" + testGroup: labelEnabled}
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			claim,
		},
		dynamicObjects: []runtime.Object{
			testRecurringJobObject(t, testJob, backupTask, true, testGroup),
			testLonghornVolumeObject(t, testVolume, nil),
		},
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.Observations != 0 {
		t.Fatalf("Observations = %d, want the volume's own labels to decide", report.Observations)
	}
	wantNoWrite(t, store)
}

func TestRunKeepsAHistoryRecordWhoseClaimIsNoLongerEnrolled(t *testing.T) {
	const recreatedVolume = "pvc-9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{testVolume},
			testBackup(testVolume, testBackupName, 3),
		)),
		found: true,
	}
	// The claim was re-created on a generation no job selects any more: the history
	// its name accumulated stays exactly as it is, and gains nothing.
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", recreatedVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: []runtime.Object{
			testRecurringJobObject(t, testJob, backupTask, true, testGroup),
			testLonghornVolumeObject(t, recreatedVolume, nil),
		},
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if report.IndexWritten {
		t.Fatalf("report = %+v, want no history created for an unenrolled claim", report)
	}
	wantNoWrite(t, store)
	stored, err := restoreindex.Decode(store.object, testEnvironment)
	if err != nil {
		t.Fatalf("decoding the stored index: %v", err)
	}
	record := stored.Claims[0]
	if record.SourceVolume != testVolume || len(record.SourceVolumes) != 1 {
		t.Fatalf("record = %+v, want the recorded generation kept and no new one added", record)
	}
	if len(record.Backups) != 1 || record.Backups[0].BackupName != testBackupName {
		t.Fatalf("record = %+v, want the retained backup kept", record)
	}
}

func TestRunFailsClosedOnAMissingLonghornVolume(t *testing.T) {
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: []runtime.Object{
			testRecurringJobObject(t, testJob, backupTask, true, testGroup),
		},
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want a volume the cluster does not hold to stop the run", report)
	}
	if report.Outcome != OutcomeFailed {
		t.Fatalf("Outcome = %q, want %q", report.Outcome, OutcomeFailed)
	}
	wantContains(t, err.Error(), "is not in longhorn-system")
	wantNoWrite(t, store)
}

func TestRunFailsClosedOnAnUnresolvableEnrollment(t *testing.T) {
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
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: []runtime.Object{
			testRecurringJobObject(t, testJob, backupTask, true, testGroup),
			testLonghornVolumeObject(t, testVolume, map[string]string{
				groupLabelPrefix + "/" + secondGroup: labelEnabled,
			}),
		},
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want a group no job holds to stop the run", report)
	}
	wantContains(t, err.Error(), "holds no enabled backup RecurringJob")
	wantNoWrite(t, store)
}

func TestRunFailsClosedOnARecurringJobItCannotRead(t *testing.T) {
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
	})
	h.dynamic.PrependReactor("list", recurringJobsResource, func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewForbidden(
			schema.GroupResource{Group: longhornGroup, Resource: recurringJobsResource},
			"", errors.New("rbac"),
		)
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want an unreadable job list to stop the run", report)
	}
	wantContains(t, err.Error(), "forbidden")
	wantNoWrite(t, store)
	wantObjects(t, h, VolumeSnapshotContentGVR(), 0)
}

func TestRunRefusesABackupJobInTheDefaultGroup(t *testing.T) {
	store := &fakeIndexStore{}
	h := newHarness(t, options{
		store: store,
		kubeObjects: []runtime.Object{
			testNamespaceObject(testNamespace),
			testVolumeObject("pv-data", testVolume, testNamespace, "data", testClaimUID),
			testClaimObject(testNamespace, "data", testClaimUID, "pv-data"),
		},
		dynamicObjects: []runtime.Object{
			// The volume itself carries no label, so the job in the default group is
			// what would select it - and what makes every unlabelled volume protected.
			testRecurringJobObject(t, "longhorn-backup-default", backupTask, true, defaultJobGroup),
			testLonghornVolumeObject(t, testVolume, nil),
		},
	})

	report, err := h.reconciler.Run(context.Background())
	if err == nil {
		t.Fatalf("Run = %+v, want a default-group backup job to stop the run", report)
	}
	wantContains(t, err.Error(), "no volume can be shown unenrolled")
	wantNoWrite(t, store)
}

func TestRunSkipsTheEnrollmentReadsWhenNoClaimExists(t *testing.T) {
	// History for a claim that is gone needs no enrollment decision, so a job set the
	// function cannot read does not stop it being refreshed.
	store := &fakeIndexStore{
		object: stagedIndex(t, claimObservation(
			testNamespace, "data", testClaimUID, testVolume, []string{olderVolume, testVolume},
			testBackup(testVolume, testBackupName, 3),
		)),
		found: true,
	}
	h := newHarness(t, options{
		store:       store,
		kubeObjects: []runtime.Object{testNamespaceObject(testNamespace)},
		dynamicObjects: []runtime.Object{
			testBackupObject(t, olderBackupName, olderVolume, backupStateCompleted, testTime(1)),
		},
	})
	h.presence.present(testVolume, testBackupName)
	h.presence.present(olderVolume, olderBackupName)
	h.dynamic.PrependReactor("list", recurringJobsResource, func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("longhorn is unreachable")
	})
	h.dynamic.PrependReactor("list", volumesResource, func(k8stesting.Action) (bool, runtime.Object, error) {
		return true, nil, errors.New("longhorn is unreachable")
	})

	report, err := h.reconciler.Run(context.Background())
	if err != nil {
		t.Fatalf("Run: %v", err)
	}
	if !report.IndexWritten {
		t.Fatalf("report = %+v, want the late backup of a recorded generation written", report)
	}
}
