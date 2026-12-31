package chain_test

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/chain"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/fsx"
)

const segmentCap = 1 << 20

// segmentLimits is the roomy budget most tests use: one cap for the whole
// directory, with room for every record a test writes.
var segmentLimits = chain.Limits{TotalBytes: segmentCap}

func fixedClock() func() time.Time {
	return func() time.Time { return time.Date(2024, 5, 1, 12, 0, 0, 0, time.UTC) }
}

func open(t *testing.T, dir string, total int64) *chain.Log {
	t.Helper()
	return openLimits(t, dir, chain.Limits{TotalBytes: total})
}

func openLimits(t *testing.T, dir string, limits chain.Limits) *chain.Log {
	t.Helper()
	log, err := chain.Open(dir, limits)
	if err != nil {
		t.Fatalf("open chain: %v", err)
	}
	log.SetClock(fixedClock())
	t.Cleanup(func() { _ = log.Close() })
	return log
}

// dirBytes is every byte the directory holds, whoever wrote it.
func dirBytes(t *testing.T, dir string) int64 {
	t.Helper()
	used, err := fsx.OwnedBytes(dir, func(string) bool { return true })
	if err != nil {
		t.Fatalf("measure %s: %v", dir, err)
	}
	return used
}

func TestEmptyChainIsEmpty(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)
	if !log.Empty() {
		t.Fatalf("new chain is not empty")
	}
	if len(log.Records()) != 0 {
		t.Fatalf("new chain has %d records", len(log.Records()))
	}
}

func TestAppendLinksRecords(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)

	first, err := log.Append(chain.KindEpochInit, 1, &chain.Ident{Namespace: "ns", Name: "claim", UID: "uid-1"},
		map[string]string{"reason": "first-boot"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}
	second, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]string{"volume": "vol-1"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}

	if first.Seq != 1 || second.Seq != 2 {
		t.Fatalf("sequence is %d,%d; want 1,2", first.Seq, second.Seq)
	}
	if second.Prev != first.Hash {
		t.Fatalf("second record does not link to the first")
	}
	if len(first.Hash) != 64 {
		t.Fatalf("hash %q is not a sha-256 hex digest", first.Hash)
	}

	reopened := open(t, dir, segmentCap)
	if reopened.Len() != 2 {
		t.Fatalf("reopened chain has %d records; want 2", reopened.Len())
	}
	if reopened.Head().Hash != second.Hash {
		t.Fatalf("reopened head %q; want %q", reopened.Head().Hash, second.Hash)
	}
}

func TestTamperedRecordFailsVerification(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)
	for i := 0; i < 3; i++ {
		if _, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]int{"n": i}); err != nil {
			t.Fatalf("append: %v", err)
		}
	}
	path := filepath.Join(dir, "records-000001.log")
	body := readFile(t, path)
	lines := strings.Split(strings.TrimSuffix(string(body), "\n"), "\n")
	if len(lines) != 3 {
		t.Fatalf("expected 3 lines, found %d", len(lines))
	}
	lines[1] = strings.Replace(lines[1], `"n":1`, `"n":9`, 1)
	writeFile(t, path, []byte(strings.Join(lines, "\n")+"\n"))

	_, err := chain.Open(dir, segmentLimits)
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("open with a tampered record returned %v; want ErrIntegrity", err)
	}
}

func TestRemovedRecordFailsVerification(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)
	for i := 0; i < 3; i++ {
		if _, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]int{"n": i}); err != nil {
			t.Fatalf("append: %v", err)
		}
	}
	path := filepath.Join(dir, "records-000001.log")
	lines := strings.Split(strings.TrimSuffix(string(readFile(t, path)), "\n"), "\n")
	writeFile(t, path, []byte(strings.Join(append(lines[:1], lines[2:]...), "\n")+"\n"))

	_, err := chain.Open(dir, segmentLimits)
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("open with a removed record returned %v; want ErrIntegrity", err)
	}
}

