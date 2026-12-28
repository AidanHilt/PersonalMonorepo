package decision

import (
	"context"
	"errors"
	"fmt"
	"time"

	"k8s.io/apimachinery/pkg/util/validation"
	storagev1client "k8s.io/client-go/kubernetes/typed/storage/v1"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restoreindex"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restorestore"
)

// Action is what the calling policy does with the claim under admission.
type Action string

const (
	// ActionFresh means the claim has no history and must be created untouched.
	ActionFresh Action = "fresh"
	// ActionRestore means the claim's data comes from the named prepared snapshot.
	ActionRestore Action = "restore"
	// ActionDeny means the create is refused rather than silently provisioned.
	ActionDeny Action = "deny"
)

// Request is one admission question: which claim, in which namespace, and what
// its own storage class field says.
//
// StorageClassSpecified distinguishes an absent storageClassName (the cluster's
// default applies) from an explicit empty one (the claim asks for no dynamic
// provisioning). The two are different requests and never collapse into one. On the
// wire it is the required JSON string "true" or "false"; see UnmarshalJSON.
type Request struct {
	Namespace             string `json:"namespace"`
	Claim                 string `json:"claim"`
	StorageClassName      string `json:"storageClassName"`
	StorageClassSpecified bool   `json:"storageClassSpecified"`
}

// Response is one answer. A restore names the snapshot and the namespace it lives
// in; a deny names why; a fresh answer carries neither.
type Response struct {
	Action    Action `json:"action"`
	Namespace string `json:"namespace,omitempty"`
	Snapshot  string `json:"snapshot,omitempty"`
	Reason    string `json:"reason,omitempty"`
}

// Presence answers whether one backup's metadata object exists.
type Presence interface {
	BackupPresence(ctx context.Context, ref restorestore.BackupRef) (restorestore.Presence, error)
}

// PairReader resolves the prepared snapshot pair one backup of one claim is
// restored from, validating it against the cluster as it is now.
type PairReader interface {
	ReadyPair(ctx context.Context, namespace, claim string, backup restoreindex.Backup) (string, error)
}

// Deps are what one Decider works through.
type Deps struct {
	// Classes reads the cluster's StorageClasses.
	Classes storagev1client.StorageClassInterface
	// Indexes reads the environment's restore index object.
	Indexes *restoreindex.Repository
	// Presence asks the backup plane whether a backup's metadata exists.
	Presence Presence
	// Pairs resolves and validates a prepared snapshot pair.
	Pairs PairReader
}

// Decider answers one question per call and keeps no state between calls: the
// index in the backup plane and the objects in the cluster are the state.
type Decider struct {
	cfg      Config
	classes  storagev1client.StorageClassInterface
	indexes  *restoreindex.Repository
	presence Presence
	pairs    PairReader
}

// New builds a Decider over deps.
func New(cfg Config, deps Deps) (*Decider, error) {
	cfg, err := cfg.withDefaults()
	if err != nil {
		return nil, err
	}
	switch {
	case deps.Classes == nil:
		return nil, errors.New("storage class reader is required")
	case deps.Indexes == nil:
		return nil, errors.New("restore index repository is required")
	case deps.Presence == nil:
		return nil, errors.New("backup presence probe is required")
	case deps.Pairs == nil:
		return nil, errors.New("prepared pair reader is required")
	}
	return &Decider{
		cfg:      cfg,
		classes:  deps.Classes,
		indexes:  deps.Indexes,
		presence: deps.Presence,
		pairs:    deps.Pairs,
	}, nil
}

// Deadline is the end-to-end bound one decision gets.
func (d *Decider) Deadline() time.Duration {
	return d.cfg.Deadline
}

// Decide answers one question. Every failure is a deny: a claim that cannot be
// shown to have no history and no restorable backup is refused rather than
// provisioned empty.
func (d *Decider) Decide(ctx context.Context, request Request) Response {
	if err := validateRequest(request); err != nil {
		return d.denied(request, err)
	}

	longhorn, err := d.restoresUnderClass(ctx, request)
	if err != nil {
		return d.denied(request, fmt.Errorf("resolving the claim's storage class: %w", err))
	}
	if !longhorn {
		// Nothing this function can restore is involved: the claim keeps whatever
		// another provisioner makes of it.
		return Response{Action: ActionFresh}
	}

	index, err := d.indexes.Load(ctx)
	if err != nil {
		return d.denied(request, err)
	}
	record, found := historyFor(index, request.Namespace, request.Claim)
	if !found {
		// A confirmed absent index and an index without a record for this claim are
		// both "no history": there is nothing to restore.
		return Response{Action: ActionFresh}
	}
	if len(record.Backups) == 0 {
		return d.denied(request, errors.New(
			"the restore index records claim history with no completed backup",
		))
	}

	backup, err := d.selectBackup(ctx, record)
	if err != nil {
		return d.denied(request, err)
	}

	requestCtx, cancel := d.request(ctx)
	snapshot, err := d.pairs.ReadyPair(requestCtx, request.Namespace, request.Claim, backup)
	cancel()
	if err != nil {
		return d.denied(request, err)
	}
	return Response{Action: ActionRestore, Namespace: request.Namespace, Snapshot: snapshot}
}

// request bounds one request inside a decision.
func (d *Decider) request(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(ctx, d.cfg.RequestTimeout)
}

// denied renders and logs a refusal.
func (d *Decider) denied(request Request, cause error) Response {
	d.cfg.Logf("restore-decision: refusing %s/%s: %v", request.Namespace, request.Claim, cause)
	return Response{Action: ActionDeny, Reason: cause.Error()}
}

// validateRequest rejects anything that is not a plain claim identity and a plain
// storage class name, so nothing a request carries is ever used as anything but
// those.
func validateRequest(request Request) error {
	if problems := validation.IsDNS1123Label(request.Namespace); len(problems) > 0 {
		return fmt.Errorf("namespace %q is not a namespace name: %v", request.Namespace, problems)
	}
	// A claim's metadata.name is a DNS subdomain, not a DNS label.
	if problems := validation.IsDNS1123Subdomain(request.Claim); len(problems) > 0 {
		return fmt.Errorf("claim %q is not a claim name: %v", request.Claim, problems)
	}
	if !request.StorageClassSpecified && request.StorageClassName != "" {
		return errors.New("request carries a storage class it also says the claim does not set")
	}
	if request.StorageClassSpecified && request.StorageClassName != "" {
		if problems := validation.IsDNS1123Subdomain(request.StorageClassName); len(problems) > 0 {
			return fmt.Errorf(
				"storage class %q is not a storage class name: %v", request.StorageClassName, problems,
			)
		}
	}
	return nil
}
