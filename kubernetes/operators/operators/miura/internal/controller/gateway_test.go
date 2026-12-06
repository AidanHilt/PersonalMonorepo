package controller

import (
	"context"
	"encoding/json"
	"reflect"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/util/intstr"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// These are builder-level unit tests: they exercise the pure functions that
// shape the managed Gateway and the per-Function AuthorizationPolicy, plus
// the opt-out gate, without a fake client. The repo has no fake-client test
// harness (its test/ tree is hand-authored fixtures, not Go tests), and the
// interesting parts here — hosts derivation, label scheme, selector wiring —
// are pure data anyway. The gating test is the important one: with
// --ensure-function-gateway off, reconcileExternalAccess must touch no client
// at all, which a nil Client proves.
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

func TestGatewayHosts(t *testing.T) {
	cases := []struct {
		name   string
		domain string
		want   []interface{}
	}{
		{name: "wildcard over the default domain", domain: "apps.example.internal", want: []interface{}{"*.apps.example.internal"}},
		{name: "no default domain configured", domain: "", want: []interface{}{"*"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := gatewayHosts(tc.domain); !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("gatewayHosts(%q) = %v, want %v", tc.domain, got, tc.want)
			}
		})
	}
}

func TestIngressPolicyName(t *testing.T) {
	fn := testFunction("hello", "team-a")
	if got, want := ingressPolicyName(fn), "miura-allow-hello-team-a"; got != want {
		t.Fatalf("ingressPolicyName() = %q, want %q", got, want)
	}
}

func TestPopulateGateway(t *testing.T) {
	cfg := &config.Config{DefaultDomain: "apps.example.internal"}
	gw := &unstructured.Unstructured{}
	gw.SetGroupVersionKind(istioGatewayGVK)

	selector := map[string]string{"app": "istio-gateway"}
	if err := populateGateway(gw, cfg, selector); err != nil {
		t.Fatalf("populateGateway: %v", err)
	}

	if got := gw.GetLabels()[labelManaged]; got != labelManagedValue {
		t.Errorf("gateway label %s = %q, want %q", labelManaged, got, labelManagedValue)
	}

	gotSelector, found, err := unstructured.NestedStringMap(gw.Object, "spec", "selector")
	if err != nil || !found {
		t.Fatalf("read spec.selector: found=%v err=%v", found, err)
	}
	if !reflect.DeepEqual(gotSelector, selector) {
		t.Errorf("spec.selector = %v, want %v", gotSelector, selector)
	}

	servers, found, err := unstructured.NestedSlice(gw.Object, "spec", "servers")
	if err != nil || !found || len(servers) != 1 {
		t.Fatalf("read spec.servers: servers=%v found=%v err=%v", servers, found, err)
	}
	server, ok := servers[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.servers[0] is %T, want map[string]interface{}", servers[0])
	}

	port, found, err := unstructured.NestedInt64(server, "port", "number")
	if err != nil || !found || port != int64(gatewayHTTPPort) {
		t.Errorf("spec.servers[0].port.number = %d (found=%v err=%v), want %d", port, found, err, gatewayHTTPPort)
	}
	protocol, _, _ := unstructured.NestedString(server, "port", "protocol")
	if protocol != "HTTP" {
		t.Errorf("spec.servers[0].port.protocol = %q, want HTTP", protocol)
	}

	hosts, found, err := unstructured.NestedStringSlice(server, "hosts")
	if err != nil || !found {
		t.Fatalf("read spec.servers[0].hosts: found=%v err=%v", found, err)
	}
	if want := []string{"*.apps.example.internal"}; !reflect.DeepEqual(hosts, want) {
		t.Errorf("spec.servers[0].hosts = %v, want %v", hosts, want)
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

	// The external host the VirtualService matches on, plus the Function's own
	// cluster-local Knative Service host that same VirtualService rewrites Host
	// to — the loopback hop re-enters these pods and would otherwise be denied.
	wantHosts := []string{"hello.apps.example.internal", "hello.team-a.svc.cluster.local"}
	if got := allowedHosts(t, ap); !reflect.DeepEqual(got, wantHosts) {
		t.Errorf("allowed hosts = %v, want %v", got, wantHosts)
	}
}

// The internal host in an allow rule is the Function's own, derived in the
// Function's namespace rather than being some cluster-wide constant, and it is
// always present alongside the external host. Functions that route through a
// Gateway other than the managed one never reach this builder at all —
// reconcileExternalAccess deletes their policy instead, and TestUsesManagedGateway
// pins that predicate.
func TestPopulateAuthorizationPolicyInternalHost(t *testing.T) {
	fn := testFunction("report", "team-b")
	selector := map[string]string{"app": "istio-gateway"}
	ap := &unstructured.Unstructured{}
	ap.SetGroupVersionKind(istioAuthorizationPolicyGVK)

	if err := populateAuthorizationPolicy(ap, fn, "report.example.com", selector); err != nil {
		t.Fatalf("populateAuthorizationPolicy: %v", err)
	}

	if want := []string{"report.example.com", "report.team-b.svc.cluster.local"}; !reflect.DeepEqual(allowedHosts(t, ap), want) {
		t.Errorf("allowed hosts = %v, want %v", allowedHosts(t, ap), want)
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

func TestReconcileExternalAccessGatedOff(t *testing.T) {
	// A nil Client proves the opt-out path performs no API access at all:
	// any Get/List/Create would panic here.
	r := &FunctionReconciler{Config: &config.Config{EnsureFunctionGateway: false}}
	fn := testFunction("hello", "team-a")
	fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{}

	if err := r.reconcileExternalAccess(context.Background(), fn); err != nil {
		t.Fatalf("reconcileExternalAccess with --ensure-function-gateway=false: %v", err)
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
