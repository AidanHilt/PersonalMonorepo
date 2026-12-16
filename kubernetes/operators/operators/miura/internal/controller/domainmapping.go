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

var knativeDomainMappingGVK = schema.GroupVersionKind{
	Group:   "serving.knative.dev",
	Version: "v1beta1",
	Kind:    "DomainMapping",
}

var clusterDomainClaimGVK = schema.GroupVersionKind{
	Group:   "networking.internal.knative.dev",
	Version: "v1alpha1",
	Kind:    "ClusterDomainClaim",
}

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

func ensureThenSweep(ensure func() error, sweep func() error) error {
	if err := ensure(); err != nil {
		return err
	}
	return sweep()
}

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
