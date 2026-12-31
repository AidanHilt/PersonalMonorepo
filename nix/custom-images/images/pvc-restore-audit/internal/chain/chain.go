// Package chain is the append-only, hash-chained evidence journal.
//
// The audit keeps the same journal on both of its mounts. The one in the host
// path is authoritative and never stops growing; the one on the claim's own
// mount is a mirror of it, written record for record, and a snapshot captures
// whatever prefix of it existed at that moment. Every state transition is
// appended to the authoritative journal, fsynced, mirrored into the claim's
// journal, and only then materialized into the ledger. A crash at any point
// leaves the ledger at most one record behind and the mirror an exact prefix,
// which is what a restore checks.
//
// A record carries the hash of its predecessor, so removing, reordering or
// editing any record invalidates every later one. Segments are size-targeted
// and rotate; each rotation is itself a record, so segments are never
// silently dropped. The whole directory is kept inside one byte cap, and a
// record that would cross it is refused rather than traded for older evidence.
package chain

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/fsx"
)

// Kind classifies a record. It is a closed set: replay handles each kind and
// an unknown kind is an integrity failure rather than something ignored.
type Kind string

const (
	// KindTornTailRepair records that an interrupted append was discarded.
	KindTornTailRepair Kind = "torn-tail-repair"
	// KindSegmentStart is the first record of every segment after the first.
	KindSegmentStart Kind = "segment-start"
	// KindEpochInit starts a new audit epoch over a fresh ledger.
	KindEpochInit Kind = "epoch-init"
	// KindBaseline records the restore source an epoch adopted without proof.
	KindBaseline Kind = "baseline"
	// KindVerification records one restore verification outcome.
	KindVerification Kind = "verification"
	// KindCheckpoint records the snapshot list and its resourceVersion.
	KindCheckpoint Kind = "checkpoint"
	// KindCandidate records a newly observed recurring snapshot.
	KindCandidate Kind = "candidate"
	// KindGap records snapshots that a watch interruption left unprovable.
	KindGap Kind = "gap"
	// KindAssociation records a completed backup of a proven-new snapshot.
	KindAssociation Kind = "association"
	// KindAssociationExpired records a candidate that can never be associated.
	KindAssociationExpired Kind = "candidate-expired"
	// KindBlock records a blocking audit outcome and its archive target.
	KindBlock Kind = "block"
	// KindRecovery records an authorized archive rename and the epoch it ends.
	KindRecovery Kind = "recovery"
	// KindBlockCleared records that a resolved block marker was removed.
	KindBlockCleared Kind = "block-cleared"
	// KindLedgerCompaction is historical: an older build wrote it when it shrank
	// the ledger to fit a cap. The audit no longer compacts, and the kind is
	// still recognised so a chain that carries one replays.
	KindLedgerCompaction Kind = "ledger-compaction"
)

// Ident is the claim a record is about.
type Ident struct {
	Namespace string `json:"namespace"`
	Name      string `json:"name"`
	UID       string `json:"uid"`
}

// String renders the identity for logs and reports.
func (i Ident) String() string {
	if i.UID == "" {
		return i.Namespace + "/" + i.Name
	}
	return i.Namespace + "/" + i.Name + " (uid " + i.UID + ")"
}

// Record is one line of the chain.
type Record struct {
	Seq     uint64          `json:"seq"`
	Prev    string          `json:"prev"`
	Epoch   int             `json:"epoch"`
	Kind    Kind            `json:"kind"`
	At      string          `json:"at"`
	PVC     *Ident          `json:"pvc,omitempty"`
	Payload json.RawMessage `json:"payload,omitempty"`
	Hash    string          `json:"hash"`
}

// hashed is the exact serialization the record hash covers: every field of
// Record except Hash itself, in the same order.
type hashed struct {
	Seq     uint64          `json:"seq"`
	Prev    string          `json:"prev"`
	Epoch   int             `json:"epoch"`
	Kind    Kind            `json:"kind"`
	At      string          `json:"at"`
	PVC     *Ident          `json:"pvc,omitempty"`
	Payload json.RawMessage `json:"payload,omitempty"`
}

