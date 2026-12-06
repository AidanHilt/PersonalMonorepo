package controller

import (
	"context"
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/util/intstr"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// These are builder-level unit tests: they exercise the pure functions that
// shape the per-Function AuthorizationPolicy (miura's only remaining edge object
// since the Gateway and VirtualService were retired on 2026-12-12), plus the
// opt-out gate, without a fake client. The repo has no fake-client test harness
// (its test/ tree is hand-authored fixtures, not Go tests), and the interesting
// parts here — host derivation, label scheme, selector wiring — are pure data
// anyway. The gating test is the important one: with --ensure-function-gateway
// off, reconcileIngressPolicies must touch no client at all, which a nil Client
// proves.
//
// The tail of the file holds the pure-function tests for the Knative Service
// template drift helper (templateDrift, unstructured.go), for the guard's
// normalization of Knative's webhook-defaulted fields (stripWebhookDefaults,
// unstructured.go) and for the guard itself: see the comment above
// TestTemplateDrift.

func testFunction(name, namespace string) *miurav1alpha1.Function {
	return &miurav1alpha1.Function{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: namespace},
	}
}

func TestIngressPolicyName(t *testing.T) {
	fn := testFunction("hello", "team-a")
	if got, want := ingressPolicyName(fn), "miura-allow-hello-team-a"; got != want {
		t.Fatalf("ingressPolicyName() = %q, want %q", got, want)
	}
}

func TestPopulateAuthorizationPolicy(t *testing.T) {
	fn := testFunction("hello", "team-a")
	selector := map[string]string{"app": "istio-gateway", "istio": "ingressgateway"}
	ap := &unstructured.Unstructured{}
	ap.SetGroupVersionKind(istioAuthorizationPolicyGVK)

	if err := populateAuthorizationPolicy(ap, fn, "hello.apps.example.internal", selector); err != nil {
		t.Fatalf("populateAuthorizationPolicy: %v", err)
	}

	wantLabels := map[string]string{
		labelManaged:           labelManagedValue,
		labelFunction:          "hello",
		labelFunctionNamespace: "team-a",
		labelFunctionHost:      "hello.apps.example.internal",
	}
	for key, want := range wantLabels {
		if got := ap.GetLabels()[key]; got != want {
			t.Errorf("policy label %s = %q, want %q", key, got, want)
		}
	}

	action, _, _ := unstructured.NestedString(ap.Object, "spec", "action")
	if action != "ALLOW" {
		t.Errorf("spec.action = %q, want ALLOW", action)
	}

	gotSelector, found, err := unstructured.NestedStringMap(ap.Object, "spec", "selector", "matchLabels")
	if err != nil || !found {
		t.Fatalf("read spec.selector.matchLabels: found=%v err=%v", found, err)
	}
	if !reflect.DeepEqual(gotSelector, selector) {
		t.Errorf("spec.selector.matchLabels = %v, want %v", gotSelector, selector)
	}

	// Exactly one host is admitted: the external host the Function is served
	// under. The cluster-local loopback entry that used to sit beside it went away
	// with miura's own VirtualService (2026-12-12) — net-istio's external route
	// sends the public host straight to the revision Service, so nothing re-enters
	// these pods under the cluster-local host any more.
	wantHosts := []string{"hello.apps.example.internal"}
	if got := allowedHosts(t, ap); !reflect.DeepEqual(got, wantHosts) {
		t.Errorf("allowed hosts = %v, want %v", got, wantHosts)
	}
}

// allowedHosts reads spec.rules[0].to[0].operation.hosts out of a generated
// AuthorizationPolicy. It walks the lists by hand because NestedField* only
// indexes maps, so a nested-slice path cannot be expressed there.
func allowedHosts(t *testing.T, ap *unstructured.Unstructured) []string {
	t.Helper()
	rules, found, err := unstructured.NestedSlice(ap.Object, "spec", "rules")
	if err != nil || !found || len(rules) != 1 {
		t.Fatalf("read spec.rules: rules=%v found=%v err=%v", rules, found, err)
	}
	rule, ok := rules[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.rules[0] is %T, want map[string]interface{}", rules[0])
	}
	to, found, err := unstructured.NestedSlice(rule, "to")
	if err != nil || !found || len(to) != 1 {
		t.Fatalf("read spec.rules[0].to: to=%v found=%v err=%v", to, found, err)
	}
	match, ok := to[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.rules[0].to[0] is %T, want map[string]interface{}", to[0])
	}
	hosts, found, err := unstructured.NestedStringSlice(match, "operation", "hosts")
	if err != nil || !found {
		t.Fatalf("read spec.rules[0].to[0].operation.hosts: found=%v got=%v err=%v", found, hosts, err)
	}
	return hosts
}

func TestHTTPHost(t *testing.T) {
	r := &FunctionReconciler{Config: &config.Config{DefaultDomain: "apps.example.internal"}}

	fn := testFunction("hello", "team-a")
	if _, ok := r.httpHost(fn); ok {
		t.Fatal("httpHost reported an HTTP trigger for a Function without triggers.http")
	}

	fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{}
	if got, ok := r.httpHost(fn); !ok || got != "hello.apps.example.internal" {
		t.Errorf("httpHost() = %q, %v, want hello.apps.example.internal, true", got, ok)
	}

	fn.Spec.Triggers.HTTP.Hostname = "custom.example.com"
	if got, _ := r.httpHost(fn); got != "custom.example.com" {
		t.Errorf("httpHost() = %q, want custom.example.com", got)
	}
}

