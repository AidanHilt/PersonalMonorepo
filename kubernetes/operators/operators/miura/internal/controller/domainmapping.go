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
