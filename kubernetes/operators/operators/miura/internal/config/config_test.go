package config

import (
	"flag"
	"reflect"
	"testing"
)

func TestGatewaySelectorLabels(t *testing.T) {
	cases := []struct {
		name     string
		selector string
		want     map[string]string
		wantErr  bool
	}{
		{
			name:     "single pair, the default",
			selector: "app=istio-gateway",
			want:     map[string]string{"app": "istio-gateway"},
		},
		{
			name:     "multiple pairs with surrounding spaces",
			selector: " app=istio-gateway , istio=ingressgateway ",
			want:     map[string]string{"app": "istio-gateway", "istio": "ingressgateway"},
		},
		{
			name:     "empty selector is an error, not a match-everything selector",
			selector: "",
			wantErr:  true,
		},
		{
			name:     "entry without '=' is an error",
			selector: "istio",
			wantErr:  true,
		},
		{
			name:     "entry with an empty value is an error",
			selector: "istio=",
			wantErr:  true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := &Config{DefaultGatewaySelector: tc.selector}
			got, err := cfg.GatewaySelectorLabels()
			if tc.wantErr {
				if err == nil {
					t.Fatalf("GatewaySelectorLabels(%q) = %v, want an error", tc.selector, got)
				}
				return
			}
			if err != nil {
				t.Fatalf("GatewaySelectorLabels(%q): %v", tc.selector, err)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("GatewaySelectorLabels(%q) = %v, want %v", tc.selector, got, tc.want)
			}
		})
	}
}

func TestParseFlagsGatewayDefaults(t *testing.T) {
	// Keep the test hermetic: an environment variable in the build
	// environment would otherwise change the expected defaults below.
	t.Setenv("MIURA_ENSURE_FUNCTION_GATEWAY", "")
	t.Setenv("MIURA_DEFAULT_GATEWAY_SELECTOR", "")
	t.Setenv("MIURA_KNATIVE_SERVING_NAMESPACE", "")
	t.Setenv("MIURA_KNATIVE_SERVING_NAME", "")
	t.Setenv("MIURA_KNATIVE_SERVING_VERSION", "")
	t.Setenv("MIURA_EDGE_GATEWAY_SERVICE", "")

	fs := flag.NewFlagSet("miura-test", flag.ContinueOnError)
	cfg := ParseFlags(fs)
	if err := fs.Parse(nil); err != nil {
		t.Fatalf("parse flags: %v", err)
	}

	// The feature is on by default and opted out of explicitly (both as a
	// flag and through its environment fallback), per docs/function.md.
	if !cfg.EnsureFunctionGateway {
		t.Error("EnsureFunctionGateway = false by default, want true")
	}
	if want := "app=istio-gateway"; cfg.DefaultGatewaySelector != want {
		t.Errorf("DefaultGatewaySelector = %q, want %q", cfg.DefaultGatewaySelector, want)
	}

	if err := fs.Parse([]string{"--ensure-function-gateway=false", "--default-gateway-selector=istio=ingressgateway"}); err != nil {
		t.Fatalf("parse flags: %v", err)
	}
	if cfg.EnsureFunctionGateway {
		t.Error("EnsureFunctionGateway = true after --ensure-function-gateway=false")
	}
	if want := "istio=ingressgateway"; cfg.DefaultGatewaySelector != want {
		t.Errorf("DefaultGatewaySelector = %q, want %q", cfg.DefaultGatewaySelector, want)
	}
}

// TestParseFlagsJWTAuth pins the operator-wide JWT defaults: empty by default
// (there is no portable correct issuer), settable by flag and by environment
// fallback, with the explicit flag winning. Both halves feed the same
// issuer/jwksUri pair auth.go resolves per Function, so a regression here would
// either silently point every Jwt Function at the wrong provider or settle them
// all at AuthConfigured=False/IssuerMissing.
func TestParseFlagsJWTAuth(t *testing.T) {
	for _, name := range []string{
		"MIURA_DEFAULT_JWT_ISSUER",
		"MIURA_DEFAULT_JWKS_URI",
	} {
		t.Setenv(name, "")
	}

	fs := flag.NewFlagSet("miura-test", flag.ContinueOnError)
	cfg := ParseFlags(fs)
	if err := fs.Parse(nil); err != nil {
		t.Fatalf("parse flags: %v", err)
	}
	if cfg.DefaultJWTIssuer != "" || cfg.DefaultJWKSURI != "" {
		t.Errorf("default JWT pair = %q/%q, want empty", cfg.DefaultJWTIssuer, cfg.DefaultJWKSURI)
	}

	if err := fs.Parse([]string{
		"--default-jwt-issuer=https://authentik.example.internal/application/o/miura/",
		"--default-jwt-jwks-uri=https://authentik.example.internal/application/o/miura/jwks/",
	}); err != nil {
		t.Fatalf("parse flags: %v", err)
	}
	if want := "https://authentik.example.internal/application/o/miura/"; cfg.DefaultJWTIssuer != want {
		t.Errorf("DefaultJWTIssuer = %q, want %q", cfg.DefaultJWTIssuer, want)
	}
	if want := "https://authentik.example.internal/application/o/miura/jwks/"; cfg.DefaultJWKSURI != want {
		t.Errorf("DefaultJWKSURI = %q, want %q", cfg.DefaultJWKSURI, want)
	}
}

