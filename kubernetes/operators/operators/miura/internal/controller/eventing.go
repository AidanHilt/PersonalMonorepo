package controller

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	miurav1alpha1 "miura/api/v1alpha1"
)

var (
	knativeTriggerGVK = schema.GroupVersionKind{
		Group:   "eventing.knative.dev",
		Version: "v1",
		Kind:    "Trigger",
	}
	knativePingSourceGVK = schema.GroupVersionKind{
		Group:   "sources.knative.dev",
		Version: "v1",
		Kind:    "PingSource",
	}
)

const (
	knativeBrokerInjectionLabel = "eventing.knative.dev/injection"

	// knativeBrokerInjectionEnabled is the only value of that label that injects.
	// `disabled` is Knative's opt-out and an absent label means "no broker".
	knativeBrokerInjectionEnabled = "enabled"

	// triggerNameSuffix and pingSourceNameSuffix sit between the Function's name
	// and the content hash in the children's names, matching docs/function.md's
	// documented `<name>-trigger-<hash8>` / `<name>-pingsource-<hash8>` rules.
	triggerNameSuffix    = "-trigger-"
	pingSourceNameSuffix = "-pingsource-"

	eventingNameHashLength = 8
)

// +kubebuilder:rbac:groups=eventing.knative.dev,resources=triggers,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=sources.knative.dev,resources=pingsources,verbs=get;list;watch;create;update;patch;delete

func (r *FunctionReconciler) reconcileEventingDelivery(ctx context.Context, fn *miurav1alpha1.Function) error {
	if !eventingAPIsReady(fn) {
		return nil
	}

	if triggersNeedEventing(fn) {
		if err := r.ensureBrokerInjection(ctx, fn); err != nil {
			return err
		}
	}

	desiredTriggers := make(map[string]struct{}, len(fn.Spec.Triggers.Events))
	for _, entry := range fn.Spec.Triggers.Events {
		desired, err := desiredEventTrigger(fn, entry)
		if err != nil {
			return fmt.Errorf("build desired trigger for broker %q: %w", entry.Broker, err)
		}
		desiredTriggers[desired.GetName()] = struct{}{}
		if err := r.ensureEventingChild(ctx, fn, desired); err != nil {
			return err
		}
	}

	desiredPingSources := make(map[string]struct{}, len(fn.Spec.Triggers.Schedules))
	for _, entry := range fn.Spec.Triggers.Schedules {
		desired, err := desiredEventPingSource(fn, entry)
		if err != nil {
			return fmt.Errorf("build desired pingsource for schedule %q: %w", entry.Cron, err)
		}
		desiredPingSources[desired.GetName()] = struct{}{}
		if err := r.ensureEventingChild(ctx, fn, desired); err != nil {
			return err
		}
	}

	if err := r.sweepEventingChildren(ctx, fn, knativeTriggerGVK, desiredTriggers); err != nil {
		return err
	}
	return r.sweepEventingChildren(ctx, fn, knativePingSourceGVK, desiredPingSources)
}

func eventingAPIsReady(fn *miurav1alpha1.Function) bool {
	cond := meta.FindStatusCondition(fn.Status.Conditions, miurav1alpha1.ConditionEventingReady)
	return cond != nil && cond.Status == metav1.ConditionTrue
}

// brokerInjectionChange is what reconcileEventingDelivery has to do to a
// namespace's broker-injection label.
type brokerInjectionChange int

const (
	// brokerInjectionUnchanged: the label already asks for injection.
	brokerInjectionUnchanged brokerInjectionChange = iota
	// brokerInjectionSet: the label was absent (or empty), so it is written.
	brokerInjectionSet
	// brokerInjectionOverridden: the label held some other value and is
	// rewritten to enabled. Only `disabled` is reachable in practice, since it is
	// the only other documented value.
	brokerInjectionOverridden
)

func brokerInjectionDecision(labels map[string]string) (previous string, change brokerInjectionChange) {
	value, found := labels[knativeBrokerInjectionLabel]
	switch {
	case !found || value == "":
		return "", brokerInjectionSet
	case value == knativeBrokerInjectionEnabled:
		return value, brokerInjectionUnchanged
	default:
		return value, brokerInjectionOverridden
	}
}