// ErrIntegrity reports evidence that cannot be trusted: a chain that does not
// link, a record whose hash does not cover it, a missing segment. It is never
// recoverable, unlike a torn tail.
var ErrIntegrity = errors.New("evidence integrity failure")

// ErrRecordTooLarge reports a payload that cannot fit the log's byte cap even
// on its own, so rotation cannot help.
var ErrRecordTooLarge = errors.New("record exceeds the audit log byte cap")

// ErrReadOnly reports an append against a log opened for inspection only.
var ErrReadOnly = errors.New("audit log is opened read-only")

// Limits bounds the log directory.
type Limits struct {
	// TotalBytes caps every byte the log occupies in its directory: all
	// segments plus any temporary file an interrupted write left behind.
	TotalBytes int64
	// SegmentBytes targets one segment, so the log stays a handful of files
	// rather than one that grows without bound. Zero derives it from
	// TotalBytes. Only the journal that decides its own rotation uses it: a
	// mirror follows the boundaries its records name (see AppendRecord).
	SegmentBytes int64
}

// segmentTarget resolves the per-segment size a Limits value asks for.
func (l Limits) segmentTarget() int64 {
	if l.SegmentBytes > 0 {
		if l.SegmentBytes > l.TotalBytes {
			return l.TotalBytes
		}
		return l.SegmentBytes
	}
	target := l.TotalBytes / 4
	if target < 1<<10 {
		target = 1 << 10
	}
	if target > l.TotalBytes {
		return l.TotalBytes
	}
	return target
}

// Repair describes a torn tail that Open found. The bytes stay on disk until
// the first Append drops them, so a process that only reads the log never
// changes what a crash left behind.
type Repair struct {
	Segment      string
	DroppedBytes int64
	DroppedSeq   uint64
}

// Log is an opened chain. It is not safe for concurrent use: the process is
// the single writer of its own evidence.
type Log struct {
	dir          string
	maxBytes     int64
	segmentBytes int64
	readOnly     bool
	segments     []string
	records      []Record
	head         Record
	repair       *Repair
	repairLen    int64
	active       *os.File
	activeLen    int64
	now          func() time.Time
}

// genesisPrev is the Prev of the first record ever written.
var genesisPrev = strings.Repeat("0", sha256.Size*2)

// Open reads and verifies every segment in dir for a session that may append,
// reporting an interrupted final append through Repair. The directory is
// created when absent.
func Open(dir string, limits Limits) (*Log, error) {
	return open(dir, limits, false)
}

// OpenReadOnly reads and verifies every segment without creating a directory,
// creating a first segment or truncating anything: the bytes on disk stay
// exactly as the last writer left them. A missing directory is an empty log.
func OpenReadOnly(dir string, limits Limits) (*Log, error) {
	return open(dir, limits, true)
}

// open is the shared constructor behind Open and OpenReadOnly.
func open(dir string, limits Limits, readOnly bool) (*Log, error) {
	if limits.TotalBytes <= 0 {
		return nil, fmt.Errorf("chain: total byte cap must be positive, got %d", limits.TotalBytes)
	}
	if !readOnly {
		if err := os.MkdirAll(dir, 0o750); err != nil {
			return nil, fmt.Errorf("chain: create %s: %w", dir, err)
		}
	}

	log := &Log{
		dir:          dir,
		maxBytes:     limits.TotalBytes,
		segmentBytes: limits.segmentTarget(),
		readOnly:     readOnly,
		now:          time.Now,
	}
	names, err := segmentNames(dir)
	if err != nil {
		return nil, err
	}
	log.segments = names

	for i, name := range names {
		last := i == len(names)-1
		repair, err := log.load(name, last)
		if err != nil {
			return nil, err
		}
		if repair != nil {
			log.repair = repair
		}
	}
	if len(log.records) > 0 {
		log.head = log.records[len(log.records)-1]
	}
	// A torn tail is dropped by the first append, not here: reading the log
	// must leave the evidence exactly as the crash left it, and the caller
	// records what was dropped before it writes again.
	if log.repair == nil && !readOnly {
		if err := log.openActive(); err != nil {
			return nil, err
		}
	}
	return log, nil
}

