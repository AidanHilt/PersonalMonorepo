// Package ledger is the durable host-path state and the decisions the audit
// makes about it at startup.
//
// Four things live in the audit directory on the host path, deliberately
// independent of the claim's own mount:
//
//   - witness/ holds the authoritative hash-chained journal: every transition
//     the audit ever recorded, and the only journal that survives a teardown
//     without being cut back to a snapshot.
//   - ledger.json is the materialized checkpoint: the claim and volume it
//     audits, the last verification outcome, and the backups whose creation
//     the audit proved. It is a cache of the witness journal, never an
//     authority of its own: startup rebuilds the same bytes from that journal
//     and refuses when they disagree.
//   - block.json is the block marker: a finding that stops all further writes
//     until an operator archives the ledger. It records the digest of the
//     ledger it blocks, so it cannot be paired with a different ledger.
//   - archive-<audit id>/ holds the ledgers of epochs an operator ended. An
//     archive is evidence: it is counted against the directory's byte cap and
//     only an operator ever removes one.
//
// Ordering is always journal first, marker or ledger second, so a crash at any
// point leaves a state that startup can name and settle.
package ledger

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/chain"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/fsx"
)

// FileName is the ledger file inside the data directory.
const FileName = "ledger.json"

// WitnessDirName names the directory inside the audit directory that holds the
// authoritative witness journal. It is a subdirectory so the journal's own
// segments and the ledger, marker and archives are separately recognisable, and
// its whole tree counts against the audit directory's byte cap.
const WitnessDirName = "witness"

// BlockFileName is the block marker inside the data directory.
const BlockFileName = "block.json"

// ArchivePrefix names the directory an operator renames the blocked ledger
// into: archive-<audit id>.
const ArchivePrefix = "archive-"

// Version is the ledger schema version.
const Version = 1

// Candidate states.
const (
	CandidatePending    = "pending"
	CandidateAssociated = "associated"
	CandidateAmbiguous  = "ambiguous"
	CandidateExpired    = "expired"
)

// Outcomes.
const (
	OutcomePass         = "PASS"
	OutcomeFail         = "FAIL"
	OutcomeInconclusive = "INCONCLUSIVE"
)

// Checkpoint is the snapshot list the watch was opened from, plus the
// snapshots a watch interruption left unprovable. A snapshot named in
// Snapshots or GapSnapshots can never become a candidate: nothing after the
// checkpoint proves it was created later.
type Checkpoint struct {
	Volume          string   `json:"volume"`
	ResourceVersion string   `json:"resourceVersion"`
	Snapshots       []string `json:"snapshots,omitempty"`
	GapSnapshots    []string `json:"gapSnapshots,omitempty"`
	ReadySnapshots  []string `json:"readySnapshots,omitempty"`
	Seq             uint64   `json:"seq"`
}

// Contains reports whether the checkpoint already accounted for a snapshot,
// either as listed or as hidden by a gap.
func (c *Checkpoint) Contains(name string) bool {
	for _, known := range c.Snapshots {
		if known == name {
			return true
		}
	}
	for _, known := range c.GapSnapshots {
		if known == name {
			return true
		}
	}
	return false
}

// Candidate is a snapshot observed through the watch rather than through a
// list, and therefore provably created after the checkpoint.
type Candidate struct {
	Snapshot    string `json:"snapshot"`
	SnapshotUID string `json:"snapshotUID,omitempty"`
	Seq         uint64 `json:"seq"`
	State       string `json:"state"`
	Reason      string `json:"reason,omitempty"`
}

// Association is a completed backup of a candidate snapshot. It is the only
// evidence a restore verification can pass on.
type Association struct {
	Snapshot string `json:"snapshot"`
	Backup   string `json:"backup"`
	Volume   string `json:"volume"`
	State    string `json:"state"`
	Epoch    int    `json:"epoch"`
	Seq      uint64 `json:"seq"`
	// Inherited marks an association proved in an earlier, archived epoch.
	Inherited bool `json:"inherited,omitempty"`
}

// Prefix is the checkpoint a restored volume's journal was captured at: how many records of the
// witness journal it carries, and the hash of the last one. It is recorded with the verification
// that was decided against it, so the boundary is evidence rather than something a later run
// infers, and so a retry cannot move it.
type Prefix struct {
	Records int    `json:"records"`
	Head    string `json:"head,omitempty"`
}

