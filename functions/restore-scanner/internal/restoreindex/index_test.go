package restoreindex

import (
	"bytes"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
)

const (
	stagingEnvironment = "staging"
	// stagingVolume is the CSI volume handle restorestore's fixtures use, which
	// keeps reference validation pinned to a name the backupstore layout accepts.
	stagingVolume = "pvc-6c7ad0a3-0759-4510-9f52-cae8717a7f26"
	// earlierVolume is a superseded generation of the same claim's volume.
	earlierVolume = "pvc-1d0e4f22-5c31-4d7b-9b0e-2a6c8f5d3e11"
	// stagingClaimUID is one claim object's identity.
	stagingClaimUID = "8f14e45f-ceea-467a-9a5b-0bd1c9e7c1a0"
	// stagingYear is the year every fixture timestamp sits in.
	stagingYear = 2026
)

// stagedTime is the fixture clock offset by hour.
func stagedTime(hour int) time.Time {
	return time.Date(stagingYear, time.March, 1, hour, 0, 0, 0, time.UTC)
}

// stagedBackup builds one reference created at a fixed offset.
func stagedBackup(volume, name string, hour int) Backup {
	return Backup{VolumeName: volume, BackupName: name, CreatedAt: stagedTime(hour)}
}

// stagedClaims returns a valid index over the given records.
func stagedClaims(records ...ClaimRecord) Index {
	return Index{
		Version:     Version,
		Environment: stagingEnvironment,
		Claims:      append([]ClaimRecord{}, records...),
	}
}

// stagedRecord is a valid claim record holding one reference.
func stagedRecord() ClaimRecord {
	return ClaimRecord{
		Namespace:    "miura",
		Claim:        "data",
		UID:          stagingClaimUID,
		SourceVolume: stagingVolume,
		Backups:      []Backup{stagedBackup(stagingVolume, "backup-new", 3)},
	}
}

// volumeNames is the generation list one claim record holds, in order.
func volumeNames(t *testing.T, index Index, claim string) []string {
	t.Helper()
	for _, record := range index.Claims {
		if record.Claim == claim {
			return record.SourceVolumes
		}
	}
	t.Fatalf("index holds no record for claim %s", claim)
	return nil
}

func TestEncodeIsDeterministic(t *testing.T) {
	index := stagedClaims(
		ClaimRecord{
			Namespace: "miura",
			Claim:     "zeta",
			Backups:   []Backup{},
		},
		ClaimRecord{
			Namespace:    "miura",
			Claim:        "data",
			UID:          stagingClaimUID,
			SourceVolume: stagingVolume,
			Backups: []Backup{
				stagedBackup(stagingVolume, "backup-old", 1),
				stagedBackup(stagingVolume, "backup-new", 3),
			},
		},
	)

	want := `{"version":1,"environment":"staging","claims":[` +
		`{"namespace":"miura","claim":"data","claimUID":"` + stagingClaimUID + `",` +
		`"sourceVolume":"` + stagingVolume + `","sourceVolumes":["` + stagingVolume + `"],"backups":[` +
		`{"volumeName":"` + stagingVolume + `","backupName":"backup-new","createdAt":"2026-03-01T03:00:00Z"},` +
		`{"volumeName":"` + stagingVolume + `","backupName":"backup-old","createdAt":"2026-03-01T01:00:00Z"}]},` +
		`{"namespace":"miura","claim":"zeta","sourceVolumes":[],"backups":[]}]}`

	encoded, err := Encode(index)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if string(encoded) != want {
		t.Fatalf("Encode = %s, want %s", encoded, want)
	}

	again, err := Encode(index)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if !bytes.Equal(encoded, again) {
		t.Errorf("Encode = %s and %s, want the same bytes", encoded, again)
	}
}

func TestEncodeCapsRetainedHistory(t *testing.T) {
	index := stagedClaims(ClaimRecord{
		Namespace: "miura",
		Claim:     "data",
		Backups: []Backup{
			stagedBackup(stagingVolume, "backup-1", 1),
			stagedBackup(stagingVolume, "backup-4", 4),
			stagedBackup(stagingVolume, "backup-2", 2),
			stagedBackup(stagingVolume, "backup-3", 3),
		},
	})

	encoded, err := Encode(index)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	for _, kept := range []string{"backup-4", "backup-3", "backup-2"} {
		if !bytes.Contains(encoded, []byte(kept)) {
			t.Errorf("Encode = %s, want it to keep %s", encoded, kept)
		}
	}
	if bytes.Contains(encoded, []byte("backup-1")) {
		t.Errorf("Encode = %s, want the superseded backup dropped", encoded)
	}
}

