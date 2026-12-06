package controller

import (
	"context"
	"fmt"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// The operator owns the external serving network layer for its Functions:
// one Istio Gateway object (created once, in the gateway namespace) and one
// ALLOW AuthorizationPolicy per HTTP Function. It deliberately does NOT own
// the gateway *workload* — the Deployment/Service that actually terminates
// connections. Those already exist in a real environment (the upstream
// istio `gateway` chart, selected by the `app: istio-gateway` label the repo's
// istio-ingress-config chart also uses), and reusing them is what lets
// miura's routes coexist with everything else already served there. See
// IMPLEMENTERS.md "External serving network" for the full rationale, and
// docs/function.md for the user-facing description.
var (
	// istioGatewayGVK and istioAuthorizationPolicyGVK are managed as
	// unstructured.Unstructured for the same reason the VirtualService is
	// (see IMPLEMENTERS.md's style guide): no istio.io client dependency.
	// Both are the operator's own object version — the istio-ingress-config
	// chart elsewhere in this repo still emits v1alpha3/v1beta1, which the
	// same CRDs serve.
	istioGatewayGVK = schema.GroupVersionKind{
		Group:   "networking.istio.io",
		Version: "v1",
		Kind:    "Gateway",
	}
	istioAuthorizationPolicyGVK = schema.GroupVersionKind{
		Group:   "security.istio.io",
		Version: "v1",
		Kind:    "AuthorizationPolicy",
	}
)

const (
	// Labels carried by every object miura creates outside a Function's own
	// namespace. They are the whole garbage-collection mechanism for those
	// objects: an owner reference is impossible for the AuthorizationPolicy
	// (it lives in the gateway namespace, the Function in its own) and
	// undesirable for the shared Gateway (nothing in particular created it
	// from Kubernetes' point of view, and one Function must not be able to
	// delete it for everyone). sweepFunctionIngressPolicies reads them back.
	labelManaged           = "miura.io/managed"
	labelManagedValue      = "true"
	labelFunction          = "miura.io/function"
	labelFunctionNamespace = "miura.io/function-namespace"
	labelFunctionHost      = "miura.io/host"

	// gatewayHTTPPort is the port the managed Gateway listens on. There is
	// no TLS/certificate field anywhere in the Function API (docs/function.md
	// reports status.url as plain http:// for the same reason), so the
	// Gateway exposes HTTP only; an HTTPS listener added by hand to the same
	// workload is untouched.
	gatewayHTTPPort = 80
)

// reconcileExternalAccess reconciles the operator's external serving
// network objects for fn: the shared Gateway, fn's ALLOW AuthorizationPolicy
// (including deleting it when triggers.http is gone), and the sweep of
// orphaned policies left by Functions that no longer exist.
//
// Everything here is gated on --ensure-function-gateway: with the flag off
// the operator performs no read or write in the gateway namespace at all, so
// the behavior of a deployment that supplies its own Gateway and edge
// policies is exactly what it was before this feature existed.
func (r *FunctionReconciler) reconcileExternalAccess(ctx context.Context, fn *miurav1alpha1.Function) error {
	if !r.Config.EnsureFunctionGateway {
		return nil
	}
	selector, err := r.Config.GatewaySelectorLabels()
	if err != nil {
		return err
	}
	if err := r.ensureFunctionGateway(ctx, selector); err != nil {
		return err
	}

	host, hasHTTP := r.httpHost(fn)
	if !hasHTTP || !r.usesManagedGateway(fn) {
		// miura only manages external access for Functions routed through
		// the one Gateway it is configured for; a Function pointing at some
		// other Gateway (possibly one miura cannot see the workloads of) is
		// left entirely to whoever owns that Gateway.
		if err := r.deleteIngressPolicy(ctx, fn); err != nil {
			return err
		}
		return r.sweepFunctionIngressPolicies(ctx, fn)
	}
	if err := r.ensureFunctionIngressPolicy(ctx, fn, host, selector); err != nil {
		return err
	}
	return r.sweepFunctionIngressPolicies(ctx, fn)
}

// usesManagedGateway reports whether fn's HTTP trigger routes through the
// Gateway the operator reconciles, i.e. whether miura is responsible for
// that Function's edge allow rule.
func (r *FunctionReconciler) usesManagedGateway(fn *miurav1alpha1.Function) bool {
	namespace, name := r.gatewayRef(fn)
	return namespace == r.Config.DefaultGatewayNamespace && name == r.Config.DefaultGatewayName
}

// ensureFunctionGateway creates or updates the single Gateway object the
// operator manages, named and placed by
// --default-gateway-name/--default-gateway-namespace.
//
// CreateOrUpdate only issues a write when the object is missing or its
// spec/labels drifted, so a steady-state reconcile is a single GET. With
// neither a gateway name nor namespace configured there is nothing to
// manage (and routing.go is already rendering an empty gateway reference
// from the same values), so this is a no-op rather than an error.
func (r *FunctionReconciler) ensureFunctionGateway(ctx context.Context, selector map[string]string) error {
	cfg := r.Config
	if cfg.DefaultGatewayName == "" || cfg.DefaultGatewayNamespace == "" {
		return nil
	}

	gw := &unstructured.Unstructured{}
	gw.SetGroupVersionKind(istioGatewayGVK)
	gw.SetName(cfg.DefaultGatewayName)
	gw.SetNamespace(cfg.DefaultGatewayNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, gw, func() error {
		// Deliberately no SetControllerReference: the Gateway is shared by
		// every Function (in every namespace), so no single Function may own
		// it. The miura.io/managed label is its ownership marker.
		return populateGateway(gw, cfg, selector)
	})
	if err != nil {
		return fmt.Errorf("reconcile gateway %s/%s: %w", cfg.DefaultGatewayNamespace, cfg.DefaultGatewayName, err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled managed gateway",
			"gateway", gw.GetName(), "namespace", gw.GetNamespace(), "operation", op)
	}
	return nil
}

// populateGateway fills gw's labels and spec. The hosts list is a wildcard
// over --default-domain rather than a Function's exact hostname, so adding a
// Function needs no Gateway edit and Functions in any namespace share the
// one object; the per-Function AuthorizationPolicies, not the Gateway's host
// list, are what limits who may reach which host.
func populateGateway(gw *unstructured.Unstructured, cfg *config.Config, selector map[string]string) error {
	setManagedLabels(gw, nil)
	if err := unstructured.SetNestedStringMap(gw.Object, selector, "spec", "selector"); err != nil {
		return err
	}
	return unstructured.SetNestedSlice(gw.Object, []interface{}{
		map[string]interface{}{
			"port": map[string]interface{}{
				"number":   int64(gatewayHTTPPort),
				"name":     "http",
				"protocol": "HTTP",
			},
			"hosts": gatewayHosts(cfg.DefaultDomain),
		},
	}, "spec", "servers")
}

// gatewayHosts is the Gateway's host list for the operator's default domain.
// Istio Gateway hosts support a single-label wildcard prefix, and a Function
// host is always "<name>.<domain>", so "*.example.com" covers every Function
// without an explicit triggers.http.hostname. With no default domain
// configured there is no suffix to wildcard ("*.", or "*." with an empty
// domain, is not a valid Istio host), so the Gateway matches any host and the
// AuthorizationPolicies remain the only access boundary.
func gatewayHosts(domain string) []interface{} {
	if domain == "" {
		return []interface{}{"*"}
	}
	return []interface{}{"*." + domain}
}

// ingressPolicyName is the deterministic name of fn's ALLOW
// AuthorizationPolicy. Function names are capped at 40 characters and
// namespaces at 63, so this can never exceed the 253-character limit on an
// object name (13 + 40 + 1 + 63).
func ingressPolicyName(fn *miurav1alpha1.Function) string {
	return fmt.Sprintf("miura-allow-%s-%s", fn.Name, fn.Namespace)
}

// ensureFunctionIngressPolicy creates or updates the per-Function ALLOW
// policy in the gateway workloads' namespace. An AuthorizationPolicy only
// attaches to workloads in its own namespace, which is why this lives here
// (with the Gateway) rather than alongside the Function, and why the
// per-Function metadata has to be in labels rather than an owner reference.
func (r *FunctionReconciler) ensureFunctionIngressPolicy(ctx context.Context, fn *miurav1alpha1.Function, host string, selector map[string]string) error {
	ap := &unstructured.Unstructured{}
	ap.SetGroupVersionKind(istioAuthorizationPolicyGVK)
	ap.SetName(ingressPolicyName(fn))
	ap.SetNamespace(r.Config.DefaultGatewayNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, ap, func() error {
		return populateAuthorizationPolicy(ap, fn, host, selector)
	})
	if err != nil {
		return fmt.Errorf("reconcile authorization policy %s/%s: %w", ap.GetNamespace(), ap.GetName(), err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled function ingress policy",
			"authorizationpolicy", ap.GetName(), "namespace", ap.GetNamespace(),
			"function", fn.Namespace+"/"+fn.Name, "host", host, "operation", op)
	}
	return nil
}

// populateAuthorizationPolicy fills ap with an action: ALLOW policy that
// admits requests for exactly one Function's hosts on the selected gateway
// workloads, with no source restriction (anyone the edge lets through). This is
// additive to whatever else is attached to the same workloads: an Istio
// deny-by-default edge (an empty-spec AuthorizationPolicy plus a per-service
// ALLOW, the idiom the repo's istio-ingress-config chart uses) keeps denying
// everything else, and this policy just adds one more allowed host — see
// docs/function.md's "External serving network" section.
//
// Two hosts are allowed, both for the same Function and both derived from the
// helpers routing.go routes with: host (the external hostname the generated
// VirtualService matches) and functionServiceHost(fn) (the
// <name>.<namespace>.svc.cluster.local host that same VirtualService rewrites
// Host to before forwarding). The second is not decoration. Routing after the
// gateway is Host-header based, and a Function's cluster-local Service is an
// ExternalName to knative-local-gateway, which selects istio=ingressgateway —
// so the rewritten request loops back into these same gateway pods (see the
// master-stack istio-gateway entry: the workload's pod template carries that
// label, along with the app: istio-gateway label this operator selects by) and
// is evaluated against this policy a second time. A policy admitting only the
// external host would deny that loopback with 403.
func populateAuthorizationPolicy(ap *unstructured.Unstructured, fn *miurav1alpha1.Function, host string, selector map[string]string) error {
	setManagedLabels(ap, map[string]string{
		labelFunction:          fn.Name,
		labelFunctionNamespace: fn.Namespace,
		labelFunctionHost:      host,
	})
	matchLabels := map[string]interface{}{}
	for key, value := range selector {
		matchLabels[key] = value
	}
	return unstructured.SetNestedMap(ap.Object, map[string]interface{}{
		"action": "ALLOW",
		"selector": map[string]interface{}{
			"matchLabels": matchLabels,
		},
		"rules": []interface{}{
			map[string]interface{}{
				"to": []interface{}{
					map[string]interface{}{
						"operation": map[string]interface{}{
							"hosts": []interface{}{host, functionServiceHost(fn)},
						},
					},
				},
			},
		},
	}, "spec")
}

// deleteIngressPolicy removes fn's ALLOW policy, if any. No owner reference
// means Kubernetes will not do it for us when triggers.http is removed, so
// the reconcile that notices the removal does.
func (r *FunctionReconciler) deleteIngressPolicy(ctx context.Context, fn *miurav1alpha1.Function) error {
	ap := &unstructured.Unstructured{}
	ap.SetGroupVersionKind(istioAuthorizationPolicyGVK)
	ap.SetName(ingressPolicyName(fn))
	ap.SetNamespace(r.Config.DefaultGatewayNamespace)
	if err := r.Get(ctx, client.ObjectKeyFromObject(ap), ap); err != nil {
		if apierrors.IsNotFound(err) {
			return nil
		}
		return fmt.Errorf("get authorization policy for deletion: %w", err)
	}
	if err := r.Delete(ctx, ap); err != nil && !apierrors.IsNotFound(err) {
		return fmt.Errorf("delete authorization policy: %w", err)
	}
	return nil
}

// sweepFunctionIngressPolicies deletes managed ALLOW policies that no longer
// describe a live Function's edge access. It runs on every Function
// reconcile (including the ones that only pass through here after a build
// poll), which is what replaces a finalizer: the policy is not owned by the
// Function, so a Function delete enqueues nothing, but the next reconcile of
// any Function tidies up. A deployment with no Functions left at all can
// therefore retain stale policies until the next Function is created — the
// accepted cost of not using finalizers (see IMPLEMENTERS.md).
//
// The sweep is label-driven: it only looks at policies carrying
// miura.io/managed=true in the one namespace miura writes to, and a policy is
// removed when its Function is gone, has no HTTP trigger any more, routes
// through a different Gateway, or has a different effective host (the labels
// are then stale and ensureFunctionIngressPolicy did not produce this
// object). Policies without the function labels are left alone — they were
// not created by a version of miura that attributes them. current's own
// policy is skipped by name: it was just reconciled above, and the cache may
// not reflect that write yet.
func (r *FunctionReconciler) sweepFunctionIngressPolicies(ctx context.Context, current *miurav1alpha1.Function) error {
	namespace := r.Config.DefaultGatewayNamespace
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(istioAuthorizationPolicyGVK.GroupVersion().WithKind("AuthorizationPolicyList"))
	if err := r.List(ctx, list,
		client.InNamespace(namespace),
		client.MatchingLabels{labelManaged: labelManagedValue},
	); err != nil {
		return fmt.Errorf("list managed authorization policies in %s: %w", namespace, err)
	}

	logger := log.FromContext(ctx)
	for i := range list.Items {
		ap := &list.Items[i]
		if ap.GetName() == ingressPolicyName(current) {
			continue
		}
		labels := ap.GetLabels()
		functionName := labels[labelFunction]
		functionNamespace := labels[labelFunctionNamespace]
		if functionName == "" || functionNamespace == "" {
			continue
		}

		var target miurav1alpha1.Function
		err := r.Get(ctx, client.ObjectKey{Namespace: functionNamespace, Name: functionName}, &target)
		if err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("get function %s/%s while sweeping %s: %w", functionNamespace, functionName, ap.GetName(), err)
		}
		if err == nil {
			if host, ok := r.httpHost(&target); ok && r.usesManagedGateway(&target) && host == labels[labelFunctionHost] {
				continue
			}
		}

		if err := r.Delete(ctx, ap); err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete stale authorization policy %s: %w", ap.GetName(), err)
		}
		logger.Info("deleted stale managed authorization policy",
			"authorizationpolicy", ap.GetName(), "namespace", namespace,
			"function", functionNamespace+"/"+functionName)
	}
	return nil
}

// setManagedLabels marks obj as operator-managed and merges in extra labels,
// leaving any labels someone else put on the object intact.
func setManagedLabels(obj *unstructured.Unstructured, extra map[string]string) {
	labels := obj.GetLabels()
	if labels == nil {
		labels = map[string]string{}
	}
	labels[labelManaged] = labelManagedValue
	for key, value := range extra {
		labels[key] = value
	}
	obj.SetLabels(labels)
}
