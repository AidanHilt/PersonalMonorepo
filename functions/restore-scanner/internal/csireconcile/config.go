package csireconcile

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"time"
)

const (
	// LonghornDriver is the CSI driver of a Longhorn-backed volume and of the
	// snapshot objects derived from its backups.
	LonghornDriver = "driver.longhorn.io"
	// SnapshotRetainPolicy is the deletion policy a content carries, so deleting
	// the wrapper never deletes the backup behind it.
	SnapshotRetainPolicy = "Retain"

	// defaultRunTimeout bounds one scheduled run end to end.
	defaultRunTimeout = 2 * time.Minute
	// defaultRequestTimeout bounds one Kubernetes or backup-plane request.
	defaultRequestTimeout = 15 * time.Second
	// defaultLeaseDuration is how long a run's ownership survives without being
	// renewed. A run has to finish inside it, which New enforces.
	defaultLeaseDuration = 5 * time.Minute

	// defaultNamespace is where the function and its lease live.
	defaultNamespace = "miura"
	// defaultLeaseName is the lease that keeps overlapping runs apart.
	defaultLeaseName = "restore-csi-reconcile"
	// defaultLonghornNamespace holds Longhorn's own CRs.
	defaultLonghornNamespace = "longhorn-system"
)

// defaultLonghornAPIVersions are tried in order when listing Backup CRs, so a
// CRD served under only one of them still works.
var defaultLonghornAPIVersions = []string{"v1beta2", "v1beta1"}

// Config is everything about its surroundings the reconciler has to be told. The
// names in here are a contract with objects provisioned outside the function, so
// they are declared once and never repeated as literals.
type Config struct {
	// Environment names the environment the restore index and the generated
	// snapshot objects belong to.
	Environment string
	// Namespace holds the lease that serializes runs.
	Namespace string
	// LeaseName is the lease object's name.
	LeaseName string
	// LonghornNamespace holds Longhorn's own Backup CRs.
	LonghornNamespace string
	// LonghornAPIVersions are tried in order when listing Backup CRs.
	LonghornAPIVersions []string
	// SnapshotClassName is the VolumeSnapshotClass both generated objects name.
	// The class is provisioned outside the function and is never defaulted here,
	// because a snapshot prepared under the wrong class is not a restore source.
	SnapshotClassName string
	// HolderIdentity identifies this process, its pod name being the natural
	// choice. Every run appends a token to it, so two runs of one process are
	// told apart in the lease.
	HolderIdentity string
	// RunTimeout bounds one run end to end.
	RunTimeout time.Duration
	// RequestTimeout bounds one request, Kubernetes or backup-plane.
	RequestTimeout time.Duration
	// LeaseDuration is how long a run's ownership survives without renewal. It
	// has to outlast a run, which New enforces.
	LeaseDuration time.Duration
	// RunToken produces one run's unique token. It defaults to sixteen hex
	// characters of crypto/rand randomness.
	RunToken func() (string, error)
	// Now is the clock, defaulting to time.Now.
	Now func() time.Time
	// Logf reports one line to the run's log, defaulting to log.Printf.
	Logf func(format string, args ...any)
}

// withDefaults fills in what a caller left empty and rejects a configuration that
// cannot keep one run inside its own ownership.
func (c Config) withDefaults() (Config, error) {
	if c.Environment == "" {
		return Config{}, errors.New("environment is required")
	}
	if c.SnapshotClassName == "" {
		return Config{}, errors.New("snapshot class name is required")
	}
	if c.HolderIdentity == "" {
		return Config{}, errors.New("holder identity is required")
	}
	if c.Namespace == "" {
		c.Namespace = defaultNamespace
	}
	if c.LeaseName == "" {
		c.LeaseName = defaultLeaseName
	}
	if c.LonghornNamespace == "" {
		c.LonghornNamespace = defaultLonghornNamespace
	}
	if len(c.LonghornAPIVersions) == 0 {
		c.LonghornAPIVersions = defaultLonghornAPIVersions
	}
	if c.RunTimeout <= 0 {
		c.RunTimeout = defaultRunTimeout
	}
	if c.RequestTimeout <= 0 {
		c.RequestTimeout = defaultRequestTimeout
	}
	if c.LeaseDuration <= 0 {
		c.LeaseDuration = defaultLeaseDuration
	}
	if c.RunToken == nil {
		c.RunToken = defaultRunToken
	}
	if c.Now == nil {
		c.Now = time.Now
	}
	if c.Logf == nil {
		c.Logf = log.Printf
	}
	if c.RequestTimeout > c.RunTimeout {
		return Config{}, fmt.Errorf(
			"request timeout %s is longer than the %s run it has to fit in",
			c.RequestTimeout, c.RunTimeout,
		)
	}
	if c.LeaseDuration <= c.RunTimeout {
		return Config{}, fmt.Errorf(
			"lease duration %s does not outlast the %s run it serializes",
			c.LeaseDuration, c.RunTimeout,
		)
	}
	return c, nil
}

// defaultRunToken is eight random bytes in hex, which is unique enough that two
// runs of one process cannot mistake each other's ownership for their own.
func defaultRunToken() (string, error) {
	var token [8]byte
	if _, err := rand.Read(token[:]); err != nil {
		return "", fmt.Errorf("reading random bytes: %w", err)
	}
	return hex.EncodeToString(token[:]), nil
}
