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

// The operator delivers events for its Functions: one Knative Trigger per
// `triggers.events[]` entry and one Knative PingSource per
// `triggers.schedules[]` entry, both in the Function's own namespace,
// owner-referenced to it, and labelled with the miura.io/* scheme a label sweep
// uses to remove entries the spec no longer asks for.
//
// This is the delivery half of eventing. The platform half — installing the
// KnativeEventing instance and deriving EventingReady — stays in platform.go,
// and the split is deliberate: the two halves have different failure modes. An
// eventing install that never completes must not fail every Function's
// reconcile (platform.go records it on EventingReady and returns quietly),
// while a Trigger or PingSource the API server rejects *is* a real reconcile
// error, but only once the eventing CRDs are actually being served. The
// EventingReady gate below is what keeps this stage off those APIs until then.
//
// What miura does NOT do here, all of it settled by the user before this round:
//
//   - No new watches. Trigger and PingSource CRDs are installed lazily by the
//     platform stage, so an informer for them would have to start before
//     manager.Start() — which is exactly the controller-runtime "no matches for
//     kind" startup deadlock BootstrapPlatform (platform.go) exists to avoid.
//     Repair is driven by the existing Function watch and its requeues instead.
//   - No new status conditions, and no mirror of a child's readiness onto the
//     Function. EventingReady stays platform-derived for the same reason
//     PlatformReady is; a Trigger's or PingSource's own Ready condition is
//     visible on the object itself.
//   - No broker of its own beyond Knative's namespace injection. Miura labels
//     the Function's namespace so the eventing controller mints the *default*
//     broker; any other `broker:` name is the user's to provision. See
//     ensureBrokerInjection.
//   - Any API failure here is a reconcile error (requeue via the caller), and
//     never a status write: EventingReady belongs to the platform stage.
//
// Everything is unstructured.Unstructured with an explicit GVK, for the reason
// IMPLEMENTERS.md's style guide gives: importing knative.dev/eventing's Go types
// would add another large dependency tree for what is, from miura's side, two
// small, mostly-static object shapes.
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
	// knativeBrokerInjectionLabel is Knative Eventing's namespace label that asks
	// its default-broker injection controller to create a Broker named `default`
	// in that namespace. It is the only broker miura ever causes to exist: the
	// label's whole value is one broker per namespace, named `default`, so a
	// `triggers.events[].broker` naming anything else addresses a Broker the user
	// provisioned.
	knativeBrokerInjectionLabel = "eventing.knative.dev/injection"

	// knativeBrokerInjectionEnabled is the only value of that label that injects.
	// `disabled` is Knative's opt-out and an absent label means "no broker".
	knativeBrokerInjectionEnabled = "enabled"

	// triggerNameSuffix and pingSourceNameSuffix sit between the Function's name
	// and the content hash in the children's names, matching docs/function.md's
	// documented `<name>-trigger-<hash8>` / `<name>-pingsource-<hash8>` rules.
	triggerNameSuffix    = "-trigger-"
	pingSourceNameSuffix = "-pingsource-"

	// eventingNameHashLength is how many hex characters of the content hash go
	// into a child's name. Function names are capped at 40 characters by a CEL
	// rule, so "<name>-pingsource-<hash8>" is at most 62 characters — inside the
	// 63-character DNS-label limit as well as the 253-character object-name
	// limit. (The build Job's hash10 has one character less of headroom, which is
	// why it uses 10 and this uses 8: the suffix is longer here.)
	eventingNameHashLength = 8
)

// RBAC for the two eventing kinds this stage writes, plus the namespace label
// patch in ensureBrokerInjection. controller-gen cannot scope a marker to a
// namespace, so — like every other grant miura carries — these are cluster-wide;
// miura only ever writes Triggers/PingSources in a Function's own namespace and
// labels that same namespace.
//
// The namespace grant's update/patch half lives with the platform reconciler's
// namespace marker in platform.go, since that is the file that owns miura's
// namespace handling.
//
// +kubebuilder:rbac:groups=eventing.knative.dev,resources=triggers,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=sources.knative.dev,resources=pingsources,verbs=get;list;watch;create;update;patch;delete

