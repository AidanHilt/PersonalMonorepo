package v1alpha1

import (
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// Condition types set on FunctionRepository.status.conditions.
//
// SourceResolved mirrors the Function reconciler's source resolution
// (identical semantics, documented as mirrored in docs/funcrepo.md), so
// the package-level constants defined for Function types are reused
// rather than duplicated. Synced is funcrepo-specific: it is the outcome
// of the per-sync validate-and-apply pass. Ready is the overall
// condition.
const (
	// ConditionSynced tracks whether the last listing/validate/apply
	// pass against the resolved commit succeeded. It carries the
	// Synced* reasons below.
	ConditionSynced = "Synced"
)

// Condition reasons set on FunctionRepository conditions. The
// SourceResolved reasons (Resolved, RefNotFound, AuthFailed) are the
// package-level ReasonSource* constants reused from the Function types.
const (
	// ReasonSyncedSucceeded is set on Synced after a successful
	// validate-and-apply pass.
	ReasonSyncedSucceeded = "Succeeded"
	// ReasonSyncedListing is set on Synced while (or after) the listing
	// Job for the resolved commit is not usable yet: the Job has not
	// finished, its bundle ConfigMap has not been recorded, or the Job
	// failed. See docs/funcrepo.md, "Sync mechanics".
	ReasonSyncedListing = "Listing"
	// ReasonSyncedInvalid is set on Synced when the resolved layout
	// fails validation (a forbidden field, an invalid name or hostname,
	// a collision). Validation is atomic: nothing is applied or pruned.
	ReasonSyncedInvalid = "Invalid"
	// ReasonSyncedNameConflict is set on Synced when the apply stage
	// finds an existing object with a generated child's name that the
	// funcrepo does not own. The whole apply is aborted, consistent
	// with validate-then-apply atomicity.
	ReasonSyncedNameConflict = "NameConflict"
)

// FuncrepoSourceSpec describes where a FunctionRepository's layout lives
// and how it is kept current. It mirrors SourceSpec (Function API) where
// the funcrepo's roles match a Function's, replacing SourceSpec's
// module-scoped `path` with `root`, the repository-scoped scan boundary.
type FuncrepoSourceSpec struct {
	// URL is the git repository whose directory layout generates the
	// Functions. It must use the https:// or ssh:// scheme and is
	// immutable after creation, exactly like a Function's source.url.
	// +kubebuilder:validation:MaxLength=512
	// +kubebuilder:validation:XValidation:rule="self == oldSelf",message="source.url is immutable"
	// +kubebuilder:validation:XValidation:rule="self.matches('^(https|ssh)://')",message="source.url must be an https:// or ssh:// URL"
	URL string `json:"url"`

	// Ref is the git ref (branch, tag, or commit SHA) the layout is read
	// from. Resolving to a tag or a commit SHA disables polling
	// permanently, matching SourceSpec.Ref's rule: a pinned funcrepo
	// never re-syncs on its own.
	// +optional
	// +kubebuilder:default="main"
	Ref string `json:"ref,omitempty"`

	// Root is the directory within the repository where scanning and
	// defaults resolution start, relative to the repository root. It
	// must be a relative path and must not contain ".." segments — the
	// same rules Function's SourceSpec.Path follows.
	// +optional
	// +kubebuilder:default="."
	// +kubebuilder:validation:MaxLength=256
	// +kubebuilder:validation:XValidation:rule="!self.startsWith('/') && !self.split('/').exists(s, s == '..')",message="source.root must be a relative path with no '..' segments"
	Root string `json:"root,omitempty"`

	// PollInterval controls how often the funcrepo's ref is polled for a
	// new commit. It carries the identical marker block SourceSpec
	// carries, for identical semantics.
	// +optional
	// +kubebuilder:validation:Type=string
	// +kubebuilder:validation:MaxLength=32
	// +kubebuilder:validation:Pattern=`^([0-9]+(\.[0-9]+)?(ns|us|µs|ms|s|m|h))+$`
	// +kubebuilder:validation:XValidation:rule="duration(self) == duration('0s') || duration(self) >= duration('30s')",message="source.pollInterval must be 0 or at least 30s"
	PollInterval *metav1.Duration `json:"pollInterval,omitempty"`

	// SecretRef references a Secret in the same namespace holding git
	// credentials for a private repository. See IMPLEMENTERS.md for the
	// expected secret key(s); this is documented, not enforced — the
	// listing Job has no credential wiring this round either, matching
	// SourceSpec.SecretRef.
	// +optional
	SecretRef *corev1.LocalObjectReference `json:"secretRef,omitempty"`
}

// FuncrepoBuildSpec describes the build-infrastructure fields every
// generated Function inherits. These are deliberately operator-level
// properties (where images go, which push credentials) shared by every
// function in the layout; the per-function knobs (mainPackage, env,
// baseImage) live in the repository's own files, per
// docs/funcrepo.md's "Field ownership" table.
type FuncrepoBuildSpec struct {
	// Registry is the container registry the generated Functions'
	// images are pushed to. When unset, the operator-wide configured
	// external registry is used, matching BuildSpec.Registry.
	// +optional
	Registry string `json:"registry,omitempty"`

	// ImageRepository is the repository path within Registry for every
	// generated Function. When unset it defaults to
	// "<funcrepo namespace>/<funcrepo name>"; the default is applied at
	// generate time in the controller, where namespace and name are
	// known, the same way the Function controller resolves
	// BuildSpec.ImageRepository's default.
	// +optional
	ImageRepository string `json:"imageRepository,omitempty"`

	// PushSecretRef references a Secret in the same namespace holding
	// registry push credentials every generated build uses. When unset,
	// the operator-wide default is used, matching
	// BuildSpec.PushSecretRef.
	// +optional
	PushSecretRef *corev1.LocalObjectReference `json:"pushSecretRef,omitempty"`
}

// FuncrepoFunctionStatus is one entry of FunctionRepositoryStatus's
// functions summary. It is a summary, not a child-status mirror (the
// same principle that keeps FunctionStatus from mirroring its children):
// per-child health is read off the generated Function objects
// themselves.
type FuncrepoFunctionStatus struct {
	// Name is the generated Function's name.
	// +required
	Name string `json:"name"`

	// Commit is the source commit the generated Function is pinned to —
	// the funcrepo's resolved commit at the last successful sync.
	// +required
	Commit string `json:"commit"`

	// LastReconciled is the last time the funcrepo re-applied this
	// child's spec, refreshed by every apply pass (which is also how a
	// drift revert is recorded — see docs/funcrepo.md, "Drift").
	// +optional
	LastReconciled *metav1.Time `json:"lastReconciled,omitempty"`
}

// FunctionRepositoryStatus defines the observed state of a
// FunctionRepository.
type FunctionRepositoryStatus struct {
	// ObservedGeneration is the generation most recently observed by
	// the controller.
	// +optional
	ObservedGeneration int64 `json:"observedGeneration,omitempty"`

	// Conditions follows the standard Kubernetes condition shape. See
	// the Condition* constants in this package for the types and
	// reasons this operator sets.
	// +optional
	Conditions []metav1.Condition `json:"conditions,omitempty"`

	// ResolvedCommit is the commit SHA last resolved from
	// spec.source.ref.
	// +optional
	ResolvedCommit string `json:"resolvedCommit,omitempty"`

	// LastPolledTime is the last time the ref was polled.
	// +optional
	LastPolledTime *metav1.Time `json:"lastPolledTime,omitempty"`

	// SyncedCommit is the commit the last successful listing/apply pass
	// rendered.
	// +optional
	SyncedCommit string `json:"syncedCommit,omitempty"`

	// Functions is the summary of generated Function objects. Bounded at
	// 200 because the status is patched wholesale on every sync and
	// every child event; the bound keeps a pathological layout from
	// making each of those patches enormous for the same reason
	// Function's API bounds its per-field lists (at 32). A layout larger
	// than that fails listing loudly: the bundle ConfigMap that carries
	// it exceeds the API server's 1 MiB data ceiling first.
	// +optional
	// +kubebuilder:validation:MaxItems=200
	Functions []FuncrepoFunctionStatus `json:"functions,omitempty"`
}

// FunctionRepositorySpec defines the desired state of a
// FunctionRepository: which repository, which ref, where in the
// repository the layout starts, and the build infrastructure every
// generated Function inherits. Everything per-function lives in the
// repository's own miura.yaml/miura-defaults.yaml files.
type FunctionRepositorySpec struct {
	// Paused freezes everything: no ref polling, no listing/syncs, no
	// sweeps, no drift reverts. Existing generated Functions continue
	// serving unchanged. See docs/funcrepo.md, "Paused".
	// +optional
	// +kubebuilder:default=false
	Paused bool `json:"paused,omitempty"`

	// Source describes where the repository lives and how it is polled.
	Source FuncrepoSourceSpec `json:"source"`

	// Build describes the build infrastructure the generated Functions
	// inherit.
	// +optional
	Build FuncrepoBuildSpec `json:"build,omitempty"`

	// Domain is the base domain every derived hostname is generated
	// against. When unset, the operator-wide --default-domain applies;
	// when neither is set, functions whose hostname would need the base
	// fail validation with Synced=False/Invalid naming the missing
	// configuration.
	// +optional
	// +kubebuilder:validation:MaxLength=253
	Domain string `json:"domain,omitempty"`
}

// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:shortName=funcrepo
// +kubebuilder:printcolumn:name="Ready",type="string",JSONPath=".status.conditions[?(@.type=='Ready')].status"
// +kubebuilder:printcolumn:name="Age",type="date",JSONPath=".metadata.creationTimestamp"

// FunctionRepository is the Schema for the functionrepositories API. It
// points miura at a git repository whose directory layout is the source
// of truth for a set of Functions: one miura.yaml-bearing directory
// generates one managed Function.
//
// There is deliberately no printcolumn counting status.functions — the
// JSONPath machinery has no count function, so a functions column would
// be a lie or a list dump; `kubectl get fn -l
// miura.io/funcrepo=<name>` is the documented per-child view instead.
type FunctionRepository struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   FunctionRepositorySpec   `json:"spec,omitempty"`
	Status FunctionRepositoryStatus `json:"status,omitempty"`
}

// +kubebuilder:object:root=true

// FunctionRepositoryList contains a list of FunctionRepository.
type FunctionRepositoryList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []FunctionRepository `json:"items"`
}

func init() {
	SchemeBuilder.Register(&FunctionRepository{}, &FunctionRepositoryList{})
}
