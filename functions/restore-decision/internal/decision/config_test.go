package decision

import (
	"strings"
	"testing"

	k8sfake "k8s.io/client-go/kubernetes/fake"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restoreindex"
)

// envLookup answers a configuration read from a fixed environment.
func envLookup(env map[string]string) func(string) string {
	return func(name string) string { return env[name] }
}

// completeEnv is the environment an opted-in deployment supplies.
func completeEnv() map[string]string {
	return map[string]string{
		envEnvironment:   testEnvironment,
		envSnapshotClass: testClass,
		envBucket:        "longhorn-backups",
		envAccessKeyID:   "ACCESSKEY",
		envSecretKey:     "secretkey",
	}
}

func TestConfigFromEnvReadsAnOptedInDeployment(t *testing.T) {
	env := completeEnv()
	env[envEndpoint] = "http://rclone-bridge-backup.backup.svc.cluster.local:8080"
	env[envPrefix] = "longhorn"
	env[envRegion] = "local"

	cfg, err := ConfigFromEnv(envLookup(env))
	if err != nil {
		t.Fatalf("ConfigFromEnv = %v, want no error", err)
	}
	if cfg.Environment != testEnvironment || cfg.SnapshotClassName != testClass {
		t.Fatalf("cfg = %+v, want the environment and class the deployment names", cfg)
	}
	if cfg.Target.Endpoint != env[envEndpoint] || cfg.Target.Prefix != "longhorn" ||
		cfg.Target.Region != "local" || cfg.Target.Bucket != "longhorn-backups" {
		t.Fatalf("target = %+v, want the backup target the deployment names", cfg.Target)
	}
	if cfg.Target.IndexKey != "restore-index-staging-cluster.json" {
		t.Fatalf("index key = %q, want the environment's own index object", cfg.Target.IndexKey)
	}
	if cfg.Deadline != DefaultDeadline || cfg.RequestTimeout != DefaultRequestTimeout {
		t.Fatalf("bounds = %s/%s, want the defaults", cfg.Deadline, cfg.RequestTimeout)
	}
}

func TestConfigFromEnvRequiresEveryIdentity(t *testing.T) {
	for _, missing := range []string{
		envEnvironment, envSnapshotClass, envBucket, envAccessKeyID, envSecretKey,
	} {
		env := completeEnv()
		delete(env, missing)
		if _, err := ConfigFromEnv(envLookup(env)); err == nil {
			t.Errorf("ConfigFromEnv accepted an environment without %s", missing)
		} else if !strings.Contains(err.Error(), missing) {
			t.Errorf("error %q does not name %s", err, missing)
		}
	}
}

func TestConfigStringRedactsTheCredentialPair(t *testing.T) {
	cfg, err := ConfigFromEnv(envLookup(completeEnv()))
	if err != nil {
		t.Fatalf("ConfigFromEnv = %v, want no error", err)
	}
	rendered := cfg.String()
	if strings.Contains(rendered, "ACCESSKEY") || strings.Contains(rendered, "secretkey") {
		t.Fatalf("String() = %q, want both credentials redacted", rendered)
	}
	if !strings.Contains(rendered, testEnvironment) || !strings.Contains(rendered, testClass) {
		t.Fatalf("String() = %q, want the identity it decides for", rendered)
	}
}

func TestIndexKeyIsDistinctPerEnvironment(t *testing.T) {
	seen := map[string]string{}
	for _, environment := range []string{"staging-cluster", "prod-cluster"} {
		key := IndexKey(environment)
		if key != "restore-index-"+environment+".json" {
			t.Errorf("IndexKey(%q) = %q", environment, key)
		}
		if previous, duplicate := seen[key]; duplicate {
			t.Fatalf("%q and %q share the index object %q", previous, environment, key)
		}
		seen[key] = environment
	}
}

func TestNewRefusesAnUnboundedConfiguration(t *testing.T) {
	cfg := Config{
		Environment:       testEnvironment,
		SnapshotClassName: testClass,
		Deadline:          2,
		RequestTimeout:    3,
	}
	if _, err := New(cfg, Deps{}); err == nil {
		t.Fatal("New accepted a request timeout longer than the decision it belongs to")
	}
}

func TestNewRequiresEveryDependency(t *testing.T) {
	cfg := Config{Environment: testEnvironment, SnapshotClassName: testClass}
	repository, err := restoreindex.New(&fakeStore{}, testEnvironment, func(string, ...any) {})
	if err != nil {
		t.Fatalf("building the index repository: %v", err)
	}
	classes := k8sfake.NewSimpleClientset().StorageV1().StorageClasses()
	for _, testCase := range []struct {
		name string
		deps Deps
	}{
		{"a storage class reader", Deps{Indexes: repository, Presence: newFakePresence(), Pairs: &scriptedPairs{}}},
		{"a restore index repository", Deps{Classes: classes, Presence: newFakePresence(), Pairs: &scriptedPairs{}}},
		{"a backup presence probe", Deps{Classes: classes, Indexes: repository, Pairs: &scriptedPairs{}}},
		{"a prepared pair reader", Deps{Classes: classes, Indexes: repository, Presence: newFakePresence()}},
	} {
		if _, err := New(cfg, testCase.deps); err == nil {
			t.Errorf("New accepted a decider without %s", testCase.name)
		}
	}
}