func TestUsesManagedGateway(t *testing.T) {
	r := &FunctionReconciler{Config: &config.Config{
		DefaultGatewayName:      "knative-ingress-gateway",
		DefaultGatewayNamespace: "istio-system",
	}}

	fn := testFunction("hello", "team-a")
	fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{}
	if !r.usesManagedGateway(fn) {
		t.Error("usesManagedGateway() = false for a Function with no gateway override")
	}

	fn.Spec.Triggers.HTTP.Gateway = &miurav1alpha1.GatewayRef{Name: "other-gateway"}
	if r.usesManagedGateway(fn) {
		t.Error("usesManagedGateway() = true for a Function overriding the gateway name")
	}

	fn.Spec.Triggers.HTTP.Gateway = &miurav1alpha1.GatewayRef{Namespace: "other-namespace"}
	if r.usesManagedGateway(fn) {
		t.Error("usesManagedGateway() = true for a Function overriding the gateway namespace")
	}
}

func TestReconcileIngressPoliciesGatedOff(t *testing.T) {
	// A nil Client proves the opt-out path performs no API access at all:
	// any Get/List/Create would panic here.
	r := &FunctionReconciler{Config: &config.Config{EnsureFunctionGateway: false}}
	fn := testFunction("hello", "team-a")
	fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{}

	if err := r.reconcileIngressPolicies(context.Background(), fn); err != nil {
		t.Fatalf("reconcileIngressPolicies with --ensure-function-gateway=false: %v", err)
	}
}

// These are pure-function tests for the template drift helper (templateDrift,
// unstructured.go). The point of the helper is that its verdict decides
// whether miura writes spec.template at all, so it has to be exactly as
// forgiving as the API server about representation (numbers that survive a
// JSON round trip must not read as drift) and exactly as strict as Knative
// about content.

func TestTemplateDrift(t *testing.T) {
	container := func(extra map[string]interface{}) map[string]interface{} {
		c := map[string]interface{}{
			"image": "registry.example/team/fn@sha256:abc",
			"ports": []interface{}{map[string]interface{}{"containerPort": int64(8080)}},
		}
		for key, value := range extra {
			c[key] = value
		}
		return c
	}
	template := func(container map[string]interface{}) map[string]interface{} {
		return map[string]interface{}{
			"spec": map[string]interface{}{
				"containers": []interface{}{container},
			},
		}
	}

	cases := []struct {
		name    string
		desired map[string]interface{}
		live    map[string]interface{}
		want    []string
	}{
		{
			name:    "identical templates do not drift",
			desired: template(container(nil)),
			live:    template(container(nil)),
			want:    nil,
		},
		{
			name:    "added field is named by its path",
			desired: template(container(map[string]interface{}{"imagePullSecrets": []interface{}{map[string]interface{}{"name": "regcred"}}})),
			live:    template(container(nil)),
			want:    []string{"spec.template.spec.containers[0].imagePullSecrets (added)"},
		},
		{
			name:    "removed field is named by its path",
			desired: template(container(nil)),
			live:    template(container(map[string]interface{}{"terminationMessagePolicy": "File"})),
			want:    []string{"spec.template.spec.containers[0].terminationMessagePolicy (removed)"},
		},
		{
			name:    "changed scalar is named by its path",
			desired: template(container(map[string]interface{}{"image": "registry.example/team/fn@sha256:def"})),
			live:    template(container(nil)),
			want:    []string{"spec.template.spec.containers[0].image (changed)"},
		},
		{
			name: "changed annotation is named by key",
			desired: map[string]interface{}{
				"metadata": map[string]interface{}{
					"annotations": map[string]interface{}{knativeMaxScaleAnnotation: "3"},
				},
				"spec": map[string]interface{}{"containers": []interface{}{container(nil)}},
			},
			live: map[string]interface{}{
				"metadata": map[string]interface{}{
					"annotations": map[string]interface{}{knativeMaxScaleAnnotation: "10"},
				},
				"spec": map[string]interface{}{"containers": []interface{}{container(nil)}},
			},
			want: []string{"spec.template.metadata.annotations.autoscaling.knative.dev/max-scale (changed)"},
		},
		{
			name:    "slice length mismatch is reported once, on the slice",
			desired: template(map[string]interface{}{"env": []interface{}{map[string]interface{}{"name": "A", "value": "1"}}}),
			live:    template(container(nil)),
			want:    []string{"spec.template.spec.containers[0].env (changed: 1 != 0 entries)"},
		},
		{
			name:    "a container where the live side has a scalar is drift",
			desired: template(container(nil)),
			live:    map[string]interface{}{"spec": map[string]interface{}{"containers": "garbage"}},
			want:    []string{"spec.template.spec.containers (changed)"},
		},
		{
			name:    "numeric representation is not drift",
			desired: template(container(map[string]interface{}{"timeoutSeconds": int64(300)})),
			live:    template(container(map[string]interface{}{"timeoutSeconds": float64(300)})),
			want:    nil,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := templateDrift(tc.desired, tc.live)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("templateDrift() = %v, want %v", got, tc.want)
			}
		})
	}
}

