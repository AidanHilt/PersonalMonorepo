// Command main is the restore-scanner function: a miura funcrepo function that
// runs once a minute (see miura.yaml) and repopulates PVCs whose names were
// previously bound to a Longhorn volume that has since been deleted.
//
// Repopulation works by setting spec.fromBackup on the Longhorn Volume CR the
// recreated claim's volume will carry, because that is what Longhorn 1.8
// initiates a restore from at attach time (the backup URL is used verbatim).
// The volume has to still be pre-attach for the patch to be honored, which is
// why the schedule is a minute and why a volume that got away is logged with
// manual-intervention guidance instead of being patched late.
//
// One Knative PingSource delivery is one tick; the HTTP server exists only to
// receive those deliveries, exactly like the other schedule-triggered functions
// in this directory. A scan's memory lives entirely in the restore-mappings
// ConfigMap, so a cold start between ticks costs nothing and a restart loses
// nothing.
//
// A second restore path may run alongside it: the CSI reconciler
// (internal/csireconcile) keeps one environment's restore index in the Longhorn
// backup plane and prepares the pre-provisioned CSI snapshot pair a restore
// would be admitted from. It runs only when the deployment enables it, and it
// admits nothing and deletes nothing: it records history and prepares wrappers.
// Its configuration and backup-plane credentials arrive as environment
// variables, from a GitOps ConfigMap and a Vault-synced Secret that miura.yaml's
// runtime.envFrom references.
//
// Every configured path is attempted on every delivery, whatever the others did.
// A path whose own configuration is unusable performs no work and fails every
// delivery, so a misconfigured path is reported instead of taking the working
// paths down with it.
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"k8s.io/client-go/dynamic"
	coordinationclient "k8s.io/client-go/kubernetes/typed/coordination/v1"
	corev1client "k8s.io/client-go/kubernetes/typed/core/v1"
	"k8s.io/client-go/rest"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/csireconcile"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restorestore"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/scanner"
)

// scanTimeout bounds one path's tick. Two paths in one delivery still fit inside
// Knative's 300s request timeout, and it sits well over the handful of API calls
// a tick makes.
const scanTimeout = 2 * time.Minute

// The environment the CSI reconciler's configuration is read from. The
// RESTORE_CSI_* names other than the credential pair are the keys of the
// GitOps-rendered `restore-csi-config` ConfigMap, and the pair are the keys of
// the Vault-synced `restore-csi-credentials` Secret; both are referenced by
// name from miura.yaml's runtime.envFrom.
const (
	envCSIEnabled           = "RESTORE_CSI_ENABLED"
	envCSIEnvironment       = "RESTORE_CSI_ENVIRONMENT"
	envCSISnapshotClass     = "RESTORE_CSI_SNAPSHOT_CLASS"
	envCSIHolderIdentity    = "RESTORE_CSI_HOLDER_IDENTITY"
	envCSINamespace         = "RESTORE_CSI_NAMESPACE"
	envCSILeaseName         = "RESTORE_CSI_LEASE_NAME"
	envCSILonghornNamespace = "RESTORE_CSI_LONGHORN_NAMESPACE"
	envCSIBackupEndpoint    = "RESTORE_CSI_BACKUP_ENDPOINT"
	envCSIBackupBucket      = "RESTORE_CSI_BACKUP_BUCKET"
	envCSIBackupPrefix      = "RESTORE_CSI_BACKUP_PREFIX"
	envCSIBackupRegion      = "RESTORE_CSI_BACKUP_REGION"
	envCSIAccessKeyID       = "RESTORE_CSI_ACCESS_KEY_ID"
	envCSISecretAccessKey   = "RESTORE_CSI_SECRET_ACCESS_KEY"
)

func main() {
	restoreScanner, err := scanner.NewInCluster(scanner.DefaultConfig())
	if err != nil {
		log.Fatalf("restore-scanner: %v", err)
	}

	run := newRestoreRun(legacyPath(restoreScanner), csiPathFromEnv(os.Getenv))

	http.HandleFunc("/", handle(run))

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	log.Printf("restore-scanner listening on :%s", port)
	if err := http.ListenAndServe(":"+port, nil); err != nil {
		log.Fatalf("restore-scanner: %v", err)
	}
}

// pathFunc is one restore path's per-delivery entry point. It renders what the
// path did, whether it did any work at all, and its failure when it had one.
type pathFunc func(ctx context.Context) (report string, ran bool, err error)

// namedPath is one restore path as a delivery runs it.
type namedPath struct {
	// name identifies the path in logs and errors.
	name string
	// run is the path's entry point.
	run pathFunc
}

// outcome is how one path ended one delivery.
type outcome struct {
	// name identifies the path.
	name string
	// report renders what the path did, empty when it did not report anything.
	report string
	// ran is false when the path performed no work: it is disabled, a run of this
	// process was already in progress, another run holds the lease, or the path
	// could not be configured at all.
	ran bool
	// err is the path's failure, nil when it did not fail.
	err error
}

