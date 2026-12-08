package controller

import (
	"context"
	"encoding/json"
	"reflect"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"

	miurav1alpha1 "miura/api/v1alpha1"
)

// These are builder-level unit tests for the eventing delivery stage
// (eventing.go): the deterministic child names and their hashes, the two object
// shapes miura writes (Knative Trigger and PingSource), the label sweep's
// staleness predicate, the namespace broker-injection decision, and the
// EventingReady gate. They follow gateway_test.go/auth_test.go: no fake client,
// no envtest — the interesting behavior is pure data shaping, and the repo has no
// fake-client harness (its test/ tree is hand-authored fixtures, not Go tests).
//
// The gate test is the load-bearing one: it runs reconcileEventingDelivery with a
// nil Client on a Function whose EventingReady is not True, so any API access on
// that path panics the test instead of reaching a cluster. That gate is what keeps
// Trigger/PingSource reads off APIs a lazily-installed eventing may not be
// serving.

// ownerReferenceTestScheme registers miura's own types, which is all
// SetControllerReference needs to derive the Function's GVK for the owner
// reference it writes.
func ownerReferenceTestScheme(t *testing.T) *runtime.Scheme {
	t.Helper()
	scheme := runtime.NewScheme()
	if err := miurav1alpha1.AddToScheme(scheme); err != nil {
		t.Fatalf("register miura types in scheme: %v", err)
	}
	return scheme
}

// eventingSinkValue is the destination both children must name: the Function's
// own Knative Service, by reference. Spelled out as a literal on purpose — it is
// the contract that a Trigger/PingSource delivers to the object serving.go
// reconciles, not to a copied address.
func eventingSinkValue(fn *miurav1alpha1.Function) map[string]interface{} {
	return map[string]interface{}{
		"ref": map[string]interface{}{
			"apiVersion": "serving.knative.dev/v1",
			"kind":       "Service",
			"name":       fn.Name,
			"namespace":  fn.Namespace,
		},
	}
}

func eventingSpec(t *testing.T, obj *unstructured.Unstructured) map[string]interface{} {
	t.Helper()
	spec, found, err := unstructured.NestedMap(obj.Object, "spec")
	if err != nil || !found {
		t.Fatalf("read spec of %s %s: found=%v err=%v", obj.GetKind(), obj.GetName(), found, err)
	}
	return spec
}

// TestEventTriggerName pins the naming rule from docs/function.md
// ("<name>-trigger-<hash8>") and, more importantly, what may and may not change
// the hash: the filter's key order and a JSON round trip may not (the name is the
// child's identity, so either one would rewrite every Trigger on every reconcile),
// while a different broker or filter value must.
func TestEventTriggerName(t *testing.T) {
	fn := testFunction("hello", "team-a")
	entry := miurav1alpha1.EventTrigger{
		Broker: "default",
		Filter: map[string]string{"type": "com.example.tick", "source": "/scheduler"},
	}

	name := eventTriggerName(fn, entry)
	if name != eventTriggerName(fn, entry) {
		t.Fatalf("eventTriggerName() is not deterministic for the same entry")
	}
	if want := "hello-trigger-"; name[:len(want)] != want {
		t.Errorf("eventTriggerName() = %q, want the %q prefix", name, want)
	}
	hash := name[len("hello-trigger-"):]
	if len(hash) != eventingNameHashLength {
		t.Errorf("hash %q is %d characters, want %d", hash, len(hash), eventingNameHashLength)
	}
	if name != "hello-trigger-"+eventTriggerHash(entry) {
		t.Errorf("eventTriggerName() = %q, want it to carry eventTriggerHash()", name)
	}

	// Map iteration order is randomized in Go, so re-deriving from an equal map
	// with a different insertion order is a real check that the hash is key-sorted.
	reordered := miurav1alpha1.EventTrigger{
		Broker: "default",
		Filter: map[string]string{"source": "/scheduler", "type": "com.example.tick"},
	}
	if got, want := eventTriggerName(fn, reordered), name; got != want {
		t.Errorf("eventTriggerName() for a reordered filter = %q, want %q", got, want)
	}

	// A round trip through JSON is what an entry read back from the API server
	// has been through; it must not rename the child.
	roundTripped := roundTripEventTrigger(t, entry)
	if got := eventTriggerName(fn, roundTripped); got != name {
		t.Errorf("eventTriggerName() after a JSON round trip = %q, want %q", got, name)
	}

	for _, tc := range []struct {
		name  string
		entry miurav1alpha1.EventTrigger
	}{
		{
			name:  "another broker",
			entry: miurav1alpha1.EventTrigger{Broker: "other", Filter: entry.Filter},
		},
		{
			name:  "another filter value",
			entry: miurav1alpha1.EventTrigger{Broker: "default", Filter: map[string]string{"type": "com.example.tock", "source": "/scheduler"}},
		},
		{
			name:  "an extra filter attribute",
			entry: miurav1alpha1.EventTrigger{Broker: "default", Filter: map[string]string{"type": "com.example.tick", "source": "/scheduler", "subject": "x"}},
		},
		{
			name:  "no filter",
			entry: miurav1alpha1.EventTrigger{Broker: "default"},
		},
	} {
		if got := eventTriggerName(fn, tc.entry); got == name {
			t.Errorf("%s: eventTriggerName() = %q, which collides with the base entry", tc.name, got)
		}
	}
}

