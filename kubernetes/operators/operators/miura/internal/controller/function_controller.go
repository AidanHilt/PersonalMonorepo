// Package controller implements miura's Function reconciler: resolving
// spec.source.ref to a commit, building it with ko in a batch/v1 Job,
// reconciling the Knative Serving instance miura owns, and reconciling the
// generated Knative Service plus its edge allow rule — see docs/function.md
// (authoritative spec) and IMPLEMENTERS.md (design rationale) for the full
// picture. Reconciliation logic is split by concern: source.go (ref
// resolution/polling), build.go (the build Job), serving.go (the Knative
// Service), gateway.go (the per-Function edge ALLOW AuthorizationPolicy), and
// status.go (Routed/Ready from the Knative Service's own status). This file
// holds the top-level Reconcile orchestration, manager wiring and the Knative
// platform reconciler (see the "Platform" banner near the bottom).
package controller

import (
	"context"
	"fmt"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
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
// live with the platform reconciler at the bottom of this file. There is
// deliberately no networking.istio.io grant: miura creates no VirtualService and
// no Gateway any more (retired 2026-12-12, see IMPLEMENTERS.md).
//
// +kubebuilder:rbac:groups=miura.io,resources=functions,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=miura.io,resources=functions/status,verbs=get;update;patch
// +kubebuilder:rbac:groups=batch,resources=jobs,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups="",resources=pods,verbs=get;list;watch
// +kubebuilder:rbac:groups="",resources=secrets,verbs=get;list;watch
// +kubebuilder:rbac:groups=serving.knative.dev,resources=services,verbs=get;list;watch;create;update;patch;delete
// AuthorizationPolicy is the edge allow rule from gateway.go (gated on
// --ensure-function-gateway). controller-gen has no way to scope a marker to a
// namespace, so this is a cluster-wide grant; the operator only ever writes it in
// --default-gateway-namespace.
// +kubebuilder:rbac:groups=security.istio.io,resources=authorizationpolicies,verbs=get;list;watch;create;update;patch;delete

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
		// objects no single Function may own (see the platform section below), so
		// an Owns() watch would never fire. A change to either one re-reconciles
		// every Function, which is what flips PlatformReady/EventingReady when an
		// install completes or fails.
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

// --- Platform (KnativeServing/KnativeEventing ownership) ---------------------
//
// Everything below the banner owns the Knative control plane miura runs Functions
// on, which as of 2026-12-12 is miura's own: miura creates and reconciles a
// dedicated KnativeServing instance (and, lazily, a KnativeEventing one) rather
// than relying on a chart to create it. The knative-operator stays an environment
// prerequisite — miura is a *consumer* of it, never an installer — but nothing
// else in the repository writes Knative configuration any more, so miura's
// spec.config is the single source of domains, the domain template and the istio
// gateway wiring. See IMPLEMENTERS.md "Knative platform ownership" for why the
// chart was retired and for the shared-name caveat that comes with net-istio.
//
// This section is self-contained (its own GVKs, constants, RBAC markers and
// helpers) so it can be lifted into internal/controller/platform.go unchanged;
// keeping it here for now is a worktree artifact, not a design choice — see
// IMPLEMENTERS.md "Reconciler implementation".
//
// Everything here is unstructured.Unstructured with an explicit GVK, for the
// same reason the Knative Service is (IMPLEMENTERS.md's style guide): importing
// knative.dev/operator's Go types would add another large dependency tree for
// what miura does with them — write two specs and read a condition list.
var (
	knativeServingGVK = schema.GroupVersionKind{
		Group:   "operator.knative.dev",
		Version: "v1beta1",
		Kind:    "KnativeServing",
	}
	knativeEventingGVK = schema.GroupVersionKind{
		Group:   "operator.knative.dev",
		Version: "v1beta1",
		Kind:    "KnativeEventing",
	}
)

const (
	// knativeIngressGatewayName is the name net-istio gives the ingress Gateway
	// it generates, inside the Knative Serving namespace, from the config-istio
	// entry below. The KnativeServing key naming it has to be
	// "<namespace>/<name>", and the namespace must be the serving instance's own
	// (the operator reads the entry as "<ns>/<name>" and only defaults the
	// namespace when the key carries no "/"). So the key miura writes is
	// "<KnativeServingNamespace>/knative-ingress-gateway" — miura-serving/..., not
	// the knative-serving/... that every Knative document shows, because miura's
	// instance lives in its own namespace rather than in the operator's default
	// one.
	knativeIngressGatewayName = "knative-ingress-gateway"

	// knativeDomainTemplate is the Knative config-network domainTemplate miura
	// asks for: Function URLs of the shape "<name>.<domain>" (e.g.
	// minimal.apps.example.internal), one label per Function, instead of Knative's
	// default "{{.Name}}.{{.Namespace}}.{{.Domain}}". The flatter shape is what the
	// repository's clients (the Bruno collection in test/api) address, and it is
	// why net-istio can bind a Function's whole public host to one host rule.
	knativeDomainTemplate = "{{ .Name }}.{{ .Domain }}"

	// knativeEventingNamespace and knativeEventingName name the KnativeEventing
	// instance miura installs on demand. Eventing has no consumers in v1alpha1
	// (triggers.events/triggers.schedules generate nothing yet), so installing it
	// eagerly would mean paying for — and debugging — a control plane nothing uses.
	// It is installed the first time a Function asks for events or schedules, which
	// also keeps a broken eventing install (knative 1.21.1's "manifests of the
	// target version are not available" on staging, 2026-12-06) out of the serving
	// path entirely.
	knativeEventingNamespace = "miura-eventing"
	knativeEventingName      = "miura-eventing"

	// istioInjectionAnnotation is the default-istio-injection Kyverno policy's
	// designed per-namespace opt-out. It is set on the namespaces miura creates
	// because a Knative control plane's admission webhooks are dialed directly by
	// kube-apiserver, and that TLS stream does not survive passthrough through an
	// injected istio-proxy (see the kyverno-policies chart and IMPLEMENTERS.md).
	// The same namespaces are also in that policy's exclude list; the annotation is
	// the belt to that suspender, and the only one that travels with the object.
	istioInjectionAnnotation    = "istio.io/injection-policy"
	istioInjectionDisabledValue = "disabled"

	// platformNotReadyRequeue is how soon a Function whose Knative instance is
	// not Ready yet is retried. The watch on the KnativeServing/KnativeEventing
	// CRs (SetupWithManager) already enqueues every Function when those statuses
	// move, so this timer only covers a status miura never sees move (a CR whose
	// install stalls before reporting any condition at all).
	platformNotReadyRequeue = 30 * time.Second
)

// RBAC for the Knative control plane miura owns. controller-gen has no way to
// scope a marker to a namespace, so the object grants are cluster-wide; miura
// only ever writes the one namespace it is configured with.
//
// +kubebuilder:rbac:groups=operator.knative.dev,resources=knativeservings,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=operator.knative.dev,resources=knativeeventings,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups="",resources=namespaces,verbs=get;list;watch;create

// desiredKnativeServing builds the KnativeServing instance miura owns: the
// whole object for a create, and the source of the fields miura re-asserts on
// every later reconcile (see applyKnativeServing).
//
// spec.config is entirely derived from operator-wide flags, so a Function needs
// no per-Function Knative configuration and an install's domains are one place:
//
//	config.domain                   <- --default-domain
//	config.network.domainTemplate  <- the "<name>.<domain>" shape (constant)
//	config.istio.gateways          <- --default-gateway-selector (gatewaySelector)
//	                                  and --edge-gateway-service (serviceName)
func desiredKnativeServing(cfg *config.Config) (*unstructured.Unstructured, error) {
	specConfig, err := knativeServingConfig(cfg)
	if err != nil {
		return nil, err
	}

	cr := &unstructured.Unstructured{Object: map[string]interface{}{}}
	cr.SetGroupVersionKind(knativeServingGVK)
	cr.SetName(cfg.KnativeServingName)
	cr.SetNamespace(cfg.KnativeServingNamespace)
	if err := unstructured.SetNestedField(cr.Object, cfg.KnativeServingVersion, "spec", "version"); err != nil {
		return nil, err
	}
	if err := unstructured.SetNestedMap(cr.Object, specConfig, "spec", "config"); err != nil {
		return nil, err
	}
	return cr, nil
}

// knativeServingConfig assembles the spec.config map: the Knative ConfigMaps
// miura is the single writer of (config-domain, config-network and
// config-istio), in the shape the knative-operator applies them.
func knativeServingConfig(cfg *config.Config) (map[string]interface{}, error) {
	selectorLabels, err := cfg.GatewaySelectorLabels()
	if err != nil {
		return nil, err
	}
	gatewaySelector := map[string]interface{}{}
	for key, value := range selectorLabels {
		gatewaySelector[key] = value
	}

	specConfig := map[string]interface{}{
		"network": map[string]interface{}{
			"domainTemplate": knativeDomainTemplate,
		},
		"istio": map[string]interface{}{
			"gateways": map[string]interface{}{
				// "<serving-namespace>/<gateway-name>": net-istio generates this
				// Gateway (and binds every Function's ingress VirtualService to
				// it) inside the Knative Serving namespace, which for miura is
				// its own instance's namespace rather than knative-serving.
				fmt.Sprintf("%s/%s", cfg.KnativeServingNamespace, knativeIngressGatewayName): map[string]interface{}{
					// gatewaySelector is the label set net-istio gives the
					// generated Gateway's spec.selector, i.e. the pods that must
					// implement it. It is the same selector the per-Function
					// ALLOW policies use, so the route and the allow rule can
					// never end up on different workloads.
					"gatewaySelector": gatewaySelector,
					// serviceName is how net-istio reaches those pods: without
					// it the generated Gateway exists but nothing points traffic
					// at the edge workload, and this is also the field that makes
					// the external route work at all (miura no longer publishes
					// an edge VirtualService, 2026-12-12).
					"serviceName": cfg.EdgeGatewayService,
				},
			},
		},
	}

	// config-domain with no domains in it leaves every Function ingress
	// cluster-local (observed live 2026-12-06: route.status.url was
	// minimal.miura-dev.svc.cluster.local and no net-istio external
	// VirtualService existed), so the domain miura serves under is the whole
	// point of owning the instance. An empty --default-domain has no valid
	// ConfigMap key to write, so the entry is omitted rather than written blank.
	if cfg.DefaultDomain != "" {
		specConfig["domain"] = map[string]interface{}{cfg.DefaultDomain: ""}
	}
	return specConfig, nil
}

// desiredKnativeEventing builds the KnativeEventing instance miura installs on
// demand. Like KnativeServing it is deliberately minimal: spec.version only,
// since miura has no eventing configuration of its own to assert.
func desiredKnativeEventing(cfg *config.Config) *unstructured.Unstructured {
	cr := &unstructured.Unstructured{Object: map[string]interface{}{}}
	cr.SetGroupVersionKind(knativeEventingGVK)
	cr.SetName(knativeEventingName)
	cr.SetNamespace(knativeEventingNamespace)
	cr.Object["spec"] = map[string]interface{}{"version": cfg.KnativeServingVersion}
	return cr
}

// reconcilePlatform ensures miura's Knative Serving instance exists and is
// configured the way miura needs it, records the result on fn's PlatformReady
// condition, installs Knative Eventing when (and only when) fn needs it, and
// reports whether the serving pipeline may run.
//
// A false return is not an error: the platform simply is not Ready yet, and the
// caller must not apply a Knative Service (builds keep running). The one
// returned error is miura's own failure to write the namespace or the CR, which
// is a real reconcile error.
func (r *FunctionReconciler) reconcilePlatform(ctx context.Context, fn *miurav1alpha1.Function) (bool, error) {
	cr, err := r.ensureKnativeServing(ctx)
	if err != nil {
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionPlatformReady,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformReconcileFailed,
			Message:            fmt.Sprintf("miura could not reconcile the Knative platform: %v", err),
			ObservedGeneration: fn.Generation,
		})
		return false, err
	}

	platformReady := operatorInstallCondition(cr, miurav1alpha1.ConditionPlatformReady, fn.Generation)
	meta.SetStatusCondition(&fn.Status.Conditions, platformReady)

	if triggersNeedEventing(fn) {
		r.reconcileEventing(ctx, fn)
	} else {
		// Eventing is only installed on demand, so it is only *reported* on
		// demand too: a Function that stopped asking for events must not keep
		// a stale EventingReady in its Ready AND.
		meta.RemoveStatusCondition(&fn.Status.Conditions, miurav1alpha1.ConditionEventingReady)
	}

	return platformReady.Status == metav1.ConditionTrue, nil
}

