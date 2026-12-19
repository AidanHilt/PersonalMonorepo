package restoreindex

import (
	"bytes"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
)

// stagedObservation is one scan's view of a claim, with every backup it
// discovered on the claim's current volume.
func stagedObservation(claim string, backups ...Backup) Observation {
	return observationOn(claim, stagingVolume, backups...)
}

// observationOn is one scan's view of a claim bound through volume.
func observationOn(claim, volume string, backups ...Backup) Observation {
	return Observation{
		Namespace:    "miura",
		Claim:        claim,
		UID:          stagingClaimUID,
		SourceVolume: volume,
		Backups:      append([]Backup{}, backups...),
	}
}

// stagedMerge merges observations into index and fails the test on error.
func stagedMerge(t *testing.T, index Index, observations ...Observation) Index {
	t.Helper()
	merged, err := Merge(index, observations)
	if err != nil {
		t.Fatalf("Merge: %v", err)
	}
	return merged
}

// backupNames is the retained backup names of one claim record, in order.
func backupNames(t *testing.T, index Index, claim string) []string {
	t.Helper()
	for _, record := range index.Claims {
		if record.Claim != claim {
			continue
		}
		names := make([]string, 0, len(record.Backups))
		for _, backup := range record.Backups {
			names = append(names, backup.BackupName)
		}
		return names
	}
	t.Fatalf("index holds no record for claim %s", claim)
	return nil
}

func TestMergeAddsOnly(t *testing.T) {
	index := stagedClaims(ClaimRecord{
		Namespace: "miura",
		Claim:     "data",
		Backups: []Backup{
			stagedBackup(stagingVolume, "backup-new", 5),
			stagedBackup(stagingVolume, "backup-mid", 4),
		},
	})

	// A scan that only sees older backups, as happens when the Backup CRs for the
	// newer ones are late or already gone.
	merged := stagedMerge(t, index, stagedObservation("data", stagedBackup(stagingVolume, "backup-old", 1)))

	want := []string{"backup-new", "backup-mid", "backup-old"}
	if got := backupNames(t, merged, "data"); !slices.Equal(got, want) {
		t.Errorf("retained = %v, want %v", got, want)
	}
}

func TestMergeKeepsRetainedHistoryForAnEmptyObservation(t *testing.T) {
	index := stagedClaims(ClaimRecord{
		Namespace:    "miura",
		Claim:        "data",
		UID:          stagingClaimUID,
		SourceVolume: earlierVolume,
		Backups:      []Backup{stagedBackup(earlierVolume, "backup-new", 5)},
	})

	merged := stagedMerge(t, index, stagedObservation("data"))

	if got := backupNames(t, merged, "data"); !slices.Equal(got, []string{"backup-new"}) {
		t.Errorf("retained = %v, want the retained history untouched", got)
	}
	if got := merged.Claims[0].SourceVolume; got != stagingVolume {
		t.Errorf("source volume = %q, want the last observed %q", got, stagingVolume)
	}
	if got, want := volumeNames(t, merged, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("volumes = %v, want both generations %v", got, want)
	}
}

func TestMergeRecordsAClaimWithoutCompletedBackups(t *testing.T) {
	merged := stagedMerge(t, Empty(stagingEnvironment), stagedObservation("data"))

	if len(merged.Claims) != 1 {
		t.Fatalf("claims = %d, want the observed claim recorded", len(merged.Claims))
	}
	if got := merged.Claims[0].Backups; got == nil || len(got) != 0 {
		t.Fatalf("backups = %v, want an empty list", got)
	}

	encoded, err := Encode(merged)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if !bytes.Contains(encoded, []byte(`"claim":"data"`)) {
		t.Errorf("Encode = %s, want the zero-history claim retained", encoded)
	}

	// A claim recorded with no backups is not a claim with no history: a later
	// scan that finds one fills the record in.
	merged = stagedMerge(t, merged, stagedObservation("data", stagedBackup(stagingVolume, "backup-new", 5)))
	if got := backupNames(t, merged, "data"); !slices.Equal(got, []string{"backup-new"}) {
		t.Errorf("retained = %v, want backup-new", got)
	}
}