// TestEventPingSourceName covers the same identity rules for a schedule entry,
// whose hash is `cron` + `data` only: docs/function.md's derivation.
func TestEventPingSourceName(t *testing.T) {
	fn := testFunction("hello", "team-a")
	entry := miurav1alpha1.ScheduleTrigger{
		Cron:        "*/2 * * * *",
		Data:        `{"tick":true}`,
		ContentType: "application/json",
		Timezone:    "Europe/Berlin",
	}

	name := eventPingSourceName(fn, entry)
	if name != eventPingSourceName(fn, entry) {
		t.Fatalf("eventPingSourceName() is not deterministic for the same entry")
	}
	if want := "hello-pingsource-"; name[:len(want)] != want {
		t.Errorf("eventPingSourceName() = %q, want the %q prefix", name, want)
	}
	if len(name) > 63 {
		t.Errorf("eventPingSourceName() = %q is %d characters, outside the 63-character DNS-label limit", name, len(name))
	}

	if got := eventPingSourceName(fn, roundTripScheduleTrigger(t, entry)); got != name {
		t.Errorf("eventPingSourceName() after a JSON round trip = %q, want %q", got, name)
	}

	// Delivery options are not part of the identity: they change the PingSource's
	// spec, not which schedule it is.
	deliveryOnly := entry
	deliveryOnly.Timezone = "UTC"
	deliveryOnly.ContentType = "text/plain"
	if got := eventPingSourceName(fn, deliveryOnly); got != name {
		t.Errorf("eventPingSourceName() for a delivery-option change = %q, want %q", got, name)
	}

	for _, tc := range []struct {
		name  string
		entry miurav1alpha1.ScheduleTrigger
	}{
		{name: "another cron", entry: miurav1alpha1.ScheduleTrigger{Cron: "*/5 * * * *", Data: entry.Data}},
		{name: "another data", entry: miurav1alpha1.ScheduleTrigger{Cron: entry.Cron, Data: `{"tick":false}`}},
	} {
		if got := eventPingSourceName(fn, tc.entry); got == name {
			t.Errorf("%s: eventPingSourceName() = %q, which collides with the base entry", tc.name, got)
		}
	}
}

