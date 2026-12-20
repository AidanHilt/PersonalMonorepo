package restoreindex

import (
	"fmt"
	"slices"
	"time"
)

// Observation is what one scan saw about one claim.
type Observation struct {
	// Namespace and Claim identify the claim.
	Namespace string
	Claim     string
	// UID is the claim object's UID as observed, empty when unknown.
	UID string
	// SourceVolume is the Longhorn volume name the claim is bound through, empty
	// when it has none.
	SourceVolume string
	// Volumes are the volume generations the scan found the claim's backups
	// under, including a generation whose completed backups it has not seen yet.
	// They are generation identities, not a claim mapping.
	Volumes []string
	// Backups are the complete completed backups the scan discovered for the
	// claim, across every volume generation it found. Incomplete, in-flight and
	// newer-than-discovered backups are simply absent; they are never evidence
	// that a retained one is gone.
	Backups []Backup
}

// Merge folds observations into index and returns the canonical result.
//
// Merge only adds. A claim record and the backups already retained for it
// survive an observation that does not mention them: a Longhorn Backup CR that
// is missing, delayed or incomplete is not evidence that the backup is gone. A
// volume generation stays recorded for the claim whether or not it has a
// retained backup, so a backup discovered on a superseded generation later is
// still found. Each claim keeps its MaxBackupsPerClaim newest by backupstore
// creation time across all generations.
//
// One backup identity has one creation time. An observation that dates a
// retained reference differently, and two observations that disagree about one
// reference, are both ambiguous and are reported rather than resolved, whether
// or not the reference survives the retention limit. A reference observed again
// at the time already recorded is the same reference and adds nothing.
//
// index has to be a validated index, which Empty supplies for an environment
// with no history yet. Merge works on a copy, so index is left as the caller
// holds it, errors included.
func Merge(index Index, observations []Observation) (Index, error) {
	merged, err := index.canonical()
	if err != nil {
		return Index{}, err
	}
	known := retainedCreationTimes(merged)
	positions := make(map[claimKey]int, len(merged.Claims)+len(observations))
	for at, record := range merged.Claims {
		positions[record.key()] = at
	}
	for at, observation := range observations {
		observed, err := observation.record()
		if err != nil {
			return Index{}, fmt.Errorf("observation %d: %w", at, err)
		}
		if err := known.observeAll(observed); err != nil {
			return Index{}, fmt.Errorf("observation %d: %w", at, err)
		}
		addObservation(&merged, positions, observed)
	}
	return merged.canonical()
}

// creationTimes is the backupstore creation time every reference is known at,
// across the retained index and every observation in one merge.
type creationTimes map[backupKey]time.Time

// retainedCreationTimes seeds the tracker from the references the index retains.
func retainedCreationTimes(index Index) creationTimes {
	known := make(creationTimes, len(index.Claims))
	for _, record := range index.Claims {
		for _, backup := range record.Backups {
			known[backup.key()] = backup.CreatedAt
		}
	}
	return known
}

// observe records backup's creation time, reporting a reference already known at
// another time.
func (known creationTimes) observe(backup Backup) error {
	at, seen := known[backup.key()]
	if !seen {
		known[backup.key()] = backup.CreatedAt
		return nil
	}
	if at.Equal(backup.CreatedAt) {
		return nil
	}
	return fmt.Errorf(
		"backup %s is recorded at both %s and %s",
		backup.key(), at.Format(time.RFC3339Nano), backup.CreatedAt.Format(time.RFC3339Nano),
	)
}

// observeAll records every reference the record holds, reporting the first one
// already known at another creation time.
func (known creationTimes) observeAll(record ClaimRecord) error {
	for _, backup := range record.Backups {
		if err := known.observe(backup); err != nil {
			return fmt.Errorf("claim %s: %w", record.key(), err)
		}
	}
	return nil
}

// addObservation folds one validated record's identity, generations and
// references into merged, creating the record when the claim is new to the index.
func addObservation(merged *Index, positions map[claimKey]int, observed ClaimRecord) {
	key := observed.key()
	at, found := positions[key]
	if !found {
		merged.Claims = append(merged.Claims, ClaimRecord{
			Namespace:     observed.Namespace,
			Claim:         observed.Claim,
			SourceVolumes: []string{},
			Backups:       []Backup{},
		})
		at = len(merged.Claims) - 1
		positions[key] = at
	}
	record := &merged.Claims[at]
	if observed.UID != "" {
		record.UID = observed.UID
	}
	if observed.SourceVolume != "" {
		record.SourceVolume = observed.SourceVolume
	}
	record.SourceVolumes = unionVolumes(record.SourceVolumes, observed.SourceVolumes)
	for _, backup := range observed.Backups {
		retained := slices.ContainsFunc(record.Backups, func(seen Backup) bool {
			return seen.key() == backup.key()
		})
		if !retained {
			record.Backups = append(record.Backups, backup)
		}
	}
}

// unionVolumes returns both generation sets as one sorted, distinct set.
func unionVolumes(recorded, observed []string) []string {
	union := slices.Clone(recorded)
	for _, volume := range observed {
		if !slices.Contains(union, volume) {
			union = append(union, volume)
		}
	}
	slices.Sort(union)
	return slices.Compact(union)
}

// record normalizes an observation into the record Merge folds in. Every entry is
// validated here, so nothing unusable reaches the merged index; whether two
// references agree on a creation time is decided across the whole merge.
func (o Observation) record() (ClaimRecord, error) {
	record := ClaimRecord{
		Namespace:     o.Namespace,
		Claim:         o.Claim,
		UID:           o.UID,
		SourceVolume:  o.SourceVolume,
		SourceVolumes: make([]string, 0, len(o.Volumes)+1),
		Backups:       make([]Backup, 0, len(o.Backups)),
	}
	if err := record.validateIdentity(); err != nil {
		return ClaimRecord{}, err
	}
	seenVolumes := make(map[string]struct{}, len(o.Volumes))
	for _, volume := range o.Volumes {
		if err := checkToken("source volume", volume); err != nil {
			return ClaimRecord{}, fmt.Errorf("claim %s: %w", record.key(), err)
		}
		if _, repeated := seenVolumes[volume]; repeated {
			return ClaimRecord{}, fmt.Errorf(
				"claim %s observes volume %s twice", record.key(), volume,
			)
		}
		seenVolumes[volume] = struct{}{}
		record.SourceVolumes = append(record.SourceVolumes, volume)
	}
	for _, backup := range o.Backups {
		if err := backup.validate(); err != nil {
			return ClaimRecord{}, fmt.Errorf("claim %s: %w", record.key(), err)
		}
		record.Backups = append(record.Backups, backup)
	}
	record.SourceVolumes = record.observedVolumes()
	return record, nil
}
