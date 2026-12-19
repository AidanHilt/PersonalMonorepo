package restoreindex

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
)

// fakeIndexStore answers the repository's store operations from a script.
type fakeIndexStore struct {
	// object, found and getErr are what an index read answers.
	object []byte
	found  bool
	getErr error
	// putErr is what an index write answers.
	putErr error
	// gets and puts record the traffic the repository caused.
	gets int
	puts [][]byte
}

// GetIndex records the read and answers it.
func (f *fakeIndexStore) GetIndex(context.Context) ([]byte, bool, error) {
	f.gets++
	if f.getErr != nil {
		return nil, false, f.getErr
	}
	return f.object, f.found, nil
}

// PutIndex records the write and answers it.
func (f *fakeIndexStore) PutIndex(_ context.Context, data []byte) error {
	f.puts = append(f.puts, data)
	return f.putErr
}

// warningSink collects what the repository warned about.
type warningSink struct {
	messages []string
}

// warnf records one warning.
func (s *warningSink) warnf(format string, args ...any) {
	s.messages = append(s.messages, fmt.Sprintf(format, args...))
}

// newStagedRepository builds a repository over store that records its warnings.
func newStagedRepository(t *testing.T, store Store) (*Repository, *warningSink) {
	t.Helper()
	sink := &warningSink{}
	repository, err := New(store, stagingEnvironment, sink.warnf)
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return repository, sink
}

func TestNewRejectsIncompleteConstruction(t *testing.T) {
	sink := &warningSink{}
	tests := []struct {
		name    string
		store   Store
		environ string
		warnf   Warnf
		wantErr string
	}{
		{
			name:    "no store",
			environ: stagingEnvironment,
			warnf:   sink.warnf,
			wantErr: "store",
		},
		{
			name:    "no environment",
			store:   &fakeIndexStore{},
			warnf:   sink.warnf,
			wantErr: "environment",
		},
		{
			name:    "environment that is not one identifier",
			store:   &fakeIndexStore{},
			environ: "../staging",
			warnf:   sink.warnf,
			wantErr: "environment",
		},
		{
			name:    "no warning sink",
			store:   &fakeIndexStore{},
			environ: stagingEnvironment,
			wantErr: "warning",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			repository, err := New(tt.store, tt.environ, tt.warnf)
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("New = (%v, %v), want an error mentioning %q", repository, err, tt.wantErr)
			}
			if repository != nil {
				t.Error("New = a repository beside the error, want none")
			}
		})
	}
}

func TestLoadWithoutAnIndexWarnsAndStartsEmpty(t *testing.T) {
	store := &fakeIndexStore{}
	repository, sink := newStagedRepository(t, store)

	index, err := repository.Load(context.Background())
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if store.gets != 1 {
		t.Errorf("reads = %d, want 1", store.gets)
	}
	if index.Version != Version || index.Environment != stagingEnvironment {
		t.Errorf("Load = %+v, want the staging index", index)
	}
	if index.Claims == nil || len(index.Claims) != 0 {
		t.Errorf("Load claims = %v, want an empty list", index.Claims)
	}
	if len(sink.messages) != 1 {
		t.Fatalf("warnings = %v, want exactly one", sink.messages)
	}
	warning := sink.messages[0]
	for _, want := range []string{"WARNING", stagingEnvironment, "empty index", "lost"} {
		if !strings.Contains(warning, want) {
			t.Errorf("warning = %q, want it to mention %q", warning, want)
		}
	}
}

func TestLoadReadsTheStoreEveryTime(t *testing.T) {
	encoded, err := Encode(Empty(stagingEnvironment))
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}
	store := &fakeIndexStore{object: encoded, found: true}
	repository, sink := newStagedRepository(t, store)

	for range 2 {
		if _, err := repository.Load(context.Background()); err != nil {
			t.Fatalf("Load: %v", err)
		}
	}
	if store.gets != 2 {
		t.Errorf("reads = %d, want 2", store.gets)
	}
	if len(sink.messages) != 0 {
		t.Errorf("warnings = %v, want none for a present index", sink.messages)
	}
}