// TestTemplateDriftAfterJSONRoundTrip guards the numeric normalization with
// the real thing: a template assembled by populateKnativeService, read back
// the way the API server hands it over (integers as int64) and the way
// toJSONValue hands its own values over (integers as float64). Nothing in
// that comparison may read as drift, or the guard would rewrite the template
// and mint a Revision on every single reconcile — the churn it exists to
// prevent.
func TestTemplateDriftAfterJSONRoundTrip(t *testing.T) {
	fn := testFunction("hello", "team-a")
	fn.Status.Image = "registry.example/team/fn@sha256:abc"
	fn.Spec.Runtime.Port = 8080
	fn.Spec.Runtime.Env = []corev1.EnvVar{{Name: "GREETING", Value: "hi"}}
	fn.Spec.Runtime.Resources = corev1.ResourceRequirements{
		Limits: corev1.ResourceList{corev1.ResourceCPU: resource.MustParse("500m")},
	}
	concurrency := int32(10)
	fn.Spec.Runtime.Concurrency = &concurrency
	timeout := metav1.Duration{Duration: 5 * time.Minute}
	fn.Spec.Runtime.Timeout = &timeout
	fn.Spec.Runtime.Probes = &miurav1alpha1.RuntimeProbes{
		Readiness: &corev1.Probe{
			ProbeHandler: corev1.ProbeHandler{
				HTTPGet: &corev1.HTTPGetAction{Path: "/healthz", Port: intstr.FromInt32(8080)},
			},
			InitialDelaySeconds: 3,
			PeriodSeconds:       10,
		},
	}

	r := &FunctionReconciler{Config: &config.Config{DefaultMaxScale: 3}}
	svc := &unstructured.Unstructured{Object: map[string]interface{}{}}
	if err := r.populateKnativeService(fn, svc); err != nil {
		t.Fatalf("populateKnativeService() = %v", err)
	}
	desired, found, err := unstructured.NestedMap(svc.Object, "spec", "template")
	if err != nil || !found {
		t.Fatalf("desired template missing: found=%v err=%v", found, err)
	}

	// Exactly the same tree handed back through a JSON round trip, which is
	// what turns every integer into a float64 — on the desired side via
	// toJSONValue (unstructured.go), on the live side via any client-side
	// re-encode. Nothing in that comparison may read as drift.
	live := roundTripThroughJSON(t, desired)
	if got := templateDrift(desired, live); len(got) != 0 {
		t.Fatalf("templateDrift() after JSON round trip = %v, want none", got)
	}

	liveFromServer := map[string]interface{}{}
	if err := json.Unmarshal([]byte(`{"metadata":{"annotations":{"autoscaling.knative.dev/max-scale":"3"}},"spec":{"containers":[{"image":"registry.example/team/fn@sha256:abc","ports":[{"containerPort":8080}],"env":[{"name":"GREETING","value":"hi"}],"resources":{"limits":{"cpu":"500m"}},"readinessProbe":{"httpGet":{"path":"/healthz","port":8080},"initialDelaySeconds":3,"periodSeconds":10}}],"containerConcurrency":10,"timeoutSeconds":300}}`), &liveFromServer); err != nil {
		t.Fatalf("unmarshal live template: %v", err)
	}
	if got := templateDrift(desired, liveFromServer); len(got) != 0 {
		t.Fatalf("templateDrift() against API-shaped live template = %v, want none", got)
	}
}

