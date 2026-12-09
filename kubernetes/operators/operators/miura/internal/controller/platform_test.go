package controller

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// --- Platform (KnativeServing/KnativeEventing ownership) ---------------------
//
// Builder-level tests for the Knative control plane miura owns (platform.go):
// the two CR shapes miura writes, the "only miura's fields on update" rule, and
// the derivation of PlatformReady/EventingReady from the knative-operator's own
// status. There is no fake-client harness in this repo (see the comment at the
// top of gateway_test.go), so the load-bearing logic is deliberately in pure
// functions that can be exercised without a cluster: what miura asks the
// operator for, and how it reads back what the operator says.
//
// The one thing this file borrows from gateway_test.go is testFunction, which is
// in the same package.

func platformTestConfig() *config.Config {
	return &config.Config{
		KnativeServingNamespace: "miura-serving",
		KnativeServingName:      "miura-serving",
		KnativeServingVersion:   "1.21.1",
		EdgeGatewayService:      "miura-gateway.miura-gateway.svc.cluster.local",
		DefaultGatewaySelector:  "app=miura-gateway",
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

	// config-istio: one external-gateways entry, which net-istio parses into the
	// single ingress Gateway it creates in the instance's OWN namespace (see
	// istioGatewayConfig). The value is a JSON string because config-istio's
	// data — like every other KnativeServing spec.config value — is the raw data
	// of a ConfigMap, so it can only hold strings. An entry carries only
	// name/namespace/service: net-istio 1.21 rejects a selector there and derives
	// the Gateway's from the backing Service, so a labelSelector key appearing at
	// all is an install failure, not a stylistic slip.
	externalGateways, found, err := unstructured.NestedString(cr.Object, "spec", "config", "istio", "external-gateways")
	if err != nil || !found {
		t.Fatalf("read spec.config.istio.external-gateways: found=%v err=%v", found, err)
	}
	var gateways []struct {
		Name      string `json:"name"`
		Namespace string `json:"namespace"`
		Service   string `json:"service"`
	}
	if err := json.Unmarshal([]byte(externalGateways), &gateways); err != nil {
		t.Fatalf("spec.config.istio.external-gateways = %q, want it to parse as net-istio's []Gateway: %v",
			externalGateways, err)
	}
	if got, want := len(gateways), 1; got != want {
		t.Fatalf("spec.config.istio.external-gateways has %d entries, want %d: %s", got, want, externalGateways)
	}
	gateway := gateways[0]
	if want := "knative-ingress-gateway"; gateway.Name != want {
		t.Errorf("external-gateways[0].name = %q, want %q", gateway.Name, want)
	}
	if want := "miura-serving"; gateway.Namespace != want {
		t.Errorf("external-gateways[0].namespace = %q, want %q (the instance's own namespace, not knative-serving)",
			gateway.Namespace, want)
	}
	if want := "miura-gateway.miura-gateway.svc.cluster.local"; gateway.Service != want {
		t.Errorf("external-gateways[0].service = %q, want %q", gateway.Service, want)
	}
	// Asserted on the rendered text, not just through the struct above: an extra
	// key would be dropped by that struct silently, and this one is fatal to the
	// install (net-istio's parseNewFormat: "exactly one external gateway with no
	// selector").
	if strings.Contains(externalGateways, "labelSelector") {
		t.Errorf("spec.config.istio.external-gateways = %q, want no labelSelector key: "+
			"net-istio derives the Gateway's selector from the backing Service", externalGateways)
	}

	// local-gateways is deliberately not written: net-istio's default local
	// gateway already lands on the shared edge workload (whose pod template
	// carries istio=ingressgateway), so a custom entry would only be a second
	// thing to keep in sync. The external gateway above is a different workload
	// since 2026-12-07 — the dedicated miura gateway — which is what keeps
	// miura's JWT objects off the edge that serves everything else.
	if localGateways, found, err := unstructured.NestedString(cr.Object, "spec", "config", "istio", "local-gateways"); err != nil || found {
		t.Errorf("spec.config.istio.local-gateways = %q (found=%v err=%v), want it omitted",
			localGateways, found, err)
	}
}

// TestDesiredKnativeServingWithoutDomain pins that an unset --default-domain
// omits config-domain rather than writing an empty domain, which is not a valid
// ConfigMap key and would leave the operator rejecting the CR. The istio entry
// is unaffected: the ingress gateway is needed whether or not miura serves a
// public domain.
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
	gateways, found, err := unstructured.NestedString(cr.Object, "spec", "config", "istio", "external-gateways")
	if err != nil || !found || gateways == "" {
		t.Errorf("spec.config.istio.external-gateways = %q (found=%v err=%v), want the gateway entry kept",
			gateways, found, err)
	}
}

