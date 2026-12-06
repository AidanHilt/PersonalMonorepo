package controller

import (
	"context"
	"fmt"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"

	miurav1alpha1 "miura/api/v1alpha1"
)

// istioVirtualServiceGVK is the GVK of the Istio VirtualService this
// reconciler manages as unstructured.Unstructured (see IMPLEMENTERS.md's
// style guide: no typed istio.io client dependency).
var istioVirtualServiceGVK = schema.GroupVersionKind{
	Group:   "networking.istio.io",
	Version: "v1beta1",
	Kind:    "VirtualService",
}

const (
	reasonRoutedConfigured = "Configured"
	reasonRoutedFailed     = "Failed"

	// functionServicePort is the port a Function's own Knative Service
	// listens on for mesh traffic. The generated VirtualService below
	// forwards matched external requests straight to that Service (see
	// functionServiceHost), rather than through the shared
	// knative-local-gateway hop the documented Knative-behind-a-custom-
	// Gateway pattern normally uses. WHY that hop is not used here: at the
	// time it was tried, nothing in the cluster served it.
	// knative-local-gateway.istio-system.svc.cluster.local selects
	// workloads labelled istio=ingressgateway, and the install owned only
	// the shared edge gateway (then labelled istio=gateway), so that
	// Service had empty Endpoints and every external request died there
	// with 503 no-healthy-upstream (observed live). The label gap has
	// since been closed in the gateway workload's own chart (its pod
	// template now carries istio: ingressgateway, and repo selectors use
	// app: istio-gateway — see IMPLEMENTERS.md "External serving
	// network"), but the destination stays the direct one: addressing the
	// Function's Service host keeps the serving path single-owner and
	// independent of how the edge workload is labelled, and Knative's own
	// mesh-mode routing is what terminates the forwarding of a request to
	// the right revision either way.
	//
	// The direct destination needs no Knative child object to be looked
	// up: Knative's net-istio controller generates a mesh-mode
	// VirtualService for every Knative Service (gateways: [mesh], hosts:
	// <name>.<namespace>...), which sets the Knative-Serving-Namespace/
	// Knative-Serving-Revision headers itself. Matching that host is
	// therefore all this VirtualService has to do — see below for the
	// Host header this route sets, and IMPLEMENTERS.md for the full
	// rationale and the alternative considered (addressing the
	// Knative-generated child objects directly).
	functionServicePort = 80
)

// functionServiceHost is the cluster-local hostname of fn's own Knative
// Service, i.e. the mesh route Knative generates for it. It is both this
// VirtualService's route destination and the Host header the route sets, so
// the two can never disagree about which service is being addressed.
func functionServiceHost(fn *miurav1alpha1.Function) string {
	return fmt.Sprintf("%s.%s.svc.cluster.local", fn.Name, fn.Namespace)
}

// reconcileRouting creates or updates fn's VirtualService when
// triggers.http is set, deletes it when triggers.http has been removed,
// and sets the Routed condition and status.url accordingly.
func (r *FunctionReconciler) reconcileRouting(ctx context.Context, fn *miurav1alpha1.Function) error {
	http := fn.Spec.Triggers.HTTP
	if http == nil {
		fn.Status.URL = ""
		// Routed is only meant to be present when triggers.http is set
		// (docs/function.md); remove it if a previous reconcile set it.
		meta.RemoveStatusCondition(&fn.Status.Conditions, miurav1alpha1.ConditionRouted)
		return r.deleteVirtualService(ctx, fn)
	}

	host, _ := r.httpHost(fn)
	pathPrefix := http.PathPrefix
	if pathPrefix == "" {
		pathPrefix = "/"
	}
	gwNamespace, gwName := r.gatewayRef(fn)

	vs := &unstructured.Unstructured{}
	vs.SetGroupVersionKind(istioVirtualServiceGVK)
	vs.SetName(fn.Name)
	vs.SetNamespace(fn.Namespace)

	_, reconcileErr := controllerutil.CreateOrUpdate(ctx, r.Client, vs, func() error {
		if err := controllerutil.SetControllerReference(fn, vs, r.Scheme); err != nil {
			return err
		}
		return populateVirtualService(vs, fn, host, pathPrefix, fmt.Sprintf("%s/%s", gwNamespace, gwName))
	})

	status := metav1.ConditionTrue
	reason := reasonRoutedConfigured
	message := fmt.Sprintf("routed %s%s", host, pathPrefix)
	if reconcileErr != nil {
		status = metav1.ConditionFalse
		reason = reasonRoutedFailed
		message = reconcileErr.Error()
	}
	meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionRouted,
		Status:             status,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: fn.Generation,
	})
	if reconcileErr != nil {
		return fmt.Errorf("reconcile virtual service: %w", reconcileErr)
	}

	// No TLS/certificate configuration exists anywhere in the Function
	// API today, so status.url is reported as plain http://; see
	// IMPLEMENTERS.md.
	fn.Status.URL = fmt.Sprintf("http://%s%s", host, pathPrefix)
	return nil
}

