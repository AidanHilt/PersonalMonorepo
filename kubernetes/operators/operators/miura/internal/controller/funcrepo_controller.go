// Package-level additions for the FunctionRepository reconciler live in
// this file's siblings (funcrepo_listing.go: the listing Job and its bundle
// handoff; funcrepo_sync.go: apply, sweep and the child watch). This file
// holds the top-level Reconcile orchestration, source resolution and
// manager wiring, mirroring function_controller.go's file-by-concern split.
package controller

import (
	"context"
	"fmt"
	"strings"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
	"miura/internal/funcrepo"
)

// FunctionRepositoryReconciler reconciles a FunctionRepository object: it
// resolves spec.source.ref, lists the repository's layout through a
// clone Job, validates it, and applies/prunes the generated Functions —
// see docs/funcrepo.md (authoritative spec). The layout logic itself lives
// in the pure package internal/funcrepo; this reconciler only orchestrates
// it and reports its outcome.
type FunctionRepositoryReconciler struct {
	client.Client
	Scheme *runtime.Scheme
	Config *config.Config
}

// Markers for the funcrepo's own kinds. Everything else this reconciler
// touches — Functions (created, updated, deleted), Jobs, ConfigMaps,
// Secrets, ServiceAccounts/Roles/RoleBindings — is granted by the existing
// markers in function_controller.go and build.go: a funcrepo generates
// Functions the Function reconciler already owns end-to-end, and its
// listing Job rides the same ConfigMap handoff the build Job rides, so
// re-granting anything here would mint a second, divergent copy of the
// same cluster-wide grant.
//
// +kubebuilder:rbac:groups=miura.io,resources=functionrepositories,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=miura.io,resources=functionrepositories/status,verbs=get;update;patch

func (r *FunctionRepositoryReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := log.FromContext(ctx)

	var fr miurav1alpha1.FunctionRepository
	if err := r.Get(ctx, req.NamespacedName, &fr); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}

	original := fr.DeepCopy()
	fr.Status.ObservedGeneration = fr.Generation

	result, reconcileErr := r.doReconcile(ctx, &fr)

	if statusErr := r.Status().Patch(ctx, &fr, client.MergeFrom(original)); statusErr != nil {
		logger.Error(statusErr, "failed to update FunctionRepository status")
		if reconcileErr == nil {
			reconcileErr = fmt.Errorf("update status: %w", statusErr)
		}
	}

	return result, reconcileErr
}