// segmentNames lists the chain segments in order and rejects a gap, because a
// missing middle segment means records were removed. A missing directory is an
// empty log.
func segmentNames(dir string) ([]string, error) {
	entries, err := fsx.ListDir(dir)
	if err != nil {
		return nil, fmt.Errorf("chain: %w", err)
	}
	var names []string
	for _, entry := range entries {
		if entry.IsDir() || !isLogFileName(entry.Name()) || strings.HasSuffix(entry.Name(), fsx.TempSuffix) {
			continue
		}
		names = append(names, entry.Name())
	}
	sort.Strings(names)
	for i, name := range names {
		want := segmentName(i + 1)
		if name != want {
			return nil, fmt.Errorf("%w: segment %q is out of sequence, expected %q", ErrIntegrity, name, want)
		}
	}
	return names, nil
}

// isLogFileName reports whether a directory entry is one of the log's own
// files: a segment or the temporary file an interrupted write of one left.
func isLogFileName(name string) bool {
	name = strings.TrimSuffix(name, fsx.TempSuffix)
	return strings.HasPrefix(name, "records-") && strings.HasSuffix(name, ".log")
}

// usedBytes is every byte the log occupies in its directory.
func (l *Log) usedBytes() (int64, error) {
	return fsx.OwnedBytes(l.dir, isLogFileName)
}

func segmentName(n int) string {
	return fmt.Sprintf("records-%06d.log", n)
}

// load verifies one segment and appends its records. Only the final segment
// may end in an interrupted record.
func (l *Log) load(name string, last bool) (*Repair, error) {
	path := filepath.Join(l.dir, name)
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("chain: read %s: %w", path, err)
	}

	var repair *Repair
	complete := int64(len(data))
	if idx := bytes.LastIndexByte(data, '\n'); last && (idx != len(data)-1) {
		// Bytes after the final newline are an append that never finished.
		dropped := int64(len(data) - (idx + 1))
		complete = int64(idx + 1)
		l.repairLen = complete
		repair = &Repair{Segment: name, DroppedBytes: dropped}
	}

	var seq uint64
	lines := bytes.Split(data[:complete], []byte("\n"))
	for _, line := range lines {
		if len(line) == 0 {
			continue
		}
		record, err := decode(line)
		if err != nil {
			return nil, fmt.Errorf("%w: %s:%d: %v", ErrIntegrity, name, seq+1, err)
		}
		if err := l.accept(record); err != nil {
			return nil, fmt.Errorf("%w: %s: %v", ErrIntegrity, name, err)
		}
		seq = record.Seq
	}
	if repair != nil {
		repair.DroppedSeq = seq + 1
	}
	return repair, nil
}

// accept enforces the link properties of a record against the chain so far.
func (l *Log) accept(record Record) error {
	want := l.head.Hash
	if len(l.records) == 0 {
		want = genesisPrev
	}
	if record.Prev != want {
		return fmt.Errorf("record %d does not link to its predecessor", record.Seq)
	}
	if len(l.records) > 0 && record.Seq != l.head.Seq+1 {
		return fmt.Errorf("record %d is out of sequence after %d", record.Seq, l.head.Seq)
	}
	if len(l.records) == 0 && record.Seq != 1 {
		return fmt.Errorf("first record is %d, expected 1", record.Seq)
	}
	l.records = append(l.records, record)
	l.head = record
	return nil
}

// decode parses one line and checks its hash.
func decode(line []byte) (Record, error) {
	var record Record
	if err := json.Unmarshal(line, &record); err != nil {
		return Record{}, fmt.Errorf("malformed record: %w", err)
	}
	if got, want := record.Hash, hashOf(record); got != want {
		return Record{}, fmt.Errorf("record %d hash %s does not cover its content (%s)", record.Seq, got, want)
	}
	return record, nil
}

func hashOf(record Record) string {
	body, err := json.Marshal(hashed{
		Seq:     record.Seq,
		Prev:    record.Prev,
		Epoch:   record.Epoch,
		Kind:    record.Kind,
		At:      record.At,
		PVC:     record.PVC,
		Payload: record.Payload,
	})
	if err != nil {
		// Every field is a plain string, number or RawMessage that already
		// marshalled once, so this cannot fail; if it ever does, the chain
		// must not be written rather than written with a wrong hash.
		panic(fmt.Sprintf("chain: cannot hash record: %v", err))
	}
	sum := sha256.Sum256(body)
	return hex.EncodeToString(sum[:])
}

