package controller

import (
	"context"
	"reflect"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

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

	selector := map[string]string{"istio": "gateway"}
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
	selector := map[string]string{"istio": "gateway", "app": "istio-gateway"}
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

	rules, found, err := unstructured.NestedSlice(ap.Object, "spec", "rules")
	if err != nil || !found || len(rules) != 1 {
		t.Fatalf("read spec.rules: rules=%v found=%v err=%v", rules, found, err)
	}
	rule, ok := rules[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.rules[0] is %T, want map[string]interface{}", rules[0])
	}
	// Walk the one-element to[] list by hand: NestedField* only indexes
	// maps, so a nested-slice path cannot be expressed there.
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
	if want := []string{"hello.apps.example.internal"}; !reflect.DeepEqual(hosts, want) {
		t.Errorf("allowed hosts = %v, want %v", hosts, want)
	}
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