// String renders the prefix for logs.
func (p Prefix) String() string {
	return strconv.Itoa(p.Records) + "/" + p.Head
}

// Verification is the last restore verification recorded in the epoch.
type Verification struct {
	AuditID string `json:"auditId"`
	Outcome string `json:"outcome"`
	Volume  string `json:"volume,omitempty"`
	Backup  string `json:"backup,omitempty"`
	Reason  string `json:"reason,omitempty"`
	Epoch   int    `json:"epoch"`
	Seq     uint64 `json:"seq"`
	// Claim is the claim uid the verification was decided about, so a record left behind by a
	// crash cannot be mistaken for a verdict about a different restore.
	Claim string `json:"claim,omitempty"`
	// Prefix is the checkpoint the claim's journal was captured at when the verdict was reached.
	Prefix *Prefix `json:"prefix,omitempty"`
}

// ArchivedEpoch is one recovered predecessor, kept as evidence.
type ArchivedEpoch struct {
	Archive string      `json:"archive"`
	AuditID string      `json:"auditId"`
	Epoch   int         `json:"epoch"`
	PVC     chain.Ident `json:"pvc"`
	Digest  string      `json:"digest"`
	Seq     uint64      `json:"seq"`
}

// Ledger is the materialized checkpoint.
type Ledger struct {
	Version           int             `json:"version"`
	Epoch             int             `json:"epoch"`
	PVC               chain.Ident     `json:"pvc"`
	PriorUIDs         []string        `json:"priorUIDs,omitempty"`
	Volume            string          `json:"volume,omitempty"`
	LonghornNamespace string          `json:"longhornNamespace"`
	RecurringJob      string          `json:"recurringJob"`
	NoRestore         bool            `json:"noRestoreSource,omitempty"`
	Checkpoint        *Checkpoint     `json:"checkpoint,omitempty"`
	Candidates        []Candidate     `json:"candidates,omitempty"`
	Associations      []Association   `json:"associations,omitempty"`
	Baseline          *Association    `json:"baseline,omitempty"`
	Verified          *Verification   `json:"verified,omitempty"`
	Archived          []ArchivedEpoch `json:"archived,omitempty"`
	AuditSeq          uint64          `json:"auditSeq"`
	AuditHead         string          `json:"auditHead"`
}

// Block is the block marker.
type Block struct {
	Version      int         `json:"version"`
	AuditID      string      `json:"auditId"`
	Outcome      string      `json:"outcome"`
	Reason       string      `json:"reason"`
	Epoch        int         `json:"epoch"`
	PVC          chain.Ident `json:"pvc"`
	LedgerDigest string      `json:"ledgerDigest"`
	Archive      string      `json:"archive"`
	Seq          uint64      `json:"seq"`
}

// Store is the loaded audit directory.
type Store struct {
	Dir      string
	MaxBytes int64
	Ledger   *Ledger
	Block    *Block

	ledgerRaw []byte
	blockRaw  []byte
}

// Load reads the audit directory for a run that may write, creating the
// directory when it is absent. An oversized, unparsable or inconsistent file is
// an error the caller must treat as an integrity failure, never as absence.
func Load(dir string, maxBytes int64) (*Store, error) {
	return load(dir, maxBytes, false)
}

// LoadReadOnly reads the audit directory without creating or changing
// anything, so a missing directory is an empty store rather than an error.
func LoadReadOnly(dir string, maxBytes int64) (*Store, error) {
	return load(dir, maxBytes, true)
}

