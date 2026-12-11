package controller

import (
	"context"
	"fmt"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	miurav1alpha1 "miura/api/v1alpha1"
)

// knativeServiceGVK is the GVK of the Knative Serving Service this
// reconciler manages as unstructured.Unstructured, deliberately avoiding
// a knative.dev/serving client dependency (see IMPLEMENTERS.md's style
// guide).
var knativeServiceGVK = schema.GroupVersionKind{
	Group:   "serving.knative.dev",
	Version: "v1",
	Kind:    "Service",
}

const (
	knativeVisibilityLabel       = "networking.knative.dev/visibility"
	knativeVisibilityClusterOnly = "cluster-local"

	knativeMinScaleAnnotation = "autoscaling.knative.dev/min-scale"
	knativeMaxScaleAnnotation = "autoscaling.knative.dev/max-scale"

	defaultRuntimePort = 8080
)

// reconcileServing creates or updates fn's Knative Service once a built
// image is known (fn.Status.Image is set); it is a no-op before the
// first successful build. It also copies the Service's own routing state onto
// the Function (see applyServingStatus in status.go): net-istio, not miura,
// authors the external route since 2026-12-12. A custom host that differs
// from the route host net-istio derives gets a Knative DomainMapping instead
// (reconcileDomainMappings, domainmapping.go), called from here rather than
// doReconcile because the mapping binds exactly the Service this function
// reconciles and inherits its built-image gate.
func (r *FunctionReconciler) reconcileServing(ctx context.Context, fn *miurav1alpha1.Function) error {
	if fn.Status.Image == "" {
		return nil
	}

	svc := &unstructured.Unstructured{}
	svc.SetGroupVersionKind(knativeServiceGVK)
	svc.SetName(fn.Name)
	svc.SetNamespace(fn.Namespace)

	_, err := controllerutil.CreateOrUpdate(ctx, r.Client, svc, func() error {
		if err := controllerutil.SetControllerReference(fn, svc, r.Scheme); err != nil {
			return err
		}
		return r.applyKnativeService(ctx, fn, svc)
	})
	if err != nil {
		return fmt.Errorf("reconcile knative service: %w", err)
	}

	// svc is the live object after CreateOrUpdate (its status included), so the
	// Service's RoutesReady condition and URL are read without a second API call.
	applyServingStatus(fn, svc)

	// The custom-host half of serving, sharing the gate above: the mapping
	// points at this Service, so a Function that has not built yet has nothing
	// for it to land on. applyServingStatus's answer is what applyDomainMapping
	// (status.go) folds the mapping's state into; with no mapping needed it
	// stays the whole truth.
	if err := r.reconcileDomainMappings(ctx, fn); err != nil {
		return err
	}
	return nil
}

// applyKnativeService syncs svc (the live object, or an empty one on create)
// with fn, but writes spec.template only when the desired template actually
// differs from the live one. spec.template is what creates Revisions, so
// rewriting a template that is already correct is revision churn — and when
// the difference is a field some other writer injects (Knative's webhook
// defaulting a field, say), rewriting it also strips that field so the other
// writer has to put it back, on every reconcile. Labels live on the Knative
// Service's own metadata, create no Revisions, and are cheap, so they are
// always synced.
//
// The comparison is against the live template with Knative's webhook-defaulted
// values stripped (stripWebhookDefaults, unstructured.go), so only the
// differences a Function's spec explains count as drift.
func (r *FunctionReconciler) applyKnativeService(ctx context.Context, fn *miurav1alpha1.Function, svc *unstructured.Unstructured) error {
	// The desired template is assembled on a copy of the live object so it
	// can be compared with the live template before anything is written.
	// populateKnativeService stays the single source of the template's shape,
	// so whatever it grows, the diff below sees.
	desired := svc.DeepCopy()
	if err := r.populateKnativeService(fn, desired); err != nil {
		return err
	}
	svc.SetLabels(desired.GetLabels())

	desiredTemplate, _, err := unstructured.NestedMap(desired.Object, "spec", "template")
	if err != nil {
		return fmt.Errorf("read desired knative service template: %w", err)
	}
	liveTemplate, liveExists, err := unstructured.NestedMap(svc.Object, "spec", "template")
	if err != nil {
		return fmt.Errorf("read live knative service template: %w", err)
	}

	if liveExists {
		// The live template carries whatever Knative's defaulting webhook put
		// into it; drop exactly those defaults (and only where the desired
		// template says nothing about the field) before comparing, or the guard
		// fights the webhook rather than the spec — see knativeWebhookDefaults
		// in unstructured.go.
		stripWebhookDefaults(desiredTemplate, liveTemplate)
		changed := templateDrift(desiredTemplate, liveTemplate)
		if len(changed) == 0 {
			// Already exactly what we would write: leave the live template
			// (including anything a webhook added to it) untouched.
			return nil
		}
		// Name the delta that would produce a new Configuration generation and
		// Revision, so one reconcile of a churning Function pinpoints it;
		// identical paths repeating across reconciles mean another writer owns
		// them (see templateDrift in unstructured.go).
		log.FromContext(ctx).Info("ksvc template drift",
			"function", fn.Namespace+"/"+fn.Name,
			"knativeservice", svc.GetName(),
			"changed", changed)
	}

	return unstructured.SetNestedMap(svc.Object, desiredTemplate, "spec", "template")
}