// TestParseFlagsJWTAuthEnv pins the environment fallbacks, which are how a chart
// or a manager.env entry sets these without an args entry per flag.
func TestParseFlagsJWTAuthEnv(t *testing.T) {
	t.Setenv("MIURA_DEFAULT_JWT_ISSUER", "https://env-issuer.example.internal/")
	t.Setenv("MIURA_DEFAULT_JWKS_URI", "https://env-issuer.example.internal/jwks/")

	fs := flag.NewFlagSet("miura-test", flag.ContinueOnError)
	cfg := ParseFlags(fs)
	if err := fs.Parse(nil); err != nil {
		t.Fatalf("parse flags: %v", err)
	}
	if want := "https://env-issuer.example.internal/"; cfg.DefaultJWTIssuer != want {
		t.Errorf("from environment, DefaultJWTIssuer = %q, want %q", cfg.DefaultJWTIssuer, want)
	}
	if want := "https://env-issuer.example.internal/jwks/"; cfg.DefaultJWKSURI != want {
		t.Errorf("from environment, DefaultJWKSURI = %q, want %q", cfg.DefaultJWKSURI, want)
	}
}

// TestParseFlagsKnativePlatform covers the flags that describe the Knative
// Serving instance miura owns (2026-12-12: miura is the only writer of Knative
// configuration, so these are its own defaults rather than a chart's values).
// Defaults, environment fallbacks and explicit flags are each pinned because
// all three paths reach the KnativeServing CR's spec.
func TestParseFlagsKnativePlatform(t *testing.T) {
	for _, name := range []string{
		"MIURA_KNATIVE_SERVING_NAMESPACE",
		"MIURA_KNATIVE_SERVING_NAME",
		"MIURA_KNATIVE_SERVING_VERSION",
		"MIURA_EDGE_GATEWAY_SERVICE",
	} {
		t.Setenv(name, "")
	}

	fs := flag.NewFlagSet("miura-test", flag.ContinueOnError)
	cfg := ParseFlags(fs)
	if err := fs.Parse(nil); err != nil {
		t.Fatalf("parse flags: %v", err)
	}

	wantDefaults := []struct {
		field string
		got   string
		want  string
	}{
		{"KnativeServingNamespace", cfg.KnativeServingNamespace, "miura-serving"},
		{"KnativeServingName", cfg.KnativeServingName, "miura-serving"},
		{"KnativeServingVersion", cfg.KnativeServingVersion, "1.21.1"},
		{"EdgeGatewayService", cfg.EdgeGatewayService, "istio-gateway.istio-system.svc.cluster.local"},
	}
	for _, tc := range wantDefaults {
		if tc.got != tc.want {
			t.Errorf("default %s = %q, want %q", tc.field, tc.got, tc.want)
		}
	}

	if err := fs.Parse([]string{
		"--knative-serving-namespace=knative-serving",
		"--knative-serving-name=custom-serving",
		"--knative-serving-version=1.22.0",
		"--edge-gateway-service=istio-ingressgateway.istio-system.svc.cluster.local",
	}); err != nil {
		t.Fatalf("parse flags: %v", err)
	}
	if want := "knative-serving"; cfg.KnativeServingNamespace != want {
		t.Errorf("KnativeServingNamespace = %q, want %q", cfg.KnativeServingNamespace, want)
	}
	if want := "custom-serving"; cfg.KnativeServingName != want {
		t.Errorf("KnativeServingName = %q, want %q", cfg.KnativeServingName, want)
	}
	if want := "1.22.0"; cfg.KnativeServingVersion != want {
		t.Errorf("KnativeServingVersion = %q, want %q", cfg.KnativeServingVersion, want)
	}
	if want := "istio-ingressgateway.istio-system.svc.cluster.local"; cfg.EdgeGatewayService != want {
		t.Errorf("EdgeGatewayService = %q, want %q", cfg.EdgeGatewayService, want)
	}
}

// TestParseFlagsKnativePlatformEnv pins the environment fallbacks, which are
// how a chart sets these without an args entry per flag, and that an explicit
// flag still wins over a populated environment.
func TestParseFlagsKnativePlatformEnv(t *testing.T) {
	t.Setenv("MIURA_KNATIVE_SERVING_NAMESPACE", "env-serving")
	t.Setenv("MIURA_KNATIVE_SERVING_NAME", "env-name")
	t.Setenv("MIURA_KNATIVE_SERVING_VERSION", "1.20.0")
	t.Setenv("MIURA_EDGE_GATEWAY_SERVICE", "env-gateway.istio-system.svc.cluster.local")

	fs := flag.NewFlagSet("miura-test", flag.ContinueOnError)
	cfg := ParseFlags(fs)
	if err := fs.Parse(nil); err != nil {
		t.Fatalf("parse flags: %v", err)
	}

	cases := []struct {
		field string
		got   string
		want  string
	}{
		{"KnativeServingNamespace", cfg.KnativeServingNamespace, "env-serving"},
		{"KnativeServingName", cfg.KnativeServingName, "env-name"},
		{"KnativeServingVersion", cfg.KnativeServingVersion, "1.20.0"},
		{"EdgeGatewayService", cfg.EdgeGatewayService, "env-gateway.istio-system.svc.cluster.local"},
	}
	for _, tc := range cases {
		if tc.got != tc.want {
			t.Errorf("from environment, %s = %q, want %q", tc.field, tc.got, tc.want)
		}
	}

	if err := fs.Parse([]string{"--knative-serving-version=1.21.1"}); err != nil {
		t.Fatalf("parse flags: %v", err)
	}
	if want := "1.21.1"; cfg.KnativeServingVersion != want {
		t.Errorf("KnativeServingVersion = %q after an explicit flag, want %q", cfg.KnativeServingVersion, want)
	}
}
