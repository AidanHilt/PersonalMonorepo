// Package restorestore is the backup-plane client as importers outside this module
// consume it: the backupstore layout, the restore index object, and one backup's
// metadata presence. The implementation lives in internal/restorestore, which is
// importable only inside this module, so every name here is an alias of it and
// there is exactly one implementation.
package restorestore

import (
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restorestore"
)

// Config addresses one backup target.
type Config = restorestore.Config

// Backend is a path-style S3 client for one backup target.
type Backend = restorestore.Backend

// BackupRef names one Longhorn backup of one volume.
type BackupRef = restorestore.BackupRef

// Presence is how much is known about one object in the backup plane.
type Presence = restorestore.Presence

const (
	// PresenceUnknown means the backup plane did not answer unambiguously.
	PresenceUnknown = restorestore.PresenceUnknown
	// PresencePresent means the object answered.
	PresencePresent = restorestore.PresencePresent
	// PresenceMissing means the object is confirmed absent from a bucket that
	// answered for itself.
	PresenceMissing = restorestore.PresenceMissing

	// MaxIndexBytes bounds what an index read accepts and an index write sends.
	MaxIndexBytes = restorestore.MaxIndexBytes
)

// New builds a Backend over cfg's backup target.
func New(cfg Config) (*Backend, error) {
	return restorestore.New(cfg)
}
