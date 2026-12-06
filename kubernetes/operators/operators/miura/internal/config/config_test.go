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