func TestLoadFailsOnAnUnreadableStore(t *testing.T) {
	store := &fakeIndexStore{getErr: errors.New("backup plane unavailable")}
	repository, sink := newStagedRepository(t, store)

	index, err := repository.Load(context.Background())
	if err == nil || !strings.Contains(err.Error(), "backup plane unavailable") {
		t.Fatalf("Load = %v, want the store's error", err)
	}
	if len(index.Claims) != 0 {
		t.Errorf("Load = %+v, want no index beside the error", index)
	}
	if len(sink.messages) != 0 {
		t.Errorf("warnings = %v, want none: an unreadable store is not a missing index", sink.messages)
	}
}

func TestLoadFailsOnAnInvalidDocument(t *testing.T) {
	tests := []struct {
		name    string
		object  string
		wantErr string
	}{
		{
			name:    "not a document",
			object:  "not-json",
			wantErr: "parsing",
		},
		{
			name:    "truncated document",
			object:  `{"version":1,"environment":"staging","claims":[`,
			wantErr: "parsing",
		},
		{
			name:    "another environment's document",
			object:  `{"version":1,"environment":"production","claims":[]}`,
			wantErr: "production",
		},
		{
			name:    "unsupported schema version",
			object:  `{"version":2,"environment":"staging","claims":[]}`,
			wantErr: "schema version",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			store := &fakeIndexStore{object: []byte(tt.object), found: true}
			repository, sink := newStagedRepository(t, store)

			index, err := repository.Load(context.Background())
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("Load = %v, want an error mentioning %q", err, tt.wantErr)
			}
			if len(index.Claims) != 0 {
				t.Errorf("Load = %+v, want no index beside the error", index)
			}
			if len(sink.messages) != 0 {
				t.Errorf("warnings = %v, want none: an invalid document is not a missing index", sink.messages)
			}
		})
	}
}

func TestSaveWritesTheCanonicalDocumentUnconditionally(t *testing.T) {
	store := &fakeIndexStore{}
	repository, _ := newStagedRepository(t, store)

	index := stagedClaims(stagedRecord(), ClaimRecord{
		Namespace: "miura",
		Claim:     "aaa",
		Backups:   []Backup{stagedBackup(earlierVolume, "backup-old", 1)},
	})
	want, err := Encode(index)
	if err != nil {
		t.Fatalf("Encode: %v", err)
	}

	if err := repository.Save(context.Background(), index); err != nil {
		t.Fatalf("Save: %v", err)
	}
	if store.gets != 0 {
		t.Errorf("reads = %d, want none: a save reads nothing first", store.gets)
	}
	if len(store.puts) != 1 {
		t.Fatalf("writes = %d, want 1", len(store.puts))
	}
	if !bytes.Equal(store.puts[0], want) {
		t.Errorf("wrote %s, want %s", store.puts[0], want)
	}
}

func TestSaveFailsOnAnUnwritableStore(t *testing.T) {
	store := &fakeIndexStore{putErr: errors.New("backup plane unavailable")}
	repository, _ := newStagedRepository(t, store)

	err := repository.Save(context.Background(), Empty(stagingEnvironment))
	if err == nil || !strings.Contains(err.Error(), "backup plane unavailable") {
		t.Fatalf("Save = %v, want the store's error", err)
	}
}

func TestSaveRejectsAnIndexItCannotWrite(t *testing.T) {
	tests := []struct {
		name    string
		degrade func(index *Index)
		wantErr string
	}{
		{
			name:    "another environment's index",
			degrade: func(index *Index) { index.Environment = "production" },
			wantErr: "production",
		},
		{
			name:    "an invalid index",
			degrade: func(index *Index) { index.Claims = nil },
			wantErr: "claims list",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			index := Empty(stagingEnvironment)
			tt.degrade(&index)
			store := &fakeIndexStore{}
			repository, _ := newStagedRepository(t, store)

			err := repository.Save(context.Background(), index)
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("Save = %v, want an error mentioning %q", err, tt.wantErr)
			}
			if len(store.puts) != 0 {
				t.Errorf("writes = %d, want none", len(store.puts))
			}
		})
	}
}
