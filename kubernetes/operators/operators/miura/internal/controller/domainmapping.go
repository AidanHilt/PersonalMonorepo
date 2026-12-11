package controller

import (
	"context"
	"fmt"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	miurav1alpha1 "miura/api/v1alpha1"
)

// The operator routes the one host net-istio derives from the Knative Service
// (name dot --default-domain) for free: net-istio generates that external
// route from the instance's own configuration, and miura authors no route of
// its own (the VirtualService was retired 2026-12-12, see IMPLEMENTERS.md).
// A Function whose spec.triggers.http.hostname names a different host was
// "admitted but unrouted" before this file existed: the edge ALLOW policy let
// the host through and nothing sent it anywhere — the funcrepo-derived
// hostnames made that load-bearing, observed live as the hola Function's 404.
//
// The fix is serving.knative.dev's own custom-host-to-Service binding, a
// DomainMapping: net-istio generates the mapping's ingress from the same
// gateways it routes the Service's host through, so routing ownership stays
// net-istio and miura still authors no VirtualService. Miura reconciles one
// per Function whose effective hostname differs from the derived route host,
// names it the hostname itself (a DomainMapping's name must BE the fqdn it
// serves), and sweeps the mappings its hostname no longer matches. TLS stays
// out of this on purpose: the Function API has no certificate field.
//
// This is serving-plane state in the Function's own namespace,
// owner-referenced like the Knative Service — deliberately NOT gated on
// --ensure-function-gateway, which owns only the gateway-namespace edge
// objects (docs/function.md, "Routing ownership"). Unstructured, like every
// knative object here, per the style guide's no-knative-client rule.
var knativeDomainMappingGVK = schema.GroupVersionKind{
	Group:   "serving.knative.dev",
	Version: "v1beta1",
	Kind:    "DomainMapping",
}

// A DomainMapping cannot be claimed before the domain it
// wants is claimed cluster-wide: net-istio refuses every mapping until a
// cluster-scoped ClusterDomainClaim (networking.internal.knative.dev/v1alpha1)
// named the mapping's fqdn exists. Normal installs get those for free from
// the net-istio webhook, which ships AUTOCREATE_CLUSTER_DOMAIN_CLAIMS=true —
// but this cluster's webhook does not carry it (live diagnosis
// 2026-12-13: hola.api.api.staging-cluster-lb.lan stuck
// DomainClaimed=False/DomainAlreadyClaimed, the controller logging "no
// ClusterDomainClaim found for domain", `kubectl get clusterdomainclaims`
// empty, and the webhook Deployment's env carrying no
// AUTOCREATE_CLUSTER_DOMAIN_CLAIMS at all). Like config-br-defaults, the
// knative-operator applies its static manifests verbatim, so hand-patching
// the Deployment is not durable — the durable fix is to reconcile the claim
// here, before the mapping it gates.
var clusterDomainClaimGVK = schema.GroupVersionKind{
	Group:   "networking.internal.knative.dev",
	Version: "v1alpha1",
	Kind:    "ClusterDomainClaim",
}

// reconcileDomainMappings ensures the DomainMapping fn's effective hostname
// needs — and deletes fn's managed mappings once it stops needing one — then
// folds the mapping's own state into the routing picture applyServingStatus
// wrote (see applyDomainMappingStatus in status.go).
//
// It is called from reconcileServing, not doReconcile, for the gate that
// matters: the mapping's ref points at the Knative Service serving.go writes,
// so a Function that has not built yet (the Status.Image early return above)
// never writes a mapping that points at a Service that does not exist.
func (r *FunctionReconciler) reconcileDomainMappings(ctx context.Context, fn *miurav1alpha1.Function) error {
	host, needed := r.domainMappingHost(fn)

	// The claim gate is reconciled before the mapping it gates: a mapping
	// written for a claimed-less host stays DomainClaimed=False until the next
	// reconcile, which the ensure-then-sweep order below avoids (a claim
	// created this pass is in place by the time the mapping is written).
	if err := r.reconcileClusterDomainClaims(ctx, fn, host, needed); err != nil {
		return err
	}

	if needed {
		dm := &unstructured.Unstructured{}
		dm.SetGroupVersionKind(knativeDomainMappingGVK)
		dm.SetName(host)
		dm.SetNamespace(fn.Namespace)

		op, err := controllerutil.CreateOrUpdate(ctx, r.Client, dm, func() error {
			return applyDomainMapping(dm, fn, host, r.Scheme)
		})
		if err != nil {
			return fmt.Errorf("reconcile domainmapping %s/%s: %w", dm.GetNamespace(), dm.GetName(), err)
		}
		if op != controllerutil.OperationResultNone {
			log.FromContext(ctx).Info("reconciled function domainmapping",
				"domainmapping", dm.GetName(), "namespace", dm.GetNamespace(),
				"function", fn.Namespace+"/"+fn.Name, "operation", op)
		}

		// dm is the live object after CreateOrUpdate (its status included),
		// the same property applyServingStatus relies on for the Service.
		applyDomainMappingStatus(fn, dm)
	}

	return r.sweepDomainMappings(ctx, fn, host)
}