// doReconcile holds the actual reconciliation steps, kept separate from
// Reconcile so the status patch happens exactly once per reconcile.
//
// The steps map onto docs/funcrepo.md's "Sync mechanics": paused check,
// ref resolution, listing, validate, apply. Atomicity is the governing
// rule — nothing is applied or pruned until (a) the ref resolves, (b) the
// listing succeeded for the resolved commit, and (c) the layout validates
// clean and its names are not owned by someone else.
func (r *FunctionRepositoryReconciler) doReconcile(ctx context.Context, fr *miurav1alpha1.FunctionRepository) (ctrl.Result, error) {
	if fr.Spec.Paused {
		setFuncrepoPaused(fr)
		return ctrl.Result{}, nil
	}

	pollRequeue := r.resolveFuncrepoSource(ctx, fr)

	commit := fr.Status.ResolvedCommit
	if commit == "" {
		// Never successfully resolved (a brand-new funcrepo whose ref
		// does not exist yet, or an auth failure): nothing is listed,
		// synced or pruned.
		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionSynced,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonSyncedListing,
			Message:            "no commit resolved yet; nothing synced",
			ObservedGeneration: fr.Generation,
		})
		r.computeFuncrepoReady(ctx, fr)
		return ctrl.Result{RequeueAfter: pollRequeue}, nil
	}

	bundle, listingRequeue, err := r.reconcileListing(ctx, fr, commit)
	if err != nil {
		// An API failure mid listing (not a missing result): the ordinary
		// reconcile-error path, like every other stage's.
		r.computeFuncrepoReady(ctx, fr)
		return ctrl.Result{}, fmt.Errorf("reconcile listing: %w", err)
	}
	if bundle == nil {
		// Listing pending, failed, or its result not recorded yet. Children
		// keep serving the previous synced commit meanwhile (or nothing,
		// before the first sync); the previous syncedCommit is untouched.
		r.computeFuncrepoReady(ctx, fr)
		return ctrl.Result{RequeueAfter: soonest(pollRequeue, listingRequeue)}, nil
	}

	functions, problems := funcrepo.Resolve(*bundle, funcrepo.Inputs{
		URL:             fr.Spec.Source.URL,
		Commit:          commit,
		Root:            fr.Spec.Source.Root,
		Domain:          fr.Spec.Domain,
		DefaultDomain:   r.Config.DefaultDomain,
		Namespace:       fr.Namespace,
		Name:            fr.Name,
		Registry:        r.funcrepoRegistry(fr),
		ImageRepository: r.funcrepoImageRepository(fr),
		PushSecretRef:   r.funcrepoPushSecret(fr),
	})
	if len(problems) > 0 {
		// Validation is atomic: the entire resolved layout failed, so
		// nothing is applied and nothing is pruned — including functions
		// whose directories are fine. Every problem names itself in one
		// Synced=False message.
		blockFuncrepoSyncedOnBackoff(fr, miurav1alpha1.ReasonSyncedInvalid,
			fmt.Sprintf("invalid layout (%d problems): %s", len(problems), strings.Join(problems, "; ")),
			funcrepoValidationRetryInitial, funcrepoValidationRetryMax)
		r.computeFuncrepoReady(ctx, fr)
		return ctrl.Result{}, nil
	}

	if conflict, err := r.applyFuncrepoLayout(ctx, fr, commit, functions); err != nil {
		r.computeFuncrepoReady(ctx, fr)
		return ctrl.Result{}, fmt.Errorf("apply generated functions: %w", err)
	} else if conflict != "" {
		// A cross-funcrepo collision on the apply stage: a funcrepo never
		// adopts an object it does not own, and — consistently with
		// validate-then-apply — the whole apply is aborted, leaving every
		// child (conflicted or not) untouched.
		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionSynced,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonSyncedNameConflict,
			Message:            conflict,
			ObservedGeneration: fr.Generation,
		})
		r.computeFuncrepoReady(ctx, fr)
		return ctrl.Result{}, nil
	}

	// The sweep ran above (inside the successful apply); record the synced
	// state. The listing stage's own sweep runs here too, now that the
	// stage's Job state has been read and the listing result consumed —
	// the build stage's sweep placement, reason for reason.
	if err := r.sweepFuncrepoListingConfigMaps(ctx, fr); err != nil {
		// A failure here leaves the sync state just recorded intact; the
		// reconcile requeues through the ordinary error path.
		r.computeFuncrepoReady(ctx, fr)
		// Keep the Synced=True from the successful pass: the stale results
		// are a safety net, not the sync's outcome.
		return ctrl.Result{}, fmt.Errorf("sweep funcrepo listing configmaps: %w", err)
	}
	fr.Status.SyncedCommit = commit
	meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionSynced,
		Status:             metav1.ConditionTrue,
		Reason:             miurav1alpha1.ReasonSyncedSucceeded,
		Message:            fmt.Sprintf("applied %d generated functions from commit %s", len(functions), commit),
		ObservedGeneration: fr.Generation,
	})
	r.computeFuncrepoReady(ctx, fr)

	return ctrl.Result{RequeueAfter: soonest(pollRequeue)}, nil
}