// TestStripWebhookDefaults pins both halves of the pre-comparison
// normalization: the fields Knative's Serving webhook defaults into the stored
// template are invisible to templateDrift, and everything else — including a
// field whose live value only *looks* like a defaulted one — is still drift.
// Over-ignoring is the dangerous direction: it would silently stop miura from
// applying a removal the user asked for.
func TestStripWebhookDefaults(t *testing.T) {
	fn := testFunction("hello", "team-a")
	fn.Status.Image = "registry.example/team/fn@sha256:abc"
	desired := desiredKnativeTemplate(t, fn, &config.Config{DefaultMaxScale: 3})

	// What the API server hands back for a template miura wrote for a Function
	// that sets none of the optional runtime fields: the webhook's defaults, at
	// exactly the values reported in the 2026-12-06 drift log.
	const webhookDefaultedLive = `{
		"metadata": {"annotations": {"autoscaling.knative.dev/max-scale": "3"}},
		"spec": {
			"containerConcurrency": 0,
			"timeoutSeconds": 300,
			"enableServiceLinks": false,
			"containers": [{
				"name": "user-container",
				"image": "registry.example/team/fn@sha256:abc",
				"ports": [{"containerPort": 8080, "protocol": "TCP"}],
				"resources": {},
				"readinessProbe": {"successThreshold": 1, "tcpSocket": {"port": 0}}
			}]
		}
	}`

	cases := []struct {
		name string
		live string
		want []string
	}{
		{
			name: "every webhook default is invisible",
			live: webhookDefaultedLive,
			want: nil,
		},
		{
			name: "a user-set value still reads as changed",
			live: `{
				"metadata": {"annotations": {"autoscaling.knative.dev/max-scale": "3"}},
				"spec": {
					"containerConcurrency": 0,
					"containers": [{
						"name": "user-container",
						"image": "registry.example/team/fn@sha256:old",
						"ports": [{"containerPort": 8080, "protocol": "TCP"}],
						"resources": {}
					}]
				}
			}`,
			want: []string{"spec.template.spec.containers[0].image (changed)"},
		},
		{
			name: "a non-default timeout is still a removal",
			live: `{
				"metadata": {"annotations": {"autoscaling.knative.dev/max-scale": "3"}},
				"spec": {
					"containerConcurrency": 0,
					"timeoutSeconds": 600,
					"containers": [{
						"name": "user-container",
						"image": "registry.example/team/fn@sha256:abc",
						"ports": [{"containerPort": 8080, "protocol": "TCP"}],
						"resources": {}
					}]
				}
			}`,
			want: []string{"spec.template.spec.timeoutSeconds (removed)"},
		},
		{
			// The boolean counterpart of the case above, and the load-bearing
			// asymmetry of this table: miura never renders enableServiceLinks, so
			// a live true cannot be the webhook's filler — somebody else set it,
			// and the removal must still be written.
			name: "enableServiceLinks true is not the webhook's default and is still a removal",
			live: `{
				"metadata": {"annotations": {"autoscaling.knative.dev/max-scale": "3"}},
				"spec": {
					"containerConcurrency": 0,
					"timeoutSeconds": 300,
					"enableServiceLinks": true,
					"containers": [{
						"name": "user-container",
						"image": "registry.example/team/fn@sha256:abc",
						"ports": [{"containerPort": 8080, "protocol": "TCP"}],
						"resources": {}
					}]
				}
			}`,
			want: []string{"spec.template.spec.enableServiceLinks (removed)"},
		},
		{
			name: "a non-default readiness probe is still a removal",
			live: `{
				"metadata": {"annotations": {"autoscaling.knative.dev/max-scale": "3"}},
				"spec": {
					"containers": [{
						"image": "registry.example/team/fn@sha256:abc",
						"ports": [{"containerPort": 8080, "protocol": "TCP"}],
						"readinessProbe": {"httpGet": {"path": "/healthz", "port": 8080}}
					}]
				}
			}`,
			want: []string{"spec.template.spec.containers[0].readinessProbe (removed)"},
		},
		{
			name: "non-empty resources are still a removal",
			live: `{
				"metadata": {"annotations": {"autoscaling.knative.dev/max-scale": "3"}},
				"spec": {
					"containers": [{
						"image": "registry.example/team/fn@sha256:abc",
						"ports": [{"containerPort": 8080, "protocol": "TCP"}],
						"resources": {"limits": {"cpu": "500m"}}
					}]
				}
			}`,
			want: []string{"spec.template.spec.containers[0].resources (removed)"},
		},
		{
			name: "a container name other than the webhook's is still a removal",
			live: `{
				"metadata": {"annotations": {"autoscaling.knative.dev/max-scale": "3"}},
				"spec": {
					"containers": [{
						"name": "queue-sidecar",
						"image": "registry.example/team/fn@sha256:abc",
						"ports": [{"containerPort": 8080, "protocol": "TCP"}]
					}]
				}
			}`,
			want: []string{"spec.template.spec.containers[0].name (removed)"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			live := map[string]interface{}{}
			if err := json.Unmarshal([]byte(tc.live), &live); err != nil {
				t.Fatalf("unmarshal live template: %v", err)
			}
			stripWebhookDefaults(desired, live)
			if got := templateDrift(desired, live); !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("templateDrift() after stripWebhookDefaults() = %v, want %v", got, tc.want)
			}
		})
	}

	// The strip must also hold when the defaulted values arrive as int64
	// (straight from the API server, as the JSON literal above is unmarshalled)
	// and as float64 (a JSON round trip through any client-side re-encode).
	roundTripped := roundTripThroughJSON(t, func() map[string]interface{} {
		live := map[string]interface{}{}
		if err := json.Unmarshal([]byte(webhookDefaultedLive), &live); err != nil {
			t.Fatalf("unmarshal live template: %v", err)
		}
		return live
	}())
	stripWebhookDefaults(desired, roundTripped)
	if got := templateDrift(desired, roundTripped); len(got) != 0 {
		t.Fatalf("templateDrift() for float64-defaulted live template = %v, want none", got)
	}
}

// TestApplyKnativeServiceIgnoresWebhookDefaults is the guard's own behavior,
// not just the helper's: applying a webhook-defaulted live template must leave
// spec.template byte-for-byte as it was (no write means no new Revision), while
// a real spec change must still be written.
func TestApplyKnativeServiceIgnoresWebhookDefaults(t *testing.T) {
	r := &FunctionReconciler{Config: &config.Config{DefaultMaxScale: 3}}
	fn := testFunction("hello", "team-a")
	fn.Status.Image = "registry.example/team/fn@sha256:abc"

	// The live object: what miura wrote, defaulted by Knative's webhook (and
	// carrying int64s, as the API server hands them over).
	live := roundTripThroughJSON(t, desiredKnativeTemplate(t, fn, r.Config))
	applyWebhookDefaults(t, live)

	// enableServiceLinks is planted from the same table as the rest, and it is
	// the one that cost two Revisions per Function per controller deploy before
	// it was in that table, so pin that it is really there: the no-write
	// assertion below is what covers it.
	if enableServiceLinks, found, err := unstructured.NestedBool(live, "spec", "enableServiceLinks"); err != nil || !found || enableServiceLinks {
		t.Fatalf("applyWebhookDefaults planted spec.enableServiceLinks = %v (found=%v err=%v), want false", enableServiceLinks, found, err)
	}

	svc := &unstructured.Unstructured{Object: map[string]interface{}{
		"spec": map[string]interface{}{"template": live},
	}}
	if err := r.applyKnativeService(context.Background(), fn, svc); err != nil {
		t.Fatalf("applyKnativeService: %v", err)
	}
	got, found, err := unstructured.NestedMap(svc.Object, "spec", "template")
	if err != nil || !found {
		t.Fatalf("read spec.template after applyKnativeService: found=%v err=%v", found, err)
	}
	if !reflect.DeepEqual(got, live) {
		t.Fatalf("applyKnativeService rewrote a webhook-defaulted template (a new Revision):\n got  %v\n want %v", got, live)
	}

	// A change the Function's spec does explain must still reach the object.
	fn.Status.Image = "registry.example/team/fn@sha256:def"
	if err := r.applyKnativeService(context.Background(), fn, svc); err != nil {
		t.Fatalf("applyKnativeService after an image change: %v", err)
	}
	containers, found, err := unstructured.NestedSlice(svc.Object, "spec", "template", "spec", "containers")
	if err != nil || !found || len(containers) != 1 {
		t.Fatalf("read spec.template.spec.containers: containers=%v found=%v err=%v", containers, found, err)
	}
	container, ok := containers[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.template.spec.containers[0] is %T, want map[string]interface{}", containers[0])
	}
	if want := fn.Status.Image; container["image"] != want {
		t.Errorf("container image = %v, want %q (a real spec change was not written)", container["image"], want)
	}
}