func TestEncodeKeepsEveryVolumeGeneration(t *testing.T) {
	// The superseded generation holds no retained backup, so only the record's
	// generation list keeps it discoverable.
	index := stagedClaims(ClaimRecord{
		Namespace:     "miura",
		Claim:         "data",
		SourceVolume:  stagingVolume,
		SourceVolumes: []string{earlierVolume},
		Backups:       []Backup{stagedBackup(stagingVolume, "backup-new", 3)},
	})

	encoded, err := Encode(index)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	decoded, err := Decode(encoded, stagingEnvironment)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if got, want := volumeNames(t, decoded, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("volumes = %v, want %v", got, want)
	}
}

func TestEncodeDerivesGenerationsFromRetainedReferences(t *testing.T) {
	index := stagedClaims(ClaimRecord{
		Namespace: "miura",
		Claim:     "data",
		Backups: []Backup{
			stagedBackup(stagingVolume, "backup-new", 3),
			stagedBackup(earlierVolume, "backup-old", 1),
		},
	})

	encoded, err := Encode(index)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	decoded, err := Decode(encoded, stagingEnvironment)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	if got, want := volumeNames(t, decoded, "data"), []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("volumes = %v, want every reference's generation %v", got, want)
	}
}

func TestEncodeRejectsInvalidIndex(t *testing.T) {
	tests := []struct {
		name    string
		degrade func(index *Index)
		wantErr string
	}{
		{
			name:    "schema version zero",
			degrade: func(index *Index) { index.Version = 0 },
			wantErr: "schema version",
		},
		{
			name:    "unsupported schema version",
			degrade: func(index *Index) { index.Version = Version + 1 },
			wantErr: "schema version",
		},
		{
			name:    "no environment",
			degrade: func(index *Index) { index.Environment = "" },
			wantErr: "environment",
		},
		{
			name:    "environment that is not one identifier",
			degrade: func(index *Index) { index.Environment = "../staging" },
			wantErr: "environment",
		},
		{
			name:    "no claims list",
			degrade: func(index *Index) { index.Claims = nil },
			wantErr: "claims list",
		},
		{
			name:    "no backups list",
			degrade: func(index *Index) { index.Claims[0].Backups = nil },
			wantErr: "backups list",
		},
		{
			name:    "no claim namespace",
			degrade: func(index *Index) { index.Claims[0].Namespace = "" },
			wantErr: "claim namespace",
		},
		{
			name:    "claim name that is not one identifier",
			degrade: func(index *Index) { index.Claims[0].Claim = "../data" },
			wantErr: "claim name",
		},
		{
			name:    "claim uid that is not one identifier",
			degrade: func(index *Index) { index.Claims[0].UID = "../uid" },
			wantErr: "claim uid",
		},
		{
			name:    "source volume that is not one identifier",
			degrade: func(index *Index) { index.Claims[0].SourceVolume = "../volume" },
			wantErr: "source volume",
		},
		{
			name: "recorded generation that is not one identifier",
			degrade: func(index *Index) {
				index.Claims[0].SourceVolumes = []string{"../volume"}
			},
			wantErr: "source volume",
		},
		{
			name: "generation recorded twice",
			degrade: func(index *Index) {
				index.Claims[0].SourceVolumes = []string{stagingVolume, stagingVolume}
			},
			wantErr: "twice",
		},
		{
			name: "backup without a creation time",
			degrade: func(index *Index) {
				index.Claims[0].Backups[0].CreatedAt = time.Time{}
			},
			wantErr: "creation time",
		},
		{
			name: "backup the backupstore cannot address",
			degrade: func(index *Index) {
				index.Claims[0].Backups[0].BackupName = "../backup"
			},
			wantErr: "backup name",
		},
		{
			name: "claim held twice",
			degrade: func(index *Index) {
				index.Claims = append(index.Claims, stagedRecord())
			},
			wantErr: "twice",
		},
		{
			name: "backup held twice",
			degrade: func(index *Index) {
				index.Claims[0].Backups = []Backup{
					stagedBackup(stagingVolume, "backup-new", 3),
					stagedBackup(stagingVolume, "backup-new", 3),
				}
			},
			wantErr: "twice",
		},
		{
			name: "backup recorded at two creation times",
			degrade: func(index *Index) {
				index.Claims[0].Backups = []Backup{
					stagedBackup(stagingVolume, "backup-new", 3),
					stagedBackup(stagingVolume, "backup-new", 4),
				}
			},
			wantErr: "recorded at both",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			index := stagedClaims(stagedRecord())
			tt.degrade(&index)

			if _, err := Encode(index); err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("Encode = %v, want an error mentioning %q", err, tt.wantErr)
			}
		})
	}
}