// resolveFuncrepoSource resolves fr.Spec.Source.Ref against the remote
// repository — the same in-process `git ls-remote` machinery a Function's
// source resolution uses, reporting through SourceResolved with the
// package-level reason constants (identical semantics, documented as
// mirrored) — and returns how soon to requeue to notice a new commit
// (0 when the funcrepo is pinned, i.e. its ref resolved to a tag or a
// full SHA, or polling is disabled). A failed lookup is reported via the
// condition, not a returned error: an ordinary "ref not found yet" is not
// a reconcile failure. Status fields status.resolvedCommit and
// status.lastPolledTime are maintained exactly as a Function's
// status.source is.
func (r *FunctionRepositoryReconciler) resolveFuncrepoSource(ctx context.Context, fr *miurav1alpha1.FunctionRepository) time.Duration {
	logger := log.FromContext(ctx)

	ref := fr.Spec.Source.Ref
	if ref == "" {
		ref = "main"
	}

	if isFullSHA(ref) {
		fr.Status.ResolvedCommit = ref
		fr.Status.LastPolledTime = &metav1.Time{Time: time.Now()}
		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionSourceResolved,
			Status:             metav1.ConditionTrue,
			Reason:             miurav1alpha1.ReasonSourceResolved,
			Message:            fmt.Sprintf("source.ref %q is a commit SHA; no polling.", ref),
			ObservedGeneration: fr.Generation,
		})
		return 0
	}

	commit, isBranch, lookupErr := lsRemote(fr.Spec.Source.URL, ref)
	fr.Status.LastPolledTime = &metav1.Time{Time: time.Now()}

	if lookupErr != nil {
		reason := miurav1alpha1.ReasonSourceRefNotFound
		if isAuthError(lookupErr) {
			reason = miurav1alpha1.ReasonSourceAuthFailed
		}
		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionSourceResolved,
			Status:             metav1.ConditionFalse,
			Reason:             reason,
			Message:            lookupErr.Error(),
			ObservedGeneration: fr.Generation,
		})
		logger.Info("funcrepo source ref resolution failed", "ref", ref, "reason", reason, "error", lookupErr)

		interval := r.effectivePollInterval(fr)
		if interval <= 0 {
			interval = refResolutionRetryInterval
		}
		return interval
	}

	fr.Status.ResolvedCommit = commit
	meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionSourceResolved,
		Status:             metav1.ConditionTrue,
		Reason:             miurav1alpha1.ReasonSourceResolved,
		Message:            fmt.Sprintf("resolved %q to %s", ref, commit),
		ObservedGeneration: fr.Generation,
	})

	if !isBranch {
		return 0 // tags/SHAs are immutable; no need to poll
	}
	interval := r.effectivePollInterval(fr)
	if interval <= 0 {
		return 0 // polling explicitly disabled
	}
	return interval
}

// effectivePollInterval returns fr's configured source poll interval,
// falling back to the operator-wide default when unset.
func (r *FunctionRepositoryReconciler) effectivePollInterval(fr *miurav1alpha1.FunctionRepository) time.Duration {
	if fr.Spec.Source.PollInterval != nil {
		return fr.Spec.Source.PollInterval.Duration
	}
	return r.Config.DefaultPollInterval
}

// funcrepoRegistry, funcrepoImageRepository and funcrepoPushSecret return
// the build-infrastructure fields every generated Function inherits, with
// the same operator-wide fallbacks the Function controller applies
// (r.Config). The imageRepository default is resolved here — at generate
// time, where the funcrepo's namespace and name are known — rather than
// via a CRD default, which is how the Function controller resolves its
// equivalent default too.
func (r *FunctionRepositoryReconciler) funcrepoRegistry(fr *miurav1alpha1.FunctionRepository) string {
	if fr.Spec.Build.Registry != "" {
		return fr.Spec.Build.Registry
	}
	return r.Config.DefaultRegistry
}

func (r *FunctionRepositoryReconciler) funcrepoImageRepository(fr *miurav1alpha1.FunctionRepository) string {
	if fr.Spec.Build.ImageRepository != "" {
		return fr.Spec.Build.ImageRepository
	}
	return fmt.Sprintf("%s/%s", fr.Namespace, fr.Name)
}

func (r *FunctionRepositoryReconciler) funcrepoPushSecret(fr *miurav1alpha1.FunctionRepository) string {
	if fr.Spec.Build.PushSecretRef != nil && fr.Spec.Build.PushSecretRef.Name != "" {
		return fr.Spec.Build.PushSecretRef.Name
	}
	return r.Config.DefaultPushSecret
}

// setFuncrepoPaused sets Ready=False/Paused and leaves everything else —
// every other condition, and every existing generated Function — untouched,
// per docs/funcrepo.md's "Paused": no polling, no listing, no sweeps, no
// drift reverts, no requeue.
func setFuncrepoPaused(fr *miurav1alpha1.FunctionRepository) {
	meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionReady,
		Status:             metav1.ConditionFalse,
		Reason:             miurav1alpha1.ReasonReadyPaused,
		Message:            "spec.paused is true; polling, syncing, sweeps and drift reverts are stopped",
		ObservedGeneration: fr.Generation,
	})
}

