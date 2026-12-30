// Package config reads the audit's entire configuration from the environment.
//
// Everything has a default except the two values that identify what is being
// audited; a configuration the process cannot act on is refused at startup
// rather than half-applied.
//
// The two directories are separate mounts on purpose. The host path holds the
// authoritative witness journal, the ledger, the block marker and the archives,
// so they survive the claim's teardown; the claim's own mount holds a mirror of
// that journal, so a snapshot of the volume carries the data-side prefix of it.
// Each mount has its own byte cap.
package config

import (
	"fmt"
	"strconv"
	"strings"
)

// Environment variables.
const (
	EnvPodNamespace  = "POD_NAMESPACE"
	EnvPVCName       = "PVC_NAME"
	EnvLonghornNS    = "LONGHORN_NAMESPACE"
	EnvRecurringJob  = "RECURRING_JOB"
	EnvDataDir       = "DATA_DIR"
	EnvAuditDir      = "AUDIT_DIR"
	EnvMaxDataBytes  = "MAX_DATA_BYTES"
	EnvMaxAuditBytes = "MAX_AUDIT_BYTES"
)

// Defaults.
const (
	DefaultLonghornNamespace = "longhorn-system"
	DefaultRecurringJob      = "longhorn-backup-frequent"
	DefaultDataDir           = "/data"
	DefaultAuditDir          = "/audit"
	DefaultMaxDataBytes      = 64 << 20
	// DefaultMaxAuditBytes is larger than DefaultMaxDataBytes because the host
	// path now holds a full copy of the journal the claim's mount mirrors, plus
	// the ledger, the marker and one archive per recovery. The mirror stops at
	// MaxDataBytes first, so the journal is bounded by the smaller of the two.
	DefaultMaxAuditBytes = 96 << 20
)

// Config is the resolved runtime configuration.
type Config struct {
	// PodNamespace and PVCName are the claim being audited.
	PodNamespace string
	PVCName      string
	// LonghornNamespace and RecurringJob scope the Longhorn CRs the audit
	// reads and the backups it accepts.
	LonghornNamespace string
	RecurringJob      string
	// DataDir is the claim's own mount: it holds the mirror of the witness
	// journal and is bounded by MaxDataBytes.
	DataDir string
	// AuditDir is the host path: it holds the authoritative witness journal, the
	// ledger, the block marker and the archives, and is bounded by
	// MaxAuditBytes.
	AuditDir string
	// MaxDataBytes and MaxAuditBytes cap every byte the audit occupies in
	// DataDir and AuditDir. Neither cap is enforced by deleting evidence.
	MaxDataBytes  int64
	MaxAuditBytes int64
}

// FromEnv reads the configuration through getenv.
func FromEnv(getenv func(string) string) (Config, error) {
	cfg := Config{
		PodNamespace:      strings.TrimSpace(getenv(EnvPodNamespace)),
		PVCName:           strings.TrimSpace(getenv(EnvPVCName)),
		LonghornNamespace: defaulted(getenv, EnvLonghornNS, DefaultLonghornNamespace),
		RecurringJob:      defaulted(getenv, EnvRecurringJob, DefaultRecurringJob),
		DataDir:           defaulted(getenv, EnvDataDir, DefaultDataDir),
		AuditDir:          defaulted(getenv, EnvAuditDir, DefaultAuditDir),
	}
	var err error
	if cfg.MaxDataBytes, err = bytesEnv(getenv, EnvMaxDataBytes, DefaultMaxDataBytes); err != nil {
		return Config{}, err
	}
	if cfg.MaxAuditBytes, err = bytesEnv(getenv, EnvMaxAuditBytes, DefaultMaxAuditBytes); err != nil {
		return Config{}, err
	}

	switch {
	case cfg.PodNamespace == "":
		return Config{}, fmt.Errorf("config: %s is required", EnvPodNamespace)
	case cfg.PVCName == "":
		return Config{}, fmt.Errorf("config: %s is required", EnvPVCName)
	}
	if cfg.DataDir == cfg.AuditDir {
		return Config{}, fmt.Errorf("config: %s and %s must be different directories, so the witness journal and its mirror can be lost independently",
			EnvDataDir, EnvAuditDir)
	}
	return cfg, nil
}

func defaulted(getenv func(string) string, key, fallback string) string {
	if value := strings.TrimSpace(getenv(key)); value != "" {
		return value
	}
	return fallback
}

func bytesEnv(getenv func(string) string, key string, fallback int64) (int64, error) {
	raw := strings.TrimSpace(getenv(key))
	if raw == "" {
		return fallback, nil
	}
	value, err := strconv.ParseInt(raw, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("config: %s=%q is not a byte count: %w", key, raw, err)
	}
	if value <= 0 {
		return 0, fmt.Errorf("config: %s=%q must be positive", key, raw)
	}
	return value, nil
}