func TestMergeKeepsAGenerationWithNoBackupAcrossReload(t *testing.T) {
	// A claim with no completed backup yet, on its first generation.
	merged := stagedMerge(t, Empty(stagingEnvironment), observationOn("data", earlierVolume))

	// It is recreated on a new volume before the old one's backup appears.
	merged = stagedMerge(t, merged, observationOn("data", stagingVolume))
	if got, want := volumeNames(t, merged, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Fatalf("volumes = %v, want %v: a generation with no backup is still an identity", got, want)
	}

	// The identity survives the round trip through the document.
	encoded, err := Encode(merged)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	reloaded, err := Decode(encoded, stagingEnvironment)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if got, want := volumeNames(t, reloaded, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Fatalf("reloaded volumes = %v, want %v", got, want)
	}

	// The superseded generation's batch completes much later, and is still found.
	merged = stagedMerge(t, reloaded,
		observationOn("data", stagingVolume, stagedBackup(earlierVolume, "backup-late", 9)))
	if got, want := backupNames(t, merged, "data"), []string{"backup-late"}; !slices.Equal(got, want) {
		t.Errorf("retained = %v, want the delayed backup on the superseded generation", got)
	}
	if got := merged.Claims[0].SourceVolume; got != stagingVolume {
		t.Errorf("source volume = %q, want the current generation %q", got, stagingVolume)
	}
	if got, want := volumeNames(t, merged, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("volumes = %v, want %v", got, want)
	}
}

func TestMergeKeepsAGenerationWhoseBackupFallsOutOfRetention(t *testing.T) {
	merged := stagedMerge(t, Empty(stagingEnvironment),
		observationOn("data", earlierVolume, stagedBackup(earlierVolume, "backup-old", 1)))
	if got, want := volumeNames(t, merged, "data"), []string{earlierVolume}; !slices.Equal(got, want) {
		t.Fatalf("volumes = %v, want %v", got, want)
	}

	merged = stagedMerge(t, merged, observationOn("data", stagingVolume,
		stagedBackup(stagingVolume, "backup-c", 5),
		stagedBackup(stagingVolume, "backup-b", 4),
		stagedBackup(stagingVolume, "backup-a", 3),
	))

	if got, want := backupNames(t, merged, "data"), []string{"backup-c", "backup-b", "backup-a"}; !slices.Equal(got, want) {
		t.Fatalf("retained = %v, want %v", got, want)
	}
	// backup-old is gone from the retained list, so only the generation list keeps
	// its volume discoverable.
	if got, want := volumeNames(t, merged, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("volumes = %v, want %v after the superseded backup fell out", got, want)
	}
	if got := merged.Volumes(); !slices.Contains(got, earlierVolume) {
		t.Errorf("Volumes = %v, want the superseded generation exposed", got)
	}

	// A later scan of the superseded generation that rediscovers the dropped
	// backup puts it back only if it belongs in the newest three.
	merged = stagedMerge(t, merged, observationOn("data", stagingVolume, stagedBackup(earlierVolume, "backup-old", 1)))
	if got, want := backupNames(t, merged, "data"), []string{"backup-c", "backup-b", "backup-a"}; !slices.Equal(got, want) {
		t.Errorf("retained = %v, want %v: the limit holds across generations", got, want)
	}
}

func TestMergeRecordsAGenerationWithNoBackupAtAll(t *testing.T) {
	merged := stagedMerge(t, Empty(stagingEnvironment), Observation{
		Namespace:    "miura",
		Claim:        "data",
		UID:          stagingClaimUID,
		SourceVolume: stagingVolume,
		Volumes:      []string{earlierVolume},
	})

	if got, want := volumeNames(t, merged, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("volumes = %v, want %v", got, want)
	}
	if got := merged.Claims[0].Backups; got == nil || len(got) != 0 {
		t.Errorf("backups = %v, want an empty list", got)
	}
}