// domainMappingHost returns the hostname that needs a DomainMapping and
// whether one is needed at all.
//
// The derived route host is <name>.<--default-domain>, exactly what net-istio
// serves from the config-domain/domainTemplate pair platform.go writes (the
// same derivation httpHost uses for the allow rule; the derivation here is
// spelled separately because its job is the inverse — naming the host that
// still needs a mapping, not the host miura admits). With --default-domain
// empty the platform configures no domain at all and leaves every ingress
// cluster-local (platform.go), so there is no derived external host and ANY
// spec.triggers.http.hostname needs a mapping.
//
// A Function with no HTTP trigger has no hostname, and a hostname equal to
// the derived host is already routed by net-istio for free; both get no
// mapping. Their leftovers are swept by the same call.
func (r *FunctionReconciler) domainMappingHost(fn *miurav1alpha1.Function) (host string, needed bool) {
	http := fn.Spec.Triggers.HTTP
	if http == nil || http.Hostname == "" {
		return "", false
	}
	derived := ""
	if r.Config.DefaultDomain != "" {
		derived = fmt.Sprintf("%s.%s", fn.Name, r.Config.DefaultDomain)
	}
	if derived != "" && http.Hostname == derived {
		return "", false
	}
	return http.Hostname, true
}

// applyDomainMapping writes one desired DomainMapping onto the live object:
// the owner reference (the mapping lives in fn's namespace, so — like the
// Knative Service, unlike the edge objects — a deleted Function takes it with
// it), the labels the sweep selects on, and the whole spec.
//
// The spec is replaced wholesale, like every other miura child: these objects
// are entirely miura's, no human is expected to hand-edit one, and status
// (the half net-istio/Knative's controllers write) is never touched here.
func applyDomainMapping(live *unstructured.Unstructured, fn *miurav1alpha1.Function, host string, scheme *runtime.Scheme) error {
	if err := controllerutil.SetControllerReference(fn, live, scheme); err != nil {
		return err
	}
	// The sweep label scheme is the eventing children's (function +
	// function-namespace), by the same reasoning: an owner reference cannot
	// back a List selector, and the sweep is a List.
	setManagedLabels(live, eventingChildLabels(fn))
	return populateDomainMapping(live, fn, host)
}

// populateDomainMapping writes dm's whole spec: the hostname it serves (its
// own metadata name again — a DomainMapping's name is required to be the
// fqdn) and the Function Knative Service it lands on, by reference only, so
// the mapping cannot hold a stale address.
func populateDomainMapping(dm *unstructured.Unstructured, fn *miurav1alpha1.Function, host string) error {
	return unstructured.SetNestedMap(dm.Object, map[string]interface{}{
		"hostname": host,
		"ref":      knativeServiceSinkRef(fn),
	}, "spec")
}

