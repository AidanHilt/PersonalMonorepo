package scanner

import (
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

// mustTime parses an RFC3339 timestamp, failing the test on a bad literal.
func mustTime(t *testing.T, value string) time.Time {
	t.Helper()
	parsed, err := time.Parse(time.RFC3339, value)
	if err != nil {
		t.Fatalf("parsing %q: %v", value, err)
	}
	return parsed
}

func TestSelectLatestBackup(t *testing.T) {
	tests := []struct {
		name      string
		volume    string
		backups   []backupRecord
		wantName  string
		wantFound bool
	}{
		{
			name:   "newest completed backup wins regardless of list order",
			volume: "pvc-1",
			backups: []backupRecord{
				{Name: "backup-old", VolumeName: "pvc-1", State: backupStateCompleted, CreatedAt: mustTime(t, "2026-01-01T00:00:00Z")},
				{Name: "backup-new", VolumeName: "pvc-1", State: backupStateCompleted, CreatedAt: mustTime(t, "2026-03-01T00:00:00Z")},
				{Name: "backup-mid", VolumeName: "pvc-1", State: backupStateCompleted, CreatedAt: mustTime(t, "2026-02-01T00:00:00Z")},
			},
			wantName:  "backup-new",
			wantFound: true,
		},
		{
			name:   "in-flight and errored backups are never chosen",
			volume: "pvc-1",
			backups: []backupRecord{
				{Name: "backup-done", VolumeName: "pvc-1", State: backupStateCompleted, CreatedAt: mustTime(t, "2026-01-01T00:00:00Z")},
				{Name: "backup-busy", VolumeName: "pvc-1", State: "InProgress", CreatedAt: mustTime(t, "2026-03-01T00:00:00Z")},
				{Name: "backup-bad", VolumeName: "pvc-1", State: "Error", CreatedAt: mustTime(t, "2026-04-01T00:00:00Z")},
				{Name: "backup-new", VolumeName: "pvc-1", State: "New", CreatedAt: mustTime(t, "2026-05-01T00:00:00Z")},
			},
			wantName:  "backup-done",
			wantFound: true,
		},
		{
			name:   "backups of another volume are ignored",
			volume: "pvc-1",
			backups: []backupRecord{
				{Name: "backup-other", VolumeName: "pvc-2", State: backupStateCompleted, CreatedAt: mustTime(t, "2026-03-01T00:00:00Z")},
			},
			wantFound: false,
		},
		{
			name:      "no backups at all",
			volume:    "pvc-1",
			backups:   nil,
			wantFound: false,
		},
		{
			name:   "a timestamp tie is broken deterministically",
			volume: "pvc-1",
			backups: []backupRecord{
				{Name: "backup-aaa", VolumeName: "pvc-1", State: backupStateCompleted, CreatedAt: mustTime(t, "2026-01-01T00:00:00Z")},
				{Name: "backup-zzz", VolumeName: "pvc-1", State: backupStateCompleted, CreatedAt: mustTime(t, "2026-01-01T00:00:00Z")},
			},
			wantName:  "backup-zzz",
			wantFound: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, found := selectLatestBackup(tc.backups, tc.volume)
			if found != tc.wantFound {
				t.Fatalf("selectLatestBackup() found = %v, want %v", found, tc.wantFound)
			}
			if got.Name != tc.wantName {
				t.Errorf("selectLatestBackup() = %q, want %q", got.Name, tc.wantName)
			}
		})
	}
}

func TestBackupRecordOf(t *testing.T) {
	created := mustTime(t, "2026-01-02T03:04:05Z")

	full := &unstructured.Unstructured{Object: map[string]any{
		"metadata": map[string]any{
			"name":              "backup-1234",
			"creationTimestamp": created.Format(time.RFC3339),
			"labels": map[string]any{
				backupVolumeLabel: "pvc-abc",
				backupNameLabel:   "backup-store-name",
			},
		},
		"status": map[string]any{
			"state":      backupStateCompleted,
			"volumeName": "pvc-status-volume",
			"url":        "s3://bucket@region/?backup=backup-1234&volume=pvc-abc",
		},
	}}

	record := backupRecordOf(full)
	if record.Name != "backup-1234" {
		t.Errorf("Name = %q, want %q", record.Name, "backup-1234")
	}
	// status.volumeName wins over the label: it is the authoritative field.
	if record.VolumeName != "pvc-status-volume" {
		t.Errorf("VolumeName = %q, want %q", record.VolumeName, "pvc-status-volume")
	}
	if record.State != backupStateCompleted {
		t.Errorf("State = %q, want %q", record.State, backupStateCompleted)
	}
	if record.URL != "s3://bucket@region/?backup=backup-1234&volume=pvc-abc" {
		t.Errorf("URL = %q", record.URL)
	}
	if record.BackupName != "backup-store-name" {
		t.Errorf("BackupName = %q, want the label value", record.BackupName)
	}
	if !record.CreatedAt.Equal(created) {
		t.Errorf("CreatedAt = %s, want %s", record.CreatedAt, created)
	}

	// A Backup CR with no status and no labels still yields a usable record: the
	// name is the fallback for both the volume and the backup name.
	sparse := &unstructured.Unstructured{Object: map[string]any{
		"metadata": map[string]any{"name": "backup-sparse"},
	}}
	record = backupRecordOf(sparse)
	if record.Name != "backup-sparse" || record.BackupName != "backup-sparse" {
		t.Errorf("sparse record = %+v, want name and backup name = backup-sparse", record)
	}
	if record.State != "" || record.URL != "" {
		t.Errorf("sparse record = %+v, want empty state and url", record)
	}
}