func TestMissingMiddleSegmentFailsVerification(t *testing.T) {
	dir := t.TempDir()
	writeFile(t, filepath.Join(dir, "records-000001.log"), []byte("\n"))
	writeFile(t, filepath.Join(dir, "records-000003.log"), []byte("\n"))

	_, err := chain.Open(dir, segmentLimits)
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("open with a missing segment returned %v; want ErrIntegrity", err)
	}
}

func TestTornTailIsDroppedByTheNextAppend(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)
	first, err := log.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := log.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	path := filepath.Join(dir, "records-000001.log")
	original := readFile(t, path)
	torn := append(append([]byte{}, original...), []byte(`{"seq":2,"prev":"abc`)...)
	writeFile(t, path, torn)

	reopened := open(t, dir, segmentCap)
	repair := reopened.Repair()
	if repair == nil {
		t.Fatalf("torn tail was not reported")
	}
	if repair.DroppedSeq != 2 {
		t.Fatalf("dropped sequence %d; want 2", repair.DroppedSeq)
	}
	if reopened.Len() != 1 || reopened.Head().Hash != first.Hash {
		t.Fatalf("after repair the chain is not the single intact record")
	}
	// Reading the log must not change the bytes the crash left behind: the
	// dropped tail is still there for the caller to record.
	if got := readFile(t, path); string(got) != string(torn) {
		t.Fatalf("opening the chain truncated the torn tail")
	}

	next, err := reopened.Append(chain.KindCheckpoint, 1, nil, map[string]int{"n": 1})
	if err != nil {
		t.Fatalf("append after repair: %v", err)
	}
	if next.Seq != 2 {
		t.Fatalf("next sequence %d; want 2", next.Seq)
	}
	body := readFile(t, path)
	if strings.Contains(string(body), `{"seq":2,"prev":"abc`) {
		t.Fatalf("the append did not drop the torn tail: %q", body)
	}
	if got := strings.Count(string(body), "\n"); got != 2 {
		t.Fatalf("repaired segment holds %d records; want 2", got)
	}
}

func TestDropRepairTruncatesBeforeTheRecordThatNamesIt(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)
	if _, err := log.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := log.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	path := filepath.Join(dir, "records-000001.log")
	torn := append(append([]byte{}, readFile(t, path)...), []byte(`{"seq":2,"prev":"abc`)...)
	writeFile(t, path, torn)

	reopened := open(t, dir, segmentCap)
	if reopened.Repair() == nil {
		t.Fatalf("torn tail was not reported")
	}
	// DropRepair is the explicit truncation a caller needs when the record it writes
	// next is not the append that would have dropped the tail itself.
	if err := reopened.DropRepair(); err != nil {
		t.Fatalf("drop repair: %v", err)
	}
	if got := readFile(t, path); strings.Contains(string(got), `{"seq":2,"prev":"abc`) {
		t.Fatalf("the torn tail survived DropRepair: %q", got)
	}
	if reopened.Len() != 1 {
		t.Fatalf("the log holds %d records after the drop; want 1", reopened.Len())
	}
	if err := reopened.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// A log with nothing to drop is left alone.
	again := open(t, dir, segmentCap)
	if err := again.DropRepair(); err != nil {
		t.Fatalf("drop repair on a clean log: %v", err)
	}
	if err := again.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
}

func TestCompleteButCorruptLineIsNotTorn(t *testing.T) {
	dir := t.TempDir()
	writeFile(t, filepath.Join(dir, "records-000001.log"), []byte(`{"seq":1,"prev":"x"}`+"\n"))

	_, err := chain.Open(dir, segmentLimits)
	if !errors.Is(err, chain.ErrIntegrity) {
		t.Fatalf("open with a complete but invalid record returned %v; want ErrIntegrity", err)
	}
}

