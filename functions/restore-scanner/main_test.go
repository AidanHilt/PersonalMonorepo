package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/runtime"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	k8sfake "k8s.io/client-go/kubernetes/fake"
)

func envLookup(env map[string]string) func(string) string {
	return func(name string) string { return env[name] }
}

func completeCSIEnv() map[string]string {
	env := make(map[string]string, 13)
	env[envCSIEnabled] = "true"
	env[envCSIEnvironment] = "staging-cluster"
	env[envCSISnapshotClass] = "restore-csi-longhorn"
	env[envCSINamespace] = "miura"
	env[envCSILeaseName] = "restore-csi-reconcile"
	env[envCSILonghornNamespace] = "longhorn-system"
	env[envCSIBackupEndpoint] = "http://rclone-bridge-backup.backup.svc.cluster.local:8080"
	env[envCSIBackupBucket] = "longhorn-backups"
	env[envCSIBackupPrefix] = ""
	env[envCSIBackupRegion] = "local"
	env[envCSIAccessKeyID] = "ACCESSTESTKEY"
	env[envCSISecretAccessKey] = "secrettestaccESSTESTKEY"
	env["HOSTNAME"] = "restore-scanner-7d9c4f8b6-x2vql"
	return env
}

func testCSIConfig() csiConfig {
	cfg := csiConfig{}
	cfg.Environment = "staging-cluster"
	cfg.SnapshotClass = "restore-csi-longhorn"
	cfg.HolderIdentity = "restore-scanner-7d9c4f8b6-x2vql"
	cfg.Namespace = "miura"
	cfg.LeaseName = "restore-csi-reconcile"
	cfg.LonghornNamespace = "longhorn-system"
	cfg.Endpoint = "http://rclone-bridge-backup.backup.svc.cluster.local:8080"
	cfg.Bucket = "longhorn-backups"
	cfg.Region = "local"
	cfg.AccessKeyID = "ACCESSTESTKEY"
	cfg.SecretAccessKey = "secrettestaccESSTESTKEY"
	return cfg
}

type fakePath struct {
	calls  int
	report string
	ran    bool
	err    error
}

func (f *fakePath) run(context.Context) (string, bool, error) {
	f.calls++
	return f.report, f.ran, f.err
}

func TestCSIConfigFromEnvIsDisabledByDefault(t *testing.T) {
	for _, env := range []map[string]string{nil, {envCSIEnabled: ""}, {envCSIEnabled: "false"}} {
		cfg, enabled, err := csiConfigFromEnv(envLookup(env))
		if err != nil {
			t.Fatalf("csiConfigFromEnv(%v) = %v, want no error", env, err)
		}
		if enabled {
			t.Errorf("csiConfigFromEnv(%v) enabled the path, want it off", env)
		}
		if cfg != (csiConfig{}) {
			t.Errorf("csiConfigFromEnv(%v) read %+v, want nothing read", env, cfg)
		}
	}
}

func TestCSIConfigFromEnvRejectsAnUnreadableEnable(t *testing.T) {
	for _, value := range []string{"yes", "1", "TRUE"} {
		env := completeCSIEnv()
		env[envCSIEnabled] = value
		if _, _, err := csiConfigFromEnv(envLookup(env)); err == nil {
			t.Errorf("%s=%q = nil error, want an error", envCSIEnabled, value)
		}
	}
}

func TestCSIConfigFromEnvReadsAnOptedInDeployment(t *testing.T) {
	cfg, enabled, err := csiConfigFromEnv(envLookup(completeCSIEnv()))
	if err != nil {
		t.Fatalf("csiConfigFromEnv: %v", err)
	}
	if !enabled {
		t.Fatal("csiConfigFromEnv did not enable the path")
	}
	if want := testCSIConfig(); cfg != want {
		t.Fatalf("csiConfigFromEnv = %+v, want %+v", cfg, want)
	}
}

func TestCSIConfigFromEnvPrefersAnExplicitHolderIdentity(t *testing.T) {
	env := completeCSIEnv()
	env[envCSIHolderIdentity] = "restore-scanner-canary"

	cfg, _, err := csiConfigFromEnv(envLookup(env))
	if err != nil {
		t.Fatalf("csiConfigFromEnv: %v", err)
	}
	if cfg.HolderIdentity != "restore-scanner-canary" {
		t.Fatalf("HolderIdentity = %q, want the configured one", cfg.HolderIdentity)
	}
}