// load is the shared constructor behind Load and LoadReadOnly. Both only read
// state: a leftover *.tmp file is an interrupted atomic write and is ignored
// rather than cleaned up here, because removing it from a reader would race the
// single writer that owns the directory.
func load(dir string, maxBytes int64, readOnly bool) (*Store, error) {
	if maxBytes <= 0 {
		return nil, fmt.Errorf("ledger: byte cap must be positive, got %d", maxBytes)
	}
	if !readOnly {
		if err := os.MkdirAll(dir, 0o750); err != nil {
			return nil, fmt.Errorf("ledger: create %s: %w", dir, err)
		}
	}
	store := &Store{Dir: dir, MaxBytes: maxBytes}

	raw, err := fsx.ReadFile(filepath.Join(dir, FileName))
	switch {
	case err == nil:
		if int64(len(raw)) > maxBytes {
			return nil, fsx.Check(dir, maxBytes, 0, int64(len(raw)), FileName)
		}
		var parsed Ledger
		if err := json.Unmarshal(raw, &parsed); err != nil {
			return nil, fmt.Errorf("%w: %s: %v", chain.ErrIntegrity, FileName, err)
		}
		if err := parsed.validate(); err != nil {
			return nil, err
		}
		store.Ledger = &parsed
		store.ledgerRaw = raw
	case errors.Is(err, os.ErrNotExist):
	default:
		return nil, fmt.Errorf("ledger: read %s: %w", FileName, err)
	}

	rawBlock, err := fsx.ReadFile(filepath.Join(dir, BlockFileName))
	switch {
	case err == nil:
		var parsed Block
		if err := json.Unmarshal(rawBlock, &parsed); err != nil {
			return nil, fmt.Errorf("%w: %s: %v", chain.ErrIntegrity, BlockFileName, err)
		}
		if parsed.AuditID == "" || parsed.Outcome == "" {
			return nil, fmt.Errorf("%w: %s is missing its audit id or outcome", chain.ErrIntegrity, BlockFileName)
		}
		store.Block = &parsed
		store.blockRaw = rawBlock
	case errors.Is(err, os.ErrNotExist):
	default:
		return nil, fmt.Errorf("ledger: read %s: %w", BlockFileName, err)
	}

	return store, nil
}

func (l *Ledger) validate() error {
	switch {
	case l.Version != Version:
		return fmt.Errorf("%w: %s schema version %d, expected %d", chain.ErrIntegrity, FileName, l.Version, Version)
	case l.Epoch < 1:
		return fmt.Errorf("%w: %s epoch %d", chain.ErrIntegrity, FileName, l.Epoch)
	case l.AuditSeq < 1:
		return fmt.Errorf("%w: %s has no audit position", chain.ErrIntegrity, FileName)
	}
	return nil
}

// Digest is the hex SHA-256 of the ledger file the store loaded, or the empty
// string when there is no ledger.
func (s *Store) Digest() string {
	if s.Ledger == nil {
		return ""
	}
	return fsx.Digest(s.ledgerRaw)
}

// BlockSeq is the audit position the loaded marker was written at.
func (s *Store) BlockSeq() uint64 {
	if s.Block == nil {
		return 0
	}
	return s.Block.Seq
}

// ArchivePath is where an operator archives the blocked ledger for auditID.
func ArchivePath(dir, auditID string) string {
	return filepath.Join(dir, ArchivePrefix+auditID, FileName)
}

// ArchiveName is the directory name an operator renames the ledger into.
func ArchiveName(auditID string) string {
	return ArchivePrefix + auditID
}

// MatchesJournal reports whether the loaded ledger is exactly what the witness
// journal says existed at its own audit position, and returns the ledger the
// journal says exists at the head.
func (s *Store) MatchesJournal(journal *chain.Log) (bool, *Ledger, error) {
	if s.Ledger == nil {
		return false, nil, nil
	}
	atLedger, err := Replay(journal, s.Ledger.AuditSeq)
	if err != nil {
		return false, nil, err
	}
	body, err := json.Marshal(atLedger)
	if err != nil {
		return false, nil, fmt.Errorf("ledger: marshal replay: %w", err)
	}
	if string(body) != string(s.ledgerRaw) {
		return false, nil, nil
	}

	head, err := Replay(journal, journal.Head().Seq)
	if err != nil {
		return false, nil, err
	}
	return true, head, nil
}

// Save writes the ledger durably, refusing when the write would push the audit
// directory past its cap.
func (s *Store) Save(l *Ledger) error {
	data, err := json.Marshal(l)
	if err != nil {
		return fmt.Errorf("ledger: marshal: %w", err)
	}
	if err := s.check(FileName, int64(len(data))); err != nil {
		return err
	}
	if err := fsx.WriteFileAtomic(filepath.Join(s.Dir, FileName), data, 0o640); err != nil {
		return err
	}
	s.Ledger = l
	s.ledgerRaw = data
	return nil
}

