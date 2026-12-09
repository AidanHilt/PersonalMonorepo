package controller

import (
	"encoding/json"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// Builder- and decision-level tests for domainmapping.go, in the same style
// as gateway_test.go: no fake client, no cluster — just the pure functions
// that decide whether a Function's custom host gets a DomainMapping, what the
// mapping carries, and how the mapping's state folds into the Routed
// condition and status.url. The reconcile loop's CreateOrUpdate/List/Delete
// wiring is deliberately not exercised here (the repo has no fake-client test
// harness); the interesting parts — the predicate and the status fold — are
// pure data.

// TestDomainMappingHost pins the predicate that decides whether a Function's
// effective hostname needs a DomainMapping: mapping only when
// triggers.http.hostname is set AND differs from the route host net-istio
// derives (<name>.<--default-domain>). With --default-domain empty there is
// no derived external host at all, so ANY hostname needs a mapping.
func TestDomainMappingHost(t *testing.T) {
	cases := []struct {
		name          string
		defaultDomain string
		hostname      string // spec.triggers.http.hostname
		wantHost      string
		wantNeeded    bool
	}{
		{
			name:          "an override equal to the derived host needs no mapping",
			defaultDomain: "apps.example.internal",
			hostname:      "hello.apps.example.internal",
		},
		{
			name:          "a different override needs a mapping",
			defaultDomain: "apps.example.internal",
			hostname:      "hello.api.api.example.internal",
			wantHost:      "hello.api.api.example.internal",
			wantNeeded:    true,
		},
		{
			name:       "any hostname needs a mapping when no default domain is configured",
			hostname:   "hello.apps.example.internal",
			wantHost:   "hello.apps.example.internal",
			wantNeeded: true,
		},
		{
			name:          "a function without a hostname override needs no mapping",
			defaultDomain: "apps.example.internal",
		},
		{
			name: "a function without triggers.http needs no mapping",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := &FunctionReconciler{Config: &config.Config{DefaultDomain: tc.defaultDomain}}

			fn := testFunction("hello", "team-a")
			if tc.hostname != "" || tc.defaultDomain != "" {
				// A Function with an HTTP trigger (and the hostname it names)
				// is the only predicate input; the last two cases leave
				// triggers.http nil or its hostname unset entirely.
				fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{
					Hostname: tc.hostname,
					Auth:     miurav1alpha1.AuthSpec{Mode: miurav1alpha1.AuthModeNone},
				}
			}

			gotHost, gotNeeded := r.domainMappingHost(fn)
			if gotNeeded != tc.wantNeeded {
				t.Fatalf("domainMappingHost needed = %v, want %v (host %q)", gotNeeded, tc.wantNeeded, gotHost)
			}
			if gotHost != tc.wantHost {
				t.Errorf("domainMappingHost host = %q, want %q", gotHost, tc.wantHost)
			}
		})
	}
}

// TestApplyDomainMapping pins the desired mapping's shape: its name is the
// hostname itself (a DomainMapping's name must BE the fqdn it serves), it is
// namespaced with the Function, its spec points at the Function's Knative
// Service by reference only, and the mutate carries the owner reference and
// the sweep's labels.
func TestApplyDomainMapping(t *testing.T) {
	fn := testFunction("hello", "team-a")
	fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{Hostname: "hello.api.api.example.internal"}

	host, needed := (&FunctionReconciler{Config: &config.Config{DefaultDomain: "apps.example.internal"}}).domainMappingHost(fn)
	if !needed {
		t.Fatalf("predicate says no mapping for %q, want one", fn.Spec.Triggers.HTTP.Hostname)
	}

	dm := &unstructured.Unstructured{}
	dm.SetGroupVersionKind(knativeDomainMappingGVK)
	dm.SetName(host)
	dm.SetNamespace(fn.Namespace)
	if err := applyDomainMapping(dm, fn, host, ownerReferenceTestScheme(t)); err != nil {
		t.Fatalf("applyDomainMapping: %v", err)
	}

	if got := dm.GetName(); got != host {
		t.Errorf("mapping name = %q, want the hostname itself %q", got, host)
	}
	if got := dm.GetNamespace(); got != fn.Namespace {
		t.Errorf("mapping namespace = %q, want the Function's %q", got, fn.Namespace)
	}

	hostname, _, err := unstructured.NestedString(dm.Object, "spec", "hostname")
	if err != nil || hostname != host {
		t.Errorf("spec.hostname = %q (err %v), want the hostname itself %q", hostname, err, host)
	}
	ref, found, err := unstructured.NestedMap(dm.Object, "spec", "ref")
	if err != nil || !found {
		t.Fatalf("spec.ref absent (err %v)", err)
	}
	// The reference is spelled out as literals on purpose — it must name the
	// object serving.go reconciles, not a copied address.
	wantRef := map[string]interface{}{
		"apiVersion": "serving.knative.dev/v1",
		"kind":       "Service",
		"name":       "hello",
		"namespace":  "team-a",
	}
	for key, want := range wantRef {
		if got := ref[key]; got != want {
			t.Errorf("spec.ref.%s = %v, want %v", key, got, want)
		}
	}

	labels := dm.GetLabels()
	if got := labels[labelManaged]; got != labelManagedValue {
		t.Errorf("label %s = %q, want %q", labelManaged, got, labelManagedValue)
	}
	if got := labels[labelFunction]; got != fn.Name {
		t.Errorf("label %s = %q, want %q", labelFunction, got, fn.Name)
	}
	if got := labels[labelFunctionNamespace]; got != fn.Namespace {
		t.Errorf("label %s = %q, want %q", labelFunctionNamespace, got, fn.Namespace)
	}

	owner := dm.GetOwnerReferences()
	if len(owner) != 1 {
		t.Fatalf("owner references = %+v, want exactly one", owner)
	}
	if owner[0].Name != fn.Name || owner[0].Kind != "Function" {
		t.Errorf("owner reference = %s/%s, want the Function %s", owner[0].Kind, owner[0].Name, fn.Name)
	}
}