// reconcileEventingDelivery reconciles fn's eventing children: one Trigger per
// triggers.events[] entry, one PingSource per triggers.schedules[] entry, the
// namespace label that gets the default Broker injected when either is asked
// for, and the sweep that removes children whose spec entry is gone.
//
// It is gated twice, on purpose:
//
//   - EventingReady must be True. That condition is the platform stage's verdict
//     on the KnativeEventing instance, and it is the only cheap signal available
//     that eventing.knative.dev/v1 and sources.knative.dev/v1 are actually being
//     served. Until it is True nothing here touches those APIs, which is what
//     keeps a broken or still-installing eventing install from turning every
//     Function reconcile into an error. The platform watch re-reconciles every
//     Function when the CR's status moves, so a later True arrives by itself.
//   - A Function that no longer asks for events or schedules gets no broker
//     injection, but its leftover children are still swept below. They are
//     owner-referenced, so a deleted Function takes them with it; a spec that
//     merely stops asking for a delivery does not, which is why the sweep runs
//     with an empty desired set in that case.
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

// eventingAPIsReady reports whether the eventing CRDs may be touched, i.e.
// whether the platform stage has reported the KnativeEventing instance Ready.
//
// An absent condition means the same as a False one: the instance is not known
// to be installed, so nothing in this file may look for a Trigger or PingSource
// (the List in the sweep would fail with "no matches for kind" on a cluster
// where eventing has never installed). It is a plain predicate rather than an
// inline condition read so the gate is testable without a cluster.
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

// brokerInjectionDecision reads a namespace's labels and reports what miura has
// to do about the broker-injection label, plus the value it found (for the log
// line that says an existing setting was overridden).
//
// The rule is "assert enabled unless it already is":
//
//   - absent → set it. This is the whole mechanism by which `broker: default`
//     exists at all.
//   - already enabled → nothing (the steady state; one GET per reconcile).
//   - anything else → overwrite with enabled, and log the previous value. The
//     alternatives are worse: honouring `disabled` (or a typo like `Enabled`)
//     leaves every Trigger on that Function pointing at a Broker nobody created,
//     and a Trigger whose broker is missing simply never becomes ready, silently,
//     because miura does not mirror that readiness onto the Function. A loud
//     override with a log line is the failure mode that can be diagnosed from
//     `kubectl describe`.
//
// The label is never removed, in any case: removing it makes the eventing
// controller delete the injected Broker, which would break every Trigger already
// consuming from it. A Function that stops asking for events therefore leaves its
// namespace labelled — and the Broker there — alone.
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

// ensureBrokerInjection labels fn's namespace so Knative Eventing injects the
// default Broker into it, which is the only Broker miura is ever responsible for
// (see brokerInjectionDecision, and docs/function.md "Event delivery").
//
// The namespace is patched rather than updated, so only the one label key is in
// the request body: every other label or annotation on it — including whatever
// put the namespace there in the first place and miura's own istio-injection
// exemption when miura created it — is left exactly as it is. There is no owner
// reference involved: a Namespace outlives the Function, and the label is
// deliberately never removed anyway.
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

// eventingChildLabels is the metadata every delivered child carries: the same
// managed-label scheme the gateway/auth objects use, minus `miura.io/host` (a
// Trigger has a broker, not a Function host).
//
// The children live in the Function's own namespace, so they can and do carry an
// owner reference — but an owner reference cannot back a List selector, and the
// sweep is a List: it has to find children whose spec entry is gone, and their
// names are content hashes of an entry that no longer exists anywhere. Labels are
// what makes that possible; the owner reference is only what cleans up a deleted
// Function.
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