// computeFuncrepoReady is the reconciler's view: it lists the funcrepo's
// generated Functions (by the label pair the apply stamps on them) and
// conjuncts their Ready with SourceResolved and Synced. A child mid-build
// reads False via its own conditions; a deleted child reads as absent and
// Ready goes False until the next apply recreates it.
func (r *FunctionRepositoryReconciler) computeFuncrepoReady(ctx context.Context, fr *miurav1alpha1.FunctionRepository) {
	childrenList := &miurav1alpha1.FunctionList{}
	if err := r.List(ctx, childrenList, client.InNamespace(fr.Namespace),
		client.MatchingLabels{
			funcrepo.LabelManaged:           funcrepo.LabelManagedValue,
			funcrepo.LabelFuncrepo:          fr.Name,
			funcrepo.LabelFuncrepoNamespace: fr.Namespace,
		}); err != nil {
		// An API failure here is the reconcile error path's, not the Ready
		// path's — but Ready must not silently read True either.
		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionReady,
			Status:             metav1.ConditionFalse,
			Reason:             reasonNotReady,
			Message:            fmt.Sprintf("list generated functions: %v", err),
			ObservedGeneration: fr.Generation,
		})
		return
	}
	children := map[string]*miurav1alpha1.Function{}
	for i := range childrenList.Items {
		children[childrenList.Items[i].Name] = &childrenList.Items[i]
	}
	computeFuncrepoReadyForChildren(fr, children)
}

// computeFuncrepoReadyForChildren sets the Ready condition: the AND of
// SourceResolved, Synced, and every generated Function named in
// status.functions being present and Ready. (status.functions is the
// summary the apply pass maintains, so it names exactly the layout the
// last sync rendered.)
func computeFuncrepoReadyForChildren(fr *miurav1alpha1.FunctionRepository, children map[string]*miurav1alpha1.Function) {
	status := metav1.ConditionTrue
	reason := reasonReady
	message := "all generated functions ready"
	setNotReady := func(nextReason, nextMessage string) {
		if status == metav1.ConditionTrue {
			status = metav1.ConditionFalse
			reason = nextReason
			message = nextMessage
		}
	}

	for _, t := range []string{miurav1alpha1.ConditionSourceResolved, miurav1alpha1.ConditionSynced} {
		cond := meta.FindStatusCondition(fr.Status.Conditions, t)
		if cond == nil || cond.Status != metav1.ConditionTrue {
			if cond != nil {
				setNotReady(cond.Reason, t+" has not succeeded: "+cond.Message)
			} else {
				setNotReady(reasonNotReady, t+" has not been reconciled yet")
			}
		}
	}
	for _, summary := range fr.Status.Functions {
		child, found := children[summary.Name]
		if !found {
			setNotReady(reasonNotReady, fmt.Sprintf("generated function %s is absent", summary.Name))
			continue
		}
		if cond := meta.FindStatusCondition(child.Status.Conditions, miurav1alpha1.ConditionReady); cond == nil || cond.Status != metav1.ConditionTrue {
			if cond != nil {
				setNotReady(cond.Reason, fmt.Sprintf("generated function %s: %s", summary.Name, cond.Message))
			} else {
				setNotReady(reasonNotReady, fmt.Sprintf("generated function %s has not been reconciled yet", summary.Name))
			}
		}
	}

	meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionReady,
		Status:             status,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: fr.Generation,
	})
}

// SetupWithManager wires the FunctionRepository controller: For() the
// funcrepo kind itself, Owns() its listing Jobs (their completion is what
// unblocks the listing wait faster than any poll), and Watches() every
// Function — the drift trigger, docs/funcrepo.md's "Sync mechanics" step
// 5. The watch's map function enqueues a funcrepo only for a Function
// carrying its labels: a non-generated Function carries no
// miura.io/funcrepo labels and enqueues nothing, and the served
// functions CRD never needs a lazily installed one (the reason
// Trigger/PingSource watches were avoided in eventing.go does not apply).
func (r *FunctionRepositoryReconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&miurav1alpha1.FunctionRepository{}).
		Owns(&batchv1.Job{}).
		Watches(&miurav1alpha1.Function{}, handler.EnqueueRequestsFromMapFunc(r.funcreposOnChildChange)).
		Complete(r)
}

// funcreposOnChildChange maps a change to one Function onto the funcrepo
// that generated it, by label. The map never consults the owner reference:
// labels are what the apply pass stamps on every generated Function, and
// they survive every event shape the watch delivers.
func (r *FunctionRepositoryReconciler) funcreposOnChildChange(_ context.Context, obj client.Object) []reconcile.Request {
	labels := obj.GetLabels()
	name := labels[funcrepo.LabelFuncrepo]
	namespace := labels[funcrepo.LabelFuncrepoNamespace]
	if name == "" || namespace == "" || namespace != obj.GetNamespace() {
		return nil
	}
	return []reconcile.Request{{
		NamespacedName: client.ObjectKey{Namespace: namespace, Name: name},
	}}
}
