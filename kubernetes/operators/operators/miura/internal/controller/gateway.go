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