// eventTriggerHash hashes the whole entry — broker first, then the filter's keys
// in ascending order with their values — into the name suffix that identifies it.
//
// The name IS the identity, the same trick buildJobName uses: there is no status
// field recording "last applied events", and the reconciler just computes today's
// names and compares them with what carries the labels. Entry order in the spec,
// or a map's iteration order, must therefore not reach the hash, or a Function
// would rewrite every Trigger on every reconcile.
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

// eventPingSourceHash hashes a schedule entry's cron and data into its name
// suffix, which is the derivation docs/function.md pins: a PingSource entry has
// no name field, so "<name>-pingsource-<hash8>" is `cron` + `data` and nothing
// else.
//
// contentType and timezone are deliberately not inputs. They are delivery
// options, and including them would rename the PingSource — i.e. delete and
// recreate it — for a change that Knative applies in place, plus split the naming
// rule the API documentation states. The cost is that two entries with the same
// cron and data but different delivery options are the same child, which is the
// same "one child per distinct trigger" reading the events side has.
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

// desiredEventTrigger builds the Knative Trigger delivering one
// triggers.events[] entry to fn's Knative Service.
//
// spec.filter.attributes is omitted entirely when the entry has no filter: an
// empty attributes map means "match nothing" to a reader and is rejected by some
// versions of the webhook, while an absent filter is the documented "every event
// from the broker". The subscriber is fn's own Knative Service — the same object
// serving.go reconciles — by reference in fn's namespace, so no address is copied
// and the Trigger cannot point at a stale URL.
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

// desiredEventPingSource builds the Knative PingSource delivering one
// triggers.schedules[] entry to fn's Knative Service.
//
// Optional fields are omitted when unset rather than written with a default:
// contentType in particular must not be rendered with "application/json" here,
// because it is the API's own default (the CRD defaults it, so the value arrives
// back in the spec anyway when it applies) and a Knative that changes its default
// should not have to have miura's copy edited to match. `spec.sink` names the
// Function's Knative Service by reference, exactly as the Trigger's subscriber
// does.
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

// applyEventingChild writes one desired child onto the live object: the owner
// reference (a deleted Function takes its deliveries with it), the labels the
// sweep selects on, and the whole spec.
//
// Labels are merged, not replaced, so anything another writer put on the object
// survives — the same rule setManagedLabels follows for miura's own objects. The
// spec is replaced wholesale, because these objects are entirely miura's: unlike
// the KnativeServing instance, no human is expected to hand-edit a Trigger, and
// status (the half Knative's own controllers write) is never touched here.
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

// sweepEventingChildren deletes children of this kind that belong to fn and are
// no longer in its desired set — the entries the spec dropped, or every child
// when the spec stopped asking for events entirely (desired is then empty).
//
// Why a sweep and not just the names: a child's name is a content hash of a spec
// entry, so a removed entry leaves a child whose name nothing derives any more.
// The list is label-scoped to this Function in this namespace, which is also why
// the children carry the labels at all. The just-written children are in desired,
// so they are never candidates — worth stating because the controller's cache may
// not reflect those writes yet (the same caveat sweepFunctionIngressPolicies
// records).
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

// eventingChildIsStale reports whether obj is a child of fn whose spec entry is
// gone, i.e. whether the sweep should delete it.
//
// An object that does not name fn in its labels is never stale: either it belongs
// to another Function in the same namespace (the List selector already excludes
// those, and this keeps the predicate correct on its own) or a version of miura
// that did not write those labels put it there, and it is not this version's to
// delete. Everything else is decided by name membership alone, since the name is
// the entry's identity.
func eventingChildIsStale(obj *unstructured.Unstructured, fn *miurav1alpha1.Function, desired map[string]struct{}) bool {
	labels := obj.GetLabels()
	if labels[labelFunction] != fn.Name || labels[labelFunctionNamespace] != fn.Namespace {
		return false
	}
	_, wanted := desired[obj.GetName()]
	return !wanted
}