func TestEncodeValidatesEveryReferenceBeforeTheRetentionCap(t *testing.T) {
	// The retention cap drops the fourth and later references, so an invalid or
	// repeated one there has to be reported instead of disappearing.
	tests := []struct {
		name   string
		fourth Backup
	}{
		{
			name:   "invalid reference",
			fourth: Backup{VolumeName: stagingVolume, BackupName: "backup-1"},
		},
		{
			name: "reference the backupstore cannot address",
			fourth: Backup{
				VolumeName: "../escape", BackupName: "backup-1", CreatedAt: stagedTime(1),
			},
		},
		{
			name:   "repeated reference",
			fourth: stagedBackup(stagingVolume, "backup-3", 3),
		},
		{
			name:   "reference at a conflicting creation time",
			fourth: stagedBackup(stagingVolume, "backup-3", 1),
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			index := stagedClaims(ClaimRecord{
				Namespace: "miura",
				Claim:     "data",
				Backups: []Backup{
					stagedBackup(stagingVolume, "backup-4", 4),
					stagedBackup(stagingVolume, "backup-3", 3),
					stagedBackup(stagingVolume, "backup-2", 2),
					tt.fourth,
				},
			})

			if _, err := Encode(index); err == nil {
				t.Fatal("Encode = nil, want the fourth reference reported")
			}
		})
	}
}

func TestEncodeLeavesTheIndexAsGiven(t *testing.T) {
	// Every normalization canonicalization does, and every failure it reports,
	// happens to a copy: a caller's index is not rewritten under it.
	offset := time.FixedZone("staged", 2*60*60)
	index := stagedClaims(ClaimRecord{
		Namespace: "miura",
		Claim:     "data",
		Backups: []Backup{
			{VolumeName: stagingVolume, BackupName: "backup-new", CreatedAt: stagedTime(5).In(offset)},
			{VolumeName: stagingVolume, BackupName: "backup-bad"},
		},
	})
	before := deepCopy(index)

	if _, err := Encode(index); err == nil {
		t.Fatal("Encode = nil, want the reference without a creation time reported")
	}
	if !reflect.DeepEqual(index, before) {
		t.Errorf("index = %+v, want it unchanged as %+v", index, before)
	}

	valid := stagedClaims(ClaimRecord{
		Namespace: "miura",
		Claim:     "data",
		Backups: []Backup{
			{VolumeName: stagingVolume, BackupName: "backup-new", CreatedAt: stagedTime(5).In(offset)},
		},
	})
	before = deepCopy(valid)
	if _, err := Encode(valid); err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if !reflect.DeepEqual(valid, before) {
		t.Errorf("index = %+v, want it unchanged as %+v", valid, before)
	}
}

// deepCopy copies index without normalizing anything.
func deepCopy(index Index) Index {
	copied := Index{
		Version:     index.Version,
		Environment: index.Environment,
		Claims:      slices.Clone(index.Claims),
	}
	for at := range copied.Claims {
		copied.Claims[at].SourceVolumes = slices.Clone(copied.Claims[at].SourceVolumes)
		copied.Claims[at].Backups = slices.Clone(copied.Claims[at].Backups)
	}
	return copied
}