// TestDesiredEventTrigger pins the Trigger's shape: broker by name, the filter as
// CloudEvents attributes (omitted entirely when there is none), the subscriber
// referencing the Function's Knative Service, the owner reference that deletes it
// with the Function, and the labels the sweep selects on.
func TestDesiredEventTrigger(t *testing.T) {
	fn := testFunction("hello", "team-a")
	fn.Spec.Triggers.Events = []miurav1alpha1.EventTrigger{{
		Broker: "default",
		Filter: map[string]string{"type": "com.example.tick"},
	}}

	desired, err := desiredEventTrigger(fn, fn.Spec.Triggers.Events[0])
	if err != nil {
		t.Fatalf("desiredEventTrigger: %v", err)
	}
	if got, want := desired.GroupVersionKind(), knativeTriggerGVK; got != want {
		t.Errorf("gvk = %v, want %v", got, want)
	}
	if got, want := desired.GetName(), eventTriggerName(fn, fn.Spec.Triggers.Events[0]); got != want {
		t.Errorf("name = %q, want %q", got, want)
	}
	if got, want := desired.GetNamespace(), fn.Namespace; got != want {
		t.Errorf("namespace = %q, want %q", got, want)
	}

	// The builder marks the object, and applying it to a live one must merge that
	// scheme in rather than replacing whatever else is there.
	if got := desired.GetLabels()[labelManaged]; got != labelManagedValue {
		t.Errorf("desired label %s = %q, want %q", labelManaged, got, labelManagedValue)
	}
	live := &unstructured.Unstructured{Object: map[string]interface{}{}}
	live.SetLabels(map[string]string{"someone-else": "keep"})
	if err := applyEventingChild(live, desired, fn, ownerReferenceTestScheme(t)); err != nil {
		t.Fatalf("applyEventingChild: %v", err)
	}
	wantLabels := map[string]string{
		labelManaged:           labelManagedValue,
		labelFunction:          "hello",
		labelFunctionNamespace: "team-a",
		"someone-else":         "keep",
	}
	if got := live.GetLabels(); !reflect.DeepEqual(got, wantLabels) {
		t.Errorf("labels = %v, want %v", got, wantLabels)
	}

	refs := live.GetOwnerReferences()
	if len(refs) != 1 {
		t.Fatalf("owner references = %v, want exactly one", refs)
	}
	ref := refs[0]
	if ref.APIVersion != "miura.io/v1alpha1" || ref.Kind != "Function" || ref.Name != fn.Name {
		t.Errorf("owner reference = %+v, want the Function it was built for", ref)
	}
	if ref.Controller == nil || !*ref.Controller {
		t.Errorf("owner reference = %+v, want controller=true", ref)
	}

	spec := eventingSpec(t, live)
	if got, want := spec["broker"], "default"; got != want {
		t.Errorf("spec.broker = %v, want %q", got, want)
	}
	if got, want := spec["subscriber"], eventingSinkValue(fn); !reflect.DeepEqual(got, want) {
		t.Errorf("spec.subscriber = %v, want %v", got, want)
	}
	wantFilter := map[string]interface{}{
		"attributes": map[string]interface{}{"type": "com.example.tick"},
	}
	if got := spec["filter"]; !reflect.DeepEqual(got, wantFilter) {
		t.Errorf("spec.filter = %v, want %v", got, wantFilter)
	}
}

// TestDesiredEventTriggerWithoutFilter pins the omission: an entry with no filter
// must produce no spec.filter at all, not an empty attributes map (which reads as
// "match nothing").
func TestDesiredEventTriggerWithoutFilter(t *testing.T) {
	fn := testFunction("hello", "team-a")
	desired, err := desiredEventTrigger(fn, miurav1alpha1.EventTrigger{Broker: "default"})
	if err != nil {
		t.Fatalf("desiredEventTrigger: %v", err)
	}
	spec := eventingSpec(t, desired)
	if _, found := spec["filter"]; found {
		t.Errorf("spec.filter is present for an entry with no filter: %v", spec["filter"])
	}
	if got, want := spec["broker"], "default"; got != want {
		t.Errorf("spec.broker = %v, want %q", got, want)
	}
}

