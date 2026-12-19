package restorestore

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
)

// presenceProbe reports one candidate's presence.
type presenceProbe func(context.Context, BackupRef) (Presence, error)

// SelectRestorable returns the newest backup whose metadata is confirmed present,
// after confirming that every newer candidate is absent.
//
// ok is false when selection is denied: there are no candidates, or every
// candidate is confirmed missing. An answer that is not unambiguous denies
// selection with the error that caused it, after at most one probe per candidate
// considered. A candidate that cannot be ordered or addressed denies selection
// before any probe is made. Nothing about a Backup CR disappearing, or about a
// CSI snapshot being ready, is treated as evidence that a backup exists.
//
// Presence is the whole of what this reports. A present metadata object says the
// backup's block map exists, not that its blocks are intact and not that a
// snapshot of the volume is ready. An integrator that finds the selected
// candidate unready must deny the restore: falling back to an older candidate
// would restore a volume to a state the operator did not ask for.
func (b *Backend) SelectRestorable(ctx context.Context, candidates []BackupRef) (BackupRef, bool, error) {
	return selectNewestPresent(ctx, candidates, b.BackupPresence)
}

// selectNewestPresent walks candidates newest-first and stops at the first one
// confirmed present. A candidate is skipped only when it is confirmed missing.
func selectNewestPresent(
	ctx context.Context, candidates []BackupRef, probe presenceProbe,
) (BackupRef, bool, error) {
	if err := validateCandidates(candidates); err != nil {
		return BackupRef{}, false, err
	}

	ordered := slices.Clone(candidates)
	slices.SortStableFunc(ordered, newestFirst)

	for _, candidate := range ordered {
		presence, err := probe(ctx, candidate)
		if err != nil {
			return BackupRef{}, false, fmt.Errorf(
				"backup %s of volume %s: %w",
				candidate.BackupName, candidate.VolumeName, err,
			)
		}
		switch presence {
		case PresencePresent:
			return candidate, true, nil
		case PresenceMissing:
			continue
		default:
			return BackupRef{}, false, fmt.Errorf(
				"backup %s of volume %s: presence is unknown",
				candidate.BackupName, candidate.VolumeName,
			)
		}
	}
	return BackupRef{}, false, nil
}

// validateCandidates rejects every candidate that cannot be ordered or addressed,
// so a malformed reference denies selection instead of being skipped or sorted
// into a position the caller did not intend.
func validateCandidates(candidates []BackupRef) error {
	for _, candidate := range candidates {
		if err := candidate.validate(); err != nil {
			return fmt.Errorf(
				"backup %q of volume %q: %w",
				candidate.BackupName, candidate.VolumeName, err,
			)
		}
	}
	return nil
}

// validate reports whether the reference names an orderable, addressable backup.
func (r BackupRef) validate() error {
	if r.CreatedAt.IsZero() {
		return errors.New("creation time is missing")
	}
	if err := checkKeyElement("volume name", r.VolumeName); err != nil {
		return err
	}
	return checkKeyElement("backup name", r.BackupName)
}

// newestFirst orders candidates by creation time, then by a name pair so
// repeated runs consider equal-timestamped candidates in the same order.
func newestFirst(a, b BackupRef) int {
	if order := b.CreatedAt.Compare(a.CreatedAt); order != 0 {
		return order
	}
	if order := strings.Compare(b.BackupName, a.BackupName); order != 0 {
		return order
	}
	return strings.Compare(b.VolumeName, a.VolumeName)
}
