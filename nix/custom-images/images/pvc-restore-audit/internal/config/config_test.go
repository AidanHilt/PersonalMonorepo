package config_test

import (
	"strings"
	"testing"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/config"
)

func env(values map[string]string) func(string) string {
	return func(key string) string { return values[key] }
}

func TestDefaults(t *testing.T) {
	cfg, err := config.FromEnv(env(map[string]string{
		config.EnvPodNamespace: "staging",
		config.EnvPVCName:      "data",
	}))
	if err != nil {
		t.Fatalf("config: %v", err)
	}
	if cfg.LonghornNamespace != config.DefaultLonghornNamespace {
		t.Fatalf("longhorn namespace %q", cfg.LonghornNamespace)
	}
	if cfg.RecurringJob != config.DefaultRecurringJob {
		t.Fatalf("recurring job %q", cfg.RecurringJob)
	}
	if cfg.DataDir != config.DefaultDataDir || cfg.AuditDir != config.DefaultAuditDir {
		t.Fatalf("directories %q/%q", cfg.DataDir, cfg.AuditDir)
	}
	if cfg.MaxDataBytes != config.DefaultMaxDataBytes || cfg.MaxAuditBytes != config.DefaultMaxAuditBytes {
		t.Fatalf("caps %d/%d", cfg.MaxDataBytes, cfg.MaxAuditBytes)
	}
}

func TestOverrides(t *testing.T) {
	cfg, err := config.FromEnv(env(map[string]string{
		config.EnvPodNamespace:  "staging",
		config.EnvPVCName:       "data",
		config.EnvLonghornNS:    "longhorn",
		config.EnvRecurringJob:  "nightly",
		config.EnvDataDir:       "/state",
		config.EnvAuditDir:      "/log",
		config.EnvMaxDataBytes:  "2048",
		config.EnvMaxAuditBytes: "4096",
	}))
	if err != nil {
		t.Fatalf("config: %v", err)
	}
	if cfg.LonghornNamespace != "longhorn" || cfg.RecurringJob != "nightly" {
		t.Fatalf("overrides not applied: %+v", cfg)
	}
	if cfg.DataDir != "/state" || cfg.AuditDir != "/log" {
		t.Fatalf("directories %q/%q", cfg.DataDir, cfg.AuditDir)
	}
	if cfg.MaxDataBytes != 2048 || cfg.MaxAuditBytes != 4096 {
		t.Fatalf("caps %d/%d", cfg.MaxDataBytes, cfg.MaxAuditBytes)
	}
}

func TestRejections(t *testing.T) {
	tests := []struct {
		name    string
		env     map[string]string
		wantSub string
	}{
		{
			name:    "missing namespace",
			env:     map[string]string{config.EnvPVCName: "data"},
			wantSub: config.EnvPodNamespace,
		},
		{
			name:    "missing claim",
			env:     map[string]string{config.EnvPodNamespace: "staging"},
			wantSub: config.EnvPVCName,
		},
		{
			name: "shared directory",
			env: map[string]string{
				config.EnvPodNamespace: "staging",
				config.EnvPVCName:      "data",
				config.EnvDataDir:      "/state",
				config.EnvAuditDir:     "/state",
			},
			wantSub: "different directories",
		},
		{
			name: "unparsable cap",
			env: map[string]string{
				config.EnvPodNamespace: "staging",
				config.EnvPVCName:      "data",
				config.EnvMaxDataBytes: "lots",
			},
			wantSub: config.EnvMaxDataBytes,
		},
		{
			name: "non-positive cap",
			env: map[string]string{
				config.EnvPodNamespace:  "staging",
				config.EnvPVCName:       "data",
				config.EnvMaxAuditBytes: "0",
			},
			wantSub: "must be positive",
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			_, err := config.FromEnv(env(test.env))
			if err == nil {
				t.Fatalf("configuration was accepted")
			}
			if !strings.Contains(err.Error(), test.wantSub) {
				t.Fatalf("error %q does not mention %q", err, test.wantSub)
			}
		})
	}
}