// TestDesiredKnativeServingInvalidSelector pins that a malformed
// --default-gateway-selector is an error rather than a platform CR built with a
// selector nothing can parse. The flag is no longer an input to config-istio
// (net-istio derives the Gateway's selector from the Service), but it is still
// the selector the ALLOW AuthorizationPolicies use, so the platform path keeps
// validating it and the first reconcile after startup is where it fails.
func TestDesiredKnativeServingInvalidSelector(t *testing.T) {
	cfg := platformTestConfig()
	cfg.DefaultGatewaySelector = "istio"

	cr, err := desiredKnativeServing(cfg)
	if err == nil {
		t.Fatalf("desiredKnativeServing accepted an empty/ malformed gateway selector, want an error (got %v)", cr)
	}
}

func TestDesiredKnativeEventing(t *testing.T) {
	cr, err := desiredKnativeEventing(platformTestConfig())
	if err != nil {
		t.Fatalf("desiredKnativeEventing: %v", err)
	}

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

	// config-sugar: the namespace selector that makes the
	// eventing.knative.dev/injection: enabled label something the sugar controller
	// acts on. The shipped ConfigMap has no selector at all, and an absent selector
	// matches NO namespace — so this entry is what a labelled namespace needs in
	// order to get a Broker (live finding on staging, 2026-12-08). The value is a
	// string for the same reason every serving spec.config value is: it is written
	// verbatim as ConfigMap data.
	selector, found, err := unstructured.NestedString(cr.Object, "spec", "config", "sugar", "namespace-selector")
	if err != nil || !found {
		t.Fatalf("read spec.config.sugar.namespace-selector: found=%v err=%v", found, err)
	}
	if want := `{"matchExpressions":[{"key":"eventing.knative.dev/injection","operator":"In","values":["enabled"]}]}`; selector != want {
		t.Errorf("spec.config.sugar.namespace-selector = %q, want %q", selector, want)
	}
	// Parsed, not just compared as text, because this string is what eventing
	// hands to metav1.LabelSelectorAsSelector: invalid JSON here is a silently
	// inert selector, not a rejected CR.
	var parsed struct {
		MatchExpressions []struct {
			Key      string   `json:"key"`
			Operator string   `json:"operator"`
			Values   []string `json:"values"`
		} `json:"matchExpressions"`
	}
	if err := json.Unmarshal([]byte(selector), &parsed); err != nil {
		t.Fatalf("spec.config.sugar.namespace-selector does not parse as a metav1.LabelSelector: %v", err)
	}
	if got, want := len(parsed.MatchExpressions), 1; got != want {
		t.Fatalf("namespace-selector has %d matchExpressions, want %d: %s", got, want, selector)
	}
	if expression := parsed.MatchExpressions[0]; expression.Key != knativeBrokerInjectionLabel ||
		expression.Operator != "In" || len(expression.Values) != 1 ||
		expression.Values[0] != knativeBrokerInjectionEnabled {
		t.Errorf("namespace-selector matchExpressions[0] = %+v, want {%s In [%s]}",
			expression, knativeBrokerInjectionLabel, knativeBrokerInjectionEnabled)
	}

	// config-br-defaults: the default Broker template, with the channel
	// ConfigMap's namespace corrected to miura's own eventing namespace. The
	// operator's static manifest points at knative-eventing, which does not exist
	// under a dedicated instance — so a Broker created from the untouched default
	// would mis-resolve its channel (live finding on staging, 2026-12-08).
	//
	// The spec.config key is "br-defaults", not "br": the operator writes
	// spec.config[key] as the data of the ConfigMap named "config-<key>", so a
	// "br" entry looked for a config-br nothing ships and silently left
	// config-br-defaults at the operator's wrong default — every Broker then
	// failed ChannelTemplateFailed (live, 2026-12-08). "sugar" -> config-sugar in
	// the same test works by that same rule.
	brConfig, found, err := unstructured.NestedString(cr.Object, "spec", "config", "br-defaults", "default-br-config")
	if err != nil || !found {
		t.Fatalf("read spec.config.br-defaults.default-br-config: found=%v err=%v", found, err)
	}
	// Compared as the exact document, not parsed: the value is YAML the operator
	// writes as one ConfigMap data entry and eventing parses with its own schema,
	// so a line-for-line pin is both the strictest check and the one that needs no
	// YAML dependency in this module. The trailing newline is part of the shape.
	wantBR := "clusterDefault:\n" +
		"  apiVersion: v1\n" +
		"  brokerClass: MTChannelBasedBroker\n" +
		"  kind: ConfigMap\n" +
		"  name: config-br-default-channel\n" +
		"  namespace: miura-eventing\n"
	if brConfig != wantBR {
		t.Errorf("spec.config.br-defaults.default-br-config = %q, want %q", brConfig, wantBR)
	}
	// The operator's own block names namespace knative-eventing for the channel
	// ConfigMap, where nothing exists under a dedicated instance. Stated
	// separately from the exact pin so the reason a wrong namespace matters is in
	// the failure message.
	if strings.Contains(brConfig, "knative-eventing") {
		t.Errorf("spec.config.br-defaults.default-br-config = %q, want no reference to the operator's own namespaces: "+
			"eventing, and config-br-default-channel with it, is installed into miura-eventing", brConfig)
	}

	// Exactly those two ConfigMaps are asserted; anything else the operator
	// manages (config-features, ...) stays operator-managed.
	config, found, err := unstructured.NestedMap(cr.Object, "spec", "config")
	if err != nil || !found {
		t.Fatalf("read spec.config: found=%v err=%v", found, err)
	}
	if got, want := len(config), 2; got != want {
		t.Errorf("spec.config has %d keys (%v), want exactly %d: sugar and br-defaults", got, config, want)
	}
	// Named individually as well as counted, because a key the operator does not
	// turn into a ConfigMap is silently inert: "br" (a config-br no manifest
	// ships) left config-br-defaults at the operator's wrong default and every
	// Broker failed ChannelTemplateFailed on staging (2026-12-08). The rule is
	// that spec.config[key] lands in the ConfigMap named "config-<key>".
	for _, key := range []string{"sugar", "br-defaults"} {
		if _, ok := config[key]; !ok {
			t.Errorf("spec.config has no %q key (%v): spec.config[key] is written into the ConfigMap named config-<key>, so any other spelling is silently inert", key, config)
		}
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

// TestApplyKnativeEventing pins the same rule for the eventing CR: on create miura
// writes the whole spec, and on every later reconcile it re-asserts only
// spec.version and spec.config — so somebody else's extra spec keys survive, and
// miura's own two config entries cannot be quietly dropped or duplicated.
func TestApplyKnativeEventing(t *testing.T) {
	desired, err := desiredKnativeEventing(platformTestConfig())
	if err != nil {
		t.Fatalf("desiredKnativeEventing: %v", err)
	}

	t.Run("create writes the whole spec", func(t *testing.T) {
		cr := &unstructured.Unstructured{Object: map[string]interface{}{}}
		cr.SetGroupVersionKind(knativeEventingGVK)
		cr.SetName("miura-eventing")
		cr.SetNamespace("miura-eventing")

		if err := applyKnativeEventing(cr, desired); err != nil {
			t.Fatalf("applyKnativeEventing: %v", err)
		}
		if version, _, _ := unstructured.NestedString(cr.Object, "spec", "version"); version != "1.21.1" {
			t.Errorf("spec.version = %q, want 1.21.1", version)
		}
		if selector, found, err := unstructured.NestedString(cr.Object, "spec", "config", "sugar", "namespace-selector"); err != nil || !found || selector == "" {
			t.Errorf("spec.config.sugar.namespace-selector = %q (found=%v err=%v), want it written on a create",
				selector, found, err)
		}
	})

	t.Run("update asserts miura's fields and keeps the rest", func(t *testing.T) {
		// A live CR somebody has extended, carrying a stale version, a stale
		// selector, a config key miura does not render, and an extra spec key.
		cr := &unstructured.Unstructured{Object: map[string]interface{}{
			"metadata": map[string]interface{}{"resourceVersion": "7"},
			"spec": map[string]interface{}{
				"version": "1.20.0",
				"config": map[string]interface{}{
					"x":     "y",
					"sugar": map[string]interface{}{"namespace-selector": "stale"},
				},
				"resources": []interface{}{
					map[string]interface{}{
						"container": map[string]interface{}{"name": "controller"},
					},
				},
			},
		}}
		cr.SetGroupVersionKind(knativeEventingGVK)
		cr.SetName("miura-eventing")
		cr.SetNamespace("miura-eventing")

		if err := applyKnativeEventing(cr, desired); err != nil {
			t.Fatalf("applyKnativeEventing: %v", err)
		}

		// Owned fields are re-asserted, including a stale selector a previous
		// reconcile (or a hand edit) left behind.
		if version, _, _ := unstructured.NestedString(cr.Object, "spec", "version"); version != "1.21.1" {
			t.Errorf("spec.version = %q, want it updated to 1.21.1", version)
		}
		selector, found, err := unstructured.NestedString(cr.Object, "spec", "config", "sugar", "namespace-selector")
		if err != nil || !found {
			t.Fatalf("read spec.config.sugar.namespace-selector: found=%v err=%v", found, err)
		}
		if strings.Contains(selector, "stale") || !strings.Contains(selector, knativeBrokerInjectionLabel) {
			t.Errorf("spec.config.sugar.namespace-selector = %q, want miura's selector (not the stale one)", selector)
		}
		if brConfig, found, err := unstructured.NestedString(cr.Object, "spec", "config", "br-defaults", "default-br-config"); err != nil || !found || brConfig == "" {
			t.Errorf("spec.config.br-defaults.default-br-config = %q (found=%v err=%v), want it asserted", brConfig, found, err)
		}

		// spec.config is replaced wholesale, exactly as on the serving instance:
		// miura owns the eventing instance's configuration, so a key it does not
		// render is dropped rather than merged around.
		if got, found, err := unstructured.NestedString(cr.Object, "spec", "config", "x"); err != nil || found {
			t.Errorf("spec.config.x = %q (found=%v err=%v), want it dropped: spec.config is miura's alone",
				got, found, err)
		}

		// Everything else — the keys outside spec.version/spec.config — survives.
		if resources, found, err := unstructured.NestedSlice(cr.Object, "spec", "resources"); err != nil || !found || len(resources) != 1 {
			t.Errorf("spec.resources = %v (found=%v err=%v), want somebody else's one entry preserved", resources, found, err)
		}
	})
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
// a condition the reconciler never sets would wedge Ready at False forever, so the
// always-present set is deliberately the conditions a reconcile past the paused
// check always writes, and the spec-dependent ones are only added for the specs
// that make their reconciler set them (AuthConfigured for triggers.http.auth.mode:
// Jwt, see auth.go).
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
			name: "jwt mode adds AuthConfigured",
			spec: miurav1alpha1.TriggersSpec{HTTP: &miurav1alpha1.HTTPTrigger{
				Auth: miurav1alpha1.AuthSpec{Mode: miurav1alpha1.AuthModeJwt, JWT: &miurav1alpha1.JWTAuthSpec{Audiences: []string{"aud"}}},
			}},
			want: []string{
				miurav1alpha1.ConditionSourceResolved,
				miurav1alpha1.ConditionBuilt,
				miurav1alpha1.ConditionPlatformReady,
				miurav1alpha1.ConditionRouted,
				miurav1alpha1.ConditionAuthConfigured,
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
