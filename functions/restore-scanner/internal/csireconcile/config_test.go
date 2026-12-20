package csireconcile

import (
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	k8sfake "k8s.io/client-go/kubernetes/fake"
)

// testDeps is a set of fakes every dependency of a reconciler can be built from.
func testDeps(t *testing.T) Deps {
	t.Helper()

	kube := k8sfake.NewSimpleClientset()
	return Deps{
		Core:         kube.CoreV1(),
		Coordination: kube.CoordinationV1(),
		Dynamic: dynamicfake.NewSimpleDynamicClientWithCustomListKinds(
			runtime.NewScheme(), testListKinds(),
		),
		Index:    &fakeIndexStore{},
		Presence: newFakePresence(),
	}
}

func TestNewRejectsAnIncompleteConfiguration(t *testing.T) {
	tests := []struct {
		name   string
		mutate func(config *Config)
		want   string
	}{
		{
			name:   "no environment",
			mutate: func(config *Config) { config.Environment = "" },
			want:   "environment",
		},
		{
			name:   "no snapshot class",
			mutate: func(config *Config) { config.SnapshotClassName = "" },
			want:   "snapshot class",
		},
		{
			name:   "no holder identity",
			mutate: func(config *Config) { config.HolderIdentity = "" },
			want:   "holder identity",
		},
		{
			name:   "a lease that does not outlast the run",
			mutate: func(config *Config) { config.LeaseDuration = config.RunTimeout },
			want:   "lease duration",
		},
		{
			name:   "a request timeout that does not fit in the run",
			mutate: func(config *Config) { config.RequestTimeout = config.RunTimeout + time.Second },
			want:   "request timeout",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			config := testConfig()
			tc.mutate(&config)
			if _, err := New(config, testDeps(t)); err == nil {
				t.Fatal("New = nil, want the configuration rejected")
			} else {
				wantContains(t, err.Error(), tc.want)
			}
		})
	}
}

func TestNewRequiresItsDependencies(t *testing.T) {
	tests := []struct {
		name   string
		mutate func(deps *Deps)
		want   string
	}{
		{
			name:   "no core client",
			mutate: func(deps *Deps) { deps.Core = nil },
			want:   "core client",
		},
		{
			name:   "no coordination client",
			mutate: func(deps *Deps) { deps.Coordination = nil },
			want:   "coordination client",
		},
		{
			name:   "no dynamic client",
			mutate: func(deps *Deps) { deps.Dynamic = nil },
			want:   "dynamic client",
		},
		{
			name:   "no presence probe",
			mutate: func(deps *Deps) { deps.Presence = nil },
			want:   "presence",
		},
		{
			name:   "no index store",
			mutate: func(deps *Deps) { deps.Index = nil },
			want:   "store",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			deps := testDeps(t)
			tc.mutate(&deps)
			if _, err := New(testConfig(), deps); err == nil {
				t.Fatal("New = nil, want the missing dependency reported")
			} else {
				wantContains(t, err.Error(), tc.want)
			}
		})
	}
}

func TestNewFillsInDefaults(t *testing.T) {
	config := Config{
		Environment:       testEnvironment,
		SnapshotClassName: testClass,
		HolderIdentity:    "pod-a",
	}
	reconciler, err := New(config, testDeps(t))
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	got := reconciler.cfg
	if got.Namespace != defaultNamespace || got.LeaseName != defaultLeaseName {
		t.Errorf("lease location = %s/%s, want %s/%s",
			got.Namespace, got.LeaseName, defaultNamespace, defaultLeaseName)
	}
	if got.LonghornNamespace != defaultLonghornNamespace {
		t.Errorf("longhorn namespace = %q, want %q", got.LonghornNamespace, defaultLonghornNamespace)
	}
	if len(got.LonghornAPIVersions) != len(defaultLonghornAPIVersions) {
		t.Errorf("api versions = %v, want %v", got.LonghornAPIVersions, defaultLonghornAPIVersions)
	}
	if got.RunTimeout != defaultRunTimeout || got.RequestTimeout != defaultRequestTimeout {
		t.Errorf("timeouts = %s/%s, want %s/%s",
			got.RunTimeout, got.RequestTimeout, defaultRunTimeout, defaultRequestTimeout)
	}
	if got.LeaseDuration != defaultLeaseDuration {
		t.Errorf("lease duration = %s, want %s", got.LeaseDuration, defaultLeaseDuration)
	}
	if got.Now == nil || got.Logf == nil || got.RunToken == nil {
		t.Error("the clock, log sink and run token generator are not filled in")
	}
}

func TestRunTokenIsUniquePerRun(t *testing.T) {
	first, err := defaultRunToken()
	if err != nil {
		t.Fatalf("defaultRunToken: %v", err)
	}
	second, err := defaultRunToken()
	if err != nil {
		t.Fatalf("defaultRunToken: %v", err)
	}
	if first == second {
		t.Fatalf("two runs share the token %q", first)
	}
	if len(first) != 16 {
		t.Fatalf("token %q is %d characters, want 16", first, len(first))
	}
}