// check reports a capacity error when writing need bytes over name would push
// the audit directory past its cap. Every artifact of the audit counts: the
// ledger, the block marker, the archived ledgers of earlier epochs and the
// temporary files an interrupted atomic write left behind.
func (s *Store) check(name string, need int64) error {
	used, err := fsx.OwnedBytes(s.Dir, func(entry string) bool {
		if entry == name || entry == name+fsx.TempSuffix {
			return false
		}
		return ownsFile(entry)
	})
	if err != nil {
		return err
	}
	return fsx.Check(s.Dir, s.MaxBytes, used, need, name)
}

// ownsFile reports whether a directory entry is one of the audit's own
// artifacts in the audit directory.
func ownsFile(entry string) bool {
	switch {
	case entry == FileName, entry == BlockFileName, entry == WitnessDirName:
		return true
	case strings.HasPrefix(entry, ArchivePrefix):
		return true
	default:
		return strings.HasSuffix(entry, fsx.TempSuffix)
	}
}

// SaveBlock writes the block marker durably.
func (s *Store) SaveBlock(b *Block) error {
	data, err := json.Marshal(b)
	if err != nil {
		return fmt.Errorf("ledger: marshal %s: %w", BlockFileName, err)
	}
	if err := s.check(BlockFileName, int64(len(data))); err != nil {
		return err
	}
	if err := fsx.WriteFileAtomic(filepath.Join(s.Dir, BlockFileName), data, 0o640); err != nil {
		return err
	}
	s.Block = b
	s.blockRaw = data
	return nil
}

// ClearBlock removes the block marker.
func (s *Store) ClearBlock() error {
	if err := fsx.Remove(filepath.Join(s.Dir, BlockFileName)); err != nil {
		return err
	}
	s.Block = nil
	s.blockRaw = nil
	return nil
}

// EnsureArchiveDir creates the archive directory a blocked operator renames
// the ledger into, so the emitted rename needs no mkdir.
func (s *Store) EnsureArchiveDir(auditID string) (string, error) {
	dir := filepath.Join(s.Dir, ArchiveName(auditID))
	if err := fsx.MkdirAll(dir); err != nil {
		return "", err
	}
	return dir, nil
}

// Archive holds a blocked ledger that an operator renamed into place.
type Archive struct {
	Name   string
	Path   string
	Digest string
	Ledger *Ledger
}

// ReadArchive loads the archived ledger for auditID. A missing file is not an
// error: the operator has not performed the rename yet.
func ReadArchive(dir, auditID string) (*Archive, error) {
	path := ArchivePath(dir, auditID)
	raw, err := fsx.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("ledger: read archive %s: %w", path, err)
	}
	var parsed Ledger
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return nil, fmt.Errorf("%w: archived ledger: %v", chain.ErrIntegrity, err)
	}
	if err := parsed.validate(); err != nil {
		return nil, fmt.Errorf("%w: archived ledger", err)
	}
	return &Archive{
		Name:   ArchiveName(auditID),
		Path:   path,
		Digest: fsx.Digest(raw),
		Ledger: &parsed,
	}, nil
}

// Action is what startup decided to do.
type Action string

const (
	// ActionInit starts the first epoch of an empty data directory.
	ActionInit Action = "init"
	// ActionResume continues the current epoch.
	ActionResume Action = "resume"
	// ActionRecover starts a new epoch after an authorized archive rename.
	ActionRecover Action = "recover"
	// ActionRefuse stops without writing, because the evidence does not permit
	// continuing.
	ActionRefuse Action = "refuse"
	// ActionFreshStart stops without writing anything, because what is on the
	// host path cannot be turned into a witness journal: it was written by a
	// build that kept its only journal on the claim's mount. Inferring a witness
	// journal from a ledger is the migration this audit does not do, so the only
	// way forward is a new environment.
	ActionFreshStart Action = "fresh-start"
)

// Decision is the startup verdict on the evidence on disk.
type Decision struct {
	Action Action
	Reason string
	// AuditID is set by ActionRefuse when the refusal must be recorded as a
	// durable block.
	AuditID string
	Outcome string
	// Archive is the path segment an ActionRecover consumed.
	Archive string
	// ArchivedLedger is the blocked predecessor recovered by ActionRecover.
	ArchivedLedger *Ledger
	// ArchivedDigest is the digest of the archived ledger file.
	ArchivedDigest string
	// ResolvedBlock is set when a block marker is stale and may be cleared.
	ResolvedBlock bool
}