func (r *FunctionReconciler) ensureBrokerInjection(ctx context.Context, fn *miurav1alpha1.Function) error {
	namespace := &corev1.Namespace{}
	if err := r.Get(ctx, client.ObjectKey{Name: fn.Namespace}, namespace); err != nil {
		return fmt.Errorf("get namespace %s to label it for broker injection: %w", fn.Namespace, err)
	}

	previous, change := brokerInjectionDecision(namespace.GetLabels())
	if change == brokerInjectionUnchanged {
		return nil
	}

	original := namespace.DeepCopy()
	labels := namespace.GetLabels()
	if labels == nil {
		labels = map[string]string{}
	}
	labels[knativeBrokerInjectionLabel] = knativeBrokerInjectionEnabled
	namespace.SetLabels(labels)

	if err := r.Patch(ctx, namespace, client.MergeFrom(original)); err != nil {
		return fmt.Errorf("label namespace %s with %s=%s: %w",
			fn.Namespace, knativeBrokerInjectionLabel, knativeBrokerInjectionEnabled, err)
	}
	log.FromContext(ctx).Info("labelled namespace for default broker injection",
		"namespace", fn.Namespace,
		"label", knativeBrokerInjectionLabel,
		"previous", previous,
		"function", fn.Namespace+"/"+fn.Name)
	return nil
}

func eventingChildLabels(fn *miurav1alpha1.Function) map[string]string {
	return map[string]string{
		labelFunction:          fn.Name,
		labelFunctionNamespace: fn.Namespace,
	}
}

// eventTriggerName is the deterministic name of the Trigger generated for entry:
// "<name>-trigger-<hash8>", per docs/function.md.
func eventTriggerName(fn *miurav1alpha1.Function, entry miurav1alpha1.EventTrigger) string {
	return fmt.Sprintf("%s%s%s", fn.Name, triggerNameSuffix, eventTriggerHash(entry))
}

// eventPingSourceName is the deterministic name of the PingSource generated for
// entry: "<name>-pingsource-<hash8>", per docs/function.md.
func eventPingSourceName(fn *miurav1alpha1.Function, entry miurav1alpha1.ScheduleTrigger) string {
	return fmt.Sprintf("%s%s%s", fn.Name, pingSourceNameSuffix, eventPingSourceHash(entry))
}

// eventFilterAttribute is one filter entry in the Trigger hash input. A slice of
// these — not the map itself — is what gets serialized, so the hash depends on
// the filter's contents and nothing else: encoding/json sorts map keys too, but
// spelling the order out here means a future encoder change cannot silently
// reorder the hash and rename every Trigger in the cluster.
type eventFilterAttribute struct {
	Key   string `json:"key"`
	Value string `json:"value"`
}

func eventTriggerHash(entry miurav1alpha1.EventTrigger) string {
	type hashInput struct {
		Broker string                 `json:"broker"`
		Filter []eventFilterAttribute `json:"filter,omitempty"`
	}
	in := hashInput{Broker: entry.Broker}
	for _, key := range sortedKeys(entry.Filter) {
		in.Filter = append(in.Filter, eventFilterAttribute{Key: key, Value: entry.Filter[key]})
	}
	return eventingNameHash(in)
}

func eventPingSourceHash(entry miurav1alpha1.ScheduleTrigger) string {
	type hashInput struct {
		Cron string `json:"cron"`
		Data string `json:"data"`
	}
	return eventingNameHash(hashInput{Cron: entry.Cron, Data: entry.Data})
}

// eventingNameHash renders v to JSON and returns the first
// eventingNameHashLength hex characters of its SHA-256. A struct of strings and
// string-valued slices has no map in it once eventTriggerHash is done, so the
// marshal is byte-stable for equal input.
func eventingNameHash(v interface{}) string {
	b, _ := json.Marshal(v)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])[:eventingNameHashLength]
}

func desiredEventTrigger(fn *miurav1alpha1.Function, entry miurav1alpha1.EventTrigger) (*unstructured.Unstructured, error) {
	obj := &unstructured.Unstructured{Object: map[string]interface{}{}}
	obj.SetGroupVersionKind(knativeTriggerGVK)
	obj.SetName(eventTriggerName(fn, entry))
	obj.SetNamespace(fn.Namespace)
	setManagedLabels(obj, eventingChildLabels(fn))

	spec := map[string]interface{}{
		"broker": entry.Broker,
		"subscriber": map[string]interface{}{
			"ref": knativeServiceSinkRef(fn),
		},
	}
	if len(entry.Filter) > 0 {
		attributes := make(map[string]interface{}, len(entry.Filter))
		for key, value := range entry.Filter {
			attributes[key] = value
		}
		spec["filter"] = map[string]interface{}{"attributes": attributes}
	}

	if err := unstructured.SetNestedMap(obj.Object, spec, "spec"); err != nil {
		return nil, err
	}
	return obj, nil
}