// sweepDomainMappings deletes fn's managed DomainMappings in fn's namespace
// whose name is no longer the effective hostname — the mapping of a hostname
// the spec renamed, of an override equal to the derived host again, or of a
// triggers.http that is gone (desiredHost is then empty, so all of fn's
// labelled mappings go).
//
// The names here (unlike the eventing children's) are derivable, which makes
// the sweep belt-and-braces rather than the only delete mechanism: the
// Function's normal requeues would re-derive today's name either way. It
// exists because a hostname rename must not leave the OLD host mapped and
// routed — the derived host's route only exists when the spec does not
// override it, so the stale mapping is the only thing still serving it.
//
// The list is label-scoped to this Function in its namespace, the same
// selector the eventing sweep uses, which keeps other Functions' mappings out
// of this delete path.
func (r *FunctionReconciler) sweepDomainMappings(ctx context.Context, fn *miurav1alpha1.Function, desiredHost string) error {
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(knativeDomainMappingGVK.GroupVersion().WithKind("DomainMappingList"))
	if err := r.List(ctx, list,
		client.InNamespace(fn.Namespace),
		client.MatchingLabels{
			labelManaged:           labelManagedValue,
			labelFunction:          fn.Name,
			labelFunctionNamespace: fn.Namespace,
		},
	); err != nil {
		return fmt.Errorf("list managed domainmappings in %s: %w", fn.Namespace, err)
	}

	logger := log.FromContext(ctx)
	for i := range list.Items {
		dm := &list.Items[i]
		if dm.GetName() == desiredHost {
			continue
		}
		if err := r.Delete(ctx, dm); err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete stale domainmapping %s: %w", dm.GetName(), err)
		}
		logger.Info("deleted stale managed domainmapping",
			"domainmapping", dm.GetName(), "namespace", fn.Namespace,
			"function", fn.Namespace+"/"+fn.Name)
	}
	return nil
}

// reconcileClusterDomainClaims keeps the claim gate of fn's DomainMapping in
// step with the mapping itself: the claim for the CURRENT effective host is
// ensured first, and claims the hostname no longer needs are swept second.
// The order matters — ensure-before-sweep — because a hostname change must
// reap the old claim and free the new one with the new claim already in
// place by the time the mapping for the new host is written, and because a
// failed ensure short-circuits the sweep: a pass that could not get its
// create through leaves the labels it already swept alone. The order is
// written as ensureThenSweep so it is testable without a fake client (which
// this repo has none of).
func (r *FunctionReconciler) reconcileClusterDomainClaims(ctx context.Context, fn *miurav1alpha1.Function, host string, needed bool) error {
	return ensureThenSweep(
		func() error {
			if !needed {
				// No effective host, so no mapping and nothing to claim; the
				// sweep below reaps whatever leftover claims this Function has.
				return nil
			}
			return r.ensureClusterDomainClaim(ctx, fn, host)
		},
		func() error { return r.sweepClusterDomainClaims(ctx, fn, host) },
	)
}

// ensureThenSweep runs the claim reconcile's two steps in the only supported
// order: the create for today's host first, the sweep of stale ones second,
// with a failed ensure short-circuiting the sweep. It is a two-argument
// function rather than inline code in reconcileClusterDomainClaims only
// because the order is the behavioral contract here and the tests pin it
// with recording stubs — this repo has no fake client, and pure functions
// are what its test style tests.
func ensureThenSweep(ensure func() error, sweep func() error) error {
	if err := ensure(); err != nil {
		return err
	}
	return sweep()
}

// ensureClusterDomainClaim creates the ClusterDomainClaim that gates fn's
// DomainMapping for host.
//
// The create is deliberately the ONLY mutation ever attempted: a claim for
// this fqdn that already exists — managed by another Function, or written by
// a webhook or a hand — is left exactly as it is. Adopting or overwriting a
// claim would assert miura's entitlement to a domain it might not own, so
// instead the DomainMapping's own reconcile surfaces the conflict
// (DomainClaimed=False/DomainAlreadyClaimed) as it does today. The create
// is naturally idempotent: an AlreadyExists is a tolerated outcome, not an
// error.
func (r *FunctionReconciler) ensureClusterDomainClaim(ctx context.Context, fn *miurav1alpha1.Function, host string) error {
	claim := &unstructured.Unstructured{}
	claim.SetGroupVersionKind(clusterDomainClaimGVK)
	// The claim's name IS the fqdn, like the DomainMapping's: a claim names
	// the exact domain it admits mappings for.
	claim.SetName(host)
	applyClusterDomainClaim(claim, fn)

	logger := log.FromContext(ctx)
	err := r.Create(ctx, claim)
	toleratedErr := tolerateClusterDomainClaimExists(err, host)
	if toleratedErr != nil {
		return toleratedErr
	}
	if err != nil {
		// AlreadyExists: a claim for this fqdn exists and stays untouched.
		logger.Info("clusterdomainclaim already exists, left untouched",
			"clusterdomainclaim", host,
			"function", fn.Namespace+"/"+fn.Name)
		return nil
	}
	logger.Info("created clusterdomainclaim",
		"clusterdomainclaim", host,
		"function", fn.Namespace+"/"+fn.Name)
	return nil
}