func TestMergeAcrossVolumeGenerations(t *testing.T) {
	index := stagedClaims(ClaimRecord{
		Namespace:    "miura",
		Claim:        "data",
		SourceVolume: earlierVolume,
		Backups: []Backup{
			stagedBackup(earlierVolume, "backup-a", 3),
			stagedBackup(earlierVolume, "backup-b", 2),
		},
	})

	merged := stagedMerge(t, index, stagedObservation("data",
		stagedBackup(stagingVolume, "backup-c", 5),
		stagedBackup(stagingVolume, "backup-d", 4),
	))

	if got, want := backupNames(t, merged, "data"), []string{"backup-c", "backup-d", "backup-a"}; !slices.Equal(got, want) {
		t.Errorf("retained = %v, want %v (newest three across generations)", got, want)
	}
	if got := merged.Claims[0].SourceVolume; got != stagingVolume {
		t.Errorf("source volume = %q, want the current generation %q", got, stagingVolume)
	}

	// The older generation's newest backups still outrank nothing: a later scan
	// that rediscovers the older generation must not resurrect a dropped one past
	// the retention limit.
	merged = stagedMerge(t, merged, stagedObservation("data", stagedBackup(earlierVolume, "backup-b", 2)))
	if got, want := backupNames(t, merged, "data"), []string{"backup-c", "backup-d", "backup-a"}; !slices.Equal(got, want) {
		t.Errorf("retained = %v, want %v", got, want)
	}
}

func TestMergeKeepsOneBackupNameOnTwoVolumes(t *testing.T) {
	merged := stagedMerge(t, Empty(stagingEnvironment), stagedObservation("data",
		stagedBackup(earlierVolume, "backup-shared", 3),
		stagedBackup(stagingVolume, "backup-shared", 3),
	))

	names := backupNames(t, merged, "data")
	if len(names) != 2 {
		t.Fatalf("retained = %v, want both volumes' backup-shared kept", names)
	}
	volumes := make([]string, 0, len(merged.Claims[0].Backups))
	for _, backup := range merged.Claims[0].Backups {
		if backup.BackupName != "backup-shared" {
			t.Fatalf("retained backup = %s, want backup-shared", backup.BackupName)
		}
		volumes = append(volumes, backup.VolumeName)
	}
	// Equal creation times order by descending name, as restorestore orders them,
	// so the greater volume name comes first.
	if !slices.Equal(volumes, []string{stagingVolume, earlierVolume}) {
		t.Errorf("volumes = %v, want %v", volumes, []string{stagingVolume, earlierVolume})
	}

	// Rediscovering the same backup name on the current volume adds nothing.
	merged = stagedMerge(t, merged, stagedObservation("data", stagedBackup(stagingVolume, "backup-shared", 3)))
	if got := len(merged.Claims[0].Backups); got != 2 {
		t.Errorf("retained = %d backups, want 2", got)
	}
}

func TestMergeOrdersEqualTimestampsDeterministically(t *testing.T) {
	observations := []Observation{
		stagedObservation("data",
			stagedBackup(stagingVolume, "backup-d", 4),
			stagedBackup(stagingVolume, "backup-b", 4),
			stagedBackup(stagingVolume, "backup-c", 4),
			stagedBackup(stagingVolume, "backup-a", 4),
		),
	}
	merged := stagedMerge(t, Empty(stagingEnvironment), observations...)

	// Ties break on descending backup name, and the limit keeps the three greatest
	// names of the equal-timestamped set.
	if got, want := backupNames(t, merged, "data"), []string{"backup-d", "backup-c", "backup-b"}; !slices.Equal(got, want) {
		t.Errorf("retained = %v, want %v", got, want)
	}
}

func TestMergeIsDeterministicAcrossObservationOrder(t *testing.T) {
	newest := stagedObservation("data", stagedBackup(stagingVolume, "backup-new", 5))
	older := stagedObservation("data", stagedBackup(earlierVolume, "backup-old", 1))
	other := stagedObservation("logs", stagedBackup(stagingVolume, "backup-log", 2))

	forwards := stagedMerge(t, Empty(stagingEnvironment), newest, older, other)
	backwards := stagedMerge(t, Empty(stagingEnvironment), other, older, newest)

	forwardBytes, err := Encode(forwards)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	backwardBytes, err := Encode(backwards)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if !bytes.Equal(forwardBytes, backwardBytes) {
		t.Errorf("Encode = %s and %s, want the same document", forwardBytes, backwardBytes)
	}
}

func TestMergeFoldsARepeatedReference(t *testing.T) {
	// A scan that walks two volume generations can reach the same backup twice.
	merged := stagedMerge(t, Empty(stagingEnvironment), stagedObservation("data",
		stagedBackup(stagingVolume, "backup-new", 5),
		stagedBackup(stagingVolume, "backup-new", 5),
	))
	if got := backupNames(t, merged, "data"); !slices.Equal(got, []string{"backup-new"}) {
		t.Errorf("retained = %v, want one backup-new", got)
	}
}