// Decide classifies the loaded evidence. It never writes. journal is the
// authoritative witness journal; the claim's own journal is compared against it
// before this is called, so a ledger here that the journal does not account for
// is never explained away as a shorter mirror.
func Decide(store *Store, journal *chain.Log) (Decision, error) {
	ledgerPresent := store.Ledger != nil
	blockPresent := store.Block != nil
	journalPresent := !journal.Empty()

	switch {
	case !journalPresent && (ledgerPresent || blockPresent):
		what := FileName
		if !ledgerPresent {
			what = BlockFileName
		}
		return Decision{
			Action:  ActionFreshStart,
			Outcome: OutcomeFail,
			Reason: fmt.Sprintf("%s is present but the witness journal under %s/ holds no record: this state was written by a build that kept its only journal on the claim's mount, and a witness journal is never inferred from a ledger",
				what, WitnessDirName),
		}, nil

	case !ledgerPresent && !blockPresent && !journalPresent:
		return Decision{Action: ActionInit, Reason: "no ledger, no block marker and no witness records"}, nil

	case !ledgerPresent && blockPresent:
		return recoverDecision(store, journal)

	case !ledgerPresent && !blockPresent && journalPresent:
		return Decision{
			Action:  ActionRefuse,
			Outcome: OutcomeFail,
			Reason:  fmt.Sprintf("witness records exist but %s is missing and no archive authorizes recovery", FileName),
		}, nil

	case ledgerPresent && blockPresent:
		if store.Block.LedgerDigest != store.Digest() {
			return Decision{
				Action:  ActionRefuse,
				Outcome: OutcomeFail,
				Reason: fmt.Sprintf("%s does not cover the current %s: the marker and ledger were not written together",
					BlockFileName, FileName),
			}, nil
		}
		if resolved, err := blockResolved(journal, store.Block.AuditID); err != nil {
			return Decision{}, err
		} else if resolved {
			return Decision{
				Action:        ActionResume,
				ResolvedBlock: true,
				Reason: fmt.Sprintf("the witness journal records the recovery of %s but the marker is still present",
					store.Block.AuditID),
			}, nil
		}
		return Decision{
			Action:  ActionRefuse,
			Outcome: store.Block.Outcome,
			Reason:  store.Block.Reason,
			AuditID: store.Block.AuditID,
		}, nil
	}

	// ledgerPresent && !blockPresent
	if !journal.Has(store.Ledger.AuditSeq, store.Ledger.AuditHead) {
		return Decision{
			Action:  ActionRefuse,
			Outcome: OutcomeFail,
			Reason: fmt.Sprintf("%s position %d/%s is not in the witness journal: the ledger was rolled back or does not belong to this journal",
				FileName, store.Ledger.AuditSeq, store.Ledger.AuditHead),
		}, nil
	}
	// A block record whose marker was never written is still a finding: the
	// journal is what the audit trusts, so the run must not resume past it.
	if unresolved, err := unresolvedBlock(journal); err != nil {
		return Decision{}, err
	} else if unresolved != nil {
		return Decision{
			Action:  ActionRefuse,
			Outcome: unresolved.Outcome,
			Reason:  unresolved.Reason,
			AuditID: unresolved.AuditID,
		}, nil
	}
	return Decision{Action: ActionResume, Reason: "ledger matches the witness journal"}, nil
}

// unresolvedBlock is the newest block record that no recovery has resolved.
func unresolvedBlock(log *chain.Log) (*BlockPayload, error) {
	recovered := map[string]struct{}{}
	var pending *BlockPayload
	for _, record := range log.Records() {
		switch record.Kind {
		case chain.KindRecovery:
			var payload recoveryPayload
			if err := record.PayloadAs(&payload); err != nil {
				return nil, err
			}
			recovered[payload.AuditID] = struct{}{}
		case chain.KindBlock:
			var payload BlockPayload
			if err := record.PayloadAs(&payload); err != nil {
				return nil, err
			}
			block := payload
			pending = &block
		}
	}
	if pending == nil {
		return nil, nil
	}
	if _, ok := recovered[pending.AuditID]; ok {
		return nil, nil
	}
	return pending, nil
}