// ensureKnativeServing creates the KnativeServing instance's namespace if it is
// missing and then creates or updates the CR, returning the live object (whose
// status the caller reads). A steady-state reconcile is one GET per object.
func (r *FunctionReconciler) ensureKnativeServing(ctx context.Context) (*unstructured.Unstructured, error) {
	cfg := r.Config
	desired, err := desiredKnativeServing(cfg)
	if err != nil {
		return nil, err
	}
	if err := r.ensureNamespace(ctx, cfg.KnativeServingNamespace); err != nil {
		return nil, err
	}

	cr := &unstructured.Unstructured{}
	cr.SetGroupVersionKind(knativeServingGVK)
	cr.SetName(cfg.KnativeServingName)
	cr.SetNamespace(cfg.KnativeServingNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, cr, func() error {
		return applyKnativeServing(cr, desired)
	})
	if err != nil {
		return nil, fmt.Errorf("reconcile knativeserving %s/%s: %w", cfg.KnativeServingNamespace, cfg.KnativeServingName, err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled knative serving",
			"knativeserving", cr.GetName(), "namespace", cr.GetNamespace(), "operation", op)
	}
	return cr, nil
}

// applyKnativeServing writes miura's half of the KnativeServing CR. On create
// there is nothing to preserve, so the whole spec is written. On every later
// reconcile only the fields miura owns are re-asserted — spec.version and
// spec.config — so anything a human or another tool added elsewhere in the CR
// (resources, pod templates, extra spec keys) survives. That is the single-writer
// rule: miura owns the configuration it derives from its own flags, not the CR.
func applyKnativeServing(cr, desired *unstructured.Unstructured) error {
	if cr.GetResourceVersion() == "" {
		spec, found, err := unstructured.NestedMap(desired.Object, "spec")
		if err != nil {
			return err
		}
		if !found {
			return fmt.Errorf("desired knativeserving has no spec")
		}
		return unstructured.SetNestedMap(cr.Object, spec, "spec")
	}

	version, _, err := unstructured.NestedString(desired.Object, "spec", "version")
	if err != nil {
		return err
	}
	if err := unstructured.SetNestedField(cr.Object, version, "spec", "version"); err != nil {
		return err
	}
	specConfig, found, err := unstructured.NestedMap(desired.Object, "spec", "config")
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("desired knativeserving has no spec.config")
	}
	return unstructured.SetNestedMap(cr.Object, specConfig, "spec", "config")
}