// applyClusterDomainClaim writes the desired claim's shape: the managed
// labels the sweep selects on and the spec naming the Function the claim
// serves (mirroring what the DomainMapping is about to point at).
//
// The labels are the eventing children's scheme, not the edge objects':
// like a Trigger there is nothing host-scoped about the claim beyond the
// name that is one. No owner reference: the claim is cluster-scoped and the
// Function namespaced, so nothing can reference its owner.
func applyClusterDomainClaim(claim *unstructured.Unstructured, fn *miurav1alpha1.Function) {
	setManagedLabels(claim, eventingChildLabels(fn))
	claim.Object["spec"] = map[string]interface{}{
		"namespace": fn.Namespace,
		"name":      fn.Name,
	}
}

// tolerateClusterDomainClaimExists is the create's only accepted failure:
// an existing claim is a tolerated outcome (whoever already holds it keeps
// it; the DomainMapping's DomainAlreadyClaimed is the surface for the
// conflict), every other failure is wrapped and reported.
func tolerateClusterDomainClaimExists(err error, host string) error {
	if err == nil || apierrors.IsAlreadyExists(err) {
		return nil
	}
	return fmt.Errorf("create clusterdomainclaim %s: %w", host, err)
}

// sweepClusterDomainClaims deletes fn's managed ClusterDomainClaims whose
// name is no longer the effective hostname — the claim of a hostname the
// spec renamed, of an override equal to the derived host again, or of a
// triggers.http that is gone (desiredHost is then empty, so all of fn's
// labelled claims go). Freeing a stale claim is the second half of a
// hostname change: the claim is cluster-wide, so a fqdn this Function no
// longer claims is domain space it must hand back.
//
// The list is label-scoped to this Function, the same selector the other
// sweeps use — which keeps other Functions' claims (whose fqdn might well be
// one this Function was refused to claim) out of this delete path. Like the
// DomainMapping sweep, it runs every reconcile with no finalizer; a claim
// whose Function was deleted while the operator was down survives until the
// next reconcile of any Function under the same no-finalizer caveat.
func (r *FunctionReconciler) sweepClusterDomainClaims(ctx context.Context, fn *miurav1alpha1.Function, desiredHost string) error {
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(clusterDomainClaimGVK.GroupVersion().WithKind("ClusterDomainClaimList"))
	if err := r.List(ctx, list,
		client.MatchingLabels{
			labelManaged:           labelManagedValue,
			labelFunction:          fn.Name,
			labelFunctionNamespace: fn.Namespace,
		},
	); err != nil {
		return fmt.Errorf("list managed clusterdomainclaims: %w", err)
	}

	names := make([]string, 0, len(list.Items))
	for i := range list.Items {
		names = append(names, list.Items[i].GetName())
	}
	logger := log.FromContext(ctx)
	for _, name := range staleClusterDomainClaims(names, desiredHost) {
		claim := &unstructured.Unstructured{}
		claim.SetGroupVersionKind(clusterDomainClaimGVK)
		claim.SetName(name)
		if err := r.Delete(ctx, claim); err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete stale clusterdomainclaim %s: %w", name, err)
		}
		logger.Info("deleted stale managed clusterdomainclaim",
			"clusterdomainclaim", name,
			"function", fn.Namespace+"/"+fn.Name)
	}
	return nil
}

// staleClusterDomainClaims is the sweep's decision: given the names of fn's
// managed claims and the effective host this reconcile computed ("" when no
// mapping is needed), which of them no longer belong. It is pure so the
// membership contract — kept when unchanged, reaped on a hostname change,
// every claim gone when the host is gone — is testable without a client.
func staleClusterDomainClaims(names []string, desiredHost string) []string {
	stale := []string{}
	for _, name := range names {
		if name != desiredHost {
			stale = append(stale, name)
		}
	}
	return stale
}