// recoverDecision handles a missing ledger next to a block marker: the only
// way forward is exactly the archive rename the block instructed.
func recoverDecision(store *Store, log *chain.Log) (Decision, error) {
	block := store.Block
	record, found, err := blockRecord(log, block.AuditID)
	if err != nil {
		return Decision{}, err
	}
	if !found {
		return Decision{
			Action:  ActionRefuse,
			Outcome: OutcomeFail,
			Reason: fmt.Sprintf("%s names audit %s but the witness journal has no such block record: the marker was not written with this journal",
				BlockFileName, block.AuditID),
		}, nil
	}
	if record.Seq != block.Seq {
		return Decision{
			Action:  ActionRefuse,
			Outcome: OutcomeFail,
			Reason: fmt.Sprintf("%s records position %d but audit %s was block record %d",
				BlockFileName, block.Seq, block.AuditID, record.Seq),
		}, nil
	}
	if resolved, err := blockResolved(log, block.AuditID); err != nil {
		return Decision{}, err
	} else if resolved {
		return Decision{
			Action:  ActionRefuse,
			Outcome: OutcomeFail,
			Reason: fmt.Sprintf("audit %s was already recovered once and %s is missing again: the archive is spent",
				block.AuditID, FileName),
		}, nil
	}

	archive, err := ReadArchive(store.Dir, block.AuditID)
	if err != nil {
		return Decision{}, err
	}
	if archive == nil {
		return Decision{
			Action:  ActionRefuse,
			Outcome: block.Outcome,
			AuditID: block.AuditID,
			Reason: fmt.Sprintf("%s is missing and %s has not been created yet",
				FileName, ArchivePath(store.Dir, block.AuditID)),
		}, nil
	}
	if archive.Digest != block.LedgerDigest || block.LedgerDigest == "" {
		return Decision{
			Action:  ActionRefuse,
			Outcome: OutcomeFail,
			Reason: fmt.Sprintf("archived ledger digest %s does not match the blocked ledger digest %s",
				archive.Digest, block.LedgerDigest),
		}, nil
	}
	return Decision{
		Action:         ActionRecover,
		Reason:         fmt.Sprintf("archived ledger %s matches the blocked ledger and audit %s is not yet recovered", archive.Name, block.AuditID),
		AuditID:        block.AuditID,
		Outcome:        block.Outcome,
		Archive:        archive.Name,
		ArchivedLedger: archive.Ledger,
		ArchivedDigest: archive.Digest,
	}, nil
}

// blockPayload is the block record's payload.
type BlockPayload struct {
	AuditID string `json:"auditId"`
	Outcome string `json:"outcome"`
	Reason  string `json:"reason"`
	Archive string `json:"archive"`
	Digest  string `json:"ledgerDigest"`
	FromSeq uint64 `json:"fromSeq"`
	Volume  string `json:"volume,omitempty"`
	Backup  string `json:"backup,omitempty"`
}

// BlockRecord finds the block record for auditID in the chain.
func BlockRecord(log *chain.Log, auditID string) (chain.Record, bool, error) {
	return blockRecord(log, auditID)
}

// blockRecord is the internal lookup.
func blockRecord(log *chain.Log, auditID string) (chain.Record, bool, error) {
	for i := len(log.Records()) - 1; i >= 0; i-- {
		record := log.Records()[i]
		if record.Kind != chain.KindBlock {
			continue
		}
		var payload BlockPayload
		if err := record.PayloadAs(&payload); err != nil {
			return chain.Record{}, false, err
		}
		if payload.AuditID == auditID {
			return record, true, nil
		}
	}
	return chain.Record{}, false, nil
}

// recoveryPayload is the recovery record's payload.
type recoveryPayload struct {
	AuditID string `json:"auditId"`
	Archive string `json:"archive"`
	Digest  string `json:"ledgerDigest"`
	Epoch   int    `json:"epoch"`
}

func blockResolved(log *chain.Log, auditID string) (bool, error) {
	for _, record := range log.Records() {
		if record.Kind != chain.KindRecovery {
			continue
		}
		var payload recoveryPayload
		if err := record.PayloadAs(&payload); err != nil {
			return false, err
		}
		if payload.AuditID == auditID {
			return true, nil
		}
	}
	return false, nil
}

