// Package restoreindex defines the restore index: one versioned JSON document
// per environment recording, per namespace/claim, the newest completed Longhorn
// backups observed across volume generations. It is the record of a claim's
// history that outlives the Backup CRs describing it, and it is not wired into
// the scanner's runtime.
package restoreindex

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restorestore"
)

const (
	// Version is the document schema version this package reads and writes. A
	// document claiming another version is rejected rather than read partially.
	Version = 1
	// MaxBackupsPerClaim is how many completed backups one claim retains: the
	// newest by backupstore creation time, across every volume generation.
	MaxBackupsPerClaim = 3
	// maxIndexBytes bounds what a decoded document may occupy, matching the
	// object bound the store enforces. It is the only bound on how many volume
	// generations a record names.
	maxIndexBytes = restorestore.MaxIndexBytes
)

// Index is one environment's restore index document.
type Index struct {
	// Version is the schema version the document was written at.
	Version int `json:"version"`
	// Environment names the environment the history belongs to, so one
	// environment's index is never applied to another.
	Environment string `json:"environment"`
	// Claims holds one record per namespace/claim pair, ordered by namespace,
	// then claim.
	Claims []ClaimRecord `json:"claims"`
}

// ClaimRecord is the history retained for one claim.
type ClaimRecord struct {
	// Namespace and Claim are the claim's identity. They are the record's key,
	// so a claim recreated under the same name inherits the name's history.
	Namespace string `json:"namespace"`
	Claim     string `json:"claim"`
	// UID is the claim object's identity as last observed.
	UID string `json:"claimUID,omitempty"`
	// SourceVolume is the Longhorn volume name the claim was last observed bound
	// through, empty when it has none yet.
	SourceVolume string `json:"sourceVolume,omitempty"`
	// SourceVolumes is every volume generation observed for the claim, ordered by
	// name and always including SourceVolume. A generation stays recorded after
	// its backups fall out of the retained list, or after it was observed with no
	// completed backup at all, so a backup discovered on it later is still
	// findable. An empty list is a claim no volume was observed for; a missing
	// list is a partial document and is rejected.
	SourceVolumes []string `json:"sourceVolumes"`
	// Backups are the retained completed backups, newest first and at most
	// MaxBackupsPerClaim. An empty list records a claim observed with no complete
	// backup yet; a missing list is a partial document and is rejected.
	Backups []Backup `json:"backups"`
}

// Backup references one completed Longhorn backup of one volume.
type Backup struct {
	// VolumeName is the Longhorn volume the backup was taken from: the CSI volume
	// handle, and how one volume generation is told apart from its successor.
	VolumeName string `json:"volumeName"`
	// BackupName is the backup's name in the backupstore.
	BackupName string `json:"backupName"`
	// CreatedAt is the backupstore creation time (the Backup CR's
	// status.backupCreatedAt), never the CR's own creation time.
	CreatedAt time.Time `json:"createdAt"`
}

// Volumes returns every volume generation the index records, sorted and
// distinct: the set a later scan enumerates when it looks for backups it has not
// seen. It reports identities only, so it does not claim which generation a
// claim is currently bound through; each record holds that.
func (index Index) Volumes() []string {
	volumes := make([]string, 0, len(index.Claims))
	for _, record := range index.Claims {
		volumes = append(volumes, record.SourceVolumes...)
	}
	slices.Sort(volumes)
	return slices.Compact(volumes)
}

// claimKey identifies one claim record.
type claimKey struct {
	namespace string
	claim     string
}

// String renders the key for errors and logs.
func (k claimKey) String() string {
	return k.namespace + "/" + k.claim
}

// key is the record's identity.
func (r ClaimRecord) key() claimKey {
	return claimKey{namespace: r.Namespace, claim: r.Claim}
}

// backupKey identifies one backup; the same backup name on two volumes is two
// backups.
type backupKey struct {
	volume string
	backup string
}

// String renders the key for errors and logs.
func (k backupKey) String() string {
	return k.volume + "/" + k.backup
}

// key is the backup's identity.
func (b Backup) key() backupKey {
	return backupKey{volume: b.VolumeName, backup: b.BackupName}
}

// Empty is the index of an environment with no recorded history.
func Empty(environment string) Index {
	return Index{Version: Version, Environment: environment, Claims: []ClaimRecord{}}
}

