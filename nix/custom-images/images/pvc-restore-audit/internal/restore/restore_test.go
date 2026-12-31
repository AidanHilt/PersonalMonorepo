package restore_test

import (
	"context"
	"testing"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/chain"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube/apitest"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/ledger"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/restore"
)

const (
	namespace      = "staging"
	claimName      = "data"
	longhornSource = "longhorn-system"
)

type fixture struct {
	cluster *apitest.Cluster
	client  *kube.Client
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	cluster := apitest.New()
	return &fixture{cluster: cluster, client: cluster.Client(t)}
}

// seedRestoredClaim installs a claim restored from one backup through the
// VolumeSnapshot -> VolumeSnapshotContent path.
func (f *fixture) seedRestoredClaim(t *testing.T, uid, volume, backupVolume, backup string) {
	t.Helper()
	f.cluster.PutPVC(kube.PVC{
		Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName, UID: uid},
		Spec: kube.PVCSpec{
			VolumeName: volume,
			DataSource: &kube.TypeRef{
				APIGroup: restore.SnapshotAPIGroup, Kind: "VolumeSnapshot", Name: claimName + "-snap",
			},
		},
	})
	f.cluster.PutSnapshot(kube.VolumeSnapshot{
		Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName + "-snap", UID: "snap-uid"},
		Spec: kube.VolumeSnapshotSpec{
			Source: kube.VolumeSnapshotSource{
				VolumeSnapshotContentName: claimName + "-content",
			},
		},
		Status: kube.VolumeSnapshotStatus{BoundVolumeSnapshotContentName: claimName + "-content"},
	})
	f.cluster.PutContent(kube.VolumeSnapshotContent{
		Metadata: kube.ObjectMeta{Name: claimName + "-content"},
		Spec: kube.VolumeSnapshotContentSpec{
			Driver:            restore.LonghornDriver,
			VolumeSnapshotRef: kube.SnapshotRef{Namespace: namespace, Name: claimName + "-snap", UID: "snap-uid"},
			Source: kube.SnapshotContent{
				SnapshotHandle: ptr(restore.HandleScheme + backupVolume + "/" + backup),
			},
		},
	})
}

func ptr[T any](value T) *T { return &value }

func TestParseHandle(t *testing.T) {
	tests := []struct {
		name       string
		handle     string
		wantVolume string
		wantBackup string
		wantErr    bool
	}{
		{name: "valid", handle: "bak://pvc-1/backup-1", wantVolume: "pvc-1", wantBackup: "backup-1"},
		{name: "wrong scheme", handle: "csi://pvc-1/backup-1", wantErr: true},
		{name: "no backup", handle: "bak://pvc-1", wantErr: true},
		{name: "empty volume", handle: "bak:///backup-1", wantErr: true},
		{name: "two backups", handle: "bak://pvc-1/backup-1/backup-2", wantErr: true},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			volume, backup, err := restore.ParseHandle(test.handle)
			if test.wantErr {
				if err == nil {
					t.Fatalf("expected an error for %q", test.handle)
				}
				return
			}
			if err != nil {
				t.Fatalf("parse: %v", err)
			}
			if volume != test.wantVolume || backup != test.wantBackup {
				t.Fatalf("parsed %q/%q", volume, backup)
			}
		})
	}
}

func TestResolveClaimFollowsTheHandle(t *testing.T) {
	f := newFixture(t)
	f.seedRestoredClaim(t, "uid-1", "pvc-new", "pvc-old", "backup-old")

	claim, problem := restore.ResolveClaim(context.Background(), f.client, namespace, claimName)
	if problem != nil {
		t.Fatalf("resolve: %+v", problem)
	}
	if claim.Source == nil {
		t.Fatalf("claim resolved without a source")
	}
	if claim.Source.BackupVolume != "pvc-old" || claim.Source.BackupName != "backup-old" {
		t.Fatalf("handle %q parsed to %q/%q", claim.Source.Handle,
			claim.Source.BackupVolume, claim.Source.BackupName)
	}
	if claim.PVCUID != "uid-1" || claim.VolumeName != "pvc-new" {
		t.Fatalf("claim identity %q/%q", claim.PVCUID, claim.VolumeName)
	}
}

