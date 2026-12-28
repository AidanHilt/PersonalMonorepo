package decision

import (
	"context"
	"fmt"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restoreindex"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restorestore"
)

// historyFor returns the record the index holds for one claim, and whether it
// holds one at all. A record's identity is its namespace and name, so a claim
// re-created under a name keeps that name's history.
func historyFor(index restoreindex.Index, namespace, claim string) (restoreindex.ClaimRecord, bool) {
	for _, record := range index.Claims {
		if record.Namespace == namespace && record.Claim == claim {
			return record, true
		}
	}
	return restoreindex.ClaimRecord{}, false
}

// selectBackup returns the newest backup of one claim's record whose metadata the
// backup plane confirms present.
//
// The record's references are in the index's canonical newest-first order. A
// reference is skipped only when the plane confirms its metadata missing from a
// bucket that answered for itself, which is what makes falling back to an older
// backup safe. A presence that cannot be established denies, and so does an
// answer that is neither present nor missing: falling back there would restore a
// volume to a state nobody asked for.
func (d *Decider) selectBackup(
	ctx context.Context, record restoreindex.ClaimRecord,
) (restoreindex.Backup, error) {
	for _, backup := range record.Backups {
		presence, err := d.backupPresence(ctx, backup)
		if err != nil {
			return restoreindex.Backup{}, fmt.Errorf(
				"backup %s of volume %s: %w", backup.BackupName, backup.VolumeName, err,
			)
		}
		switch presence {
		case restorestore.PresencePresent:
			return backup, nil
		case restorestore.PresenceMissing:
			d.cfg.Logf(
				"restore-decision: backup %s of volume %s is missing from the backup plane",
				backup.BackupName, backup.VolumeName,
			)
			continue
		default:
			return restoreindex.Backup{}, fmt.Errorf(
				"backup %s of volume %s: the backup plane did not answer unambiguously",
				backup.BackupName, backup.VolumeName,
			)
		}
	}
	return restoreindex.Backup{}, errNoPresentBackup
}

// backupPresence asks the backup plane whether one reference's metadata exists.
func (d *Decider) backupPresence(
	ctx context.Context, backup restoreindex.Backup,
) (restorestore.Presence, error) {
	requestCtx, cancel := d.request(ctx)
	defer cancel()

	return d.presence.BackupPresence(requestCtx, restorestore.BackupRef{
		VolumeName: backup.VolumeName,
		BackupName: backup.BackupName,
		CreatedAt:  backup.CreatedAt,
	})
}