// Encode renders index as its canonical document: claims and backups sorted, each
// claim capped at MaxBackupsPerClaim newest, timestamps in UTC, every volume
// generation the record names retained, no insignificant whitespace. The result
// is a function of index alone, so equal indexes encode to identical bytes.
//
// Every entry index holds is validated before anything is sorted or capped, so a
// reference that is invalid, repeated or recorded at two creation times is
// reported rather than dropped by the retention limit. index itself is left as
// the caller holds it.
func Encode(index Index) ([]byte, error) {
	document, err := index.canonical()
	if err != nil {
		return nil, err
	}
	encoded, err := json.Marshal(document)
	if err != nil {
		return nil, fmt.Errorf("encoding restore index: %w", err)
	}
	if len(encoded) > maxIndexBytes {
		return nil, fmt.Errorf(
			"restore index encodes to %d bytes, more than the %d the store accepts",
			len(encoded), maxIndexBytes,
		)
	}
	return encoded, nil
}

// Decode parses one index document written for environment.
//
// A field spelled with another case, a key repeated inside one object at any
// depth, trailing content, a document for another environment, a document this
// package cannot account for completely and an oversized body are all errors: a
// partially understood document is never read as a partial history.
func Decode(data []byte, environment string) (Index, error) {
	if len(data) > maxIndexBytes {
		return Index{}, fmt.Errorf(
			"restore index is %d bytes, more than the %d the store accepts",
			len(data), maxIndexBytes,
		)
	}
	if err := checkDocumentKeys(data); err != nil {
		return Index{}, err
	}
	var document Index
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&document); err != nil {
		return Index{}, fmt.Errorf("parsing restore index: %w", err)
	}
	if err := requireNoTrailingContent(decoder); err != nil {
		return Index{}, err
	}
	if err := document.validate(); err != nil {
		return Index{}, err
	}
	if document.Environment != environment {
		return Index{}, fmt.Errorf(
			"restore index is for environment %q, not %q", document.Environment, environment,
		)
	}
	return document, nil
}

// requireNoTrailingContent rejects a body carrying anything after its single
// JSON document.
func requireNoTrailingContent(decoder *json.Decoder) error {
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return errors.New("restore index has content after its document")
	}
	return nil
}

// fieldSchema is what the document declares at one position: the fields of an
// object, or the elements of an array.
type fieldSchema struct {
	// fields are the exact JSON names an object declares, nil when the position
	// holds neither an object nor an array.
	fields map[string]*fieldSchema
	// elements is what an array's elements are, nil when the position is not an
	// array.
	elements *fieldSchema
}

var (
	// scalarSchema is a position holding a string, a number or a timestamp.
	scalarSchema = &fieldSchema{}
	// backupSchema is one backup reference.
	backupSchema = &fieldSchema{fields: map[string]*fieldSchema{
		"volumeName": scalarSchema,
		"backupName": scalarSchema,
		"createdAt":  scalarSchema,
	}}
	// claimSchema is one claim record.
	claimSchema = &fieldSchema{fields: map[string]*fieldSchema{
		"namespace":     scalarSchema,
		"claim":         scalarSchema,
		"claimUID":      scalarSchema,
		"sourceVolume":  scalarSchema,
		"sourceVolumes": {elements: scalarSchema},
		"backups":       {elements: backupSchema},
	}}
	// indexSchema is the document itself.
	indexSchema = &fieldSchema{fields: map[string]*fieldSchema{
		"version":     scalarSchema,
		"environment": scalarSchema,
		"claims":      {elements: claimSchema},
	}}
)