func desiredEventPingSource(fn *miurav1alpha1.Function, entry miurav1alpha1.ScheduleTrigger) (*unstructured.Unstructured, error) {
	obj := &unstructured.Unstructured{Object: map[string]interface{}{}}
	obj.SetGroupVersionKind(knativePingSourceGVK)
	obj.SetName(eventPingSourceName(fn, entry))
	obj.SetNamespace(fn.Namespace)
	setManagedLabels(obj, eventingChildLabels(fn))

	spec := map[string]interface{}{
		"schedule": entry.Cron,
		"sink": map[string]interface{}{
			"ref": knativeServiceSinkRef(fn),
		},
	}
	if entry.Timezone != "" {
		spec["timezone"] = entry.Timezone
	}
	if entry.Data != "" {
		spec["data"] = entry.Data
	}
	if entry.ContentType != "" {
		spec["contentType"] = entry.ContentType
	}

	if err := unstructured.SetNestedMap(obj.Object, spec, "spec"); err != nil {
		return nil, err
	}
	return obj, nil
}

// knativeServiceSinkRef is the destination both children deliver to: the plain
// Knative Service serving.go reconciles for this Function, in the Function's own
// namespace (a Function's namespace is also where its Broker and its children
// live — `triggers.events[].broker` names a Broker in that same namespace).
func knativeServiceSinkRef(fn *miurav1alpha1.Function) map[string]interface{} {
	return map[string]interface{}{
		"apiVersion": knativeServiceGVK.GroupVersion().String(),
		"kind":       knativeServiceGVK.Kind,
		"name":       fn.Name,
		"namespace":  fn.Namespace,
	}
}

// ensureEventingChild creates or updates one Trigger or PingSource from its
// desired shape. The desired object is built fresh from the spec (see the two
// builders above); applyEventingChild is what puts it onto the live object.
func (r *FunctionReconciler) ensureEventingChild(ctx context.Context, fn *miurav1alpha1.Function, desired *unstructured.Unstructured) error {
	live := &unstructured.Unstructured{}
	live.SetGroupVersionKind(desired.GroupVersionKind())
	live.SetName(desired.GetName())
	live.SetNamespace(desired.GetNamespace())

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, live, func() error {
		return applyEventingChild(live, desired, fn, r.Scheme)
	})
	if err != nil {
		return fmt.Errorf("reconcile knative %s %s/%s: %w",
			desired.GetKind(), desired.GetNamespace(), desired.GetName(), err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled eventing delivery object",
			"kind", desired.GetKind(), "name", live.GetName(), "namespace", live.GetNamespace(),
			"function", fn.Namespace+"/"+fn.Name, "operation", op)
	}
	return nil
}

func applyEventingChild(live, desired *unstructured.Unstructured, fn *miurav1alpha1.Function, scheme *runtime.Scheme) error {
	if err := controllerutil.SetControllerReference(fn, live, scheme); err != nil {
		return err
	}
	live.SetLabels(mergeLabels(live.GetLabels(), desired.GetLabels()))

	spec, found, err := unstructured.NestedMap(desired.Object, "spec")
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("desired %s %s has no spec", desired.GetKind(), desired.GetName())
	}
	return unstructured.SetNestedMap(live.Object, spec, "spec")
}

// mergeLabels returns dst with src's entries merged in — src wins, dst's other
// entries survive — creating dst if it is nil. setManagedLabels (gateway.go)
// merges one fixed scheme into an object; this merges one object's labels into
// another's, which is what applying a desired child to a live one needs.
func mergeLabels(dst, src map[string]string) map[string]string {
	if dst == nil {
		dst = make(map[string]string, len(src))
	}
	for key, value := range src {
		dst[key] = value
	}
	return dst
}

func (r *FunctionReconciler) sweepEventingChildren(ctx context.Context, fn *miurav1alpha1.Function, gvk schema.GroupVersionKind, desired map[string]struct{}) error {
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(gvk.GroupVersion().WithKind(gvk.Kind + "List"))
	if err := r.List(ctx, list,
		client.InNamespace(fn.Namespace),
		client.MatchingLabels{
			labelManaged:           labelManagedValue,
			labelFunction:          fn.Name,
			labelFunctionNamespace: fn.Namespace,
		},
	); err != nil {
		return fmt.Errorf("list managed %s objects in %s: %w", gvk.Kind, fn.Namespace, err)
	}

	logger := log.FromContext(ctx)
	for i := range list.Items {
		obj := &list.Items[i]
		if !eventingChildIsStale(obj, fn, desired) {
			continue
		}
		if err := r.Delete(ctx, obj); err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete stale %s %s: %w", gvk.Kind, obj.GetName(), err)
		}
		logger.Info("deleted stale eventing delivery object",
			"kind", gvk.Kind, "name", obj.GetName(), "namespace", fn.Namespace,
			"function", fn.Namespace+"/"+fn.Name)
	}
	return nil
}

func eventingChildIsStale(obj *unstructured.Unstructured, fn *miurav1alpha1.Function, desired map[string]struct{}) bool {
	labels := obj.GetLabels()
	if labels[labelFunction] != fn.Name || labels[labelFunctionNamespace] != fn.Namespace {
		return false
	}
	_, wanted := desired[obj.GetName()]
	return !wanted
}
