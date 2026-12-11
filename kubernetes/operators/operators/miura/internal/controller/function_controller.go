// Package controller implements miura's Function reconciler: resolving
// spec.source.ref to a commit, building it with ko in a batch/v1 Job (and reading
// the image it produced back from the Job's result ConfigMap), reconciling the
// Knative Serving instance miura owns, and reconciling the
// generated Knative Service plus its edge allow rule — see docs/function.md
// (authoritative spec) and IMPLEMENTERS.md (design rationale) for the full
// picture. Reconciliation logic is split by concern: source.go (ref
// resolution/polling), build.go (the build Job), serving.go (the Knative
// Service), gateway.go (the per-Function edge ALLOW AuthorizationPolicy),
// auth.go (the per-Function RequestAuthentication plus DENY
// AuthorizationPolicy behind triggers.http.auth.mode: Jwt), eventing.go (the
// Trigger/PingSource delivery behind triggers.events/triggers.schedules),
// status.go (Routed/AuthConfigured/Ready from the generated objects' own status)
// and platform.go (the Knative control plane miura owns). This file holds the
// top-level Reconcile orchestration and manager wiring.
package controller

import (
	"context"
	"fmt"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// FunctionReconciler reconciles a Function object.
type FunctionReconciler struct {
	client.Client
	Scheme *runtime.Scheme
	Config *config.Config
}

// Markers below are what controller-gen reads to produce RBAC. If this
// reconciler starts touching a new resource kind, add a marker here or the
// generated role silently won't grant access to it.
//
// The Knative control plane's markers (operator.knative.dev CRs and namespaces)
// live with the platform reconciler in platform.go, and the build result handoff's
// (configmaps, serviceaccounts, roles, rolebindings) with the build reconciler in
// build.go. There is deliberately no networking.istio.io grant: miura creates no
// VirtualService and no Gateway any more (retired 2026-12-12, see IMPLEMENTERS.md).
// There is no pods grant either, since 2026-12-13: a build's result is read from
// the Job's ConfigMap, not from the finished build Pod (see build.go).
//
// +kubebuilder:rbac:groups=miura.io,resources=functions,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=miura.io,resources=functions/status,verbs=get;update;patch
// +kubebuilder:rbac:groups=batch,resources=jobs,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups="",resources=secrets,verbs=get;list;watch
// +kubebuilder:rbac:groups=serving.knative.dev,resources=services,verbs=get;list;watch;create;update;patch;delete
// DomainMapping is serving.knative.dev's custom-host-to-Service binding,
// written by domainmapping.go for a Function whose effective hostname differs
// from the route host net-istio derives. Serving-plane, so — unlike the two
// istio marks below — it is NOT gated on --ensure-function-gateway, which owns
// only the gateway-namespace edge objects (docs/function.md, "Routing
// ownership"). Like every marker this is a cluster-wide grant
// (controller-gen cannot scope a marker to a namespace); miura only ever
// writes DomainMappings in a Function's own namespace.
// +kubebuilder:rbac:groups=serving.knative.dev,resources=domainmappings,verbs=get;list;watch;create;update;patch;delete
// ClusterDomainClaim is the cluster-scoped gate a DomainMapping cannot pass
// without: net-istio refuses every mapping until a claim named the fqdn
// exists. This grant exists for the autocreate-absent install — this
// cluster's net-istio webhook carries no AUTOCREATE_CLUSTER_DOMAIN_CLAIMS
// (the knative-operator applies its static manifests verbatim), so nothing
// else ever creates the claim and miura creates it itself, before the
// mapping (domainmapping.go). The reconcile's ensure is create-only: an
// existing claim — whoever wrote it — is never adopted or stolen; a
// conflicting claim surfaces through the mapping's DomainAlreadyClaimed.
// +kubebuilder:rbac:groups=networking.internal.knative.dev,resources=clusterdomainclaims,verbs=get;list;watch;create;delete
// AuthorizationPolicy is the edge allow rule from gateway.go (gated on
// --ensure-function-gateway). controller-gen has no way to scope a marker to a
// namespace, so this is a cluster-wide grant; the operator only ever writes it in
// --default-gateway-namespace.
// +kubebuilder:rbac:groups=security.istio.io,resources=authorizationpolicies,verbs=get;list;watch;create;update;patch;delete
// RequestAuthentication is the JWT validation rule from auth.go, in the same
// gateway namespace and gated on the same flag. Without this marker the generated
// role silently lacks the grant and every Jwt Function's reconcile fails on the
// first read of its own object.
// +kubebuilder:rbac:groups=security.istio.io,resources=requestauthentications,verbs=get;list;watch;create;update;patch;delete

func (r *FunctionReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := log.FromContext(ctx)

	var fn miurav1alpha1.Function
	if err := r.Get(ctx, req.NamespacedName, &fn); err != nil {
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}

	original := fn.DeepCopy()
	fn.Status.ObservedGeneration = fn.Generation

	result, reconcileErr := r.doReconcile(ctx, &fn)

	if statusErr := r.Status().Patch(ctx, &fn, client.MergeFrom(original)); statusErr != nil {
		logger.Error(statusErr, "failed to update Function status")
		if reconcileErr == nil {
			reconcileErr = fmt.Errorf("update status: %w", statusErr)
		}
	}

	return result, reconcileErr
}

// doReconcile holds the actual reconciliation steps. It is kept separate
// from Reconcile so the status patch above always happens exactly once,
// regardless of which step below returns early.
func (r *FunctionReconciler) doReconcile(ctx context.Context, fn *miurav1alpha1.Function) (ctrl.Result, error) {
	if fn.Spec.Paused {
		setPaused(fn)
		return ctrl.Result{}, nil
	}

	// The platform comes first, and unconditionally: it is cluster-level, not
	// per-Function state, and both the serving step below and the Ready condition
	// depend on its verdict.
	platformReady, err := r.reconcilePlatform(ctx, fn)
	if err != nil {
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("reconcile knative platform: %w", err)
	}

	pollRequeue, err := r.resolveSource(ctx, fn)
	if err != nil {
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("resolve source: %w", err)
	}
	if fn.Status.Source.ResolvedCommit == "" {
		// Never successfully resolved (e.g. a brand new Function whose
		// ref doesn't exist yet): nothing to build/serve/route yet.
		computeReady(fn)
		return ctrl.Result{RequeueAfter: pollRequeue}, nil
	}

	buildRequeue, err := r.reconcileBuild(ctx, fn)
	if err != nil {
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("reconcile build: %w", err)
	}

	// The build stage's own sweep, alongside the edge and eventing sweeps: the
	// result ConfigMaps of earlier builds that nothing else will collect (see
	// sweepBuildResultConfigMaps). It runs after the Job's state has been read so a
	// build that has just succeeded keeps its result for this pass, and only once
	// a commit is resolved — today's ConfigMap name is derived from it.
	if err := r.sweepBuildResultConfigMaps(ctx, fn); err != nil {
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("sweep build result configmaps: %w", err)
	}

	if !platformReady {
		// Knative Serving is not Ready, so there is nothing a Knative Service
		// could be applied against: it would be rejected by a missing webhook, or
		// accepted and never routed. Builds above deliberately keep running — a
		// Function that is built and waiting is exactly what should happen while
		// the control plane installs.
		computeReady(fn)
		return ctrl.Result{RequeueAfter: soonest(pollRequeue, buildRequeue, platformNotReadyRequeue)}, nil
	}

	if err := r.reconcileServing(ctx, fn); err != nil {
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("reconcile serving: %w", err)
	}

	if err := r.reconcileIngressPolicies(ctx, fn); err != nil {
		// A failure here leaves the Knative Service (and so net-istio's route) in
		// place but the Function's host not actually allowed through the edge, so
		// report it on Routed rather than leaving Ready at True from the serving
		// step alone.
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionRouted,
			Status:             metav1.ConditionFalse,
			Reason:             reasonRoutedFailed,
			Message:            fmt.Sprintf("edge allow rule: %v", err),
			ObservedGeneration: fn.Generation,
		})
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("reconcile ingress policies: %w", err)
	}

	if err := r.reconcileJWTAuth(ctx, fn); err != nil {
		// Auth objects are part of the serving path (the DENY policy is what makes
		// the Function's host require a token), so a failure is reported on
		// AuthConfigured rather than left to Ready's view of the serving step alone.
		// reconcileJWTAuth sets Configured/IssuerMissing itself for the two settled
		// outcomes; this is the API-failure half.
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionAuthConfigured,
			Status:             metav1.ConditionFalse,
			Reason:             reasonAuthFailed,
			Message:            fmt.Sprintf("jwt auth: %v", err),
			ObservedGeneration: fn.Generation,
		})
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("reconcile jwt auth: %w", err)
	}

	// Eventing delivery comes last because it depends on both halves above: the
	// Knative Service it delivers to (reconcileServing) and the platform's verdict
	// on Knative Eventing (reconcilePlatform, via EventingReady). Its own gate
	// returns before touching any Trigger/PingSource API while eventing is still
	// installing, so this is a no-op for a Function that asks for events on a
	// cluster whose eventing never came up. A failure is an ordinary reconcile
	// error (the serving stage's pattern): there is no condition to report it on —
	// EventingReady belongs to the platform stage, and miura deliberately does not
	// mirror a child's readiness onto the Function.
	if err := r.reconcileEventingDelivery(ctx, fn); err != nil {
		computeReady(fn)
		return ctrl.Result{}, fmt.Errorf("reconcile eventing delivery: %w", err)
	}

	computeReady(fn)

	return ctrl.Result{RequeueAfter: soonest(pollRequeue, buildRequeue)}, nil
}

