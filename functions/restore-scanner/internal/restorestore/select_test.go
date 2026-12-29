package restorestore

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"
)

// stagedRef builds a reference created at a fixed offset, so ordering is
// readable in the table.
func stagedRef(name string, hour int) BackupRef {
	return BackupRef{
		VolumeName: stagingVolume,
		BackupName: name,
		CreatedAt:  time.Date(2026, time.March, 1, hour, 0, 0, 0, time.UTC),
	}
}

func TestSelectNewestPresent(t *testing.T) {
	newest, middle, oldest := stagedRef("backup-new", 3), stagedRef("backup-mid", 2), stagedRef("backup-old", 1)

	tests := []struct {
		name       string
		candidates []BackupRef
		presence   map[string]Presence
		failFor    string
		want       string
		wantOK     bool
		wantErr    string
		wantProbed []string
	}{
		{
			name:       "newest present wins",
			candidates: []BackupRef{oldest, newest, middle},
			presence:   map[string]Presence{"backup-new": PresencePresent},
			want:       "backup-new",
			wantOK:     true,
			wantProbed: []string{"backup-new"},
		},
		{
			name:       "older present is chosen once every newer one is missing",
			candidates: []BackupRef{newest, middle, oldest},
			presence: map[string]Presence{
				"backup-new": PresenceMissing,
				"backup-mid": PresencePresent,
			},
			want:       "backup-mid",
			wantOK:     true,
			wantProbed: []string{"backup-new", "backup-mid"},
		},
		{
			name:       "unknown newer candidate denies selection",
			candidates: []BackupRef{newest, middle, oldest},
			presence: map[string]Presence{
				"backup-new": PresenceUnknown,
				"backup-mid": PresencePresent,
			},
			wantErr:    "backup-new",
			wantProbed: []string{"backup-new"},
		},
		{
			name:       "error on a newer candidate denies selection",
			candidates: []BackupRef{newest, middle, oldest},
			presence:   map[string]Presence{"backup-mid": PresencePresent},
			failFor:    "backup-new",
			wantErr:    "backup plane unavailable",
			wantProbed: []string{"backup-new"},
		},
		{
			name:       "all candidates missing denies selection",
			candidates: []BackupRef{newest, middle, oldest},
			presence: map[string]Presence{
				"backup-new": PresenceMissing,
				"backup-mid": PresenceMissing,
				"backup-old": PresenceMissing,
			},
			wantProbed: []string{"backup-new", "backup-mid", "backup-old"},
		},
		{
			name:    "no candidates denies selection",
			wantErr: "",
		},
		{
			name: "equal creation times fall back to the name",
			candidates: []BackupRef{
				stagedRef("backup-a", 1),
				stagedRef("backup-b", 1),
			},
			presence:   map[string]Presence{"backup-b": PresencePresent, "backup-a": PresencePresent},
			want:       "backup-b",
			wantOK:     true,
			wantProbed: []string{"backup-b"},
		},
		{
			name:       "candidates are considered newest first",
			candidates: []BackupRef{oldest, newest},
			presence:   map[string]Presence{"backup-new": PresencePresent},
			want:       "backup-new",
			wantOK:     true,
			wantProbed: []string{"backup-new"},
		},
		{
			name:       "candidate without a creation time denies selection",
			candidates: []BackupRef{{VolumeName: stagingVolume, BackupName: "backup-new"}},
			presence:   map[string]Presence{"backup-new": PresencePresent},
			wantErr:    "creation time",
		},
		{
			name: "one unorderable candidate denies the whole selection",
			candidates: []BackupRef{
				newest,
				{VolumeName: stagingVolume, BackupName: "backup-untimed", CreatedAt: time.Time{}},
			},
			presence:   map[string]Presence{"backup-new": PresencePresent},
			wantErr:    "creation time",
			wantProbed: nil,
		},
		{
			name:       "candidate with no volume name denies selection",
			candidates: []BackupRef{{BackupName: "backup-new", CreatedAt: newest.CreatedAt}},
			presence:   map[string]Presence{"backup-new": PresencePresent},
			wantErr:    "volume name",
		},
		{
			name: "candidate whose backup name escapes the layout denies selection",
			candidates: []BackupRef{
				{VolumeName: stagingVolume, BackupName: "../backup-new", CreatedAt: newest.CreatedAt},
			},
			presence: map[string]Presence{"../backup-new": PresencePresent},
			wantErr:  "backup name",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			before := slices.Clone(tt.candidates)
			probed := []string{}
			probe := func(_ context.Context, ref BackupRef) (Presence, error) {
				probed = append(probed, ref.BackupName)
				if ref.BackupName == tt.failFor {
					return PresenceUnknown, errors.New("backup plane unavailable")
				}
				return tt.presence[ref.BackupName], nil
			}

			selected, ok, err := selectNewestPresent(context.Background(), tt.candidates, probe)

			if selected.BackupName != tt.want {
				t.Errorf("selected = %q, want %q", selected.BackupName, tt.want)
			}
			if ok != tt.wantOK {
				t.Errorf("ok = %t, want %t", ok, tt.wantOK)
			}
			switch {
			case tt.wantErr == "" && err != nil:
				t.Fatalf("selectNewestPresent = %v, want no error", err)
			case tt.wantErr != "" && err == nil:
				t.Fatalf("selectNewestPresent = nil, want an error mentioning %q", tt.wantErr)
			case tt.wantErr != "" && !strings.Contains(err.Error(), tt.wantErr):
				t.Fatalf("selectNewestPresent = %v, want it to mention %q", err, tt.wantErr)
			}
			if !slices.Equal(probed, tt.wantProbed) {
				t.Errorf("probed %v, want %v", probed, tt.wantProbed)
			}
			if !slices.Equal(before, tt.candidates) {
				t.Errorf("candidates = %v, want them left as given (%v)", tt.candidates, before)
			}
		})
	}
}