// ensureKnativeEventing creates the eventing namespace and CR if they are
// missing, and otherwise updates only the fields miura owns — the same
// single-writer rule as ensureKnativeServing.
func (r *FunctionReconciler) ensureKnativeEventing(ctx context.Context) (*unstructured.Unstructured, error) {
	desired := desiredKnativeEventing(r.Config)
	if err := r.ensureNamespace(ctx, knativeEventingNamespace); err != nil {
		return nil, err
	}

	cr := &unstructured.Unstructured{}
	cr.SetGroupVersionKind(knativeEventingGVK)
	cr.SetName(knativeEventingName)
	cr.SetNamespace(knativeEventingNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, cr, func() error {
		return applyKnativeEventing(cr, desired)
	})
	if err != nil {
		return nil, fmt.Errorf("reconcile knativeeventing %s/%s: %w", knativeEventingNamespace, knativeEventingName, err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled knative eventing",
			"knativeeventing", cr.GetName(), "namespace", cr.GetNamespace(), "operation", op)
	}
	return cr, nil
}

// applyKnativeEventing mirrors applyKnativeServing for the eventing CR.
func applyKnativeEventing(cr, desired *unstructured.Unstructured) error {
	version, _, err := unstructured.NestedString(desired.Object, "spec", "version")
	if err != nil {
		return err
	}
	return unstructured.SetNestedField(cr.Object, version, "spec", "version")
}