// ensureActive drops a repaired tail and opens the segment appends go to, so
// the truncation is durable before the record that describes it is written.
func (l *Log) ensureActive() error {
	if l.readOnly {
		return fmt.Errorf("chain: %w", ErrReadOnly)
	}
	if l.active != nil {
		return nil
	}
	if l.repair != nil {
		path := filepath.Join(l.dir, l.repair.Segment)
		if err := fsx.Truncate(path, l.repairLen); err != nil {
			return fmt.Errorf("chain: drop torn tail of %s: %w", path, err)
		}
	}
	return l.openActive()
}

// openActive opens the segment new records are appended to.
func (l *Log) openActive() error {
	if len(l.segments) == 0 {
		l.segments = append(l.segments, segmentName(1))
	}
	name := l.segments[len(l.segments)-1]
	path := filepath.Join(l.dir, name)
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o640)
	if err != nil {
		return fmt.Errorf("chain: open %s: %w", path, err)
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return fmt.Errorf("chain: stat %s: %w", path, err)
	}
	l.active = f
	l.activeLen = info.Size()
	return nil
}

// SetClock replaces the record timestamp source. Tests use it; production
// keeps time.Now. Timestamps are informational only: ordering decisions never
// compare them.
func (l *Log) SetClock(now func() time.Time) {
	l.now = now
}

// Close releases the active segment.
func (l *Log) Close() error {
	if l.active == nil {
		return nil
	}
	err := l.active.Close()
	l.active = nil
	if err != nil {
		return fmt.Errorf("chain: close active segment: %w", err)
	}
	return nil
}

// Records returns every verified record loaded so far, oldest first.
func (l *Log) Records() []Record {
	return l.records
}

// Len is the number of records.
func (l *Log) Len() int { return len(l.records) }

// Empty reports whether the chain holds no records.
func (l *Log) Empty() bool { return len(l.records) == 0 }

// Head is the newest record; the zero record when the chain is empty.
func (l *Log) Head() Record { return l.head }

// Repair is the torn tail discarded at Open, if any.
func (l *Log) Repair() *Repair { return l.repair }

// DropRepair truncates the interrupted append Open reported, and opens the segment
// appends go to, so the bytes are gone durably before the record that names them is
// written. It is a no-op when nothing was interrupted, and refuses a read-only log.
func (l *Log) DropRepair() error {
	if l.repair == nil {
		return nil
	}
	return l.ensureActive()
}

// SegmentBytes is the size of the named segment.
func (l *Log) SegmentBytes(name string) int64 {
	info, err := os.Stat(filepath.Join(l.dir, name))
	if err != nil {
		return 0
	}
	return info.Size()
}

// Has reports whether the chain holds the record with this sequence and hash,
// which is how a ledger proves the head it was materialized from still exists.
func (l *Log) Has(seq uint64, hash string) bool {
	for _, record := range l.records {
		if record.Seq == seq {
			return record.Hash == hash
		}
	}
	return false
}

// After returns every record with a sequence greater than seq.
func (l *Log) After(seq uint64) []Record {
	var out []Record
	for _, record := range l.records {
		if record.Seq > seq {
			out = append(out, record)
		}
	}
	return out
}

// Last returns the newest record of a kind, if any.
func (l *Log) Last(kind Kind) (Record, bool) {
	for i := len(l.records) - 1; i >= 0; i-- {
		if l.records[i].Kind == kind {
			return l.records[i], true
		}
	}
	return Record{}, false
}

// FirstMismatch reports the first sequence at which this log stops being an
// exact prefix of other, or 0 when it is one. Records are compared by hash, so
// a record edited, reordered, dropped or invented in either journal shows up
// here; the two journals describe one history only while this returns 0.
func (l *Log) FirstMismatch(other *Log) uint64 {
	for i, record := range l.records {
		if i >= len(other.records) {
			return record.Seq
		}
		if other.records[i].Hash != record.Hash {
			return record.Seq
		}
	}
	return 0
}

