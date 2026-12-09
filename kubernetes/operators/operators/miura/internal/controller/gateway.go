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
)

// The operator owns the edge *allow rule* for its Functions: one ALLOW
// AuthorizationPolicy per HTTP Function, in the dedicated function gateway's
// namespace (--default-gateway-namespace). It owns no Gateway object and no
// VirtualService (both retired
// 2026-12-12): the ingress route is net-istio's, generated from the
// KnativeServing instance miura configures in platform.go, and it is bound to
// the gateway the edge workload implements. Miura therefore only has to say
// "this host is allowed through the edge", never "route this host to that
// service".
//
// It also does not own the gateway *workload* — the Deployment/Service that
// terminates connections. A real environment already runs one: since 2026-12-07
// the stack installs the upstream istio `gateway` chart a second time as a
// dedicated `miura-gateway` workload (master-stack's `miura-gateway`
// dependentApp) next to the shared edge, and miura selects it, never deploys or
// configures it. That dedication is what lets miura's policies coexist with
// everything else on the shared edge instead of attaching to it. See
// IMPLEMENTERS.md "Dedicated function gateway" and "Edge allow policies" for
// the full rationale, and docs/function.md for the user-facing description.
var (
	// istioAuthorizationPolicyGVK is managed as unstructured.Unstructured for the
	// same reason the VirtualService used to be (see IMPLEMENTERS.md's style
	// guide): no istio.io client dependency.
	istioAuthorizationPolicyGVK = schema.GroupVersionKind{
		Group:   "security.istio.io",
		Version: "v1",
		Kind:    "AuthorizationPolicy",
	}
)

const (
	// Labels carried by every object miura creates outside a Function's own
	// namespace. They are the whole garbage-collection mechanism for those
	// objects: an owner reference is impossible for the AuthorizationPolicy (it
	// lives in the gateway namespace, the Function in its own).
	// sweepFunctionIngressPolicies reads them back.
	labelManaged           = "miura.io/managed"
	labelManagedValue      = "true"
	labelFunction          = "miura.io/function"
	labelFunctionNamespace = "miura.io/function-namespace"
	labelFunctionHost      = "miura.io/host"
)

// reconcileIngressPolicies reconciles the operator's edge allow rules for fn:
// fn's ALLOW AuthorizationPolicy (including deleting it when triggers.http is
// gone), and the sweep of orphaned policies left by Functions that no longer
// exist.
//
// Everything here is gated on --ensure-function-gateway: with the flag off the
// operator performs no read or write in the gateway namespace at all, so the
// behavior of a deployment that supplies its own edge policies is exactly what
// it was before this feature existed.
func (r *FunctionReconciler) reconcileIngressPolicies(ctx context.Context, fn *miurav1alpha1.Function) error {
	if !r.Config.EnsureFunctionGateway {
		return nil
	}
	selector, err := r.Config.GatewaySelectorLabels()
	if err != nil {
		return err
	}

	host, hasHTTP := r.httpHost(fn)
	if !hasHTTP || !r.usesManagedGateway(fn) {
		// miura only manages an edge allow rule for Functions that are served by
		// the gateway it is configured for; a Function pointing at some other
		// Gateway (possibly one miura cannot see the workloads of) is left
		// entirely to whoever owns that Gateway.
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

// usesManagedGateway reports whether fn is served by the gateway the operator
// writes edge allow rules for, i.e. whether miura is responsible for that
// Function's edge access.
func (r *FunctionReconciler) usesManagedGateway(fn *miurav1alpha1.Function) bool {
	namespace, name := r.gatewayRef(fn)
	return namespace == r.Config.DefaultGatewayNamespace && name == r.Config.DefaultGatewayName
}

// httpHost returns the external hostname fn's HTTP trigger is served at
// (spec.triggers.http.hostname when set, else "<name>.<--default-domain>") and
// whether triggers.http is set at all. It is the host the generated
// AuthorizationPolicy admits, and it is derived exactly the way net-istio
// derives a Function's public host from the KnativeServing config miura writes
// (config-domain plus the "<name>.<domain>" domainTemplate), so the allow rule
// and the route cannot disagree about the host.
func (r *FunctionReconciler) httpHost(fn *miurav1alpha1.Function) (string, bool) {
	http := fn.Spec.Triggers.HTTP
	if http == nil {
		return "", false
	}
	if http.Hostname != "" {
		return http.Hostname, true
	}
	return fmt.Sprintf("%s.%s", fn.Name, r.Config.DefaultDomain), true
}

// gatewayRef returns the namespace and name of the Istio Gateway fn is expected
// to be reached through: the per-Function spec.triggers.http.gateway override
// where set, else the operator-wide
// --default-gateway-name/--default-gateway-namespace. Since routing moved to
// net-istio this no longer feeds a VirtualService — it decides whether miura
// writes fn's edge allow rule (usesManagedGateway).
func (r *FunctionReconciler) gatewayRef(fn *miurav1alpha1.Function) (namespace, name string) {
	namespace = r.Config.DefaultGatewayNamespace
	name = r.Config.DefaultGatewayName
	if http := fn.Spec.Triggers.HTTP; http != nil && http.Gateway != nil {
		if http.Gateway.Name != "" {
			name = http.Gateway.Name
		}
		if http.Gateway.Namespace != "" {
			namespace = http.Gateway.Namespace
		}
	}
	return namespace, name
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
// (with the gateway workload) rather than alongside the Function, and why the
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
// admits requests for exactly one Function's host on the selected gateway
// workloads, with no source restriction (anyone the edge lets through). This is
// additive to whatever else is attached to the same workloads: an Istio
// deny-by-default edge (an empty-spec AuthorizationPolicy plus a per-service
// ALLOW, the idiom the repo's istio-ingress-config chart uses) keeps denying
// everything else, and this policy just adds one more allowed host — see
// docs/function.md's "Edge allow policies" section.
//
// Exactly one host is allowed: the external host httpHost derives. It used to
// carry a second, cluster-local entry, for the loopback hop a miura-authored
// VirtualService made into these same pods by rewriting Host to
// <name>.<namespace>.svc.cluster.local. That hop is gone with the VirtualService
// (2026-12-12): net-istio's external VirtualService routes the public host
// straight to the Function's revision Service, so nothing re-enters the gateway
// pods under the cluster-local host and admitting it would only widen the rule.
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
							"hosts": []interface{}{host},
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
// removed when its Function is gone, has no HTTP trigger any more, is served by
// a different Gateway, or has a different effective host (the labels are then
// stale and ensureFunctionIngressPolicy did not produce this object). Policies
// without the function labels are left alone — they were not created by a
// version of miura that attributes them. current's own policy is skipped by
// name: it was just reconciled above, and the cache may not reflect that write
// yet.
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