// checkDocumentKeys walks the document's first value and rejects an object that
// names a key the schema does not declare with exactly that spelling, or names
// one key twice, at any depth. encoding/json matches a field name
// case-insensitively and keeps the last of two keys naming one field, so either
// would read an ambiguous document as a complete one: "Environment" fills the
// same field as "environment", and the later of the two wins silently.
func checkDocumentKeys(data []byte) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	next := indexSchema
	var open []keyFrame
	for {
		token, err := decoder.Token()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("parsing restore index: %w", err)
		}
		if delim, ok := token.(json.Delim); ok {
			switch delim {
			case '{':
				schema := next
				if at := len(open) - 1; at >= 0 && open[at].elements != nil {
					schema = open[at].elements
				}
				if schema == nil || schema.fields == nil {
					return errors.New("restore index opens an object the schema declares no fields for")
				}
				next = nil
				open = append(open, keyFrame{fields: schema.fields, expectKey: true, keys: map[string]struct{}{}})
			case '[':
				if next == nil || next.elements == nil {
					return errors.New("restore index opens an array the schema declares no elements for")
				}
				open = append(open, keyFrame{elements: next.elements})
				next = nil
			default:
				if len(open) == 0 {
					return errors.New("restore index closes a value it never opened")
				}
				open = open[:len(open)-1]
				if len(open) == 0 {
					return nil
				}
				finishValue(open)
			}
			continue
		}
		if at := len(open) - 1; at >= 0 && open[at].fields != nil && open[at].expectKey {
			name, ok := token.(string)
			if !ok {
				return errors.New("restore index names an object key that is not a string")
			}
			field, declared := open[at].fields[name]
			if !declared {
				return fmt.Errorf("restore index names %q, which the schema does not declare", name)
			}
			if _, repeated := open[at].keys[name]; repeated {
				return fmt.Errorf("restore index names %q twice in one object", name)
			}
			open[at].keys[name] = struct{}{}
			open[at].expectKey = false
			next = field
			continue
		}
		next = nil
		finishValue(open)
	}
}

// keyFrame is one open array or object while a document's keys are walked.
type keyFrame struct {
	// fields are the keys an open object declares, nil for an array frame.
	fields map[string]*fieldSchema
	// elements is what an open array's elements are, nil for an object frame.
	elements *fieldSchema
	// expectKey is true when the frame's next token is a key rather than a value.
	expectKey bool
	// keys are the keys the object has named so far.
	keys map[string]struct{}
}

// finishValue marks the innermost open object as expecting a key again.
func finishValue(open []keyFrame) {
	if at := len(open) - 1; at >= 0 && open[at].fields != nil {
		open[at].expectKey = true
	}
}

// canonical returns a sorted, capped, UTC-normalized copy of index, validated.
func (index Index) canonical() (Index, error) {
	document := cloneIndex(index)
	if err := document.validateObserved(); err != nil {
		return Index{}, err
	}
	for at := range document.Claims {
		record := &document.Claims[at]
		record.SourceVolumes = record.observedVolumes()
		backups := record.Backups
		slices.SortStableFunc(backups, newerFirst)
		if len(backups) > MaxBackupsPerClaim {
			backups = backups[:MaxBackupsPerClaim]
		}
		record.Backups = backups
	}
	slices.SortStableFunc(document.Claims, func(a, b ClaimRecord) int {
		return compareKeys(a.key(), b.key())
	})
	if err := document.validate(); err != nil {
		return Index{}, err
	}
	return document, nil
}

// cloneIndex copies index deeply enough that normalizing the copy leaves index
// as the caller holds it.
func cloneIndex(index Index) Index {
	document := Index{
		Version:     index.Version,
		Environment: index.Environment,
		Claims:      slices.Clone(index.Claims),
	}
	for at := range document.Claims {
		document.Claims[at].SourceVolumes = slices.Clone(document.Claims[at].SourceVolumes)
		document.Claims[at].Backups = slices.Clone(document.Claims[at].Backups)
	}
	return document
}

// validate rejects a document this package cannot account for completely: the
// document as observed, and the ordering, retention limit and volume bookkeeping
// the canonical form holds. It normalizes every timestamp to UTC in place and
// leaves everything else as given.
func (index *Index) validate() error {
	if err := index.validateHeader(); err != nil {
		return err
	}
	seen := make(map[claimKey]struct{}, len(index.Claims))
	for at := range index.Claims {
		record := &index.Claims[at]
		key := record.key()
		if _, duplicate := seen[key]; duplicate {
			return fmt.Errorf("restore index holds claim %s twice", key)
		}
		seen[key] = struct{}{}
		if err := record.validateCanonical(); err != nil {
			return err
		}
		if at == 0 {
			continue
		}
		if previous := index.Claims[at-1].key(); compareKeys(previous, key) > 0 {
			return fmt.Errorf("restore index holds claim %s after %s", key, previous)
		}
	}
	return nil
}