func TestEncodeBoundsTheDocumentByTheStore(t *testing.T) {
	// A record's generation list is bounded only by the document the store
	// accepts, and exceeding it is reported rather than truncated.
	index := stagedClaims(ClaimRecord{
		Namespace:     "miura",
		Claim:         "data",
		SourceVolumes: []string{strings.Repeat("v", maxIndexBytes)},
		Backups:       []Backup{},
	})

	if _, err := Encode(index); err == nil || !strings.Contains(err.Error(), "more than") {
		t.Fatalf("Encode = %v, want an error mentioning the store's bound", err)
	}
}

func TestDecodeRoundTripsTheCanonicalDocument(t *testing.T) {
	want := stagedClaims(
		ClaimRecord{
			Namespace: "miura",
			Claim:     "data",
			UID:       stagingClaimUID,
			// The claim's current volume, beside a retained earlier generation.
			SourceVolume: stagingVolume,
			Backups: []Backup{
				stagedBackup(stagingVolume, "backup-new", 3),
				stagedBackup(earlierVolume, "backup-old", 1),
			},
		},
		ClaimRecord{
			Namespace: "miura",
			Claim:     "zeta",
			Backups:   []Backup{},
		},
	)

	encoded, err := Encode(want)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	decoded, err := Decode(encoded, stagingEnvironment)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	encodedAgain, err := Encode(decoded)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if !bytes.Equal(encoded, encodedAgain) {
		t.Errorf("re-encode = %s, want %s", encodedAgain, encoded)
	}
	if len(decoded.Claims) != 2 {
		t.Fatalf("Decode claims = %d, want 2", len(decoded.Claims))
	}
	if got := decoded.Claims[0].Backups; len(got) != 2 ||
		got[0].BackupName != "backup-new" || got[1].BackupName != "backup-old" {
		t.Errorf("Decode backups = %v, want backup-new then backup-old", got)
	}
	if got, want := decoded.Claims[0].SourceVolumes, []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("Decode volumes = %v, want %v", got, want)
	}
	if got := decoded.Claims[1].Backups; got == nil || len(got) != 0 {
		t.Errorf("Decode zero-history backups = %v, want an empty list", got)
	}
}

func TestDecodeNormalizesTimestampOffsets(t *testing.T) {
	document := `{"version":1,"environment":"staging","claims":[{` +
		`"namespace":"miura","claim":"data","sourceVolumes":["` + stagingVolume + `"],"backups":[{` +
		`"volumeName":"` + stagingVolume + `","backupName":"backup-new",` +
		`"createdAt":"2026-03-01T05:00:00+02:00"}]}]}`

	index, err := Decode([]byte(document), stagingEnvironment)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	got := index.Claims[0].Backups[0].CreatedAt
	if !got.Equal(stagedTime(3)) {
		t.Fatalf("createdAt = %s, want %s", got, stagedTime(3))
	}
	if got.Location() != time.UTC {
		t.Errorf("createdAt location = %s, want UTC", got.Location())
	}
}

// stagedDocumentBackup renders one reference for a document literal.
func stagedDocumentBackup(name string, hour int) string {
	return `{"volumeName":"` + stagingVolume + `","backupName":"` + name +
		`","createdAt":"2026-03-01T0` + string(rune('0'+hour)) + `:00:00Z"}`
}

// stagedDocumentClaims wraps claim records in a staging document literal.
func stagedDocumentClaims(records string) string {
	return `{"version":1,"environment":"staging","claims":[` + records + `]}`
}

// stagedDocumentRecord wraps a namespace/claim pair, its generations and its
// backups.
func stagedDocumentRecord(namespace, claim, volumes, backups string) string {
	return `{"namespace":"` + namespace + `","claim":"` + claim + `","sourceVolumes":[` +
		volumes + `],"backups":[` + backups + `]}`
}

// stagedDocumentRecordOn is one record on a single generation.
func stagedDocumentRecordOn(namespace, claim, backups string) string {
	return stagedDocumentRecord(namespace, claim, `"`+stagingVolume+`"`, backups)
}

