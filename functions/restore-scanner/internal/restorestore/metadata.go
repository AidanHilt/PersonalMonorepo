package restorestore

import (
	"crypto/sha512"
	"encoding/hex"
	"fmt"
)

const (
	// backupstoreDir is the root directory every backupstore layout writes
	// under, so it is part of the key even when the target is the bucket root.
	backupstoreDir = "backupstore"
	// volumesDir holds one directory per backed-up volume.
	volumesDir = "volumes"
	// backupsDir holds the metadata objects of one volume's backups.
	backupsDir = "backups"
	// metadataFilePrefix and metadataFileSuffix wrap a backup's name in its
	// metadata object's file name: backup_<name>.cfg.
	metadataFilePrefix = "backup_"
	metadataFileSuffix = ".cfg"
	// hashDigits is how much hex SHA-512 of a volume name the layout spends on
	// the two fan-out directory levels, two digits each.
	hashDigits = 4
)

// BackupMetadataKey is one backup's metadata object key, relative to the backup
// target's directory.
//
// Longhorn 1.7.0 fans a volume out over the first four hex digits of the
// SHA-512 of the volume name, two digits per level:
//
//	backupstore/volumes/<h[0:2]>/<h[2:4]>/<volume>/backups/backup_<backup>.cfg
//
// The metadata object records the backup's block map. Its presence says nothing
// about whether those blocks are intact.
func BackupMetadataKey(volumeName, backupName string) (string, error) {
	if err := checkKeyElement("volume name", volumeName); err != nil {
		return "", err
	}
	if err := checkKeyElement("backup name", backupName); err != nil {
		return "", err
	}
	digest := sha512.Sum512([]byte(volumeName))
	hash := hex.EncodeToString(digest[:])
	return fmt.Sprintf(
		"%s/%s/%s/%s/%s/%s/%s%s%s",
		backupstoreDir,
		volumesDir,
		hash[0:2],
		hash[2:hashDigits],
		volumeName,
		backupsDir,
		metadataFilePrefix,
		backupName,
		metadataFileSuffix,
	), nil
}

// checkKeyElement rejects a name that would not stay a single plain path
// element of an object key.
func checkKeyElement(what, name string) error {
	if name == "" {
		return fmt.Errorf("%s is empty", what)
	}
	if name == "." || name == ".." {
		return fmt.Errorf("%s %q is not a path element", what, name)
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9':
		case r == '-', r == '_', r == '.':
		default:
			return fmt.Errorf("%s %q contains %q", what, name, r)
		}
	}
	return nil
}