// populateKnativeService fills in svc's labels and spec.template from
// fn. If triggers.http is unset, the Service is labeled cluster-local so
// it receives no ingress traffic. With triggers.http set the Service is left
// public: net-istio generates the ingress route for it from the Knative Serving
// instance miura owns (platform.go), which is the only reason its public host
// resolves at all.
func (r *FunctionReconciler) populateKnativeService(fn *miurav1alpha1.Function, svc *unstructured.Unstructured) error {
	labels := svc.GetLabels()
	if labels == nil {
		labels = map[string]string{}
	}
	if fn.Spec.Triggers.HTTP == nil {
		labels[knativeVisibilityLabel] = knativeVisibilityClusterOnly
	} else {
		delete(labels, knativeVisibilityLabel)
	}
	svc.SetLabels(labels)

	port := fn.Spec.Runtime.Port
	if port == 0 {
		port = defaultRuntimePort
	}

	container := map[string]interface{}{
		"image": fn.Status.Image,
		"ports": []interface{}{
			map[string]interface{}{"containerPort": int64(port)},
		},
	}
	if len(fn.Spec.Runtime.Env) > 0 {
		v, err := toJSONValue(fn.Spec.Runtime.Env)
		if err != nil {
			return fmt.Errorf("convert runtime.env: %w", err)
		}
		container["env"] = v
	}
	if len(fn.Spec.Runtime.EnvFrom) > 0 {
		v, err := toJSONValue(fn.Spec.Runtime.EnvFrom)
		if err != nil {
			return fmt.Errorf("convert runtime.envFrom: %w", err)
		}
		container["envFrom"] = v
	}
	if resourcesSet(fn.Spec.Runtime.Resources) {
		v, err := toJSONValue(fn.Spec.Runtime.Resources)
		if err != nil {
			return fmt.Errorf("convert runtime.resources: %w", err)
		}
		container["resources"] = v
	}
	if fn.Spec.Runtime.Probes != nil {
		if fn.Spec.Runtime.Probes.Liveness != nil {
			v, err := toJSONValue(fn.Spec.Runtime.Probes.Liveness)
			if err != nil {
				return fmt.Errorf("convert runtime.probes.liveness: %w", err)
			}
			container["livenessProbe"] = v
		}
		if fn.Spec.Runtime.Probes.Readiness != nil {
			v, err := toJSONValue(fn.Spec.Runtime.Probes.Readiness)
			if err != nil {
				return fmt.Errorf("convert runtime.probes.readiness: %w", err)
			}
			container["readinessProbe"] = v
		}
	}

	templateSpec := map[string]interface{}{
		"containers": []interface{}{container},
	}
	// Attach the build's push Secret as the runtime image pull Secret:
	// the credential that could push to the configured registry can
	// generally pull from it, and nothing else grants ghcr.io private
	// packages access. Live evidence: ko build Jobs (pushing via
	// $DOCKER_CONFIG) complete, then the revision Pods sit in
	// ImagePullBackOff with `401 Unauthorized` from
	// ghcr.io/token?scope=repository:...:pull -- ghcr answers 401 to
	// unauthenticated pulls of private packages, and only the one package
	// someone made public by hand ever pulled anonymously.
	//
	// effectivePushSecret is build.go's resolver, shared deliberately so
	// the Secret the build pushes with and the one serving pulls with
	// cannot disagree. It is attached by name, unconditionally, with no
	// in-cluster existence check: build's push-secret preflight already
	// guarantees the Secret exists before anything reaches
	// status.image, and if it is deleted later the pull fails exactly as
	// it does today. Setting the field only when non-empty (rather than
	// always) keeps a Service with no push Secret byte-identical to what
	// this reconciler wrote before the field existed.
	if pushSecret := r.effectivePushSecret(fn); pushSecret != "" {
		templateSpec["imagePullSecrets"] = []interface{}{
			map[string]interface{}{"name": pushSecret},
		}
	}
	if fn.Spec.Runtime.ServiceAccountName != "" {
		templateSpec["serviceAccountName"] = fn.Spec.Runtime.ServiceAccountName
	}
	if fn.Spec.Runtime.Concurrency != nil {
		templateSpec["containerConcurrency"] = int64(*fn.Spec.Runtime.Concurrency)
	}
	if fn.Spec.Runtime.Timeout != nil {
		templateSpec["timeoutSeconds"] = int64(fn.Spec.Runtime.Timeout.Duration.Seconds())
	}

	templateAnnotations := map[string]interface{}{}
	maxScale := r.Config.DefaultMaxScale
	if fn.Spec.Runtime.MaxScale != nil {
		maxScale = *fn.Spec.Runtime.MaxScale
	}
	if maxScale > 0 {
		templateAnnotations[knativeMaxScaleAnnotation] = fmt.Sprintf("%d", maxScale)
	}
	if fn.Spec.Runtime.MinScale != nil {
		templateAnnotations[knativeMinScaleAnnotation] = fmt.Sprintf("%d", *fn.Spec.Runtime.MinScale)
	}

	template := map[string]interface{}{
		"spec": templateSpec,
	}
	if len(templateAnnotations) > 0 {
		template["metadata"] = map[string]interface{}{
			"annotations": templateAnnotations,
		}
	}

	return unstructured.SetNestedMap(svc.Object, map[string]interface{}{
		"template": template,
	}, "spec")
}

// resourcesSet reports whether res has any field set, so an entirely
// zero-value ResourceRequirements is omitted rather than rendered as an
// explicit empty object.
func resourcesSet(res corev1.ResourceRequirements) bool {
	return len(res.Limits) > 0 || len(res.Requests) > 0 || len(res.Claims) > 0
}