func TestRotationKeepsSegmentsBelowTheirTarget(t *testing.T) {
	dir := t.TempDir()
	limits := chain.Limits{TotalBytes: 64 << 10, SegmentBytes: 700}
	log := openLimits(t, dir, limits)

	for i := 0; i < 20; i++ {
		if _, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]string{"padding": strings.Repeat("x", 80)}); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}

	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read dir: %v", err)
	}
	if len(entries) < 2 {
		t.Fatalf("expected several segments, found %d", len(entries))
	}
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			t.Fatalf("stat: %v", err)
		}
		if info.Size() > 700+200 {
			t.Fatalf("segment %s is %d bytes, well over the target", entry.Name(), info.Size())
		}
	}
	if used := dirBytes(t, dir); used > limits.TotalBytes {
		t.Fatalf("the log holds %d bytes, cap is %d", used, limits.TotalBytes)
	}

	reopened := openLimits(t, dir, limits)
	if reopened.Len() != log.Len() {
		t.Fatalf("reopened %d records; want %d", reopened.Len(), log.Len())
	}
	segments := 0
	for _, record := range reopened.Records() {
		if record.Kind == chain.KindSegmentStart {
			segments++
		}
	}
	if segments < 1 {
		t.Fatalf("rotation left no segment-start record")
	}
}

func TestAppendStopsAtTheDirectoryCap(t *testing.T) {
	dir := t.TempDir()
	limits := chain.Limits{TotalBytes: 1500, SegmentBytes: 600}
	log := openLimits(t, dir, limits)

	appended := 0
	var refusal error
	for i := 0; i < 50 && refusal == nil; i++ {
		_, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]string{"padding": strings.Repeat("x", 60)})
		if err != nil {
			refusal = err
			continue
		}
		appended++
	}
	if refusal == nil {
		t.Fatalf("the log accepted 50 records past a %d-byte cap", limits.TotalBytes)
	}
	if !errors.Is(refusal, fsx.ErrCapacity) {
		t.Fatalf("refusal %v is not a capacity error", refusal)
	}
	if appended == 0 {
		t.Fatalf("the log refused its first record")
	}
	// The refusal is stable: a later attempt costs nothing either.
	refused := log.Len()
	if _, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]string{"padding": strings.Repeat("x", 60)}); !errors.Is(err, fsx.ErrCapacity) {
		t.Fatalf("a second append past the cap returned %v; want a capacity error", err)
	}
	if log.Len() != refused {
		t.Fatalf("a refused append changed the log")
	}
	if used := dirBytes(t, dir); used > limits.TotalBytes {
		t.Fatalf("the log holds %d bytes, cap is %d", used, limits.TotalBytes)
	}

	// A refusal costs nothing already written: every accepted record is still
	// there and the chain still verifies end to end.
	reopened := openLimits(t, dir, limits)
	if reopened.Len() != log.Len() {
		t.Fatalf("the log holds %d records, %d were written", reopened.Len(), log.Len())
	}
	if reopened.Head().Hash != log.Head().Hash {
		t.Fatalf("the reopened log ends at a different record")
	}
}

func TestOpenReadOnlyCreatesNothing(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "absent")
	log, err := chain.OpenReadOnly(dir, chain.Limits{TotalBytes: 1 << 20})
	if err != nil {
		t.Fatalf("open read-only: %v", err)
	}
	defer func() { _ = log.Close() }()

	if !log.Empty() {
		t.Fatalf("a missing directory is not an empty log")
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("opening read-only created %s", dir)
	}
	if _, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]int{"n": 1}); !errors.Is(err, chain.ErrReadOnly) {
		t.Fatalf("append on a read-only log returned %v; want ErrReadOnly", err)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Fatalf("a refused append created %s", dir)
	}
}

