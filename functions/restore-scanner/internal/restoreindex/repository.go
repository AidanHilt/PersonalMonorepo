package restoreindex

import (
	"context"
	"errors"
	"fmt"
)

// Store is the remote backup-plane operations the index is read and written
// through. restorestore.Backend implements it.
type Store interface {
	// GetIndex returns the index object's content, and found false only when the
	// object is confirmed absent from a bucket that answered for itself.
	GetIndex(ctx context.Context) (data []byte, found bool, err error)
	// PutIndex writes the index object unconditionally.
	PutIndex(ctx context.Context, data []byte) error
}

// Warnf reports one warning to the caller's log.
type Warnf func(format string, args ...any)

// Repository reads and writes one environment's restore index.
type Repository struct {
	store       Store
	environment string
	warnf       Warnf
}

// New builds a Repository over store for environment.
func New(store Store, environment string, warnf Warnf) (*Repository, error) {
	if store == nil {
		return nil, errors.New("restore index store is required")
	}
	if err := checkToken("restore index environment", environment); err != nil {
		return nil, err
	}
	if warnf == nil {
		return nil, errors.New("restore index warning sink is required")
	}
	return &Repository{store: store, environment: environment, warnf: warnf}, nil
}

// Load reads the environment's index from the backup plane.
//
// Every load reads the object itself rather than a cached copy, so a load never
// reads a stale in-memory index. That is not fencing: the store has no
// conditional put, so a writer that read before another writer's save can still
// overwrite the newer document when it saves. A confirmed absent object is the
// only state read as "no history yet": it returns Empty and a warning, because
// an absent index cannot be told apart from a lost one and anything recorded
// before it existed is not recovered. An unreadable store, a missing bucket, a
// truncated object, a malformed document and a document for another environment
// are all errors.
func (r *Repository) Load(ctx context.Context) (Index, error) {
	data, found, err := r.store.GetIndex(ctx)
	if err != nil {
		return Index{}, fmt.Errorf("reading restore index: %w", err)
	}
	if found {
		index, err := Decode(data, r.environment)
		if err != nil {
			return Index{}, fmt.Errorf("reading restore index: %w", err)
		}
		return index, nil
	}
	r.warnf(
		"WARNING no restore index object exists for environment %q: starting from an empty index. "+
			"An absent index cannot be told apart from a lost one, so a claim that needs a backup gets "+
			"none until the index records one, and nothing recorded before this point is recovered",
		r.environment,
	)
	return Empty(r.environment), nil
}

// Save writes index to the backup plane as the environment's index.
//
// The write is unconditional: neither the store nor the backup plane offers a
// conditional put, so there is no compare-and-swap, no fencing and no protection
// against a writer that loaded before this save. A caller that must not lose a
// concurrent update has to load and save under a Lease, and that is best-effort
// serialization only: a writer paused across its Lease can still overwrite a
// newer index.
func (r *Repository) Save(ctx context.Context, index Index) error {
	if index.Environment != r.environment {
		return fmt.Errorf(
			"restore index is for environment %q, not %q", index.Environment, r.environment,
		)
	}
	data, err := Encode(index)
	if err != nil {
		return err
	}
	if err := r.store.PutIndex(ctx, data); err != nil {
		return fmt.Errorf("writing restore index: %w", err)
	}
	return nil
}