// validateObserved rejects an index whose entries cannot be read as history, as
// the caller holds them: a claim held twice and a record whose identity,
// references or volume generations are unusable. Every entry is checked, so a
// reference past the retention limit is reported rather than dropped.
func (index *Index) validateObserved() error {
	if err := index.validateHeader(); err != nil {
		return err
	}
	seen := make(map[claimKey]struct{}, len(index.Claims))
	for at := range index.Claims {
		key := index.Claims[at].key()
		if _, duplicate := seen[key]; duplicate {
			return fmt.Errorf("restore index holds claim %s twice", key)
		}
		seen[key] = struct{}{}
		if err := index.Claims[at].validateObserved(); err != nil {
			return err
		}
	}
	return nil
}

// validateHeader checks the fields every index carries.
func (index *Index) validateHeader() error {
	if index.Version != Version {
		return fmt.Errorf(
			"restore index schema version %d is not supported (want %d)", index.Version, Version,
		)
	}
	if err := checkToken("restore index environment", index.Environment); err != nil {
		return err
	}
	if index.Claims == nil {
		return errors.New("restore index has no claims list")
	}
	return nil
}

// validateObserved checks one record as observed: its identity, every reference
// it holds and every volume generation it names. A record with no generation
// list yet is accepted here: canonicalization derives the list from the current
// source volume and the generations the record's references name.
func (record *ClaimRecord) validateObserved() error {
	if err := record.validateIdentity(); err != nil {
		return err
	}
	if record.Backups == nil {
		return fmt.Errorf("claim %s: backups list is missing", record.key())
	}
	if err := record.validateReferences(); err != nil {
		return err
	}
	return record.validateVolumeNames()
}

// validateCanonical checks one record in the form canonical holds: everything
// observed, plus the retention limit, the newest-first order, the generation
// order and the generation bookkeeping.
func (record *ClaimRecord) validateCanonical() error {
	if err := record.validateObserved(); err != nil {
		return err
	}
	if record.SourceVolumes == nil {
		return fmt.Errorf("claim %s: source volumes list is missing", record.key())
	}
	if len(record.Backups) > MaxBackupsPerClaim {
		return fmt.Errorf(
			"claim %s retains %d backups, more than %d",
			record.key(), len(record.Backups), MaxBackupsPerClaim,
		)
	}
	for at := range record.Backups {
		if at == 0 {
			continue
		}
		previous, backup := record.Backups[at-1], record.Backups[at]
		if newerFirst(previous, backup) > 0 {
			return fmt.Errorf("claim %s holds backup %s out of newest-first order", record.key(), backup.key())
		}
	}
	if err := record.validateVolumeOrder(); err != nil {
		return err
	}
	if record.SourceVolume != "" && !slices.Contains(record.SourceVolumes, record.SourceVolume) {
		return fmt.Errorf(
			"claim %s: current volume %s is not a recorded source volume",
			record.key(), record.SourceVolume,
		)
	}
	for _, backup := range record.Backups {
		if !slices.Contains(record.SourceVolumes, backup.VolumeName) {
			return fmt.Errorf(
				"claim %s: backup %s names volume %s, which is not a recorded source volume",
				record.key(), backup.key(), backup.VolumeName,
			)
		}
	}
	return nil
}

// validateIdentity rejects identity fields that cannot name a claim.
func (record *ClaimRecord) validateIdentity() error {
	if err := checkToken("claim namespace", record.Namespace); err != nil {
		return err
	}
	if err := checkToken("claim name", record.Claim); err != nil {
		return err
	}
	if record.UID != "" {
		if err := checkToken("claim uid", record.UID); err != nil {
			return fmt.Errorf("claim %s: %w", record.key(), err)
		}
	}
	if record.SourceVolume != "" {
		if err := checkToken("source volume", record.SourceVolume); err != nil {
			return fmt.Errorf("claim %s: %w", record.key(), err)
		}
	}
	return nil
}