// reconcileEventing installs Knative Eventing because fn asks for it, and
// records the outcome on EventingReady. It deliberately returns no error and its
// caller ignores it: a Function whose events/schedules cannot be delivered yet
// has a condition saying so, but its build and its HTTP serving must keep
// working — an eventing install failure (knative 1.21.1's missing manifests, for
// one) is not a reason to fail every Function reconcile.
func (r *FunctionReconciler) reconcileEventing(ctx context.Context, fn *miurav1alpha1.Function) {
	logger := log.FromContext(ctx)

	cr, err := r.ensureKnativeEventing(ctx)
	if err != nil {
		logger.Error(err, "knative eventing install failed",
			"function", fn.Namespace+"/"+fn.Name)
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionEventingReady,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformReconcileFailed,
			Message:            fmt.Sprintf("miura could not reconcile the Knative platform: %v; events are not delivered until it is fixed", err),
			ObservedGeneration: fn.Generation,
		})
		return
	}

	cond := operatorInstallCondition(cr, miurav1alpha1.ConditionEventingReady, fn.Generation)
	meta.SetStatusCondition(&fn.Status.Conditions, cond)
	if cond.Status != metav1.ConditionTrue {
		logger.Info("knative eventing is not ready; events are not delivered yet",
			"function", fn.Namespace+"/"+fn.Name, "reason", cond.Reason, "message", cond.Message)
	}
}

