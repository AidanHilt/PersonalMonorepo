package restorestore

import (
	"context"
	"time"
)

// Presence is how much is known about one object in the backup plane.
type Presence int

const (
	// PresenceUnknown means the backup plane did not answer unambiguously, so
	// the state has to be treated as unresolved. Callers fail closed on it.
	PresenceUnknown Presence = iota
	// PresencePresent means the object answered. For a backup's metadata object
	// that is presence only: it is not evidence that the backup's data blocks
	// are intact, and not evidence that a restore would succeed.
	PresencePresent
	// PresenceMissing means the object is confirmed absent from a bucket that
	// answered for itself.
	PresenceMissing
)

// String renders the presence for logs and error messages.
func (p Presence) String() string {
	switch p {
	case PresencePresent:
		return "present"
	case PresenceMissing:
		return "missing"
	default:
		return "unknown"
	}
}

// BackupRef names one Longhorn backup of one volume.
type BackupRef struct {
	// VolumeName is the volume the backup was taken from: Longhorn's volume name,
	// which is also the CSI volume name and the Backup CR's "backup-volume"
	// label.
	VolumeName string
	// BackupName is the backup's name in the backupstore: the Backup CR's
	// "backup-name" label, conventionally "backup-<uuid>".
	BackupName string
	// CreatedAt is the backupstore creation time (status.backupCreatedAt),
	// which is the order candidates are considered in.
	CreatedAt time.Time
}

// BackupPresence reports whether one backup's metadata object exists.
//
// Any answer the backup plane does not make unambiguously — a missing bucket, an
// authorization failure, an outage, an unexpected status — is PresenceUnknown
// together with the error that caused it, so a caller cannot mistake it for an
// absent backup.
func (b *Backend) BackupPresence(ctx context.Context, ref BackupRef) (Presence, error) {
	key, err := BackupMetadataKey(ref.VolumeName, ref.BackupName)
	if err != nil {
		return PresenceUnknown, err
	}
	return b.objectPresence(ctx, b.objectKey(key))
}