func TestOpenReadOnlyLeavesTheBytesOnDiskAlone(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, 1<<20)
	if _, err := log.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := log.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	path := filepath.Join(dir, "records-000001.log")
	torn := append(append([]byte{}, readFile(t, path)...), []byte(`{"seq":2,"prev":"abc`)...)
	writeFile(t, path, torn)

	readOnly, err := chain.OpenReadOnly(dir, chain.Limits{TotalBytes: 1 << 20})
	if err != nil {
		t.Fatalf("open read-only: %v", err)
	}
	defer func() { _ = readOnly.Close() }()
	if readOnly.Repair() == nil {
		t.Fatalf("a torn tail was not reported")
	}
	if readOnly.Len() != 1 {
		t.Fatalf("read-only log holds %d records; want 1", readOnly.Len())
	}
	if got := readFile(t, path); string(got) != string(torn) {
		t.Fatalf("opening read-only truncated the torn tail")
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read dir: %v", err)
	}
	if len(entries) != 1 {
		t.Fatalf("opening read-only changed the directory: %d entries", len(entries))
	}
}

func TestOversizedRecordIsRefused(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, 200)
	_, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]string{"padding": strings.Repeat("x", 400)})
	if !errors.Is(err, chain.ErrRecordTooLarge) {
		t.Fatalf("oversized record returned %v; want ErrRecordTooLarge", err)
	}
}

func TestLookupsAndPayloads(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)
	first, err := log.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}
	second, err := log.Append(chain.KindCheckpoint, 1, nil, map[string]string{"volume": "v"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}

	if !log.Has(1, first.Hash) {
		t.Fatalf("Has did not find the first record")
	}
	if log.Has(1, second.Hash) {
		t.Fatalf("Has accepted a hash from another position")
	}
	if log.Has(99, second.Hash) {
		t.Fatalf("Has accepted an unknown position")
	}
	if after := log.After(1); len(after) != 1 || after[0].Seq != 2 {
		t.Fatalf("After(1) = %+v", after)
	}
	record, ok := log.Last(chain.KindCheckpoint)
	if !ok {
		t.Fatalf("Last did not find the checkpoint")
	}
	var payload struct {
		Volume string `json:"volume"`
	}
	if err := record.PayloadAs(&payload); err != nil {
		t.Fatalf("payload: %v", err)
	}
	if payload.Volume != "v" {
		t.Fatalf("payload volume %q; want v", payload.Volume)
	}
	if log.SegmentBytesTotal() <= 0 {
		t.Fatalf("segment byte total is not positive")
	}
}

func TestAppendRecordMirrorsASegmentBoundaryAndKeepsTheChainIdentical(t *testing.T) {
	sourceDir, mirrorDir := t.TempDir(), t.TempDir()
	limits := chain.Limits{TotalBytes: 64 << 10, SegmentBytes: 700}
	source := openLimits(t, sourceDir, limits)
	mirror := openLimits(t, mirrorDir, chain.Limits{TotalBytes: 64 << 10})

	// The mirror is a journal a snapshot captured at an older position: it only
	// ever receives records the source already holds.
	synced := 0
	sync := func() {
		for _, record := range source.After(uint64(synced)) {
			if err := mirror.AppendRecord(record); err != nil {
				t.Fatalf("mirror record %d: %v", record.Seq, err)
			}
			synced++
		}
	}
	for i := 0; i < 24; i++ {
		if _, err := source.Append(chain.KindCheckpoint, 1, nil,
			map[string]string{"padding": strings.Repeat("x", 80)}); err != nil {
			t.Fatalf("append %d: %v", i, err)
		}
	}
	sync()

	// Both journals hold the same records even though the mirror never decided
	// a rotation of its own: it followed the source's segment-start records.
	if mirror.FirstMismatch(source) != 0 {
		t.Fatalf("the mirror diverges at record %d", mirror.FirstMismatch(source))
	}
	if mirror.Len() != source.Len() {
		t.Fatalf("the mirror holds %d records, the source %d", mirror.Len(), source.Len())
	}
	boundaries := 0
	for _, record := range source.Records() {
		if record.Kind == chain.KindSegmentStart {
			boundaries++
		}
	}
	if boundaries < 1 {
		t.Fatalf("the source never rotated, so nothing about the boundary was tested")
	}
	entries, err := os.ReadDir(mirrorDir)
	if err != nil {
		t.Fatalf("read mirror dir: %v", err)
	}
	if len(entries) != boundaries+1 {
		t.Fatalf("the mirror has %d segments, want %d", len(entries), boundaries+1)
	}
	if source.Head().Hash != mirror.Head().Hash {
		t.Fatalf("the two journals end at different records")
	}
}