func TestResolveClaimProblems(t *testing.T) {
	tests := []struct {
		name        string
		mutate      func(*fixture)
		wantOutcome string
	}{
		{
			name:        "missing claim",
			mutate:      func(*fixture) {},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name: "no dataSource",
			mutate: func(f *fixture) {
				f.seedRestoredClaim(t, "uid-1", "pvc-new", "pvc-old", "backup-old")
				f.cluster.PutPVC(kube.PVC{
					Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName, UID: "uid-1"},
					Spec:     kube.PVCSpec{VolumeName: "pvc-new"},
				})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name: "wrong dataSource kind",
			mutate: func(f *fixture) {
				f.cluster.PutPVC(kube.PVC{
					Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName, UID: "uid-1"},
					Spec: kube.PVCSpec{
						VolumeName: "pvc-new",
						DataSource: &kube.TypeRef{APIGroup: "", Kind: "PersistentVolumeClaim", Name: "other"},
					},
				})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name: "missing VolumeSnapshot",
			mutate: func(f *fixture) {
				f.cluster.PutPVC(kube.PVC{
					Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName, UID: "uid-1"},
					Spec: kube.PVCSpec{
						VolumeName: "pvc-new",
						DataSource: &kube.TypeRef{
							APIGroup: restore.SnapshotAPIGroup, Kind: "VolumeSnapshot", Name: "gone",
						},
					},
				})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name: "missing content",
			mutate: func(f *fixture) {
				f.seedRestoredClaim(t, "uid-1", "pvc-new", "pvc-old", "backup-old")
				f.cluster.PutSnapshot(kube.VolumeSnapshot{
					Metadata: kube.ObjectMeta{Namespace: namespace, Name: claimName + "-snap", UID: "snap-uid"},
					Spec: kube.VolumeSnapshotSpec{Source: kube.VolumeSnapshotSource{
						VolumeSnapshotContentName: "absent",
					}},
				})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name: "wrong driver",
			mutate: func(f *fixture) {
				f.seedRestoredClaim(t, "uid-1", "pvc-new", "pvc-old", "backup-old")
				f.cluster.PutContent(kube.VolumeSnapshotContent{
					Metadata: kube.ObjectMeta{Name: claimName + "-content"},
					Spec: kube.VolumeSnapshotContentSpec{
						Driver: "other.csi.example.com",
						VolumeSnapshotRef: kube.SnapshotRef{
							Namespace: namespace, Name: claimName + "-snap", UID: "snap-uid",
						},
						Source: kube.SnapshotContent{
							SnapshotHandle: ptr("bak://pvc-old/backup-old"),
						},
					},
				})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name: "no handle",
			mutate: func(f *fixture) {
				f.seedRestoredClaim(t, "uid-1", "pvc-new", "pvc-old", "backup-old")
				f.cluster.PutContent(kube.VolumeSnapshotContent{
					Metadata: kube.ObjectMeta{Name: claimName + "-content"},
					Spec: kube.VolumeSnapshotContentSpec{
						Driver: restore.LonghornDriver,
						VolumeSnapshotRef: kube.SnapshotRef{
							Namespace: namespace, Name: claimName + "-snap", UID: "snap-uid",
						},
					},
				})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name: "content belongs to another snapshot",
			mutate: func(f *fixture) {
				f.seedRestoredClaim(t, "uid-1", "pvc-new", "pvc-old", "backup-old")
				f.cluster.PutContent(kube.VolumeSnapshotContent{
					Metadata: kube.ObjectMeta{Name: claimName + "-content"},
					Spec: kube.VolumeSnapshotContentSpec{
						Driver: restore.LonghornDriver,
						VolumeSnapshotRef: kube.SnapshotRef{
							Namespace: namespace, Name: "other-snap", UID: "other-uid",
						},
						Source: kube.SnapshotContent{
							SnapshotHandle: ptr("bak://pvc-old/backup-old"),
						},
					},
				})
			},
			wantOutcome: ledger.OutcomeFail,
		},
		{
			name: "handle names no backup",
			mutate: func(f *fixture) {
				f.seedRestoredClaim(t, "uid-1", "pvc-new", "pvc-old", "backup-old")
				f.cluster.PutContent(kube.VolumeSnapshotContent{
					Metadata: kube.ObjectMeta{Name: claimName + "-content"},
					Spec: kube.VolumeSnapshotContentSpec{
						Driver: restore.LonghornDriver,
						VolumeSnapshotRef: kube.SnapshotRef{
							Namespace: namespace, Name: claimName + "-snap", UID: "snap-uid",
						},
						Source: kube.SnapshotContent{SnapshotHandle: ptr("pvc-old")},
					},
				})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			f := newFixture(t)
			test.mutate(f)
			claim, problem := restore.ResolveClaim(context.Background(), f.client, namespace, claimName)
			if test.name == "no dataSource" || test.name == "wrong dataSource kind" {
				if problem != nil {
					t.Fatalf("a claim without a restore source is not a problem: %+v", problem)
				}
				if claim.Source != nil || claim.NoSourceReason == "" {
					t.Fatalf("claim resolved to %+v", claim)
				}
				return
			}
			if problem == nil {
				t.Fatalf("expected a problem")
			}
			if problem.Outcome != test.wantOutcome {
				t.Fatalf("outcome %q; want %q (%s)", problem.Outcome, test.wantOutcome, problem.Reason)
			}
		})
	}
}

// ledgerWith builds a ledger whose associations and baseline describe one
// audited volume.
func ledgerWith(associations []ledger.Association, baseline *ledger.Association) *ledger.Ledger {
	return &ledger.Ledger{
		Version:           ledger.Version,
		Epoch:             1,
		PVC:               chain.Ident{Namespace: namespace, Name: claimName, UID: "uid-1"},
		Volume:            "pvc-old",
		LonghornNamespace: longhornSource,
		RecurringJob:      "longhorn-backup-frequent",
		Associations:      associations,
		Baseline:          baseline,
		AuditSeq:          4,
		AuditHead:         "head",
	}
}

func TestVerify(t *testing.T) {
	tests := []struct {
		name        string
		backup      string
		state       func() *ledger.Ledger
		wantOutcome string
	}{
		{
			name:   "newest proved backup passes",
			backup: "backup-2",
			state: func() *ledger.Ledger {
				return ledgerWith([]ledger.Association{
					{Volume: "pvc-old", Backup: "backup-1", State: "Completed"},
					{Volume: "pvc-old", Backup: "backup-2", State: "Completed"},
				}, nil)
			},
			wantOutcome: ledger.OutcomePass,
		},
		{
			name:   "older proved backup fails",
			backup: "backup-1",
			state: func() *ledger.Ledger {
				return ledgerWith([]ledger.Association{
					{Volume: "pvc-old", Backup: "backup-1", State: "Completed"},
					{Volume: "pvc-old", Backup: "backup-2", State: "Completed"},
				}, nil)
			},
			wantOutcome: ledger.OutcomeFail,
		},
		{
			name:   "unknown backup is inconclusive",
			backup: "backup-unknown",
			state: func() *ledger.Ledger {
				return ledgerWith([]ledger.Association{
					{Volume: "pvc-old", Backup: "backup-1", State: "Completed"},
				}, nil)
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name:   "baseline only is inconclusive",
			backup: "backup-baseline",
			state: func() *ledger.Ledger {
				return ledgerWith(nil,
					&ledger.Association{Volume: "pvc-old", Backup: "backup-baseline"})
			},
			wantOutcome: ledger.OutcomeInconclusive,
		},
		{
			name:   "baseline with a newer proved backup fails",
			backup: "backup-baseline",
			state: func() *ledger.Ledger {
				return ledgerWith([]ledger.Association{
					{Volume: "pvc-old", Backup: "backup-1", State: "Completed"},
				}, &ledger.Association{Volume: "pvc-old", Backup: "backup-baseline"})
			},
			wantOutcome: ledger.OutcomeFail,
		},
		{
			name:        "no ledger is inconclusive",
			backup:      "backup-1",
			state:       func() *ledger.Ledger { return nil },
			wantOutcome: ledger.OutcomeInconclusive,
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			f := newFixture(t)
			f.seedRestoredClaim(t, "uid-2", "pvc-new", "pvc-old", test.backup)
			result, err := restore.Verify(context.Background(), f.client, test.state(), namespace, claimName)
			if err != nil {
				t.Fatalf("verify: %v", err)
			}
			if result.Outcome != test.wantOutcome {
				t.Fatalf("outcome %q; want %q (%s)", result.Outcome, test.wantOutcome, result.Reason)
			}
			if result.Source == nil {
				t.Fatalf("verify did not record the resolved source")
			}
		})
	}
}

func TestVerifyReReadsTheMatchedBackup(t *testing.T) {
	f := newFixture(t)
	f.seedRestoredClaim(t, "uid-2", "pvc-new", "pvc-old", "backup-1")
	state := ledgerWith([]ledger.Association{
		{Volume: "pvc-old", Backup: "backup-1", Snapshot: "snap-1", State: "Completed"},
	}, nil)

	// The backup object is gone: the recorded association is the evidence.
	result, err := restore.Verify(context.Background(), f.client, state, namespace, claimName)
	if err != nil {
		t.Fatalf("verify: %v", err)
	}
	if result.Outcome != ledger.OutcomePass {
		t.Fatalf("outcome %q; want PASS when the backup object was cleaned up (%s)", result.Outcome, result.Reason)
	}

	// A backup that now contradicts its recorded association is a failure.
	f.cluster.AddBackup(kube.LonghornBackup{
		Metadata: kube.ObjectMeta{Namespace: longhornSource, Name: "backup-1"},
		Status: kube.LonghornBackupStatus{
			VolumeName: "pvc-old", SnapshotName: "snap-9", State: kube.BackupStateCompleted,
		},
	})
	result, err = restore.Verify(context.Background(), f.client, state, namespace, claimName)
	if err != nil {
		t.Fatalf("verify: %v", err)
	}
	if result.Outcome != ledger.OutcomeFail {
		t.Fatalf("outcome %q; want FAIL when the backup disagrees (%s)", result.Outcome, result.Reason)
	}
}

func TestVerifyReportsUnreadableAPI(t *testing.T) {
	f := newFixture(t)
	f.seedRestoredClaim(t, "uid-2", "pvc-new", "pvc-old", "backup-1")
	f.cluster.Deny(true)

	result, err := restore.Verify(context.Background(), f.client, ledgerWith(nil, nil), namespace, claimName)
	if err != nil {
		t.Fatalf("verify: %v", err)
	}
	if result.Outcome != ledger.OutcomeInconclusive {
		t.Fatalf("outcome %q; want INCONCLUSIVE for a denied read", result.Outcome)
	}
}