func TestDecodeRejectsInvalidDocument(t *testing.T) {
	tests := []struct {
		name     string
		document string
		wantErr  string
	}{
		{
			name:    "empty body",
			wantErr: "parsing",
		},
		{
			name:     "not json",
			document: "not-json",
			wantErr:  "parsing",
		},
		{
			name:     "truncated document",
			document: `{"version":1,"environment":"staging","claims":[`,
			wantErr:  "parsing",
		},
		{
			name:     "content after the document",
			document: stagedDocumentClaims("") + `{}`,
			wantErr:  "after its document",
		},
		{
			name:     "unknown field",
			document: `{"version":1,"environment":"staging","claims":[],"extra":1}`,
			wantErr:  "does not declare",
		},
		{
			name:     "no schema version",
			document: `{"environment":"staging","claims":[]}`,
			wantErr:  "schema version",
		},
		{
			name:     "unsupported schema version",
			document: `{"version":2,"environment":"staging","claims":[]}`,
			wantErr:  "schema version",
		},
		{
			name:     "another environment",
			document: `{"version":1,"environment":"production","claims":[]}`,
			wantErr:  "production",
		},
		{
			name:     "no environment",
			document: `{"version":1,"claims":[]}`,
			wantErr:  "environment",
		},
		{
			name:     "no claims list",
			document: `{"version":1,"environment":"staging"}`,
			wantErr:  "claims list",
		},
		{
			name:     "null claims list",
			document: `{"version":1,"environment":"staging","claims":null}`,
			wantErr:  "claims list",
		},
		{
			name:     "record without a backups list",
			document: `{"version":1,"environment":"staging","claims":[{"namespace":"miura","claim":"data"}]}`,
			wantErr:  "backups list",
		},
		{
			name: "record with a null backups list",
			document: `{"version":1,"environment":"staging","claims":[{` +
				`"namespace":"miura","claim":"data","backups":null}]}`,
			wantErr: "backups list",
		},
		{
			name: "record without a generations list",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","backups":[]}`),
			wantErr: "source volumes list",
		},
		{
			name: "record with a null generations list",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","sourceVolumes":null,"backups":[]}`),
			wantErr: "source volumes list",
		},
		{
			name: "record whose generations are out of order",
			document: stagedDocumentClaims(stagedDocumentRecord("miura", "data",
				`"`+stagingVolume+`","`+earlierVolume+`"`, "")),
			wantErr: "out of order",
		},
		{
			name: "record whose current volume is not a recorded generation",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","sourceVolume":"` + stagingVolume + `",` +
					`"sourceVolumes":["` + earlierVolume + `"],"backups":[]}`),
			wantErr: "not a recorded source volume",
		},
		{
			name: "record holding a backup from an unrecorded generation",
			document: stagedDocumentClaims(stagedDocumentRecord("miura", "data", "",
				stagedDocumentBackup("backup-new", 3))),
			wantErr: "not a recorded source volume",
		},
		{
			name:     "records out of order",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "zeta", "") + `,` + stagedDocumentRecordOn("miura", "data", "")),
			wantErr:  "after",
		},
		{
			name: "backups out of order",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				stagedDocumentBackup("backup-old", 1)+`,`+stagedDocumentBackup("backup-new", 3))),
			wantErr: "order",
		},
		{
			name: "more backups than are retained",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				stagedDocumentBackup("backup-4", 4)+`,`+stagedDocumentBackup("backup-3", 3)+`,`+
					stagedDocumentBackup("backup-2", 2)+`,`+stagedDocumentBackup("backup-1", 1))),
			wantErr: "more than",
		},
		{
			name:     "claim held twice",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data", "") + `,` + stagedDocumentRecordOn("miura", "data", "")),
			wantErr:  "twice",
		},
		{
			name: "backup held twice",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				stagedDocumentBackup("backup-new", 3)+`,`+stagedDocumentBackup("backup-new", 3))),
			wantErr: "twice",
		},
		{
			name: "backup recorded at two creation times",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				stagedDocumentBackup("backup-new", 3)+`,`+stagedDocumentBackup("backup-new", 4))),
			wantErr: "recorded at both",
		},
		{
			name: "backup without a creation time",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				`{"volumeName":"`+stagingVolume+`","backupName":"backup-new","createdAt":"0001-01-01T00:00:00Z"}`)),
			wantErr: "creation time",
		},
		{
			name: "backup the backupstore cannot address",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				`{"volumeName":"../escape","backupName":"backup-new","createdAt":"2026-03-01T03:00:00Z"}`)),
			wantErr: "volume name",
		},
		{
			name:     "claim without a namespace",
			document: stagedDocumentClaims(stagedDocumentRecordOn("", "data", "")),
			wantErr:  "claim namespace",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			index, err := Decode([]byte(tt.document), stagingEnvironment)
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("Decode = %v, want an error mentioning %q", err, tt.wantErr)
			}
			if len(index.Claims) != 0 {
				t.Errorf("Decode = %+v, want no index beside the error", index)
			}
		})
	}
}

