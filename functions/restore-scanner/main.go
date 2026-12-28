// Command main is the restore-scanner function: a miura funcrepo function that
// runs once a minute (see miura.yaml) and repopulates PVCs whose names were
// previously bound to a Longhorn volume that has since been deleted.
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

const scanTimeout = 2 * time.Minute

// envLegacyEnabled turns the legacy scan path off; unset means on.
const envLegacyEnabled = "RESTORE_LEGACY_ENABLED"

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
	run, err := configuredRun(os.Getenv)
	if err != nil {
		log.Fatalf("restore-scanner: %v", err)
	}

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

type pathFunc func(ctx context.Context) (report string, ran bool, err error)

type namedPath struct {
	name string
	run  pathFunc
}

type outcome struct {
	name   string
	report string
	ran    bool
	err    error
}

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

type restoreRun struct {
	paths []namedPath
}

func newRestoreRun(scan, csi pathFunc) *restoreRun {
	paths := make([]namedPath, 0, 2)
	for _, candidate := range []namedPath{{name: "scan", run: scan}, {name: "csi", run: csi}} {
		if candidate.run != nil {
			paths = append(paths, candidate)
		}
	}
	return &restoreRun{paths: paths}
}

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

func configuredRun(get func(string) string) (*restoreRun, error) {
	legacy, err := legacyPathFromEnv(get)
	if err != nil {
		return nil, err
	}
	return newRestoreRun(legacy, csiPathFromEnv(get)), nil
}

func legacyPathFromEnv(get func(string) string) (pathFunc, error) {
	enabled, err := legacyEnabled(get)
	if err != nil {
		return nil, err
	}
	if !enabled {
		log.Printf("restore-scanner: the legacy restore path is disabled by %s", envLegacyEnabled)
		return nil, nil
	}
	restoreScanner, err := scanner.NewInCluster(scanner.DefaultConfig())
	if err != nil {
		return nil, err
	}
	return legacyPath(restoreScanner), nil
}

func legacyEnabled(get func(string) string) (bool, error) {
	switch value := strings.TrimSpace(get(envLegacyEnabled)); value {
	case "", "true":
		return true, nil
	case "false":
		return false, nil
	default:
		return false, fmt.Errorf("%s is %q, want \"true\" or \"false\"", envLegacyEnabled, value)
	}
}

func legacyPath(restoreScanner *scanner.Scanner) pathFunc {
	return func(ctx context.Context) (string, bool, error) {
		report, err := restoreScanner.Run(ctx)
		return report.String(), true, err
	}
}

func csiPath(reconciler *csireconcile.Reconciler) pathFunc {
	return func(ctx context.Context) (string, bool, error) {
		report, err := reconciler.Run(ctx)
		return report.String(), report.LeaseAcquired, err
	}
}

func brokenPath(cause error) pathFunc {
	return func(context.Context) (string, bool, error) {
		return "", false, cause
	}
}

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

type csiConfig struct {
	Environment       string
	SnapshotClass     string
	HolderIdentity    string
	Namespace         string
	LeaseName         string
	LonghornNamespace string
	Endpoint          string
	Bucket            string
	Prefix            string
	Region            string
	AccessKeyID       string
	SecretAccessKey   string
}

func indexKey(environment string) string {
	return fmt.Sprintf("restore-index-%s.json", environment)
}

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
		AccessKeyID:       get(envCSIAccessKeyID),
		SecretAccessKey:   get(envCSISecretAccessKey),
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