// soonest returns the smallest positive duration among ds (0 means "no requeue
// requested" and is ignored), so a reconcile that has several independent
// reasons to come back waits for whichever comes first.
func soonest(ds ...time.Duration) time.Duration {
	var result time.Duration
	for _, d := range ds {
		if d <= 0 {
			continue
		}
		if result == 0 || d < result {
			result = d
		}
	}
	return result
}

// SetupWithManager wires the Function controller. Every unstructured source it
// watches below — the Knative Service, the two knative-operator CRs — needs its CRD
// served by the API server before Start, not merely created: controller-runtime
// refuses to start a controller whose sources cannot start, and would then never
// reconcile anything. That is what BootstrapPlatform (platform.go) exists to
// guarantee before this runs; see IMPLEMENTERS.md, "Startup order".
func (r *FunctionReconciler) SetupWithManager(mgr ctrl.Manager) error {
	ksvc := &unstructured.Unstructured{}
	ksvc.SetGroupVersionKind(knativeServiceGVK)

	serving := &unstructured.Unstructured{}
	serving.SetGroupVersionKind(knativeServingGVK)

	eventing := &unstructured.Unstructured{}
	eventing.SetGroupVersionKind(knativeEventingGVK)

	return ctrl.NewControllerManagedBy(mgr).
		For(&miurav1alpha1.Function{}).
		Owns(&batchv1.Job{}).
		Owns(ksvc).
		// The Knative operator CRs are watched, not owned: they are cluster-level
		// objects no single Function may own (see platform.go), so an Owns() watch
		// would never fire. A change to either one re-reconciles every Function,
		// which is what flips PlatformReady/EventingReady when an install
		// completes or fails.
		Watches(serving, handler.EnqueueRequestsFromMapFunc(r.functionsOnPlatformChange)).
		Watches(eventing, handler.EnqueueRequestsFromMapFunc(r.functionsOnPlatformChange)).
		Complete(r)
}

// functionsOnPlatformChange maps a change to one of miura's own Knative operator
// CRs onto every Function in the cluster.
func (r *FunctionReconciler) functionsOnPlatformChange(ctx context.Context, _ client.Object) []reconcile.Request {
	var list miurav1alpha1.FunctionList
	if err := r.List(ctx, &list); err != nil {
		log.FromContext(ctx).Error(err, "list functions for a knative platform change")
		return nil
	}
	requests := make([]reconcile.Request, 0, len(list.Items))
	for i := range list.Items {
		requests = append(requests, reconcile.Request{
			NamespacedName: client.ObjectKey{
				Namespace: list.Items[i].Namespace,
				Name:      list.Items[i].Name,
			},
		})
	}
	return requests
}