// populateVirtualService fills vs's spec with the external route for fn's
// HTTP trigger: requests for host (any path under pathPrefix) arriving at
// the given Gateway are forwarded directly to the Function's own Knative
// Service in the mesh. A destination host of "<name>.<namespace>.svc.
// cluster.local" matches the mesh-mode VirtualService Knative generates for
// that Service, which is what applies the routing (and sets the
// Knative-Serving-Namespace/Revision headers); forwarding to it, rather than
// to the knative-local-gateway Service the standard pattern names, is what
// keeps a Function's serving path working in an install where no workload
// serves that internal gateway — see functionServicePort's comment for the
// observed failure (empty Endpoints, 503) and IMPLEMENTERS.md for the full
// rationale.
//
// The Host request header is rewritten to the same cluster-local hostname as
// the destination, so the request the mesh routes on is exactly the host the
// generated mesh VirtualService matches, independent of the external hostname
// the client asked for.
func populateVirtualService(vs *unstructured.Unstructured, fn *miurav1alpha1.Function, host, pathPrefix, gateway string) error {
	serviceHost := functionServiceHost(fn)
	return unstructured.SetNestedMap(vs.Object, map[string]interface{}{
		"hosts":    []interface{}{host},
		"gateways": []interface{}{gateway},
		"http": []interface{}{
			map[string]interface{}{
				"match": []interface{}{
					map[string]interface{}{
						"uri": map[string]interface{}{"prefix": pathPrefix},
					},
				},
				"route": []interface{}{
					map[string]interface{}{
						"destination": map[string]interface{}{
							"host": serviceHost,
							"port": map[string]interface{}{"number": int64(functionServicePort)},
						},
						"headers": map[string]interface{}{
							"request": map[string]interface{}{
								"set": map[string]interface{}{
									"Host": serviceHost,
								},
							},
						},
					},
				},
			},
		},
	}, "spec")
}

// httpHost returns the external hostname fn's HTTP trigger is served at
// (spec.triggers.http.hostname when set, else "<name>.<--default-domain>")
// and whether triggers.http is set at all. It is shared with the
// AuthorizationPolicy builder in gateway.go so a Function's route and its
// ingress allow rule can never disagree about the host.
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

// gatewayRef returns the namespace and name of the Istio Gateway fn's HTTP
// trigger routes through: the per-Function spec.triggers.http.gateway
// override where set, else the operator-wide
// --default-gateway-name/--default-gateway-namespace.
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

// deleteVirtualService removes fn's VirtualService, if any, used when
// triggers.http has been unset from a Function that previously had it.
func (r *FunctionReconciler) deleteVirtualService(ctx context.Context, fn *miurav1alpha1.Function) error {
	vs := &unstructured.Unstructured{}
	vs.SetGroupVersionKind(istioVirtualServiceGVK)
	if err := r.Get(ctx, client.ObjectKey{Namespace: fn.Namespace, Name: fn.Name}, vs); err != nil {
		if apierrors.IsNotFound(err) {
			return nil
		}
		return fmt.Errorf("get virtual service for deletion: %w", err)
	}
	if err := r.Delete(ctx, vs); err != nil && !apierrors.IsNotFound(err) {
		return fmt.Errorf("delete virtual service: %w", err)
	}
	return nil
}