// desiredKnativeTemplate is the template populateKnativeService produces for
// fn, which is what the guard compares the live template against.
func desiredKnativeTemplate(t *testing.T, fn *miurav1alpha1.Function, cfg *config.Config) map[string]interface{} {
	t.Helper()
	r := &FunctionReconciler{Config: cfg}
	svc := &unstructured.Unstructured{Object: map[string]interface{}{}}
	if err := r.populateKnativeService(fn, svc); err != nil {
		t.Fatalf("populateKnativeService: %v", err)
	}
	template, found, err := unstructured.NestedMap(svc.Object, "spec", "template")
	if err != nil || !found {
		t.Fatalf("read desired template: found=%v err=%v", found, err)
	}
	return template
}

// applyWebhookDefaults writes every field in knativeWebhookDefaults into
// template, at the paths those entries name ("*" meaning every element of the
// list there), producing the shape the API server stores after Knative's
// webhook has defaulted a template miura wrote. It reads the same table the
// strip reads, so a newly documented default is covered on both sides of the
// tests automatically.
func applyWebhookDefaults(t *testing.T, template map[string]interface{}) {
	t.Helper()
	for _, def := range knativeWebhookDefaults {
		applyWebhookDefault(t, template, def.path, def.value)
	}
}

func applyWebhookDefault(t *testing.T, node interface{}, path []string, value interface{}) {
	t.Helper()
	if len(path) == 0 {
		return
	}
	switch typed := node.(type) {
	case map[string]interface{}:
		if len(path) == 1 {
			// Deep-copy the table's value: one container per Function today, but
			// a shared map across list elements would be a trap.
			typed[path[0]] = runtime.DeepCopyJSONValue(value)
			return
		}
		applyWebhookDefault(t, typed[path[0]], path[1:], value)
	case []interface{}:
		for _, item := range typed {
			applyWebhookDefault(t, item, path[1:], value)
		}
	}
}

func roundTripThroughJSON(t *testing.T, value interface{}) map[string]interface{} {
	t.Helper()
	raw, err := json.Marshal(value)
	if err != nil {
		t.Fatalf("marshal template: %v", err)
	}
	out := map[string]interface{}{}
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("unmarshal template: %v", err)
	}
	return out
}

// --- Platform (KnativeServing/KnativeEventing ownership) ---------------------
//
// Builder-level tests for the Knative control plane miura owns (the platform
// section at the bottom of function_controller.go): the two CR shapes miura
// writes, the "only miura's fields on update" rule, and the derivation of
// PlatformReady/EventingReady from the knative-operator's own status. There is no
// fake-client harness in this repo (see the comment at the top of this file), so
// the load-bearing logic is deliberately in pure functions that can be exercised
// without a cluster: what miura asks the operator for, and how it reads back what
// the operator says.
//
// These tests belong beside the platform reconciler, not here; they live in this
// file because a new test file is invisible to the operators flake's git source
// filter until it is committed (see IMPLEMENTERS.md "Reconciler implementation").

func platformTestConfig() *config.Config {
	return &config.Config{
		KnativeServingNamespace: "miura-serving",
		KnativeServingName:      "miura-serving",
		KnativeServingVersion:   "1.21.1",
		EdgeGatewayService:      "istio-gateway.istio-system.svc.cluster.local",
		DefaultGatewaySelector:  "app=istio-gateway",
		DefaultDomain:           "apps.example.internal",
	}
}

