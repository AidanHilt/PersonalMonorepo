package controller

import (
	"reflect"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

// These are builder-level unit tests, in the same spirit as gateway_test.go:
// populateVirtualService is pure data shaping, and the repo has no
// fake-client harness that would let the whole reconcile path be exercised.
// The load-bearing assertion is the route destination: it must be the
// Function's own cluster-local Knative Service host, never the
// knative-local-gateway hop (which has no backing workload when the operator
// owns only the shared edge gateway — empty Endpoints, 503; see routing.go).

func TestFunctionServiceHost(t *testing.T) {
	fn := testFunction("hello", "team-a")
	if got, want := functionServiceHost(fn), "hello.team-a.svc.cluster.local"; got != want {
		t.Fatalf("functionServiceHost() = %q, want %q", got, want)
	}
}

func TestPopulateVirtualService(t *testing.T) {
	fn := testFunction("hello", "team-a")
	vs := &unstructured.Unstructured{}
	vs.SetGroupVersionKind(istioVirtualServiceGVK)

	if err := populateVirtualService(vs, fn, "hello.apps.example.internal", "/api", "istio-system/knative-ingress-gateway"); err != nil {
		t.Fatalf("populateVirtualService: %v", err)
	}

	hosts, found, err := unstructured.NestedStringSlice(vs.Object, "spec", "hosts")
	if err != nil || !found {
		t.Fatalf("read spec.hosts: found=%v err=%v", found, err)
	}
	if want := []string{"hello.apps.example.internal"}; !reflect.DeepEqual(hosts, want) {
		t.Errorf("spec.hosts = %v, want %v", hosts, want)
	}

	gateways, found, err := unstructured.NestedStringSlice(vs.Object, "spec", "gateways")
	if err != nil || !found {
		t.Fatalf("read spec.gateways: found=%v err=%v", found, err)
	}
	if want := []string{"istio-system/knative-ingress-gateway"}; !reflect.DeepEqual(gateways, want) {
		t.Errorf("spec.gateways = %v, want %v", gateways, want)
	}

	httpRoutes, found, err := unstructured.NestedSlice(vs.Object, "spec", "http")
	if err != nil || !found || len(httpRoutes) != 1 {
		t.Fatalf("read spec.http: http=%v found=%v err=%v", httpRoutes, found, err)
	}
	httpRoute, ok := httpRoutes[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.http[0] is %T, want map[string]interface{}", httpRoutes[0])
	}

	matches, found, err := unstructured.NestedSlice(httpRoute, "match")
	if err != nil || !found || len(matches) != 1 {
		t.Fatalf("read spec.http[0].match: match=%v found=%v err=%v", matches, found, err)
	}
	match, ok := matches[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.http[0].match[0] is %T, want map[string]interface{}", matches[0])
	}
	prefix, found, err := unstructured.NestedString(match, "uri", "prefix")
	if err != nil || !found || prefix != "/api" {
		t.Errorf("spec.http[0].match[0].uri.prefix = %q (found=%v err=%v), want /api", prefix, found, err)
	}

	// Walk route[0] by hand: NestedField* only indexes maps, so a
	// nested-slice path cannot be expressed there.
	routes, found, err := unstructured.NestedSlice(httpRoute, "route")
	if err != nil || !found || len(routes) != 1 {
		t.Fatalf("read spec.http[0].route: route=%v found=%v err=%v", routes, found, err)
	}
	route, ok := routes[0].(map[string]interface{})
	if !ok {
		t.Fatalf("spec.http[0].route[0] is %T, want map[string]interface{}", routes[0])
	}

	destinationHost, found, err := unstructured.NestedString(route, "destination", "host")
	if err != nil || !found {
		t.Fatalf("read spec.http[0].route[0].destination.host: found=%v err=%v", found, err)
	}
	if want := "hello.team-a.svc.cluster.local"; destinationHost != want {
		t.Errorf("route destination host = %q, want the Function's own Knative Service %q", destinationHost, want)
	}
	destinationPort, found, err := unstructured.NestedInt64(route, "destination", "port", "number")
	if err != nil || !found || destinationPort != int64(functionServicePort) {
		t.Errorf("route destination port = %d (found=%v err=%v), want %d", destinationPort, found, err, functionServicePort)
	}

	hostHeader, found, err := unstructured.NestedString(route, "headers", "request", "set", "Host")
	if err != nil || !found {
		t.Fatalf("read spec.http[0].route[0].headers.request.set.Host: found=%v err=%v", found, err)
	}
	if hostHeader != destinationHost {
		t.Errorf("Host header rewrite = %q, want it to match the route destination %q", hostHeader, destinationHost)
	}
}
