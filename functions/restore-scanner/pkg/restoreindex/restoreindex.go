// Package restoreindex is the restore index as importers outside this module
// consume it: the document schema, and the repository that reads and writes one
// environment's object. The implementation lives in internal/restoreindex, so
// every name here is an alias of it and there is exactly one implementation.
package restoreindex

import (
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
)

// Index is one environment's restore index document.
type Index = restoreindex.Index

// ClaimRecord is the history retained for one claim.
type ClaimRecord = restoreindex.ClaimRecord

// Backup references one completed Longhorn backup of one volume.
type Backup = restoreindex.Backup

// Repository reads and writes one environment's restore index.
type Repository = restoreindex.Repository

// Store is the remote backup-plane operations the index is read and written
// through.
type Store = restoreindex.Store

// Warnf reports one warning to the caller's log.
type Warnf = restoreindex.Warnf

const (
	// Version is the document schema version this package reads and writes.
	Version = restoreindex.Version
	// MaxBackupsPerClaim is how many completed backups one claim retains.
	MaxBackupsPerClaim = restoreindex.MaxBackupsPerClaim
)

// Empty is the index of an environment with no recorded history.
func Empty(environment string) Index {
	return restoreindex.Empty(environment)
}

// Encode renders index as its canonical document.
func Encode(index Index) ([]byte, error) {
	return restoreindex.Encode(index)
}

// Decode parses one index document written for environment.
func Decode(data []byte, environment string) (Index, error) {
	return restoreindex.Decode(data, environment)
}

// New builds a Repository over store for environment.
func New(store Store, environment string, warnf Warnf) (*Repository, error) {
	return restoreindex.New(store, environment, warnf)
}
