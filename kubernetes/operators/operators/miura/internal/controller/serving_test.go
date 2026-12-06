package controller

import (
	"reflect"
	"testing"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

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