func TestMergeRejectsInvalidObservation(t *testing.T) {
	tests := []struct {
		name        string
		observation Observation
		wantErr     string
	}{
		{
			name:        "no claim namespace",
			observation: Observation{Claim: "data", Backups: []Backup{}},
			wantErr:     "claim namespace",
		},
		{
			name:        "claim name that is not one identifier",
			observation: Observation{Namespace: "miura", Claim: "../data", Backups: []Backup{}},
			wantErr:     "claim name",
		},
		{
			name: "claim uid that is not one identifier",
			observation: Observation{
				Namespace: "miura", Claim: "data", UID: "../uid", Backups: []Backup{},
			},
			wantErr: "claim uid",
		},
		{
			name: "source volume that is not one identifier",
			observation: Observation{
				Namespace: "miura", Claim: "data", SourceVolume: "../volume", Backups: []Backup{},
			},
			wantErr: "source volume",
		},
		{
			name: "observed generation that is not one identifier",
			observation: Observation{
				Namespace: "miura", Claim: "data", Volumes: []string{"../volume"}, Backups: []Backup{},
			},
			wantErr: "source volume",
		},
		{
			name: "generation observed twice",
			observation: Observation{
				Namespace: "miura", Claim: "data",
				Volumes: []string{stagingVolume, stagingVolume}, Backups: []Backup{},
			},
			wantErr: "twice",
		},
		{
			name: "backup without a creation time",
			observation: Observation{
				Namespace: "miura", Claim: "data",
				Backups: []Backup{{VolumeName: stagingVolume, BackupName: "backup-new"}},
			},
			wantErr: "creation time",
		},
		{
			name: "backup the backupstore cannot address",
			observation: Observation{
				Namespace: "miura", Claim: "data",
				Backups: []Backup{stagedBackup("../escape", "backup-new", 3)},
			},
			wantErr: "volume name",
		},
		{
			name: "one backup observed at two creation times",
			observation: Observation{
				Namespace: "miura", Claim: "data",
				Backups: []Backup{
					stagedBackup(stagingVolume, "backup-new", 3),
					stagedBackup(stagingVolume, "backup-new", 4),
				},
			},
			wantErr: "is recorded at both",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := Merge(Empty(stagingEnvironment), []Observation{tt.observation})
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("Merge = %v, want an error mentioning %q", err, tt.wantErr)
			}
		})
	}
}

func TestMergeRejectsAnInvalidIndex(t *testing.T) {
	invalid := Empty(stagingEnvironment)
	invalid.Version = 0

	if _, err := Merge(invalid, []Observation{stagedObservation("data")}); err == nil ||
		!strings.Contains(err.Error(), "schema version") {
		t.Fatalf("Merge = %v, want an error mentioning the schema version", err)
	}
}

func TestMergeRejectsConflictingCreationTimes(t *testing.T) {
	// One backup identity is one backupstore creation time. A retained reference
	// reported at another time, and two observations that disagree about one
	// reference, are both ambiguous, and neither is resolved by keeping a time.
	index := stagedClaims(ClaimRecord{
		Namespace:    "miura",
		Claim:        "data",
		SourceVolume: stagingVolume,
		Backups: []Backup{
			stagedBackup(stagingVolume, "backup-new", 5),
			stagedBackup(stagingVolume, "backup-mid", 4),
			stagedBackup(stagingVolume, "backup-old", 3),
		},
	})

	tests := []struct {
		name         string
		observations []Observation
	}{
		{
			name: "retained reference dated differently",
			observations: []Observation{
				stagedObservation("data", stagedBackup(stagingVolume, "backup-new", 4)),
			},
		},
		{
			name: "two observations disagreeing",
			observations: []Observation{
				stagedObservation("data", stagedBackup(stagingVolume, "backup-late", 1)),
				stagedObservation("data", stagedBackup(stagingVolume, "backup-late", 2)),
			},
		},
		{
			// The claim already retains three newer backups, so the reference the two
			// observations disagree about never survives the limit. The conflict is
			// still reported rather than resolved into one of the two times.
			name: "disagreement outside the retention limit",
			observations: []Observation{
				stagedObservation("data", stagedBackup(stagingVolume, "backup-ancient", 1)),
				stagedObservation("data", stagedBackup(stagingVolume, "backup-ancient", 2)),
			},
		},
		{
			name: "disagreement inside one observation",
			observations: []Observation{
				stagedObservation("data",
					stagedBackup(stagingVolume, "backup-late", 1),
					stagedBackup(stagingVolume, "backup-late", 2),
				),
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			before := deepCopy(index)
			merged, err := Merge(index, tt.observations)
			if err == nil || !strings.Contains(err.Error(), "is recorded at both") {
				t.Fatalf("Merge = (%+v, %v), want an error naming both times", merged, err)
			}
			if len(merged.Claims) != 0 {
				t.Errorf("Merge = %+v, want no index beside the error", merged)
			}
			if !reflect.DeepEqual(index, before) {
				t.Errorf("index = %+v, want it left as %+v", index, before)
			}
		})
	}
}