// TestDesiredEventPingSource pins the schedule mapping and, in the minimal case,
// that nothing optional is rendered — contentType in particular must be absent
// rather than filled with Knative's default.
func TestDesiredEventPingSource(t *testing.T) {
	fn := testFunction("hello", "team-a")

	t.Run("every option set", func(t *testing.T) {
		entry := miurav1alpha1.ScheduleTrigger{
			Cron:        "*/2 * * * *",
			Data:        `{"tick":true}`,
			ContentType: "application/json",
			Timezone:    "Europe/Berlin",
		}
		desired, err := desiredEventPingSource(fn, entry)
		if err != nil {
			t.Fatalf("desiredEventPingSource: %v", err)
		}
		if got, want := desired.GroupVersionKind(), knativePingSourceGVK; got != want {
			t.Errorf("gvk = %v, want %v", got, want)
		}
		if got, want := desired.GetName(), eventPingSourceName(fn, entry); got != want {
			t.Errorf("name = %q, want %q", got, want)
		}
		if got, want := desired.GetLabels()[labelFunction], fn.Name; got != want {
			t.Errorf("label %s = %q, want %q", labelFunction, got, want)
		}

		want := map[string]interface{}{
			"schedule":    "*/2 * * * *",
			"data":        `{"tick":true}`,
			"contentType": "application/json",
			"timezone":    "Europe/Berlin",
			"sink":        eventingSinkValue(fn),
		}
		if got := eventingSpec(t, desired); !reflect.DeepEqual(got, want) {
			t.Errorf("spec = %v, want %v", got, want)
		}
	})

	t.Run("only the cron", func(t *testing.T) {
		entry := miurav1alpha1.ScheduleTrigger{Cron: "0 0 * * *"}
		desired, err := desiredEventPingSource(fn, entry)
		if err != nil {
			t.Fatalf("desiredEventPingSource: %v", err)
		}
		want := map[string]interface{}{
			"schedule": "0 0 * * *",
			"sink":     eventingSinkValue(fn),
		}
		got := eventingSpec(t, desired)
		if !reflect.DeepEqual(got, want) {
			t.Errorf("spec = %v, want %v (no empty data/timezone/contentType keys)", got, want)
		}
		if _, found := got["contentType"]; found {
			t.Errorf("spec.contentType is rendered from a default miura does not own")
		}
	})
}

// TestEventingChildIsStale pins the sweep's predicate: only a child labelled as
// this Function's, whose name is not in today's desired set, is deleted. A child
// of another Function in the same namespace is not this reconcile's to delete, and
// neither is an object without miura's labels.
func TestEventingChildIsStale(t *testing.T) {
	fn := testFunction("hello", "team-a")
	child := func(name string, labels map[string]string) *unstructured.Unstructured {
		obj := &unstructured.Unstructured{Object: map[string]interface{}{}}
		obj.SetName(name)
		obj.SetNamespace("team-a")
		obj.SetLabels(labels)
		return obj
	}
	labelledFor := func(name, namespace string) map[string]string {
		return map[string]string{
			labelManaged:           labelManagedValue,
			labelFunction:          name,
			labelFunctionNamespace: namespace,
		}
	}

	desired := map[string]struct{}{"hello-trigger-abc12345": {}}

	for _, tc := range []struct {
		name string
		obj  *unstructured.Unstructured
		want bool
	}{
		{
			name: "this Function's child that is no longer desired",
			obj:  child("hello-trigger-00000000", labelledFor("hello", "team-a")),
			want: true,
		},
		{
			name: "this Function's child that is still desired",
			obj:  child("hello-trigger-abc12345", labelledFor("hello", "team-a")),
			want: false,
		},
		{
			name: "another Function's child in the same namespace",
			obj:  child("other-trigger-00000000", labelledFor("other", "team-a")),
			want: false,
		},
		{
			name: "the same Function name in another namespace",
			obj:  child("hello-trigger-00000000", labelledFor("hello", "team-b")),
			want: false,
		},
		{
			name: "an unlabelled object",
			obj:  child("hello-trigger-00000000", nil),
			want: false,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := eventingChildIsStale(tc.obj, fn, desired); got != tc.want {
				t.Errorf("eventingChildIsStale() = %v, want %v", got, tc.want)
			}
		})
	}
}