// String renders the outcome for logging, never claiming a run that did not happen.
func (o outcome) String() string {
	switch {
	case o.err != nil && o.report == "":
		return fmt.Sprintf("%s failed: %v", o.name, o.err)
	case o.err != nil:
		return fmt.Sprintf("%s failed after %s: %v", o.name, o.report, o.err)
	case !o.ran:
		return fmt.Sprintf("%s did no work: %s", o.name, o.report)
	default:
		return fmt.Sprintf("%s complete: %s", o.name, o.report)
	}
}

// restoreRun is what one delivery runs: every restore path the process has.
type restoreRun struct {
	// paths are attempted in order, each of them whatever the others did.
	paths []namedPath
}

// newRestoreRun assembles the paths one delivery attempts. A nil path is one the
// deployment did not configure, and is left out rather than attempted.
func newRestoreRun(scan, csi pathFunc) *restoreRun {
	paths := make([]namedPath, 0, 2)
	for _, candidate := range []namedPath{{name: "scan", run: scan}, {name: "csi", run: csi}} {
		if candidate.run != nil {
			paths = append(paths, candidate)
		}
	}
	return &restoreRun{paths: paths}
}

// restore attempts every configured path once and reports how each one ended.
func (run *restoreRun) restore(ctx context.Context) []outcome {
	outcomes := make([]outcome, 0, len(run.paths))
	for _, restorePath := range run.paths {
		pathCtx, cancel := context.WithTimeout(ctx, scanTimeout)
		report, ran, err := restorePath.run(pathCtx)
		cancel()
		outcomes = append(outcomes, outcome{name: restorePath.name, report: report, ran: ran, err: err})
	}
	return outcomes
}

// legacyPath runs the legacy scanner's scan.
func legacyPath(restoreScanner *scanner.Scanner) pathFunc {
	return func(ctx context.Context) (string, bool, error) {
		report, err := restoreScanner.Run(ctx)
		return report.String(), true, err
	}
}

// csiPath runs one CSI reconciliation.
func csiPath(reconciler *csireconcile.Reconciler) pathFunc {
	return func(ctx context.Context) (string, bool, error) {
		report, err := reconciler.Run(ctx)
		return report.String(), report.LeaseAcquired, err
	}
}

// brokenPath is a path the deployment enabled but configured unusably: it does no
// work and reports why on every delivery.
func brokenPath(cause error) pathFunc {
	return func(context.Context) (string, bool, error) {
		return "", false, cause
	}
}

// csiPathFromEnv returns the CSI restore path the deployment's environment opts in
// to, nil when it does not opt in.
//
// A deployment that opts in but cannot be configured gets a path that fails every
// delivery instead of a quietly missing one: the CSI work it asked for never
// happens on a guess, and the legacy path keeps running.
func csiPathFromEnv(get func(string) string) pathFunc {
	cfg, enabled, err := csiConfigFromEnv(get)
	if err != nil {
		log.Printf("restore-scanner: CSI reconciliation is unavailable: %v", err)
		return brokenPath(err)
	}
	if !enabled {
		log.Printf("restore-scanner: CSI reconciliation is disabled")
		return nil
	}
	reconciler, err := newCSIReconciler(cfg)
	if err != nil {
		log.Printf("restore-scanner: CSI reconciliation is unavailable: %v", err)
		return brokenPath(err)
	}
	log.Printf(
		"restore-scanner: CSI reconciliation enabled for environment %q: backup target %s, snapshot class %q",
		cfg.Environment, cfg.storeConfig(), cfg.SnapshotClass,
	)
	return csiPath(reconciler)
}

// csiConfig is the CSI reconciler's deployment configuration. Nothing in it is
// defaulted to an environment: a cluster that opts in states every identity it
// reconciles under.
type csiConfig struct {
	// Environment names the restore index and the snapshot objects this process
	// prepares, and is what makes one environment's index distinct from another's.
	Environment string
	// SnapshotClass is the Retain VolumeSnapshotClass the prepared pair names.
	SnapshotClass string
	// HolderIdentity identifies this process in the reconcile lease.
	HolderIdentity string
	// Namespace holds the lease.
	Namespace string
	// LeaseName is the lease object's name.
	LeaseName string
	// LonghornNamespace holds Longhorn's own Backup CRs.
	LonghornNamespace string
	// Endpoint, Bucket, Prefix and Region address the backup target.
	Endpoint string
	Bucket   string
	Prefix   string
	Region   string
	// AccessKeyID and SecretAccessKey are the backup target's static key pair.
	AccessKeyID     string
	SecretAccessKey string
}

// indexKey is the environment's restore index object, named after the environment
// so two environments can never share one index.
func indexKey(environment string) string {
	return fmt.Sprintf("restore-index-%s.json", environment)
}

// storeConfig addresses the backup target the reconciler reads and writes.
func (c csiConfig) storeConfig() restorestore.Config {
	return restorestore.Config{
		Endpoint:        c.Endpoint,
		Bucket:          c.Bucket,
		Prefix:          c.Prefix,
		Region:          c.Region,
		AccessKeyID:     c.AccessKeyID,
		SecretAccessKey: c.SecretAccessKey,
		IndexKey:        indexKey(c.Environment),
	}
}