// TestApplyDomainMappingStatus covers the fold that turns
// applyServingStatus's RoutesReady-only picture into the with-mapping
// picture: Routed requires BOTH the Service's RoutesReady and the mapping's
// own Ready, and status.url moves to the effective host once the mapping is
// Ready. The mapping-absent case is TestApplyServingStatus in
// serving_test.go (nothing here runs when no mapping is needed).
func TestApplyDomainMappingStatus(t *testing.T) {
	// servedBy puts fn into the state applyServingStatus leaves after a
	// RoutesReady-True Service: Routed True/Configured and the Service's URL.
	servedBy := func() *miurav1alpha1.Function {
		fn := testFunction("hello", "team-a")
		fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{Hostname: "hello.api.api.example.internal"}
		fn.Status.URL = "http://hello.apps.example.internal"
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionRouted,
			Status:             metav1.ConditionTrue,
			Reason:             reasonRoutedConfigured,
			ObservedGeneration: fn.Generation,
		})
		return fn
	}

	t.Run("a ready mapping moves status.url to the effective host", func(t *testing.T) {
		fn := servedBy()
		dm := domainMappingWithStatus(t, "hello.api.api.example.internal", "team-a", `{
			"conditions": [{"type": "Ready", "status": "True"}]
		}`)

		applyDomainMappingStatus(fn, dm)

		if want := "http://hello.api.api.example.internal"; fn.Status.URL != want {
			t.Errorf("status.url = %q, want the mapping host %q", fn.Status.URL, want)
		}
		routed := findCondition(t, fn, miurav1alpha1.ConditionRouted)
		if routed.Status != metav1.ConditionTrue || routed.Reason != reasonRoutedConfigured {
			t.Errorf("Routed = %s/%s, want it untouched by the ready mapping", routed.Status, routed.Reason)
		}
	})

	t.Run("a mapping that has not reported yet holds Routed at NotReady", func(t *testing.T) {
		fn := servedBy()
		applyDomainMappingStatus(fn, domainMappingWithStatus(t, "hello.api.api.example.internal", "team-a", `{}`))

		routed := findCondition(t, fn, miurav1alpha1.ConditionRouted)
		if routed.Status != metav1.ConditionFalse || routed.Reason != reasonRoutedNotReady {
			t.Errorf("Routed = %s/%s, want False/%s", routed.Status, routed.Reason, reasonRoutedNotReady)
		}
		if !strings.Contains(routed.Message, "hello.api.api.example.internal") {
			t.Errorf("Routed message = %q, want it to name the mapping", routed.Message)
		}
		// The mapping is not Ready, so the Service's URL is still the only
		// host known to serve anything.
		if want := "http://hello.apps.example.internal"; fn.Status.URL != want {
			t.Errorf("status.url = %q, want the service URL %q", fn.Status.URL, want)
		}
	})

	t.Run("a failing mapping reports Failed with the mapping's detail", func(t *testing.T) {
		fn := servedBy()
		dm := domainMappingWithStatus(t, "hello.api.api.example.internal", "team-a", `{
			"conditions": [{"type": "Ready", "status": "False", "reason": "ResolvedRefNotReady",
			 "message": "referenced kservice hello not found"}]
		}`)

		applyDomainMappingStatus(fn, dm)

		routed := findCondition(t, fn, miurav1alpha1.ConditionRouted)
		if routed.Status != metav1.ConditionFalse || routed.Reason != reasonRoutedFailed {
			t.Errorf("Routed = %s/%s, want False/%s", routed.Status, routed.Reason, reasonRoutedFailed)
		}
		if !strings.Contains(routed.Message, "referenced kservice hello not found") {
			t.Errorf("Routed message = %q, want the mapping's own detail", routed.Message)
		}
	})

	t.Run("a ready mapping does not override a failed RoutesReady", func(t *testing.T) {
		fn := servedBy()
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionRouted,
			Status:             metav1.ConditionFalse,
			Reason:             reasonRoutedFailed,
			Message:            "knative service routes are not ready",
			ObservedGeneration: fn.Generation,
		})
		dm := domainMappingWithStatus(t, "hello.api.api.example.internal", "team-a", `{
			"conditions": [{"type": "Ready", "status": "True"}]
		}`)

		applyDomainMappingStatus(fn, dm)

		routed := findCondition(t, fn, miurav1alpha1.ConditionRouted)
		if routed.Status != metav1.ConditionFalse || routed.Reason != reasonRoutedFailed {
			t.Errorf("Routed = %s/%s, want the RoutesReady failure kept", routed.Status, routed.Reason)
		}
		if want := "http://hello.api.api.example.internal"; fn.Status.URL != want {
			t.Errorf("status.url = %q, want the mapping host %q", fn.Status.URL, want)
		}
	})
}

// domainMappingWithStatus builds a DomainMapping carrying statusJSON as its
// status, the shape the API server hands back once Knative has reported on
// the mapping.
func domainMappingWithStatus(t *testing.T, name, namespace, statusJSON string) *unstructured.Unstructured {
	t.Helper()
	dm := &unstructured.Unstructured{Object: map[string]interface{}{}}
	dm.SetGroupVersionKind(knativeDomainMappingGVK)
	dm.SetName(name)
	dm.SetNamespace(namespace)
	status := map[string]interface{}{}
	if err := json.Unmarshal([]byte(statusJSON), &status); err != nil {
		t.Fatalf("unmarshal domainmapping status: %v", err)
	}
	dm.Object["status"] = status
	return dm
}