func TestDecodeRejectsRepeatedObjectKeys(t *testing.T) {
	// A key repeated inside one object is ambiguous, and encoding/json would read
	// the last of the two silently, so every level is checked.
	tests := []struct {
		name     string
		document string
		wantErr  string
	}{
		{
			name:     "repeated root key",
			document: `{"version":1,"version":1,"environment":"staging","claims":[]}`,
			wantErr:  "twice",
		},
		{
			name: "repeated claim key",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","claim":"data","sourceVolumes":[],"backups":[]}`),
			wantErr: "twice",
		},
		{
			name: "repeated generation list",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","sourceVolumes":[],` +
					`"sourceVolumes":[],"backups":[]}`),
			wantErr: "twice",
		},
		{
			name: "repeated backup key",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				`{"volumeName":"`+stagingVolume+`","backupName":"backup-new",`+
					`"backupName":"backup-new","createdAt":"2026-03-01T03:00:00Z"}`)),
			wantErr: "twice",
		},
		{
			name: "repeated key in a nested object",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				`{"volumeName":"`+stagingVolume+`","backupName":"backup-new",`+
					`"createdAt":"2026-03-01T03:00:00Z",`+
					`"createdAt":"2026-03-01T04:00:00Z"}`)),
			wantErr: "twice",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			index, err := Decode([]byte(tt.document), stagingEnvironment)
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("Decode = %v, want an error mentioning %q", err, tt.wantErr)
			}
			if len(index.Claims) != 0 {
				t.Errorf("Decode = %+v, want no index beside the error", index)
			}
		})
	}
}

func TestDecodeRequiresExactFieldSpelling(t *testing.T) {
	// encoding/json matches a field name case-insensitively, so a key spelled with
	// another case fills the same destination as the declared one and the later of
	// the two wins silently. Only the declared spelling is read, at every depth.
	tests := []struct {
		name     string
		document string
	}{
		{
			name:     "root version alias",
			document: `{"Version":1,"environment":"staging","claims":[]}`,
		},
		{
			name:     "root environment alias",
			document: `{"version":1,"Environment":"staging","claims":[]}`,
		},
		{
			name:     "root claims alias",
			document: `{"version":1,"environment":"staging","Claims":[]}`,
		},
		{
			name:     "root alias beside the declared key",
			document: `{"version":1,"environment":"staging","claims":[],"Environment":"production"}`,
		},
		{
			name: "record namespace alias",
			document: stagedDocumentClaims(
				`{"Namespace":"miura","claim":"data","sourceVolumes":[],"backups":[]}`),
		},
		{
			name: "record claim alias",
			document: stagedDocumentClaims(
				`{"namespace":"miura","Claim":"data","sourceVolumes":[],"backups":[]}`),
		},
		{
			name: "record uid alias",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","claimUid":"` + stagingClaimUID + `",` +
					`"sourceVolumes":[],"backups":[]}`),
		},
		{
			name: "record source volume alias",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","SourceVolume":"` + stagingVolume + `",` +
					`"sourceVolumes":[],"backups":[]}`),
		},
		{
			name: "record backups alias",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","sourceVolumes":[],"Backups":[]}`),
		},
		{
			name: "record key that names no field",
			document: stagedDocumentClaims(
				`{"namespace":"miura","claim":"data","uid":"` + stagingClaimUID + `",` +
					`"sourceVolumes":[],"backups":[]}`),
		},
		{
			name: "backup volume alias",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				`{"VolumeName":"`+stagingVolume+`","backupName":"backup-new",`+
					`"createdAt":"2026-03-01T03:00:00Z"}`)),
		},
		{
			name: "backup name alias",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				`{"volumeName":"`+stagingVolume+`","BackupName":"backup-new",`+
					`"createdAt":"2026-03-01T03:00:00Z"}`)),
		},
		{
			name: "backup timestamp alias",
			document: stagedDocumentClaims(stagedDocumentRecordOn("miura", "data",
				`{"volumeName":"`+stagingVolume+`","backupName":"backup-new",`+
					`"CreatedAt":"2026-03-01T03:00:00Z"}`)),
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			index, err := Decode([]byte(tt.document), stagingEnvironment)
			if err == nil || !strings.Contains(err.Error(), "does not declare") {
				t.Fatalf("Decode = %v, want an error naming the undeclared field", err)
			}
			if len(index.Claims) != 0 {
				t.Errorf("Decode = %+v, want no index beside the error", index)
			}
		})
	}
}