// Payload decodes a record payload into out.
func (r Record) PayloadAs(out any) error {
	if len(r.Payload) == 0 {
		return nil
	}
	if err := json.Unmarshal(r.Payload, out); err != nil {
		return fmt.Errorf("%w: record %d payload: %v", ErrIntegrity, r.Seq, err)
	}
	return nil
}

// Append writes one record durably and returns it. A record that would push
// the active segment past its target rotates first, and a record that would
// push the whole log past its byte cap is refused: the audit never trades old
// evidence for new.
func (l *Log) Append(kind Kind, epoch int, id *Ident, payload any) (Record, error) {
	if l.readOnly {
		return Record{}, fmt.Errorf("chain: %w", ErrReadOnly)
	}
	if err := l.ensureActive(); err != nil {
		return Record{}, err
	}

	var raw json.RawMessage
	if payload != nil {
		body, err := json.Marshal(payload)
		if err != nil {
			return Record{}, fmt.Errorf("chain: marshal %s payload: %w", kind, err)
		}
		raw = body
	}

	record, line, err := l.build(kind, epoch, id, raw)
	if err != nil {
		return Record{}, err
	}

	what := fmt.Sprintf("the %s record", kind)
	var rotationLine []byte
	if l.activeLen > 0 && l.activeLen+int64(len(line)) > l.segmentBytes {
		if _, rotationLine, err = l.buildRotation(); err != nil {
			return Record{}, err
		}
		what = fmt.Sprintf("the %s record and the segment-start record before it", kind)
	}

	used, err := l.usedBytes()
	if err != nil {
		return Record{}, err
	}
	if err := fsx.Check(l.dir, l.maxBytes, used, int64(len(line)+len(rotationLine)), what); err != nil {
		return Record{}, err
	}

	if rotationLine != nil {
		if err := l.rotate(); err != nil {
			return Record{}, err
		}
		// The rotation record is the new head, so the record is rebuilt on the
		// other side of the boundary.
		if record, line, err = l.build(kind, epoch, id, raw); err != nil {
			return Record{}, err
		}
	}

	if err := l.write(line); err != nil {
		return Record{}, err
	}
	l.records = append(l.records, record)
	l.head = record
	return record, nil
}

// AppendRecord appends a record another journal of the same chain already
// holds, byte for byte. It is how a mirror that a snapshot captured at an older
// position catches up with the journal that never stopped writing: the record
// must link to this log's head, and a segment-start record opens the next
// segment here too, so both journals keep the same boundaries.
//
// Nothing is rebuilt here, including the timestamp: a rebuilt record would hash
// differently and the two journals would stop being prefixes of each other.
func (l *Log) AppendRecord(record Record) error {
	if l.readOnly {
		return fmt.Errorf("chain: %w", ErrReadOnly)
	}
	if got, want := record.Hash, hashOf(record); got != want {
		return fmt.Errorf("%w: record %d hash %s does not cover its content (%s)",
			ErrIntegrity, record.Seq, got, want)
	}
	wantPrev, wantSeq := genesisPrev, uint64(1)
	if len(l.records) > 0 {
		wantPrev, wantSeq = l.head.Hash, l.head.Seq+1
	}
	if record.Prev != wantPrev {
		return fmt.Errorf("%w: record %d does not link to this journal's head", ErrIntegrity, record.Seq)
	}
	if record.Seq != wantSeq {
		return fmt.Errorf("%w: record %d is out of sequence after %d",
			ErrIntegrity, record.Seq, l.head.Seq)
	}

	line, err := json.Marshal(record)
	if err != nil {
		return fmt.Errorf("chain: marshal record %d: %w", record.Seq, err)
	}
	line = append(line, '\n')

	if err := l.ensureActive(); err != nil {
		return err
	}
	used, err := l.usedBytes()
	if err != nil {
		return err
	}
	if err := fsx.Check(l.dir, l.maxBytes, used, int64(len(line)),
		fmt.Sprintf("the %s record", record.Kind)); err != nil {
		return err
	}
	if record.Kind == KindSegmentStart {
		if err := l.rotateToNext(); err != nil {
			return err
		}
	}
	if err := l.write(line); err != nil {
		return err
	}
	l.records = append(l.records, record)
	l.head = record
	return nil
}