func TestCSIConfigFromEnvRequiresEveryIdentity(t *testing.T) {
	for _, required := range []string{
		envCSIEnvironment,
		envCSISnapshotClass,
		envCSIHolderIdentity,
		envCSIBackupBucket,
		envCSIAccessKeyID,
		envCSISecretAccessKey,
	} {
		env := completeCSIEnv()
		delete(env, required)
		if required == envCSIHolderIdentity {
			// The holder identity falls back to HOSTNAME, so both have to go.
			delete(env, "HOSTNAME")
		}

		_, enabled, err := csiConfigFromEnv(envLookup(env))
		if err == nil {
			t.Errorf("without %s = nil error, want an error", required)
			continue
		}
		if enabled {
			t.Errorf("without %s the path was enabled, want it refused", required)
		}
		if !strings.Contains(err.Error(), required) {
			t.Errorf("without %s the error is %q, want it naming %s", required, err, required)
		}
	}
}

func TestIndexKeyIsDistinctPerEnvironment(t *testing.T) {
	staging := indexKey("staging-cluster")
	production := indexKey("prod-cluster")

	if staging == production {
		t.Fatalf("both environments index into %q, want one index each", staging)
	}
	for _, environment := range []string{"staging-cluster", "prod-cluster"} {
		if key := indexKey(environment); !strings.Contains(key, environment) {
			t.Errorf("indexKey(%q) = %q, want it naming the environment", environment, key)
		}
	}
	if got := testCSIConfig().storeConfig().IndexKey; got != staging {
		t.Errorf("storeConfig().IndexKey = %q, want %q", got, staging)
	}
}

func TestStoreConfigRedactsTheCredentialPair(t *testing.T) {
	cfg := testCSIConfig()
	rendered := cfg.storeConfig().String()

	for _, credential := range []string{cfg.AccessKeyID, cfg.SecretAccessKey} {
		if strings.Contains(rendered, credential) {
			t.Errorf("rendered store config %q leaks a credential", rendered)
		}
	}
	for _, want := range []string{
		`bucket="longhorn-backups"`,
		`region="local"`,
		"restore-index-staging-cluster.json",
	} {
		if !strings.Contains(rendered, want) {
			t.Errorf("rendered store config %q does not describe the target (%s)", rendered, want)
		}
	}
}

func TestCSIReconcilerRefusesUnusableConfiguration(t *testing.T) {
	kube := k8sfake.NewSimpleClientset()
	dynamicClient := dynamicfake.NewSimpleDynamicClient(runtime.NewScheme())

	cases := []struct {
		name   string
		mutate func(cfg *csiConfig)
		want   string
	}{
		{
			name:   "no environment",
			mutate: func(cfg *csiConfig) { cfg.Environment = "" },
			want:   "environment is required",
		},
		{
			name:   "an environment that is not one identifier",
			mutate: func(cfg *csiConfig) { cfg.Environment = "staging cluster" },
			want:   "restore index environment",
		},
		{
			name:   "no snapshot class",
			mutate: func(cfg *csiConfig) { cfg.SnapshotClass = "" },
			want:   "snapshot class name is required",
		},
		{
			name:   "no holder identity",
			mutate: func(cfg *csiConfig) { cfg.HolderIdentity = "" },
			want:   "holder identity is required",
		},
		{
			name:   "no bucket",
			mutate: func(cfg *csiConfig) { cfg.Bucket = "" },
			want:   "bucket",
		},
		{
			name:   "no credential pair",
			mutate: func(cfg *csiConfig) { cfg.SecretAccessKey = "" },
			want:   "access key pair",
		},
		{
			name:   "an endpoint that is not a URL",
			mutate: func(cfg *csiConfig) { cfg.Endpoint = "rclone-bridge-backup.backup:8080" },
			want:   "http or https",
		},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			cfg := testCSIConfig()
			test.mutate(&cfg)

			_, err := csiReconciler(cfg, kube.CoreV1(), kube.CoordinationV1(), dynamicClient)
			if err == nil {
				t.Fatalf("csiReconciler with %s = nil error, want an error", test.name)
			}
			if !strings.Contains(err.Error(), test.want) {
				t.Errorf("error %q does not name %q", err, test.want)
			}
		})
	}
}