// EpochInitPayload is the complete state a new epoch starts from, so the chain
// alone can rebuild any epoch.
type EpochInitPayload struct {
	Epoch             int             `json:"epoch"`
	Reason            string          `json:"reason"`
	PVC               chain.Ident     `json:"pvc"`
	PriorUIDs         []string        `json:"priorUIDs,omitempty"`
	Volume            string          `json:"volume,omitempty"`
	LonghornNamespace string          `json:"longhornNamespace"`
	RecurringJob      string          `json:"recurringJob"`
	NoRestore         bool            `json:"noRestoreSource,omitempty"`
	Verified          *Verification   `json:"verified,omitempty"`
	Baseline          *Association    `json:"baseline,omitempty"`
	Associations      []Association   `json:"associations,omitempty"`
	Archived          []ArchivedEpoch `json:"archived,omitempty"`
}

// Replay rebuilds the ledger the chain says existed at audit position seq.
// Every transition is deterministic, so the result is exactly what a healthy
// process wrote at that position.
func Replay(log *chain.Log, seq uint64) (*Ledger, error) {
	var base *EpochInitPayload
	var start uint64
	for _, record := range log.Records() {
		if record.Seq > seq {
			break
		}
		if record.Kind != chain.KindEpochInit {
			continue
		}
		var payload EpochInitPayload
		if err := record.PayloadAs(&payload); err != nil {
			return nil, err
		}
		base = &payload
		start = record.Seq
	}
	if base == nil {
		return nil, fmt.Errorf("%w: no epoch-init record at or before position %d", chain.ErrIntegrity, seq)
	}

	out := &Ledger{
		Version:           Version,
		Epoch:             base.Epoch,
		PVC:               base.PVC,
		PriorUIDs:         append([]string(nil), base.PriorUIDs...),
		Volume:            base.Volume,
		LonghornNamespace: base.LonghornNamespace,
		RecurringJob:      base.RecurringJob,
		NoRestore:         base.NoRestore,
		Associations:      append([]Association(nil), base.Associations...),
		Archived:          append([]ArchivedEpoch(nil), base.Archived...),
	}
	if base.Baseline != nil {
		baseline := *base.Baseline
		out.Baseline = &baseline
	}
	if base.Verified != nil {
		verified := *base.Verified
		out.Verified = &verified
	}

	for _, record := range log.Records() {
		if record.Seq <= start || record.Seq > seq {
			continue
		}
		if err := apply(out, record); err != nil {
			return nil, err
		}
	}
	out.AuditSeq = seq
	for _, record := range log.Records() {
		if record.Seq == seq {
			out.AuditHead = record.Hash
		}
	}
	if out.AuditHead == "" {
		return nil, fmt.Errorf("%w: no record at position %d", chain.ErrIntegrity, seq)
	}
	if err := out.validate(); err != nil {
		return nil, err
	}
	return out, nil
}

// apply folds one record into the in-memory ledger.
func apply(l *Ledger, record chain.Record) error {
	switch record.Kind {
	case chain.KindTornTailRepair, chain.KindSegmentStart, chain.KindBlockCleared,
		chain.KindLedgerCompaction, chain.KindBlock:
		return nil
	case chain.KindVerification:
		var verification Verification
		if err := record.PayloadAs(&verification); err != nil {
			return err
		}
		verification.Seq = record.Seq
		l.Verified = &verification
	case chain.KindBaseline:
		var association Association
		if err := record.PayloadAs(&association); err != nil {
			return err
		}
		association.Seq = record.Seq
		l.Baseline = &association
	case chain.KindCheckpoint:
		var checkpoint Checkpoint
		if err := record.PayloadAs(&checkpoint); err != nil {
			return err
		}
		checkpoint.Seq = record.Seq
		l.Checkpoint = &checkpoint
	case chain.KindCandidate:
		var candidate Candidate
		if err := record.PayloadAs(&candidate); err != nil {
			return err
		}
		candidate.Seq = record.Seq
		l.upsertCandidate(candidate)
	case chain.KindAssociationExpired:
		var expired Candidate
		if err := record.PayloadAs(&expired); err != nil {
			return err
		}
		expired.Seq = record.Seq
		l.upsertCandidate(expired)
	case chain.KindGap:
		var gap struct {
			ResourceVersion string   `json:"resourceVersion"`
			Snapshots       []string `json:"snapshots,omitempty"`
		}
		if err := record.PayloadAs(&gap); err != nil {
			return err
		}
		if l.Checkpoint == nil {
			l.Checkpoint = &Checkpoint{Volume: l.Volume}
		}
		l.Checkpoint.GapSnapshots = mergeNames(l.Checkpoint.GapSnapshots, gap.Snapshots)
		l.Checkpoint.ResourceVersion = gap.ResourceVersion
	case chain.KindAssociation:
		var association Association
		if err := record.PayloadAs(&association); err != nil {
			return err
		}
		association.Seq = record.Seq
		l.Associations = append(l.Associations, association)
		l.markCandidate(association.Snapshot, CandidateAssociated, "")
	default:
		return fmt.Errorf("%w: unknown record kind %q at position %d", chain.ErrIntegrity, record.Kind, record.Seq)
	}
	return nil
}

