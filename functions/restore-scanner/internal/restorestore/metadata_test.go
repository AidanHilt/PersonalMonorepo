package restorestore

import (
	"strings"
	"testing"
)

func TestBackupMetadataKey(t *testing.T) {
	tests := []struct {
		name       string
		volumeName string
		backupName string
		want       string
		wantErr    string
	}{
		{
			name:       "staging key served for a completed backup",
			volumeName: stagingVolume,
			backupName: stagingBackup,
			want:       stagingKey,
		},
		{
			name:       "derivation is deterministic",
			volumeName: stagingVolume,
			backupName: stagingBackup,
			want:       stagingKey,
		},
		{
			name:       "volume name is required",
			backupName: stagingBackup,
			wantErr:    "volume name is empty",
		},
		{
			name:       "backup name is required",
			volumeName: stagingVolume,
			wantErr:    "backup name is empty",
		},
		{
			name:       "volume name stays one path element",
			volumeName: "pvc-1/../../etc",
			backupName: stagingBackup,
			wantErr:    "contains",
		},
		{
			name:       "backup name stays one path element",
			volumeName: stagingVolume,
			backupName: "../backup-1",
			wantErr:    "contains",
		},
		{
			name:       "relative volume name is rejected",
			volumeName: "..",
			backupName: stagingBackup,
			wantErr:    "not a path element",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := BackupMetadataKey(tt.volumeName, tt.backupName)
			switch {
			case tt.wantErr != "":
				if err == nil {
					t.Fatalf("BackupMetadataKey() = %q, want an error mentioning %q", got, tt.wantErr)
				}
				if !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("BackupMetadataKey() = %v, want it to mention %q", err, tt.wantErr)
				}
			case err != nil:
				t.Fatalf("BackupMetadataKey() = %v, want no error", err)
			case got != tt.want:
				t.Errorf("BackupMetadataKey() = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestBackupMetadataKeyFansOutOnVolumeHash(t *testing.T) {
	key, err := BackupMetadataKey(stagingVolume, stagingBackup)
	if err != nil {
		t.Fatalf("BackupMetadataKey: %v", err)
	}
	// Two directory levels of two hex digits each, directly after volumes/.
	const wantPrefix = "backupstore/volumes/f3/89/"
	if !strings.HasPrefix(key, wantPrefix) {
		t.Errorf("key = %q, want it to start with %q", key, wantPrefix)
	}
	if !strings.HasSuffix(key, "/backups/backup_"+stagingBackup+".cfg") {
		t.Errorf("key = %q, want it to end with the backup's metadata file name", key)
	}
}