func TestDecodeAcceptsTheDeclaredSpelling(t *testing.T) {
	document := `{"version":1,"environment":"staging","claims":[{` +
		`"namespace":"miura","claim":"data","claimUID":"` + stagingClaimUID + `",` +
		`"sourceVolume":"` + stagingVolume + `",` +
		`"sourceVolumes":["` + earlierVolume + `","` + stagingVolume + `"],` +
		`"backups":[` + stagedDocumentBackup("backup-new", 3) + `]}]}`

	index, err := Decode([]byte(document), stagingEnvironment)
	if err != nil {
		t.Fatalf("Decode: %v", err)
	}
	record := index.Claims[0]
	if record.UID != stagingClaimUID {
		t.Errorf("claim uid = %q, want %q", record.UID, stagingClaimUID)
	}
	if record.SourceVolume != stagingVolume {
		t.Errorf("source volume = %q, want %q", record.SourceVolume, stagingVolume)
	}
	if got, want := record.SourceVolumes, []string{earlierVolume, stagingVolume}; !slices.Equal(got, want) {
		t.Errorf("volumes = %v, want %v", got, want)
	}
	if len(record.Backups) != 1 || record.Backups[0].BackupName != "backup-new" {
		t.Fatalf("backups = %v, want backup-new", record.Backups)
	}
	if !record.Backups[0].CreatedAt.Equal(stagedTime(3)) {
		t.Errorf("createdAt = %s, want %s", record.Backups[0].CreatedAt, stagedTime(3))
	}
}

func TestDecodeRejectsAnOversizedBody(t *testing.T) {
	body := strings.Repeat("a", maxIndexBytes+1)
	if _, err := Decode([]byte(body), stagingEnvironment); err == nil ||
		!strings.Contains(err.Error(), "more than") {
		t.Fatalf("Decode = %v, want an error mentioning the bound", err)
	}
}

func TestVolumesExposesEveryRecordedGeneration(t *testing.T) {
	index := stagedClaims(
		ClaimRecord{
			Namespace:     "miura",
			Claim:         "data",
			SourceVolume:  stagingVolume,
			SourceVolumes: []string{earlierVolume, stagingVolume},
			Backups:       []Backup{},
		},
		ClaimRecord{
			Namespace:     "miura",
			Claim:         "logs",
			SourceVolumes: []string{"pvc-aaa"},
			Backups:       []Backup{},
		},
	)

	// Identities only: what a later scan enumerates, with no claim mapping.
	want := []string{earlierVolume, stagingVolume, "pvc-aaa"}
	if got := index.Volumes(); !slices.Equal(got, want) {
		t.Errorf("Volumes = %v, want %v", got, want)
	}
}

func TestEmptyIsAnEnvironmentWithoutHistory(t *testing.T) {
	empty := Empty(stagingEnvironment)
	if empty.Claims == nil || len(empty.Claims) != 0 {
		t.Fatalf("Empty claims = %v, want an empty list", empty.Claims)
	}
	encoded, err := Encode(empty)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	if want := `{"version":1,"environment":"staging","claims":[]}`; string(encoded) != want {
		t.Errorf("Encode = %s, want %s", encoded, want)
	}
	if got := empty.Volumes(); got == nil || len(got) != 0 {
		t.Errorf("Volumes = %v, want none", got)
	}
}