func TestCSIReconcilerRefusesMissingDependencies(t *testing.T) {
	kube := k8sfake.NewSimpleClientset()
	dynamicClient := dynamicfake.NewSimpleDynamicClient(runtime.NewScheme())

	if _, err := csiReconciler(testCSIConfig(), nil, kube.CoordinationV1(), dynamicClient); err == nil {
		t.Error("csiReconciler without a core client = nil error, want an error")
	}
	if _, err := csiReconciler(testCSIConfig(), kube.CoreV1(), nil, dynamicClient); err == nil {
		t.Error("csiReconciler without a coordination client = nil error, want an error")
	}
	if _, err := csiReconciler(testCSIConfig(), kube.CoreV1(), kube.CoordinationV1(), nil); err == nil {
		t.Error("csiReconciler without a dynamic client = nil error, want an error")
	}
}

func TestRestoreAttemptsEveryPathWhateverTheOthersDo(t *testing.T) {
	legacy := &fakePath{err: errors.New("listing persistentvolumeclaims: forbidden")}
	csi := &fakePath{report: "outcome=completed claims=1", ran: true}
	run := newRestoreRun(legacy.run, csi.run)

	outcomes := run.restore(context.Background())
	if len(outcomes) != 2 {
		t.Fatalf("restore = %d outcome(s), want 2", len(outcomes))
	}
	if legacy.calls != 1 {
		t.Errorf("legacy ran %d time(s), want 1", legacy.calls)
	}
	if csi.calls != 1 {
		t.Errorf("csi ran %d time(s) despite the legacy failure, want 1", csi.calls)
	}
	if outcomes[0].name != "scan" || outcomes[0].err == nil {
		t.Fatalf("outcome[0] = %+v, want the legacy scan's failure", outcomes[0])
	}
	if outcomes[1].name != "csi" || outcomes[1].err != nil || !outcomes[1].ran {
		t.Fatalf("outcome[1] = %+v, want the CSI run to have happened", outcomes[1])
	}
}

func TestOutcomeDoesNotClaimARunThatDidNotHappen(t *testing.T) {
	cases := []struct {
		name    string
		outcome outcome
		want    string
	}{
		{
			name:    "busy",
			outcome: outcome{name: "csi", report: "outcome=busy lease=false", ran: false},
			want:    "csi did no work: outcome=busy",
		},
		{
			name:    "lease held elsewhere",
			outcome: outcome{name: "csi", report: "outcome=lease-held-elsewhere", ran: false},
			want:    "csi did no work: outcome=lease-held-elsewhere",
		},
		{
			name: "a run that failed half way",
			outcome: outcome{
				name:   "csi",
				report: "outcome=failed index=false",
				ran:    true,
				err:    errors.New("write refused"),
			},
			want: "csi failed after outcome=failed index=false: write refused",
		},
		{
			name:    "the legacy scan",
			outcome: outcome{name: "scan", report: "pvc=1 appeared=0", ran: true},
			want:    "scan complete: pvc=1 appeared=0",
		},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			if got := test.outcome.String(); !strings.Contains(got, test.want) {
				t.Errorf("rendered %q, want it containing %q", got, test.want)
			}
		})
	}
}

func TestCSIPathFromEnvLeavesTheLegacyPathAlone(t *testing.T) {
	legacy := &fakePath{report: "pvc=1 appeared=0", ran: true}
	run := newRestoreRun(legacy.run, csiPathFromEnv(envLookup(nil)))

	if len(run.paths) != 1 || run.paths[0].name != "scan" {
		t.Fatalf("paths = %+v, want the legacy scan alone", run.paths)
	}
}