func TestDesiredKnativeServing(t *testing.T) {
	cr, err := desiredKnativeServing(platformTestConfig())
	if err != nil {
		t.Fatalf("desiredKnativeServing: %v", err)
	}

	if got, want := cr.GroupVersionKind(), knativeServingGVK; got != want {
		t.Errorf("GVK = %v, want %v", got, want)
	}
	if got, want := cr.GetName(), "miura-serving"; got != want {
		t.Errorf("name = %q, want %q", got, want)
	}
	if got, want := cr.GetNamespace(), "miura-serving"; got != want {
		t.Errorf("namespace = %q, want %q", got, want)
	}
	if version, _, _ := unstructured.NestedString(cr.Object, "spec", "version"); version != "1.21.1" {
		t.Errorf("spec.version = %q, want 1.21.1", version)
	}

	// config-domain: the one entry that makes Knative mark Function ingresses
	// PUBLIC. Without it every route stays cluster-local (the live 2026-12-06
	// symptom this whole change exists to fix).
	domain, found, err := unstructured.NestedStringMap(cr.Object, "spec", "config", "domain")
	if err != nil || !found {
		t.Fatalf("read spec.config.domain: found=%v err=%v", found, err)
	}
	if want := map[string]string{"apps.example.internal": ""}; !reflect.DeepEqual(domain, want) {
		t.Errorf("spec.config.domain = %v, want %v", domain, want)
	}

	// config-network: the flat "<name>.<domain>" URL shape.
	template, found, err := unstructured.NestedString(cr.Object, "spec", "config", "network", "domainTemplate")
	if err != nil || !found {
		t.Fatalf("read spec.config.network.domainTemplate: found=%v err=%v", found, err)
	}
	if want := "{{ .Name }}.{{ .Domain }}"; template != want {
		t.Errorf("spec.config.network.domainTemplate = %q, want %q", template, want)
	}

	// config-istio: the gateway key is "<serving-namespace>/<gateway-name>", i.e.
	// the instance's OWN namespace — miura-serving/knative-ingress-gateway, not the
	// knative-serving/... every Knative document shows.
	gateways, found, err := unstructured.NestedMap(cr.Object, "spec", "config", "istio", "gateways")
	if err != nil || !found {
		t.Fatalf("read spec.config.istio.gateways: found=%v err=%v", found, err)
	}
	if got, want := len(gateways), 1; got != want {
		t.Fatalf("spec.config.istio.gateways has %d entries, want %d: %v", got, want, gateways)
	}
	gateway, found := gateways["miura-serving/knative-ingress-gateway"]
	if !found {
		t.Fatalf("spec.config.istio.gateways keys = %v, want miura-serving/knative-ingress-gateway", keysOf(gateways))
	}
	gatewayMap, ok := gateway.(map[string]interface{})
	if !ok {
		t.Fatalf("gateway entry is %T, want map[string]interface{}", gateway)
	}
	selector, found, err := unstructured.NestedStringMap(gatewayMap, "gatewaySelector")
	if err != nil || !found {
		t.Fatalf("read gatewaySelector: found=%v err=%v", found, err)
	}
	if want := map[string]string{"app": "istio-gateway"}; !reflect.DeepEqual(selector, want) {
		t.Errorf("gatewaySelector = %v, want %v", selector, want)
	}
	serviceName, found, err := unstructured.NestedString(gatewayMap, "serviceName")
	if err != nil || !found {
		t.Fatalf("read serviceName: found=%v err=%v", found, err)
	}
	if want := "istio-gateway.istio-system.svc.cluster.local"; serviceName != want {
		t.Errorf("serviceName = %q, want %q", serviceName, want)
	}
}

// TestDesiredKnativeServingWithoutDomain pins that an unset --default-domain
// omits config-domain rather than writing an empty domain, which is not a valid
// ConfigMap key and would leave the operator rejecting the CR.
func TestDesiredKnativeServingWithoutDomain(t *testing.T) {
	cfg := platformTestConfig()
	cfg.DefaultDomain = ""

	cr, err := desiredKnativeServing(cfg)
	if err != nil {
		t.Fatalf("desiredKnativeServing: %v", err)
	}
	if _, found, err := unstructured.NestedMap(cr.Object, "spec", "config", "domain"); err != nil || found {
		t.Errorf("spec.config.domain present with an empty --default-domain (found=%v err=%v), want it omitted", found, err)
	}
}

// TestDesiredKnativeServingInvalidSelector pins that a malformed
// --default-gateway-selector is an error rather than a gatewaySelector that
// selects every pod in the cluster.
func TestDesiredKnativeServingInvalidSelector(t *testing.T) {
	cfg := platformTestConfig()
	cfg.DefaultGatewaySelector = "istio"

	if _, err := desiredKnativeServing(cfg); err == nil {
		t.Fatal("desiredKnativeServing accepted an empty/ malformed gateway selector, want an error")
	}
}

func TestDesiredKnativeEventing(t *testing.T) {
	cr := desiredKnativeEventing(platformTestConfig())

	if got, want := cr.GroupVersionKind(), knativeEventingGVK; got != want {
		t.Errorf("GVK = %v, want %v", got, want)
	}
	if got, want := cr.GetName(), "miura-eventing"; got != want {
		t.Errorf("name = %q, want %q", got, want)
	}
	if got, want := cr.GetNamespace(), "miura-eventing"; got != want {
		t.Errorf("namespace = %q, want %q", got, want)
	}
	if version, _, _ := unstructured.NestedString(cr.Object, "spec", "version"); version != "1.21.1" {
		t.Errorf("spec.version = %q, want 1.21.1", version)
	}
}

