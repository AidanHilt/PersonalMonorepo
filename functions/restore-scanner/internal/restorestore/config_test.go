package restorestore

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestConfigValidated(t *testing.T) {
	tests := []struct {
		name    string
		mutate  func(*Config)
		wantErr string
	}{
		{
			name:    "bucket is required",
			mutate:  func(cfg *Config) { cfg.Bucket = "" },
			wantErr: "bucket is required",
		},
		{
			name:    "bucket is not a path",
			mutate:  func(cfg *Config) { cfg.Bucket = "longhorn/backups" },
			wantErr: "not a plain bucket name",
		},
		{
			name:    "access key is required",
			mutate:  func(cfg *Config) { cfg.AccessKeyID = "" },
			wantErr: "access key pair is required",
		},
		{
			name:    "secret is required",
			mutate:  func(cfg *Config) { cfg.SecretAccessKey = "" },
			wantErr: "access key pair is required",
		},
		{
			name:    "endpoint must be a URL",
			mutate:  func(cfg *Config) { cfg.Endpoint = "backup.example:8443" },
			wantErr: "must be an http or https URL",
		},
		{
			name:    "endpoint must have a host",
			mutate:  func(cfg *Config) { cfg.Endpoint = "https://" },
			wantErr: "has no host",
		},
		{
			name:    "prefix must not escape the bucket",
			mutate:  func(cfg *Config) { cfg.Prefix = "longhorn/../etc" },
			wantErr: "relative path element",
		},
		{
			name:    "prefix must not repeat separators",
			mutate:  func(cfg *Config) { cfg.Prefix = "longhorn//backups" },
			wantErr: "empty path element",
		},
		{
			name:    "index key must not escape the prefix",
			mutate:  func(cfg *Config) { cfg.IndexKey = ".." },
			wantErr: "restore index key",
		},
		{
			name:   "a bare target is valid",
			mutate: func(*Config) {},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			cfg := testConfig()
			tt.mutate(&cfg)
			_, err := cfg.validated()
			switch {
			case tt.wantErr == "" && err != nil:
				t.Fatalf("validated() = %v, want no error", err)
			case tt.wantErr != "" && err == nil:
				t.Fatalf("validated() = nil, want an error mentioning %q", tt.wantErr)
			case tt.wantErr != "" && !strings.Contains(err.Error(), tt.wantErr):
				t.Fatalf("validated() = %v, want it to mention %q", err, tt.wantErr)
			}
		})
	}
}

func TestConfigValidatedNormalizesAndDefaults(t *testing.T) {
	cfg := Config{
		Bucket:          "longhorn-backups",
		Prefix:          "/longhorn/",
		AccessKeyID:     "ACCESSKEYIDEXAMPLE",
		SecretAccessKey: "SECRETACCESSKEYEXAMPLE",
		IndexKey:        "/restore-index-staging.json",
	}

	got, err := cfg.validated()
	if err != nil {
		t.Fatalf("validated() = %v, want no error", err)
	}
	if got.Prefix != "longhorn" {
		t.Errorf("prefix = %q, want %q", got.Prefix, "longhorn")
	}
	if got.IndexKey != "restore-index-staging.json" {
		t.Errorf("index key = %q, want %q", got.IndexKey, "restore-index-staging.json")
	}
	if got.Region != DefaultRegion {
		t.Errorf("region = %q, want the default %q", got.Region, DefaultRegion)
	}
	if got.Timeout != DefaultTimeout {
		t.Errorf("timeout = %s, want the default %s", got.Timeout, DefaultTimeout)
	}
}

func TestConfigStringRedactsCredentials(t *testing.T) {
	cfg := testConfig()
	backend := newFakeBackend(t, cfg, &fakeBackupPlane{
		respond: func(*http.Request) (*http.Response, error) { return okAnswer(), nil },
	})

	rendered := []string{
		fmt.Sprintf("%v", cfg),
		fmt.Sprintf("%+v", cfg),
		fmt.Sprintf("%s", cfg),
		fmt.Sprintf("%v", backend),
		fmt.Sprintf("%+v", backend),
	}
	for _, text := range rendered {
		for _, secret := range []string{cfg.AccessKeyID, cfg.SecretAccessKey} {
			if strings.Contains(text, secret) {
				t.Errorf("rendered %q leaks a credential", text)
			}
		}
	}
	if !strings.Contains(fmt.Sprintf("%v", cfg), "bucket=\"longhorn-backups\"") {
		t.Errorf("rendered config does not describe the target: %v", cfg)
	}
}

func TestBackendTimesOutOneRequest(t *testing.T) {
	deadlineObserved := make(chan struct{}, 1)
	fake := &fakeBackupPlane{respond: func(request *http.Request) (*http.Response, error) {
		if _, ok := request.Context().Deadline(); ok {
			select {
			case deadlineObserved <- struct{}{}:
			default:
			}
		}
		select {
		case <-request.Context().Done():
			return nil, request.Context().Err()
		case <-time.After(5 * time.Second):
			return nil, errors.New("request was never bounded by a deadline")
		}
	}}
	cfg := testConfig()
	cfg.Timeout = 10 * time.Millisecond
	backend := newFakeBackend(t, cfg, fake)
	started := time.Now()

	presence, err := backend.BackupPresence(context.Background(), BackupRef{
		VolumeName: stagingVolume,
		BackupName: stagingBackup,
	})
	if err == nil {
		t.Fatal("BackupPresence = nil error, want the request to be cut off")
	}
	if presence != PresenceUnknown {
		t.Errorf("presence = %s, want unknown", presence)
	}
	if elapsed := time.Since(started); elapsed > time.Minute {
		t.Errorf("BackupPresence took %s, want it bounded by the configured timeout", elapsed)
	}
	select {
	case <-deadlineObserved:
	default:
		t.Error("the request carried no deadline, want the configured timeout to bound it")
	}
}
