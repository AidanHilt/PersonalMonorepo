// Package decision answers one admission question: a claim is being created, and
// the restore index either has history for that namespace and claim or it does
// not. The answer is fresh (touch nothing), restore (bind it to the prepared
// snapshot of its previous volume's newest usable backup), or deny (refuse the
// create rather than silently provision an empty volume).
//
// Every answer is computed from the cluster and the backup plane as they are at
// request time: the index object is read per request and the snapshot pair is
// validated from live Kubernetes, never from a cached report and never from an
// annotation a caller could write. Nothing here writes to the backup plane or the
// cluster.
package decision

import (
	"errors"
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restorestore"
)

const (
	// The environment names below are a contract with the rclone-bridge chart's
	// `restore-csi-config` ConfigMap and the Vault-synced
	// `restore-csi-credentials` Secret: the function reads both through
	// `runtime.envFrom`, so the ConfigMap's keys are these variables.
	envEnvironment   = "RESTORE_CSI_ENVIRONMENT"
	envSnapshotClass = "RESTORE_CSI_SNAPSHOT_CLASS"
	envEndpoint      = "RESTORE_CSI_BACKUP_ENDPOINT"
	envBucket        = "RESTORE_CSI_BACKUP_BUCKET"
	envPrefix        = "RESTORE_CSI_BACKUP_PREFIX"
	envRegion        = "RESTORE_CSI_BACKUP_REGION"
	envAccessKeyID   = "RESTORE_CSI_ACCESS_KEY_ID"
	envSecretKey     = "RESTORE_CSI_SECRET_ACCESS_KEY"
)

const (
	// DefaultDeadline bounds one decision end to end. It sits under the Function's
	// own runtime timeout and far under a webhook's, so a slow backup plane is a
	// refusal instead of a stalled kube-apiserver.
	DefaultDeadline = 8 * time.Second
	// DefaultRequestTimeout bounds one Kubernetes or backup-plane request.
	DefaultRequestTimeout = 3 * time.Second
)

// Config is the deployment's identity and its bounds. Nothing in it is defaulted
// to an environment: a cluster states the environment, the snapshot class and the
// backup target it decides against.
type Config struct {
	// Environment names the restore index this function reads.
	Environment string
	// SnapshotClassName is the class every prepared pair is expected to name.
	SnapshotClassName string
	// Target addresses the backup plane the restore index lives in. Its IndexKey
	// is the environment's index object.
	Target restorestore.Config
	// Deadline bounds one decision end to end.
	Deadline time.Duration
	// RequestTimeout bounds one request inside a decision.
	RequestTimeout time.Duration
	// Logf reports one line to the function's log, defaulting to log.Printf.
	Logf func(format string, args ...any)
}

// String renders the configuration with the backup plane's key pair redacted.
func (c Config) String() string {
	return fmt.Sprintf(
		"decision.Config{environment=%q snapshot_class=%q target=%s deadline=%s request_timeout=%s}",
		c.Environment, c.SnapshotClassName, c.Target, c.Deadline, c.RequestTimeout,
	)
}

// withDefaults fills in the bounds and rejects a configuration that cannot answer
// a question about one environment.
func (c Config) withDefaults() (Config, error) {
	if c.Environment == "" {
		return Config{}, fmt.Errorf("%s is required", envEnvironment)
	}
	if c.SnapshotClassName == "" {
		return Config{}, fmt.Errorf("%s is required", envSnapshotClass)
	}
	if c.Target.IndexKey == "" {
		c.Target.IndexKey = IndexKey(c.Environment)
	}
	if c.Deadline <= 0 {
		c.Deadline = DefaultDeadline
	}
	if c.RequestTimeout <= 0 {
		c.RequestTimeout = DefaultRequestTimeout
	}
	if c.Logf == nil {
		c.Logf = log.Printf
	}
	if c.RequestTimeout > c.Deadline {
		return Config{}, fmt.Errorf(
			"request timeout %s does not fit inside the %s decision it belongs to",
			c.RequestTimeout, c.Deadline,
		)
	}
	return c, nil
}

// IndexKey is the environment's restore index object key, relative to the backup
// target's directory. The environment is part of the name, so two environments
// can never share one index.
func IndexKey(environment string) string {
	return "restore-index-" + environment + ".json"
}

// ConfigFromEnv reads the deployment's configuration. A cluster that has not
// opted into CSI restore has none of it, which is an error rather than a
// silently disabled decision: a webhook that asks this function always gets an
// answer, and only a deployment that was meant to answer can give one.
func ConfigFromEnv(get func(string) string) (Config, error) {
	cfg := Config{
		Environment:       strings.TrimSpace(get(envEnvironment)),
		SnapshotClassName: strings.TrimSpace(get(envSnapshotClass)),
		Target: restorestore.Config{
			Endpoint: strings.TrimSpace(get(envEndpoint)),
			Bucket:   strings.TrimSpace(get(envBucket)),
			Prefix:   strings.TrimSpace(get(envPrefix)),
			Region:   strings.TrimSpace(get(envRegion)),
			// The credentials are taken verbatim: trimming them would change a
			// value the backup plane signs with.
			AccessKeyID:     get(envAccessKeyID),
			SecretAccessKey: get(envSecretKey),
		},
	}

	var missing []string
	for _, required := range []struct {
		name  string
		value string
	}{
		{envEnvironment, cfg.Environment},
		{envSnapshotClass, cfg.SnapshotClassName},
		{envBucket, cfg.Target.Bucket},
		{envAccessKeyID, cfg.Target.AccessKeyID},
		{envSecretKey, cfg.Target.SecretAccessKey},
	} {
		if required.value == "" {
			missing = append(missing, required.name)
		}
	}
	if len(missing) > 0 {
		return Config{}, errors.New("restore decisions need configuration this deployment does not carry: " +
			strings.Join(missing, ", "))
	}
	return cfg.withDefaults()
}