func (l *Ledger) upsertCandidate(candidate Candidate) {
	for i := range l.Candidates {
		if l.Candidates[i].Snapshot == candidate.Snapshot {
			l.Candidates[i] = candidate
			return
		}
	}
	l.Candidates = append(l.Candidates, candidate)
}

func (l *Ledger) markCandidate(snapshot, state, reason string) {
	for i := range l.Candidates {
		if l.Candidates[i].Snapshot != snapshot {
			continue
		}
		l.Candidates[i].State = state
		if reason != "" {
			l.Candidates[i].Reason = reason
		}
		return
	}
}

// MergeSnapshotNames unions two name lists, keeping sorted order. Nothing is
// dropped: every name is evidence about which snapshots cannot be used.
func MergeSnapshotNames(existing, added []string) []string {
	return mergeNames(existing, added)
}

func mergeNames(existing, added []string) []string {
	seen := make(map[string]struct{}, len(existing)+len(added))
	out := make([]string, 0, len(existing)+len(added))
	for _, name := range append(append([]string(nil), existing...), added...) {
		if _, ok := seen[name]; ok {
			continue
		}
		seen[name] = struct{}{}
		out = append(out, name)
	}
	sort.Strings(out)
	return out
}

// Latest is the newest association overall, across every audited volume.
func (l *Ledger) Latest() *Association {
	if len(l.Associations) == 0 {
		return nil
	}
	latest := l.Associations[len(l.Associations)-1]
	return &latest
}

// LatestFor is the newest association for one volume. A restore can only be
// stale relative to the volume it came from, so comparisons are per volume.
func (l *Ledger) LatestFor(volume string) *Association {
	for i := len(l.Associations) - 1; i >= 0; i-- {
		if l.Associations[i].Volume == volume {
			latest := l.Associations[i]
			return &latest
		}
	}
	return nil
}

// Match finds the association for an exact volume and backup pair.
func (l *Ledger) Match(volume, backup string) (*Association, bool) {
	for i := len(l.Associations) - 1; i >= 0; i-- {
		if l.Associations[i].Volume == volume && l.Associations[i].Backup == backup {
			match := l.Associations[i]
			return &match, true
		}
	}
	return nil, false
}

// MatchesBaseline reports whether the pair is the adopted first-boot source.
func (l *Ledger) MatchesBaseline(volume, backup string) bool {
	return l.Baseline != nil && l.Baseline.Volume == volume && l.Baseline.Backup == backup
}

// AddPriorUID records a replaced claim UID, deduplicated. Nothing is dropped:
// the list is evidence about which claim identities this audit has seen.
func (l *Ledger) AddPriorUID(uid string) {
	if uid == "" || uid == l.PVC.UID {
		return
	}
	for _, known := range l.PriorUIDs {
		if known == uid {
			return
		}
	}
	l.PriorUIDs = append(l.PriorUIDs, uid)
}

// Describe renders the ledger for a human reading a report.
func (l *Ledger) Describe() string {
	var b strings.Builder
	fmt.Fprintf(&b, "epoch %d, claim %s, volume %s", l.Epoch, l.PVC, l.Volume)
	if latest := l.Latest(); latest != nil {
		fmt.Fprintf(&b, ", newest proved backup %s/%s", latest.Volume, latest.Backup)
	} else {
		b.WriteString(", no proved backup")
	}
	if l.Baseline != nil {
		fmt.Fprintf(&b, ", baseline %s/%s", l.Baseline.Volume, l.Baseline.Backup)
	}
	return b.String()
}