// TestBrokerInjectionDecision pins all three cases of the namespace label rule:
// assert `enabled` when it is missing, do nothing when it already is, and override
// (loudly, with the previous value) anything else. The never-remove half is
// covered by the absence of a branch that removes it — there is nothing to test.
func TestBrokerInjectionDecision(t *testing.T) {
	for _, tc := range []struct {
		name         string
		labels       map[string]string
		wantPrevious string
		wantChange   brokerInjectionChange
	}{
		{
			name:         "no labels at all",
			labels:       nil,
			wantPrevious: "",
			wantChange:   brokerInjectionSet,
		},
		{
			name:         "label absent",
			labels:       map[string]string{"app": "x"},
			wantPrevious: "",
			wantChange:   brokerInjectionSet,
		},
		{
			name:         "label empty",
			labels:       map[string]string{knativeBrokerInjectionLabel: ""},
			wantPrevious: "",
			wantChange:   brokerInjectionSet,
		},
		{
			name:         "already enabled",
			labels:       map[string]string{knativeBrokerInjectionLabel: knativeBrokerInjectionEnabled},
			wantPrevious: knativeBrokerInjectionEnabled,
			wantChange:   brokerInjectionUnchanged,
		},
		{
			name:         "explicitly disabled is overridden",
			labels:       map[string]string{knativeBrokerInjectionLabel: "disabled"},
			wantPrevious: "disabled",
			wantChange:   brokerInjectionOverridden,
		},
		{
			name:         "an unrecognised value is overridden",
			labels:       map[string]string{knativeBrokerInjectionLabel: "Enabled"},
			wantPrevious: "Enabled",
			wantChange:   brokerInjectionOverridden,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			previous, change := brokerInjectionDecision(tc.labels)
			if previous != tc.wantPrevious || change != tc.wantChange {
				t.Errorf("brokerInjectionDecision() = (%q, %v), want (%q, %v)",
					previous, change, tc.wantPrevious, tc.wantChange)
			}
		})
	}
}

// TestEventingAPIsReady pins the gate that keeps this stage off Trigger/PingSource
// APIs: only an explicit EventingReady=True allows it, because only that says the
// eventing CRDs are being served.
func TestEventingAPIsReady(t *testing.T) {
	fn := testFunction("hello", "team-a")
	if eventingAPIsReady(fn) {
		t.Error("eventingAPIsReady() = true for a Function with no EventingReady condition")
	}

	fn.Status.Conditions = []metav1.Condition{{
		Type:   miurav1alpha1.ConditionEventingReady,
		Status: metav1.ConditionFalse,
		Reason: miurav1alpha1.ReasonPlatformInstalling,
	}}
	if eventingAPIsReady(fn) {
		t.Error("eventingAPIsReady() = true while EventingReady is False")
	}

	fn.Status.Conditions[0].Status = metav1.ConditionTrue
	if !eventingAPIsReady(fn) {
		t.Error("eventingAPIsReady() = false while EventingReady is True")
	}
}

// TestReconcileEventingDeliveryGatedOff drives the stage with a nil Client: on a
// Function whose eventing is not ready, nothing may be read, listed or written, so
// any API access panics here instead of reaching a cluster where those CRDs may
// not even be served.
func TestReconcileEventingDeliveryGatedOff(t *testing.T) {
	r := &FunctionReconciler{}
	fn := testFunction("hello", "team-a")
	fn.Spec.Triggers.Events = []miurav1alpha1.EventTrigger{{Broker: "default"}}
	fn.Spec.Triggers.Schedules = []miurav1alpha1.ScheduleTrigger{{Cron: "* * * * *"}}

	if err := r.reconcileEventingDelivery(context.Background(), fn); err != nil {
		t.Fatalf("reconcileEventingDelivery while EventingReady is unset: %v", err)
	}
}

// roundTripEventTrigger returns entry as it comes back from the API server, which
// is where the interesting cases live: map iteration order does not survive, and
// nothing about the stored entry may change the name it derives.
func roundTripEventTrigger(t *testing.T, entry miurav1alpha1.EventTrigger) miurav1alpha1.EventTrigger {
	t.Helper()
	raw, err := json.Marshal(entry)
	if err != nil {
		t.Fatalf("marshal event trigger: %v", err)
	}
	var out miurav1alpha1.EventTrigger
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("unmarshal event trigger: %v", err)
	}
	return out
}

// roundTripScheduleTrigger is roundTripEventTrigger for a schedule entry.
func roundTripScheduleTrigger(t *testing.T, entry miurav1alpha1.ScheduleTrigger) miurav1alpha1.ScheduleTrigger {
	t.Helper()
	raw, err := json.Marshal(entry)
	if err != nil {
		t.Fatalf("marshal schedule trigger: %v", err)
	}
	var out miurav1alpha1.ScheduleTrigger
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("unmarshal schedule trigger: %v", err)
	}
	return out
}