// validateReferences rejects a reference the backupstore cannot address or
// order, and a reference held twice, whether or not the two agree on its
// creation time.
func (record *ClaimRecord) validateReferences() error {
	seen := make(map[backupKey]Backup, len(record.Backups))
	for at := range record.Backups {
		backup := &record.Backups[at]
		if err := backup.validate(); err != nil {
			return fmt.Errorf("claim %s: %w", record.key(), err)
		}
		previous, repeated := seen[backup.key()]
		if !repeated {
			seen[backup.key()] = *backup
			continue
		}
		if !previous.CreatedAt.Equal(backup.CreatedAt) {
			return fmt.Errorf(
				"claim %s: backup %s is recorded at both %s and %s",
				record.key(), backup.key(),
				previous.CreatedAt.Format(time.RFC3339Nano),
				backup.CreatedAt.Format(time.RFC3339Nano),
			)
		}
		return fmt.Errorf("claim %s holds backup %s twice", record.key(), backup.key())
	}
	return nil
}

// validateVolumeNames rejects a generation that is not one identifier, and a
// generation named twice.
func (record *ClaimRecord) validateVolumeNames() error {
	seen := make(map[string]struct{}, len(record.SourceVolumes))
	for _, volume := range record.SourceVolumes {
		if err := checkToken("source volume", volume); err != nil {
			return fmt.Errorf("claim %s: %w", record.key(), err)
		}
		if _, duplicate := seen[volume]; duplicate {
			return fmt.Errorf("claim %s records volume %s twice", record.key(), volume)
		}
		seen[volume] = struct{}{}
	}
	return nil
}

// validateVolumeOrder checks the generation order canonical writes.
func (record *ClaimRecord) validateVolumeOrder() error {
	for at := 1; at < len(record.SourceVolumes); at++ {
		previous, volume := record.SourceVolumes[at-1], record.SourceVolumes[at]
		if strings.Compare(previous, volume) >= 0 {
			return fmt.Errorf(
				"claim %s records volume %s out of order after %s", record.key(), volume, previous,
			)
		}
	}
	return nil
}

// observedVolumes returns every volume generation the record names: the ones
// already recorded, the current source volume and the volume of every reference
// it holds, sorted and distinct.
func (record *ClaimRecord) observedVolumes() []string {
	volumes := make([]string, 0, len(record.SourceVolumes)+len(record.Backups)+1)
	volumes = append(volumes, record.SourceVolumes...)
	if record.SourceVolume != "" {
		volumes = append(volumes, record.SourceVolume)
	}
	for _, backup := range record.Backups {
		volumes = append(volumes, backup.VolumeName)
	}
	slices.Sort(volumes)
	return slices.Compact(volumes)
}

// validate rejects a reference the backupstore cannot address or order, and
// normalizes its timestamp to UTC.
func (b *Backup) validate() error {
	if _, err := restorestore.BackupMetadataKey(b.VolumeName, b.BackupName); err != nil {
		return err
	}
	if b.CreatedAt.IsZero() {
		return fmt.Errorf("backup %s has no creation time", b.key())
	}
	b.CreatedAt = b.CreatedAt.UTC()
	return nil
}

// checkToken rejects a value that would not stay one plain identifier.
func checkToken(what, value string) error {
	if value == "" {
		return fmt.Errorf("%s is empty", what)
	}
	if value == "." || value == ".." {
		return fmt.Errorf("%s %q is not an identifier", what, value)
	}
	for _, r := range value {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9':
		case r == '-', r == '_', r == '.':
		default:
			return fmt.Errorf("%s %q contains %q", what, value, r)
		}
	}
	return nil
}

// newerFirst orders references the way restorestore's selection does: by
// backupstore creation time newest first, then by descending backup name, then
// by descending volume name. Both packages therefore consider equal-timestamped
// references in the same order, so the backup this document retains first is the
// one restorestore selects first.
func newerFirst(a, b Backup) int {
	if order := b.CreatedAt.Compare(a.CreatedAt); order != 0 {
		return order
	}
	if order := strings.Compare(b.BackupName, a.BackupName); order != 0 {
		return order
	}
	return strings.Compare(b.VolumeName, a.VolumeName)
}

// compareKeys orders claim records by namespace, then claim.
func compareKeys(a, b claimKey) int {
	if order := strings.Compare(a.namespace, b.namespace); order != 0 {
		return order
	}
	return strings.Compare(a.claim, b.claim)
}
