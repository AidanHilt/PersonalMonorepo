package scanner

import "time"

// backupRecord is the subset of a longhorn.io Backup CR the scanner reads.
// Backups are consumed unstructured (see scanner.go) because this module
// deliberately does not depend on Longhorn's Go API types; normalizing into
// this struct is what keeps backup selection a pure, testable function.
type backupRecord struct {
	// Name is the Backup CR's name. Longhorn names backups "backup-<uuid>", so
	// this doubles as the backup's name in the backupstore.
	Name string
	// VolumeName is the original Longhorn volume the backup was taken from.
	VolumeName string
	// State is the Backup CR's status.state ("Completed", "InProgress", ...).
	State string
	// URL is the backup's backupstore URL (status.url), when Longhorn has
	// recorded one. It is used verbatim as the restore reference, because it is
	// exactly the URL the fromBackup field expects.
	URL string
	// BackupName is the backup's name in the backupstore (the "backup-name"
	// label), falling back to Name.
	BackupName string
	// CreatedAt is the CR's creation timestamp, which is the "newest" ordering
	// the plan specifies.
	CreatedAt time.Time
}

// backupStateCompleted is the only Backup state that is safe to restore from: an
// in-flight, new or errored backup has no complete snapshot behind it.
const backupStateCompleted = "Completed"

// selectLatestBackup returns the newest completed backup of volumeName.
//
// Selection is by creation timestamp, with the name as a deterministic
// tie-breaker so repeated ticks agree on which backup they pick.
func selectLatestBackup(backups []backupRecord, volumeName string) (backupRecord, bool) {
	var best backupRecord
	found := false
	for _, backup := range backups {
		if backup.VolumeName != volumeName || backup.State != backupStateCompleted {
			continue
		}
		if !found || newerBackup(backup, best) {
			best = backup
			found = true
		}
	}
	return best, found
}

// newerBackup reports whether a is the preferred choice between two otherwise
// eligible backups.
func newerBackup(a, b backupRecord) bool {
	if !a.CreatedAt.Equal(b.CreatedAt) {
		return a.CreatedAt.After(b.CreatedAt)
	}
	return a.Name > b.Name
}