// ensureNamespace creates one of miura's own control-plane namespaces if it does
// not exist. An existing namespace is left exactly as it is (no label or
// annotation reconciliation): it may predate miura, and rewriting its metadata
// could strip something its owner put there.
func (r *FunctionReconciler) ensureNamespace(ctx context.Context, name string) error {
	if name == "" {
		return fmt.Errorf("no namespace configured for the knative platform")
	}
	ns := &corev1.Namespace{}
	if err := r.Get(ctx, client.ObjectKey{Name: name}, ns); err != nil {
		if !apierrors.IsNotFound(err) {
			return fmt.Errorf("get namespace %s: %w", name, err)
		}
		ns = &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{
			Name: name,
			Annotations: map[string]string{
				// See istioInjectionAnnotation: a Knative control plane's
				// webhooks break behind a sidecar.
				istioInjectionAnnotation: istioInjectionDisabledValue,
			},
		}}
		if err := r.Create(ctx, ns); err != nil {
			return fmt.Errorf("create namespace %s: %w", name, err)
		}
		log.FromContext(ctx).Info("created knative platform namespace", "namespace", name)
	}
	return nil
}

// triggersNeedEventing reports whether fn asks for anything that only Knative
// Eventing can deliver. It is the gate for the lazy eventing install and for
// EventingReady's presence.
func triggersNeedEventing(fn *miurav1alpha1.Function) bool {
	return len(fn.Spec.Triggers.Events) > 0 || len(fn.Spec.Triggers.Schedules) > 0
}

// operatorInstallCondition derives the Function condition of type condType from
// a Knative operator CR's status. The operator reports Ready plus
// InstallSucceeded and DependenciesInstalled, and which of those is False is what
// tells an operator apart from a stuck one:
//
//   - Ready true -> Ready
//   - InstallSucceeded false -> InstallFailed (the operator's own message)
//   - DependenciesInstalled false -> DependenciesNotInstalled
//   - anything else (including no status at all, just after the CR was created)
//     -> Installing, carrying the operator's Ready message when it has one.
func operatorInstallCondition(cr *unstructured.Unstructured, condType string, generation int64) metav1.Condition {
	subject := fmt.Sprintf("%s %s/%s", cr.GetKind(), cr.GetNamespace(), cr.GetName())

	if ready, found := statusCondition(cr, "Ready"); found && ready.Status == metav1.ConditionTrue {
		return metav1.Condition{
			Type:               condType,
			Status:             metav1.ConditionTrue,
			Reason:             miurav1alpha1.ReasonPlatformReady,
			Message:            subject + " is ready",
			ObservedGeneration: generation,
		}
	}
	if installed, found := statusCondition(cr, "InstallSucceeded"); found && installed.Status == metav1.ConditionFalse {
		return metav1.Condition{
			Type:               condType,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformInstallFailed,
			Message:            conditionDetail(subject+" install failed", installed),
			ObservedGeneration: generation,
		}
	}
	if deps, found := statusCondition(cr, "DependenciesInstalled"); found && deps.Status == metav1.ConditionFalse {
		return metav1.Condition{
			Type:               condType,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformDependenciesNotInstalled,
			Message:            conditionDetail(subject+" dependencies are not installed", deps),
			ObservedGeneration: generation,
		}
	}

	message := subject + " is installing"
	if ready, found := statusCondition(cr, "Ready"); found {
		message = conditionDetail(subject+" is not ready yet", ready)
	}
	return metav1.Condition{
		Type:               condType,
		Status:             metav1.ConditionFalse,
		Reason:             miurav1alpha1.ReasonPlatformInstalling,
		Message:            message,
		ObservedGeneration: generation,
	}
}

// conditionDetail renders a status condition as "<fallback>: <reason>: <message>",
// dropping the parts the operator left empty, so an install failure reads as the
// operator described it rather than as a bare boolean.
func conditionDetail(fallback string, cond metav1.Condition) string {
	detail := fallback
	if cond.Reason != "" {
		detail += ": " + cond.Reason
	}
	if cond.Message != "" {
		detail += ": " + cond.Message
	}
	return detail
}

// --- end Platform -------------------------------------------------------------