// rotateToNext opens the next segment without writing a boundary record, for a
// journal that mirrors one whose segment-start record it has just received.
// The mirror's own boundaries are therefore the other journal's, not its own.
// A crash between opening a segment and writing its first record leaves an empty
// one; the boundary record opens that segment rather than creating another.
func (l *Log) rotateToNext() error {
	if len(l.segments) == 0 {
		return fmt.Errorf("%w: a segment boundary cannot open an empty journal", ErrIntegrity)
	}
	last := l.segments[len(l.segments)-1]
	info, err := os.Stat(filepath.Join(l.dir, last))
	if err == nil && info.Size() == 0 {
		if l.active == nil {
			return l.openActive()
		}
		return nil
	}
	if l.active != nil {
		if err := l.active.Close(); err != nil {
			return fmt.Errorf("chain: close %s: %w", last, err)
		}
		l.active = nil
	}
	l.segments = append(l.segments, segmentName(len(l.segments)+1))
	return l.openActive()
}

// build assembles the next record and its encoded line without writing.
func (l *Log) build(kind Kind, epoch int, id *Ident, raw json.RawMessage) (Record, []byte, error) {
	record := Record{
		Seq:     l.head.Seq + 1,
		Prev:    l.head.Hash,
		Epoch:   epoch,
		Kind:    kind,
		At:      l.now().UTC().Format(time.RFC3339Nano),
		PVC:     id,
		Payload: raw,
	}
	if len(l.records) == 0 {
		record.Prev = genesisPrev
	}
	record.Hash = hashOf(record)

	line, err := json.Marshal(record)
	if err != nil {
		return Record{}, nil, fmt.Errorf("chain: marshal %s record: %w", kind, err)
	}
	line = append(line, '\n')
	if int64(len(line)) > l.maxBytes {
		return Record{}, nil, fmt.Errorf("%w: %s record is %d bytes", ErrRecordTooLarge, kind, len(line))
	}
	return record, line, nil
}

func (l *Log) write(line []byte) error {
	written, err := l.active.Write(line)
	if err != nil {
		return fmt.Errorf("chain: append: %w", err)
	}
	if written != len(line) {
		return fmt.Errorf("chain: append: short write")
	}
	if err := l.active.Sync(); err != nil {
		return fmt.Errorf("chain: fsync: %w", err)
	}
	l.activeLen += int64(len(line))
	return nil
}

// buildRotation assembles the record that marks a segment boundary without
// writing it, so the append that forces the rotation can account for it.
func (l *Log) buildRotation() (Record, []byte, error) {
	rotation := struct {
		Previous string `json:"previous"`
		Head     string `json:"head"`
		Bytes    int64  `json:"bytes"`
	}{Previous: l.segments[len(l.segments)-1], Head: l.head.Hash, Bytes: l.activeLen}
	body, err := json.Marshal(rotation)
	if err != nil {
		return Record{}, nil, fmt.Errorf("chain: marshal rotation: %w", err)
	}
	return l.build(KindSegmentStart, l.head.Epoch, nil, body)
}

// rotate starts a new segment and records the boundary, so no segment boundary
// is invisible to replay.
func (l *Log) rotate() error {
	record, line, err := l.buildRotation()
	if err != nil {
		return err
	}
	previous := l.segments[len(l.segments)-1]
	if err := l.active.Close(); err != nil {
		return fmt.Errorf("chain: close %s: %w", previous, err)
	}
	l.active = nil

	name := segmentName(len(l.segments) + 1)
	l.segments = append(l.segments, name)
	if err := l.openActive(); err != nil {
		return err
	}
	if err := l.write(line); err != nil {
		return err
	}
	l.records = append(l.records, record)
	l.head = record
	return nil
}

// SegmentBytesTotal is the size of every segment, for reports.
func (l *Log) SegmentBytesTotal() int64 {
	var total int64
	for _, name := range l.segments {
		total += l.SegmentBytes(name)
	}
	return total
}