// TestApplyKnativeServing is the single-writer rule, which is the one thing about
// owning a CR that can silently hurt: on create miura writes the whole spec, and
// on every later reconcile it re-asserts only spec.version and spec.config, so
// anything else somebody put on the instance (resources, pod templates, extra
// spec keys) survives a reconcile.
func TestApplyKnativeServing(t *testing.T) {
	desired, err := desiredKnativeServing(platformTestConfig())
	if err != nil {
		t.Fatalf("desiredKnativeServing: %v", err)
	}

	t.Run("create writes the whole spec", func(t *testing.T) {
		cr := &unstructured.Unstructured{Object: map[string]interface{}{}}
		cr.SetGroupVersionKind(knativeServingGVK)
		cr.SetName("miura-serving")
		cr.SetNamespace("miura-serving")

		if err := applyKnativeServing(cr, desired); err != nil {
			t.Fatalf("applyKnativeServing: %v", err)
		}
		version, _, _ := unstructured.NestedString(cr.Object, "spec", "version")
		if want := "1.21.1"; version != want {
			t.Errorf("spec.version = %q, want %q", version, want)
		}
		if _, found, err := unstructured.NestedMap(cr.Object, "spec", "config", "domain"); err != nil || !found {
			t.Errorf("spec.config.domain absent after a create (found=%v err=%v)", found, err)
		}
	})

	t.Run("update keeps fields miura does not own", func(t *testing.T) {
		// A live CR somebody has extended beyond what miura renders.
		cr := &unstructured.Unstructured{Object: map[string]interface{}{
			"metadata": map[string]interface{}{"resourceVersion": "42"},
			"spec": map[string]interface{}{
				"version": "1.20.0",
				"resources": []interface{}{
					map[string]interface{}{
						"container": map[string]interface{}{"name": "controller"},
					},
				},
				"config": map[string]interface{}{
					"domain": map[string]interface{}{"stale.example.internal": ""},
				},
			},
		}}
		cr.SetGroupVersionKind(knativeServingGVK)
		cr.SetName("miura-serving")
		cr.SetNamespace("miura-serving")

		if err := applyKnativeServing(cr, desired); err != nil {
			t.Fatalf("applyKnativeServing: %v", err)
		}

		// Owned fields are re-asserted.
		if version, _, _ := unstructured.NestedString(cr.Object, "spec", "version"); version != "1.21.1" {
			t.Errorf("spec.version = %q, want it updated to 1.21.1", version)
		}
		domain, found, err := unstructured.NestedStringMap(cr.Object, "spec", "config", "domain")
		if err != nil || !found {
			t.Fatalf("read spec.config.domain: found=%v err=%v", found, err)
		}
		if want := map[string]string{"apps.example.internal": ""}; !reflect.DeepEqual(domain, want) {
			t.Errorf("spec.config.domain = %v, want %v (a stale domain must be replaced, not merged)", domain, want)
		}

		// Everything else survives.
		resources, found, err := unstructured.NestedSlice(cr.Object, "spec", "resources")
		if err != nil || !found || len(resources) != 1 {
			t.Errorf("spec.resources = %v (found=%v err=%v), want somebody else's one entry preserved", resources, found, err)
		}
	})
}

// TestApplyKnativeEventing pins the same rule for the eventing CR, which miura
// only ever asserts a version on.
func TestApplyKnativeEventing(t *testing.T) {
	desired := desiredKnativeEventing(platformTestConfig())
	cr := &unstructured.Unstructured{Object: map[string]interface{}{
		"metadata": map[string]interface{}{"resourceVersion": "7"},
		"spec":     map[string]interface{}{"version": "1.20.0", "config": map[string]interface{}{"x": "y"}},
	}}
	cr.SetGroupVersionKind(knativeEventingGVK)

	if err := applyKnativeEventing(cr, desired); err != nil {
		t.Fatalf("applyKnativeEventing: %v", err)
	}
	if version, _, _ := unstructured.NestedString(cr.Object, "spec", "version"); version != "1.21.1" {
		t.Errorf("spec.version = %q, want 1.21.1", version)
	}
	if config, found, _ := unstructured.NestedStringMap(cr.Object, "spec", "config"); !found || config["x"] != "y" {
		t.Errorf("spec.config = %v (found=%v), want the untouched entry preserved", config, found)
	}
}

// TestOperatorInstallCondition pins the mapping from the knative-operator's own
// conditions onto miura's. Which operator condition is False is what tells a
// still-installing instance apart from a failed one, and DependenciesInstalled
// is the one that names knative 1.21.1 eventing's real failure on staging
// ("manifests of the target version are not available"), which is why it gets its
// own reason instead of being folded into InstallFailed.
func TestOperatorInstallCondition(t *testing.T) {
	const readyTrue = `[{"type":"Ready","status":"True","reason":"Deploying","message":"all good"},
		{"type":"InstallSucceeded","status":"True"},{"type":"DependenciesInstalled","status":"True"}]`
	const installFailed = `[{"type":"Ready","status":"False","reason":"InstallFailed"},
		{"type":"InstallSucceeded","status":"False","reason":"InstallFailed",
		 "message":"failed to install: manifest not found"},{"type":"DependenciesInstalled","status":"True"}]`
	const dependenciesMissing = `[{"type":"Ready","status":"False","reason":"DependencyMissing"},
		{"type":"InstallSucceeded","status":"True"},
		{"type":"DependenciesInstalled","status":"False","reason":"InstallFailed",
		 "message":"manifests of the target version 1.21.1 are not available to this release"}]`
	const deploying = `[{"type":"Ready","status":"Unknown","reason":"Deploying","message":"waiting for deployment"}]`

	cases := []struct {
		name        string
		conditions  string
		wantStatus  metav1.ConditionStatus
		wantReason  string
		wantContain string
	}{
		{
			name:       "ready instance",
			conditions: readyTrue,
			wantStatus: metav1.ConditionTrue,
			wantReason: miurav1alpha1.ReasonPlatformReady,
		},
		{
			name:        "install failure carries the operator's message",
			conditions:  installFailed,
			wantStatus:  metav1.ConditionFalse,
			wantReason:  miurav1alpha1.ReasonPlatformInstallFailed,
			wantContain: "failed to install: manifest not found",
		},
		{
			name:        "unavailable dependency manifests get their own reason",
			conditions:  dependenciesMissing,
			wantStatus:  metav1.ConditionFalse,
			wantReason:  miurav1alpha1.ReasonPlatformDependenciesNotInstalled,
			wantContain: "manifests of the target version 1.21.1 are not available",
		},
		{
			name:        "still deploying is installing, with the operator's message",
			conditions:  deploying,
			wantStatus:  metav1.ConditionFalse,
			wantReason:  miurav1alpha1.ReasonPlatformInstalling,
			wantContain: "waiting for deployment",
		},
		{
			name:       "a CR the operator has not touched yet is installing",
			conditions: "",
			wantStatus: metav1.ConditionFalse,
			wantReason: miurav1alpha1.ReasonPlatformInstalling,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cr := crWithConditions(t, knativeServingGVK, tc.conditions)
			cond := operatorInstallCondition(cr, miurav1alpha1.ConditionPlatformReady, 3)

			if cond.Type != miurav1alpha1.ConditionPlatformReady {
				t.Errorf("condition type = %q, want %q", cond.Type, miurav1alpha1.ConditionPlatformReady)
			}
			if cond.Status != tc.wantStatus {
				t.Errorf("condition status = %q, want %q", cond.Status, tc.wantStatus)
			}
			if cond.Reason != tc.wantReason {
				t.Errorf("condition reason = %q, want %q", cond.Reason, tc.wantReason)
			}
			if tc.wantContain != "" && !strings.Contains(cond.Message, tc.wantContain) {
				t.Errorf("condition message = %q, want it to contain %q", cond.Message, tc.wantContain)
			}
			if cond.ObservedGeneration != 3 {
				t.Errorf("observedGeneration = %d, want 3", cond.ObservedGeneration)
			}
		})
	}
}