func TestAppendRecordRefusesARecordThatDoesNotLink(t *testing.T) {
	sourceDir, mirrorDir := t.TempDir(), t.TempDir()
	source := open(t, sourceDir, segmentCap)
	mirror := open(t, mirrorDir, segmentCap)

	first, err := source.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}
	second, err := source.Append(chain.KindCheckpoint, 1, nil, map[string]string{"volume": "v"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}
	third, err := source.Append(chain.KindCheckpoint, 1, nil, map[string]string{"volume": "w"})
	if err != nil {
		t.Fatalf("append: %v", err)
	}
	if err := mirror.AppendRecord(first); err != nil {
		t.Fatalf("mirror the first record: %v", err)
	}

	// A gap in the mirrored stream is an integrity failure, not a skip: the
	// mirror would otherwise claim a history it never received.
	if err := mirror.AppendRecord(third); err == nil {
		t.Fatalf("a record after a gap was accepted")
	}
	// A record whose content no longer matches its hash is refused too.
	tampered := second
	tampered.Payload = []byte(`{"volume":"edited"}`)
	if err := mirror.AppendRecord(tampered); err == nil {
		t.Fatalf("a record whose hash does not cover it was accepted")
	}
	if mirror.Len() != 1 {
		t.Fatalf("a refused mirror append changed the journal")
	}
}

func TestFirstMismatchFindsTheDivergence(t *testing.T) {
	firstDir, secondDir, longDir := t.TempDir(), t.TempDir(), t.TempDir()
	short := open(t, firstDir, segmentCap)
	other := open(t, secondDir, segmentCap)
	long := open(t, longDir, segmentCap)

	if short.FirstMismatch(long) != 0 {
		t.Fatalf("two empty journals are not prefixes of each other")
	}
	if _, err := short.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if _, err := other.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "another-boot"}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if got := short.FirstMismatch(other); got != 1 {
		t.Fatalf("FirstMismatch = %d; want 1", got)
	}

	// A journal longer than the one it is compared against diverges where the
	// comparison runs out, provided the records it shares are identical.
	if _, err := long.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if _, err := long.Append(chain.KindCheckpoint, 1, nil, map[string]int{"n": 1}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if got := long.FirstMismatch(short); got != 2 {
		t.Fatalf("FirstMismatch of a longer journal = %d; want 2", got)
	}
}

func TestUnknownFilesAreIgnored(t *testing.T) {
	dir := t.TempDir()
	writeFile(t, filepath.Join(dir, "notes.txt"), []byte("not a record\n"))
	log := open(t, dir, segmentCap)
	if _, err := log.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"}); err != nil {
		t.Fatalf("append: %v", err)
	}
	if log.Len() != 1 {
		t.Fatalf("chain has %d records; want 1", log.Len())
	}
}

func TestRecordJSONIsSingleLine(t *testing.T) {
	dir := t.TempDir()
	log := open(t, dir, segmentCap)
	if _, err := log.Append(chain.KindEpochInit, 1, nil, map[string]string{"reason": "first-boot"}); err != nil {
		t.Fatalf("append: %v", err)
	}
	body := readFile(t, filepath.Join(dir, "records-000001.log"))
	if strings.Count(string(body), "\n") != 1 {
		t.Fatalf("a record did not occupy exactly one line: %q", body)
	}
	var decoded chain.Record
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatalf("record is not valid JSON: %v", err)
	}
}

func readFile(t *testing.T, path string) []byte {
	t.Helper()
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return body
}

func writeFile(t *testing.T, path string, body []byte) {
	t.Helper()
	if err := os.WriteFile(path, body, 0o600); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}