func TestNewestFirstTieBreaksOnBothNames(t *testing.T) {
	at := time.Date(2026, time.March, 1, 3, 0, 0, 0, time.UTC)
	tieBreak := func(volume, backup string, createdAt time.Time) BackupRef {
		return BackupRef{VolumeName: volume, BackupName: backup, CreatedAt: createdAt}
	}
	earlier := at.Add(-time.Hour)

	candidates := []BackupRef{
		tieBreak("pvc-a", "backup-1", earlier),
		tieBreak("pvc-b", "backup-2", at),
		tieBreak("pvc-a", "backup-2", at),
		tieBreak("pvc-b", "backup-1", at),
	}

	ordered := slices.Clone(candidates)
	slices.SortStableFunc(ordered, newestFirst)

	want := []string{"pvc-b/backup-2", "pvc-a/backup-2", "pvc-b/backup-1", "pvc-a/backup-1"}
	got := make([]string, 0, len(ordered))
	for _, candidate := range ordered {
		got = append(got, candidate.VolumeName+"/"+candidate.BackupName)
	}
	if !slices.Equal(got, want) {
		t.Errorf("order = %v, want %v", got, want)
	}
}

func TestSelectRestorable(t *testing.T) {
	const bucketPath = "/longhorn-backups"
	newest, middle, oldest := stagedRef("backup-new", 3), stagedRef("backup-mid", 2), stagedRef("backup-old", 1)

	t.Run("falls back to an older backup once the newer one is missing", func(t *testing.T) {
		fake := &fakeBackupPlane{respond: func(request *http.Request) (*http.Response, error) {
			if request.URL.Path == bucketPath {
				return okAnswer(), nil
			}
			switch {
			case strings.Contains(request.URL.Path, "backup_backup-new.cfg"):
				return absentAnswer(), nil
			case strings.Contains(request.URL.Path, "backup_backup-mid.cfg"):
				return okAnswer(), nil
			default:
				return absentAnswer(), nil
			}
		}}
		backend := newFakeBackend(t, testConfig(), fake)

		selected, ok, err := backend.SelectRestorable(
			context.Background(), []BackupRef{oldest, middle, newest},
		)
		if err != nil {
			t.Fatalf("SelectRestorable: %v", err)
		}
		if !ok || selected.BackupName != "backup-mid" {
			t.Fatalf("SelectRestorable = (%q, %t), want %q", selected.BackupName, ok, "backup-mid")
		}
		if len(fake.requests) != 3 {
			t.Errorf("sent %d requests, want 3 (two probes plus one bucket check): %v",
				len(fake.requests), fake.paths())
		}
	})

	t.Run("denies when a newer backup cannot be resolved", func(t *testing.T) {
		fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) {
			return errorAnswer(http.StatusForbidden, "AccessDenied"), nil
		}}
		backend := newFakeBackend(t, testConfig(), fake)

		selected, ok, err := backend.SelectRestorable(
			context.Background(), []BackupRef{oldest, middle, newest},
		)
		if err == nil {
			t.Fatal("SelectRestorable = nil, want an error")
		}
		if ok || selected.BackupName != "" {
			t.Errorf("SelectRestorable = (%q, %t), want no selection", selected.BackupName, ok)
		}
		if len(fake.requests) != 1 {
			t.Errorf("sent %d requests, want 1: %v", len(fake.requests), fake.paths())
		}
	})
}