// TestTriggersNeedEventing pins the gate for the lazy eventing install: nothing
// else in miura may install Knative Eventing, and a Function that asks for events
// or schedules must.
func TestTriggersNeedEventing(t *testing.T) {
	cases := []struct {
		name string
		spec miurav1alpha1.TriggersSpec
		want bool
	}{
		{
			name: "http only needs no eventing",
			spec: miurav1alpha1.TriggersSpec{HTTP: &miurav1alpha1.HTTPTrigger{}},
		},
		{
			name: "events need eventing",
			spec: miurav1alpha1.TriggersSpec{Events: []miurav1alpha1.EventTrigger{{Broker: "default"}}},
			want: true,
		},
		{
			name: "schedules need eventing",
			spec: miurav1alpha1.TriggersSpec{Schedules: []miurav1alpha1.ScheduleTrigger{{Cron: "0 2 * * *"}}},
			want: true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fn := testFunction("hello", "team-a")
			fn.Spec.Triggers = tc.spec
			if got := triggersNeedEventing(fn); got != tc.want {
				t.Errorf("triggersNeedEventing() = %v, want %v", got, tc.want)
			}
		})
	}
}

// TestPresentConditionTypes pins which conditions participate in Ready. Including
// a condition the reconciler never sets would wedge Ready at False forever (the
// reason AuthConfigured is excluded), so the always-present set is deliberately
// the conditions a reconcile past the paused check always writes.
func TestPresentConditionTypes(t *testing.T) {
	cases := []struct {
		name string
		spec miurav1alpha1.TriggersSpec
		want []string
	}{
		{
			name: "http only",
			spec: miurav1alpha1.TriggersSpec{HTTP: &miurav1alpha1.HTTPTrigger{}},
			want: []string{
				miurav1alpha1.ConditionSourceResolved,
				miurav1alpha1.ConditionBuilt,
				miurav1alpha1.ConditionPlatformReady,
				miurav1alpha1.ConditionRouted,
			},
		},
		{
			name: "events add EventingReady",
			spec: miurav1alpha1.TriggersSpec{
				HTTP:   &miurav1alpha1.HTTPTrigger{},
				Events: []miurav1alpha1.EventTrigger{{Broker: "default"}},
			},
			want: []string{
				miurav1alpha1.ConditionSourceResolved,
				miurav1alpha1.ConditionBuilt,
				miurav1alpha1.ConditionPlatformReady,
				miurav1alpha1.ConditionRouted,
				miurav1alpha1.ConditionEventingReady,
			},
		},
		{
			name: "no http trigger means no Routed",
			spec: miurav1alpha1.TriggersSpec{
				Schedules: []miurav1alpha1.ScheduleTrigger{{Cron: "0 2 * * *"}},
			},
			want: []string{
				miurav1alpha1.ConditionSourceResolved,
				miurav1alpha1.ConditionBuilt,
				miurav1alpha1.ConditionPlatformReady,
				miurav1alpha1.ConditionEventingReady,
			},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fn := testFunction("hello", "team-a")
			fn.Spec.Triggers = tc.spec
			if got := presentConditionTypes(fn); !reflect.DeepEqual(got, tc.want) {
				t.Errorf("presentConditionTypes() = %v, want %v", got, tc.want)
			}
		})
	}
}

// crWithConditions builds an operator.knative.dev CR carrying conditionsJSON
// (a JSON array of status conditions) as status.conditions, the way the API
// server hands them over.
func crWithConditions(t *testing.T, gvk schema.GroupVersionKind, conditionsJSON string) *unstructured.Unstructured {
	t.Helper()
	cr := &unstructured.Unstructured{Object: map[string]interface{}{}}
	cr.SetGroupVersionKind(gvk)
	cr.SetName("miura-serving")
	cr.SetNamespace("miura-serving")
	if conditionsJSON == "" {
		return cr
	}
	conditions := []interface{}{}
	if err := json.Unmarshal([]byte(conditionsJSON), &conditions); err != nil {
		t.Fatalf("unmarshal conditions: %v", err)
	}
	if err := unstructured.SetNestedSlice(cr.Object, conditions, "status", "conditions"); err != nil {
		t.Fatalf("set status.conditions: %v", err)
	}
	return cr
}

func keysOf(m map[string]interface{}) []string {
	keys := make([]string, 0, len(m))
	for key := range m {
		keys = append(keys, key)
	}
	return keys
}

// --- end Platform -------------------------------------------------------------