func TestMergeAcceptsAgreeingReferences(t *testing.T) {
	index := stagedClaims(ClaimRecord{
		Namespace:    "miura",
		Claim:        "data",
		SourceVolume: stagingVolume,
		Backups:      []Backup{stagedBackup(stagingVolume, "backup-new", 5)},
	})

	// The same reference seen again at the time already recorded is the same
	// reference, and adds nothing.
	merged := stagedMerge(t, index,
		stagedObservation("data", stagedBackup(stagingVolume, "backup-new", 5)),
		stagedObservation("data", stagedBackup(stagingVolume, "backup-new", 5)),
	)
	if got := backupNames(t, merged, "data"); !slices.Equal(got, []string{"backup-new"}) {
		t.Errorf("retained = %v, want one backup-new", got)
	}

	// One backup name on two volumes is two backups, which are free to differ in
	// creation time.
	merged = stagedMerge(t, index, stagedObservation("data",
		stagedBackup(stagingVolume, "backup-shared", 2),
		stagedBackup(earlierVolume, "backup-shared", 1),
	))
	want := []string{"backup-new", "backup-shared", "backup-shared"}
	if got := backupNames(t, merged, "data"); !slices.Equal(got, want) {
		t.Errorf("retained = %v, want %v", got, want)
	}
}

func TestTieBreaksMatchRestorestoreNewestFirst(t *testing.T) {
	// The same four references restorestore's own tie-break test orders, so the two
	// packages' expectations of equal-timestamped candidates cannot drift apart:
	// newest creation time first, then descending backup name, then descending
	// volume name, which is the order restorestore.SelectRestorable selects in.
	at := stagedTime(4)
	tieBreak := func(volume, backup string) Backup {
		return Backup{VolumeName: volume, BackupName: backup, CreatedAt: at}
	}
	tied := []Backup{
		{VolumeName: "pvc-a", BackupName: "backup-1", CreatedAt: at.Add(-time.Hour)},
		tieBreak("pvc-b", "backup-2"),
		tieBreak("pvc-a", "backup-2"),
		tieBreak("pvc-b", "backup-1"),
	}

	ordered := slices.Clone(tied)
	slices.SortStableFunc(ordered, newerFirst)
	got := make([]string, 0, len(ordered))
	for _, backup := range ordered {
		got = append(got, backup.VolumeName+"/"+backup.BackupName)
	}
	want := []string{"pvc-b/backup-2", "pvc-a/backup-2", "pvc-b/backup-1", "pvc-a/backup-1"}
	if !slices.Equal(got, want) {
		t.Errorf("order = %v, want %v", got, want)
	}

	// The retention limit keeps exactly the references restorestore would consider
	// first, in that order.
	merged := stagedMerge(t, Empty(stagingEnvironment), observationOn("data", stagingVolume, tied...))
	retained := make([]string, 0, len(want))
	for _, backup := range merged.Claims[0].Backups {
		retained = append(retained, backup.VolumeName+"/"+backup.BackupName)
	}
	if !slices.Equal(retained, want[:MaxBackupsPerClaim]) {
		t.Errorf("retained = %v, want %v", retained, want[:MaxBackupsPerClaim])
	}
}
