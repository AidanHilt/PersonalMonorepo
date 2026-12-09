package controller

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// Builder-level tests for populateKnativeService, in the same style as
// gateway_test.go: no fake client, no cluster — just the pure data shaping
// that decides what the generated Knative Service carries. The interesting
// case here is the image pull Secret, which must follow build.go's
// effectivePushSecret resolver exactly (a build that can push but a runtime
// that cannot pull is precisely the ghcr 401 failure this attaches for).

func TestPopulateKnativeServiceImagePullSecrets(t *testing.T) {
	cases := []struct {
		name       string
		config     *config.Config
		pushSecret string // spec.build.pushSecretRef.name
		want       []interface{}
	}{
		{
			name:       "function-level push secret is attached as an image pull secret",
			config:     &config.Config{DefaultPushSecret: "operator-default-push"},
			pushSecret: "function-push",
			want:       []interface{}{map[string]interface{}{"name": "function-push"}},
		},
		{
			name:   "operator default push secret is attached when the Function sets none",
			config: &config.Config{DefaultPushSecret: "operator-default-push"},
			want:   []interface{}{map[string]interface{}{"name": "operator-default-push"}},
		},
		{
			name:   "no effective push secret leaves the field absent",
			config: &config.Config{},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := &FunctionReconciler{Config: tc.config}

			fn := testFunction("hello", "team-a")
			fn.Status.Image = "ghcr.io/example/hello@sha256:abc"
			if tc.pushSecret != "" {
				fn.Spec.Build.PushSecretRef = &corev1.LocalObjectReference{Name: tc.pushSecret}
			}

			svc := &unstructured.Unstructured{}
			svc.SetGroupVersionKind(knativeServiceGVK)
			if err := r.populateKnativeService(fn, svc); err != nil {
				t.Fatalf("populateKnativeService: %v", err)
			}

			got, found, err := unstructured.NestedSlice(svc.Object, "spec", "template", "spec", "imagePullSecrets")
			if err != nil {
				t.Fatalf("read spec.template.spec.imagePullSecrets: %v", err)
			}
			if tc.want == nil {
				if found {
					t.Fatalf("spec.template.spec.imagePullSecrets = %v, want the field absent", got)
				}
				return
			}
			if !found {
				t.Fatalf("spec.template.spec.imagePullSecrets absent, want %v", tc.want)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Errorf("spec.template.spec.imagePullSecrets = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestPopulateKnativeServiceImageDigest(t *testing.T) {
	r := &FunctionReconciler{Config: &config.Config{}}
	fn := testFunction("hello", "team-a")
	fn.Status.Image = "ghcr.io/example/hello@sha256:abc"

	svc := &unstructured.Unstructured{}
	svc.SetGroupVersionKind(knativeServiceGVK)
	if err := r.populateKnativeService(fn, svc); err != nil {
		t.Fatalf("populateKnativeService: %v", err)
	}

	containers, found, err := unstructured.NestedSlice(svc.Object, "spec", "template", "spec", "containers")
	if err != nil || !found || len(containers) != 1 {
		t.Fatalf("read spec.template.spec.containers: containers=%v found=%v err=%v", containers, found, err)
	}
	container, ok := containers[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.template.spec.containers[0] is %T, want map[string]interface{}", containers[0])
	}
	if got := container["image"]; got != fn.Status.Image {
		t.Errorf("container image = %v, want %q", got, fn.Status.Image)
	}
}

// TestApplyServingStatus covers what miura reports about routing now that it no
// longer authors the route: Routed mirrors the Knative Service's own RoutesReady
// condition and status.url mirrors its status.url (IMPLEMENTERS.md, "Knative
// platform ownership"). The cluster-local case keeps its old shape — no URL and
// no Routed condition — because a Function without triggers.http has no ingress.
func TestApplyServingStatus(t *testing.T) {
	withHTTP := func(name string) *miurav1alpha1.Function {
		fn := testFunction(name, "team-a")
		fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{}
		return fn
	}

	t.Run("routes ready mirrors the knative service url", func(t *testing.T) {
		fn := withHTTP("hello")
		svc := knativeServiceWithStatus(t, "hello", "team-a", `{
			"url": "http://hello.apps.example.internal",
			"conditions": [
				{"type": "Ready", "status": "True"},
				{"type": "RoutesReady", "status": "True"}
			]
		}`)

		applyServingStatus(fn, svc)

		if want := "http://hello.apps.example.internal"; fn.Status.URL != want {
			t.Errorf("status.url = %q, want %q", fn.Status.URL, want)
		}
		routed := findCondition(t, fn, miurav1alpha1.ConditionRouted)
		if routed.Status != metav1.ConditionTrue || routed.Reason != reasonRoutedConfigured {
			t.Errorf("Routed = %s/%s, want True/%s", routed.Status, routed.Reason, reasonRoutedConfigured)
		}
	})

	t.Run("not routes ready is a failed Routed", func(t *testing.T) {
		fn := withHTTP("hello")
		svc := knativeServiceWithStatus(t, "hello", "team-a", `{
			"conditions": [
				{"type": "RoutesReady", "status": "False", "reason": "IngressNotConfigured",
				 "message": "the ingress has not yet been configured"}
			]
		}`)

		applyServingStatus(fn, svc)

		routed := findCondition(t, fn, miurav1alpha1.ConditionRouted)
		if routed.Status != metav1.ConditionFalse || routed.Reason != reasonRoutedFailed {
			t.Errorf("Routed = %s/%s, want False/%s", routed.Status, routed.Reason, reasonRoutedFailed)
		}
		if !strings.Contains(routed.Message, "the ingress has not yet been configured") {
			t.Errorf("Routed message = %q, want the knative condition's message", routed.Message)
		}
	})

	t.Run("a service that has not reported yet is not routed", func(t *testing.T) {
		fn := withHTTP("hello")
		applyServingStatus(fn, knativeServiceWithStatus(t, "hello", "team-a", `{}`))

		routed := findCondition(t, fn, miurav1alpha1.ConditionRouted)
		if routed.Status != metav1.ConditionFalse || routed.Reason != reasonRoutedNotReady {
			t.Errorf("Routed = %s/%s, want False/%s", routed.Status, routed.Reason, reasonRoutedNotReady)
		}
		if fn.Status.URL != "" {
			t.Errorf("status.url = %q, want empty", fn.Status.URL)
		}
	})

	t.Run("no http trigger drops the url and the routed condition", func(t *testing.T) {
		fn := testFunction("hello", "team-a")
		fn.Status.URL = "http://stale.example.internal"
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:   miurav1alpha1.ConditionRouted,
			Status: metav1.ConditionTrue,
			Reason: reasonRoutedConfigured,
		})

		applyServingStatus(fn, knativeServiceWithStatus(t, "hello", "team-a", `{"url": "http://hello.team-a.svc.cluster.local"}`))

		if fn.Status.URL != "" {
			t.Errorf("status.url = %q, want it cleared", fn.Status.URL)
		}
		if c := meta.FindStatusCondition(fn.Status.Conditions, miurav1alpha1.ConditionRouted); c != nil {
			t.Errorf("Routed condition still present: %+v", *c)
		}
	})
}

// knativeServiceWithStatus builds a Knative Service carrying statusJSON as its
// status, the shape the API server hands back after net-istio has reported on the
// ingress.
func knativeServiceWithStatus(t *testing.T, name, namespace, statusJSON string) *unstructured.Unstructured {
	t.Helper()
	svc := &unstructured.Unstructured{Object: map[string]interface{}{}}
	svc.SetGroupVersionKind(knativeServiceGVK)
	svc.SetName(name)
	svc.SetNamespace(namespace)
	status := map[string]interface{}{}
	if err := json.Unmarshal([]byte(statusJSON), &status); err != nil {
		t.Fatalf("unmarshal knative service status: %v", err)
	}
	svc.Object["status"] = status
	return svc
}

func findCondition(t *testing.T, fn *miurav1alpha1.Function, condType string) metav1.Condition {
	t.Helper()
	c := meta.FindStatusCondition(fn.Status.Conditions, condType)
	if c == nil {
		t.Fatalf("condition %s is absent, want it set: %+v", condType, fn.Status.Conditions)
	}
	return *c
}