func TestCSIPathFromEnvFailsClosedWithoutDisablingTheLegacyPath(t *testing.T) {
	env := completeCSIEnv()
	delete(env, envCSIBackupBucket)
	legacy := &fakePath{report: "pvc=1 appeared=0", ran: true}
	run := newRestoreRun(legacy.run, csiPathFromEnv(envLookup(env)))

	outcomes := run.restore(context.Background())
	if len(outcomes) != 2 {
		t.Fatalf("restore = %d outcome(s), want both paths attempted", len(outcomes))
	}
	if legacy.calls != 1 || outcomes[0].err != nil {
		t.Fatalf("outcomes = %+v, want the legacy scan to have run", outcomes)
	}
	if outcomes[1].err == nil {
		t.Fatal("the misconfigured CSI path did no work and reported no error")
	}
	if !strings.Contains(outcomes[1].err.Error(), envCSIBackupBucket) {
		t.Errorf("error %q does not name the unusable configuration", outcomes[1].err)
	}
}

func TestHandlerAnswersAFailureForAnyFailedPath(t *testing.T) {
	legacy := &fakePath{err: errors.New("listing persistentvolumeclaims: forbidden")}
	csi := &fakePath{report: "outcome=completed claims=1", ran: true}
	handler := handle(newRestoreRun(legacy.run, csi.run))

	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, "/", nil))

	if recorder.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want %d", recorder.Code, http.StatusInternalServerError)
	}
	if !strings.Contains(recorder.Body.String(), "listing persistentvolumeclaims") {
		t.Errorf("body %q does not carry the failure", recorder.Body.String())
	}
}

func TestHandlerAcceptsADeliveryNoPathFailed(t *testing.T) {
	legacy := &fakePath{report: "pvc=1 appeared=0", ran: true}
	csi := &fakePath{report: "outcome=busy", ran: false}
	handler := handle(newRestoreRun(legacy.run, csi.run))

	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, "/", nil))

	if recorder.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want %d", recorder.Code, http.StatusNoContent)
	}
}

func TestRestoreDoesNothingWithoutAPath(t *testing.T) {
	if outcomes := newRestoreRun(nil, nil).restore(context.Background()); len(outcomes) != 0 {
		t.Fatalf("restore = %+v, want no outcome", outcomes)
	}
}

func TestLegacyEnabledIsOnByDefault(t *testing.T) {
	for _, env := range []map[string]string{nil, {envLegacyEnabled: ""}, {envLegacyEnabled: "true"}} {
		enabled, err := legacyEnabled(envLookup(env))
		if err != nil {
			t.Fatalf("legacyEnabled(%v) = %v, want no error", env, err)
		}
		if !enabled {
			t.Errorf("legacyEnabled(%v) turned the legacy path off, want it on", env)
		}
	}
}

func TestLegacyEnabledIsOffOnAnExplicitFalse(t *testing.T) {
	enabled, err := legacyEnabled(envLookup(map[string]string{envLegacyEnabled: "false"}))
	if err != nil {
		t.Fatalf("legacyEnabled = %v, want no error", err)
	}
	if enabled {
		t.Fatal("legacyEnabled left the legacy path on for an explicit false")
	}
}

func TestLegacyEnabledRejectsAnUnreadableSwitch(t *testing.T) {
	enabled, err := legacyEnabled(envLookup(map[string]string{envLegacyEnabled: "no"}))
	if err == nil {
		t.Fatal("legacyEnabled accepted an unreadable switch")
	}
	if enabled {
		t.Fatal("legacyEnabled turned the legacy path on from an unreadable switch")
	}
	if !strings.Contains(err.Error(), envLegacyEnabled) {
		t.Errorf("error %q does not name the switch", err)
	}
}

func TestLegacyPathFromEnvBuildsNoPathWhenOff(t *testing.T) {
	path, err := legacyPathFromEnv(envLookup(map[string]string{envLegacyEnabled: "false"}))
	if err != nil {
		t.Fatalf("legacyPathFromEnv = %v, want no error", err)
	}
	if path != nil {
		t.Fatal("legacyPathFromEnv built a path, want the legacy path off")
	}
}

func TestConfiguredRunFailsOnAnUnreadableSwitch(t *testing.T) {
	if _, err := configuredRun(envLookup(map[string]string{envLegacyEnabled: "off"})); err == nil {
		t.Fatal("configuredRun accepted an unreadable legacy switch")
	}
}