// csiConfigFromEnv reads the CSI reconciler's configuration. enabled is false when
// the deployment has not opted in, in which case nothing else is read.
func csiConfigFromEnv(get func(string) string) (cfg csiConfig, enabled bool, err error) {
	switch value := strings.TrimSpace(get(envCSIEnabled)); value {
	case "", "false":
		return csiConfig{}, false, nil
	case "true":
	default:
		return csiConfig{}, false, fmt.Errorf(
			"%s is %q, want \"true\" or \"false\"", envCSIEnabled, value,
		)
	}

	holderIdentity := strings.TrimSpace(get(envCSIHolderIdentity))
	if holderIdentity == "" {
		// The kubelet sets HOSTNAME to the pod's name, which is unique per process
		// and stable across a pod's lifetime.
		holderIdentity = strings.TrimSpace(get("HOSTNAME"))
	}
	cfg = csiConfig{
		Environment:       strings.TrimSpace(get(envCSIEnvironment)),
		SnapshotClass:     strings.TrimSpace(get(envCSISnapshotClass)),
		HolderIdentity:    holderIdentity,
		Namespace:         strings.TrimSpace(get(envCSINamespace)),
		LeaseName:         strings.TrimSpace(get(envCSILeaseName)),
		LonghornNamespace: strings.TrimSpace(get(envCSILonghornNamespace)),
		Endpoint:          strings.TrimSpace(get(envCSIBackupEndpoint)),
		Bucket:            strings.TrimSpace(get(envCSIBackupBucket)),
		Prefix:            strings.TrimSpace(get(envCSIBackupPrefix)),
		Region:            strings.TrimSpace(get(envCSIBackupRegion)),
		// The credentials are taken verbatim: trimming them would change a value the
		// backup plane signs with.
		AccessKeyID:     get(envCSIAccessKeyID),
		SecretAccessKey: get(envCSISecretAccessKey),
	}

	var missing []string
	for _, required := range []struct {
		name  string
		value string
	}{
		{envCSIEnvironment, cfg.Environment},
		{envCSISnapshotClass, cfg.SnapshotClass},
		{envCSIHolderIdentity, cfg.HolderIdentity},
		{envCSIBackupBucket, cfg.Bucket},
		{envCSIAccessKeyID, cfg.AccessKeyID},
		{envCSISecretAccessKey, cfg.SecretAccessKey},
	} {
		if required.value == "" {
			missing = append(missing, required.name)
		}
	}
	if len(missing) > 0 {
		return csiConfig{}, false, fmt.Errorf(
			"CSI reconciliation is enabled with required configuration unset: %s",
			strings.Join(missing, ", "),
		)
	}
	return cfg, true, nil
}

// newCSIReconciler builds the CSI reconciler from the pod's own service account.
func newCSIReconciler(cfg csiConfig) (*csireconcile.Reconciler, error) {
	restConfig, err := rest.InClusterConfig()
	if err != nil {
		return nil, fmt.Errorf("building in-cluster config: %w", err)
	}
	core, err := corev1client.NewForConfig(restConfig)
	if err != nil {
		return nil, fmt.Errorf("building core client: %w", err)
	}
	coordination, err := coordinationclient.NewForConfig(restConfig)
	if err != nil {
		return nil, fmt.Errorf("building coordination client: %w", err)
	}
	dynamicClient, err := dynamic.NewForConfig(restConfig)
	if err != nil {
		return nil, fmt.Errorf("building dynamic client: %w", err)
	}
	return csiReconciler(cfg, core, coordination, dynamicClient)
}

// csiReconciler builds the CSI reconciler over already-constructed clients and the
// backup target cfg addresses.
func csiReconciler(
	cfg csiConfig,
	core corev1client.CoreV1Interface,
	coordination coordinationclient.CoordinationV1Interface,
	dynamicClient dynamic.Interface,
) (*csireconcile.Reconciler, error) {
	backend, err := restorestore.New(cfg.storeConfig())
	if err != nil {
		return nil, fmt.Errorf("addressing the backup target: %w", err)
	}
	// The index object and the presence probe are the same backup-plane target, so
	// one backend answers both.
	deps := csireconcile.Deps{
		Core:         core,
		Coordination: coordination,
		Dynamic:      dynamicClient,
		Index:        backend,
		Presence:     backend,
	}
	config := csireconcile.Config{
		Environment:       cfg.Environment,
		Namespace:         cfg.Namespace,
		LeaseName:         cfg.LeaseName,
		LonghornNamespace: cfg.LonghornNamespace,
		SnapshotClassName: cfg.SnapshotClass,
		HolderIdentity:    cfg.HolderIdentity,
	}
	reconciler, err := csireconcile.New(config, deps)
	if err != nil {
		return nil, fmt.Errorf("building the CSI reconciler: %w", err)
	}
	return reconciler, nil
}

// handle turns one PingSource delivery into one attempt at every restore path.
func handle(run *restoreRun) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var errs []error
		for _, result := range run.restore(r.Context()) {
			log.Printf("restore-scanner: %s", result)
			if result.err != nil {
				errs = append(errs, fmt.Errorf("%s: %w", result.name, result.err))
			}
		}
		if err := errors.Join(errs...); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}
}
