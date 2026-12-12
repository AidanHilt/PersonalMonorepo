package scanner

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"maps"
	"net/url"
	"strings"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/dynamic"
	corev1client "k8s.io/client-go/kubernetes/typed/core/v1"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/util/retry"
)

const (
	// AutoRestoreLabel opts a PVC out of automatic repopulation when it is set
	// to "false". Any other value (including absent) means "restore me".
	AutoRestoreLabel = "backup.aidanhilt.com/auto-restore"
	// RestoreAnnotation is the Longhorn restore-from-backup reference stamped on
	// a PVC that is being repopulated from a backup.
	RestoreAnnotation = "longhorn.io/from-backup"
	// LonghornDriver is the CSI driver of a Longhorn-backed PersistentVolume.
	LonghornDriver = "driver.longhorn.io"

	// longhornGroup is the API group of Longhorn's own CRs.
	longhornGroup = "longhorn.io"
	// backupVolumeLabel and backupNameLabel are the labels Longhorn's backup
	// controller writes onto every Backup CR.
	backupVolumeLabel = "backup-volume"
	backupNameLabel   = "backup-name"
	// backupTargetSetting is the settings.longhorn.io CR holding the configured
	// backupstore URL, used when a Backup CR carries no status.url of its own.
	backupTargetSetting = "backup-target"
)

// Config is everything about the surrounding cluster this function needs to
// know. Names in here are a hard contract with the objects provisioned outside
// the function (the ConfigMap and its ServiceAccount's RBAC), so they are
// declared once and never repeated as literals.
type Config struct {
	// Namespace holds the restore-mappings ConfigMap.
	Namespace string
	// ConfigMapName is the pre-existing ConfigMap carrying the last-known map.
	ConfigMapName string
	// LonghornNamespace holds Longhorn's own CRs.
	LonghornNamespace string
	// LonghornAPIVersions are tried in order when addressing Longhorn's CRs, so
	// a CRD served under only one of them still works.
	LonghornAPIVersions []string
}

// DefaultConfig returns the configuration the function runs with in the cluster.
func DefaultConfig() Config {
	return Config{
		Namespace:           "miura",
		ConfigMapName:       "restore-mappings",
		LonghornNamespace:   "longhorn-system",
		LonghornAPIVersions: []string{"v1beta2", "v1beta1"},
	}
}

// withDefaults fills in anything a caller left empty, so tests (and any future
// caller) only have to state what they care about.
func (c Config) withDefaults() Config {
	defaults := DefaultConfig()
	if c.Namespace == "" {
		c.Namespace = defaults.Namespace
	}
	if c.ConfigMapName == "" {
		c.ConfigMapName = defaults.ConfigMapName
	}
	if c.LonghornNamespace == "" {
		c.LonghornNamespace = defaults.LonghornNamespace
	}
	if len(c.LonghornAPIVersions) == 0 {
		c.LonghornAPIVersions = defaults.LonghornAPIVersions
	}
	return c
}

// Report summarizes one scan, for the log line and the HTTP response.
type Report struct {
	// Known is how many PVCs exist cluster-wide.
	Known int
	// Appeared and Vanished are how many PVCs this tick saw for the first time
	// and how many it noticed are gone.
	Appeared int
	Vanished int
	// Restored is how many PVCs were annotated with a restore reference.
	Restored int
	// Skipped is how many appeared PVCs had nothing to do (opted out, or no
	// completed backup of the mapped volume).
	Skipped int
	// Failed is how many appeared PVCs hit an error and will be retried on the
	// next tick.
	Failed int
}

// String renders the report for logging.
func (r Report) String() string {
	return fmt.Sprintf(
		"pvc=%d appeared=%d vanished=%d restored=%d skipped=%d failed=%d",
		r.Known, r.Appeared, r.Vanished, r.Restored, r.Skipped, r.Failed,
	)
}

// claimState is one PVC plus the Longhorn volume handle it is bound through, if
// any ("", until it is bound to a Longhorn-backed PV).
type claimState struct {
	pvc    *corev1.PersistentVolumeClaim
	handle string
}

// Scanner performs one scan per call. It holds no state between calls: the
// ConfigMap is the state, which is what makes a restart (or a scale-from-zero
// cold start) harmless.
type Scanner struct {
	cfg     Config
	core    corev1client.CoreV1Interface
	dynamic dynamic.Interface
	logf    func(format string, args ...any)
}

// New builds a Scanner over an already-constructed pair of clients.
func New(cfg Config, core corev1client.CoreV1Interface, dyn dynamic.Interface) *Scanner {
	return &Scanner{cfg: cfg.withDefaults(), core: core, dynamic: dyn, logf: log.Printf}
}

// NewInCluster builds a Scanner from the pod's own service account.
func NewInCluster(cfg Config) (*Scanner, error) {
	restConfig, err := rest.InClusterConfig()
	if err != nil {
		return nil, fmt.Errorf("building in-cluster config: %w", err)
	}
	core, err := corev1client.NewForConfig(restConfig)
	if err != nil {
		return nil, fmt.Errorf("building core client: %w", err)
	}
	dyn, err := dynamic.NewForConfig(restConfig)
	if err != nil {
		return nil, fmt.Errorf("building dynamic client: %w", err)
	}
	return New(cfg, core, dyn), nil
}

// Run performs one scan.
//
// Errors never abort the tick half-way in a way that loses work: each PVC that
// fails is reported and left out of the last-known map (so the next tick retries
// it), while everything that succeeded is still recorded. The returned error is
// the aggregate, for logging and for the HTTP response.
func (s *Scanner) Run(ctx context.Context) (Report, error) {
	var report Report

	cm, err := s.core.ConfigMaps(s.cfg.Namespace).Get(ctx, s.cfg.ConfigMapName, metav1.GetOptions{})
	if err != nil {
		// The ConfigMap is provisioned outside this function; a missing one is a
		// wiring problem, not something to silently paper over by creating it.
		return report, fmt.Errorf("reading configmap %s/%s: %w", s.cfg.Namespace, s.cfg.ConfigMapName, err)
	}
	previous := parseState(cm.Data)

	claims, err := s.snapshot(ctx)
	if err != nil {
		return report, err
	}

	// seen is the PVC set as of this tick, handle included ("" when there is no
	// Longhorn volume behind the claim yet).
	seen := make(map[string]string, len(claims))
	for id, claim := range claims {
		seen[id] = claim.handle
	}
	appeared, vanished := diffIDs(seen, previous.current)
	report.Known, report.Appeared, report.Vanished = len(seen), len(appeared), len(vanished)

	next := state{
		current: make(map[string]string, len(seen)),
		deleted: make(map[string]string, len(previous.deleted)),
		foreign: previous.foreign,
	}
	// Archive first: a vanished PVC's handle is the restore source for whatever
	// takes its name next, and it is only available in the previous state.
	for id, handle := range previous.deleted {
		next.deleted[id] = handle
	}
	for _, id := range vanished {
		if handle := previous.current[id]; handle != "" {
			next.deleted[id] = handle
		}
	}

	var errs []error
	appearedSet := make(map[string]struct{}, len(appeared))
	for _, id := range appeared {
		appearedSet[id] = struct{}{}
		claim := claims[id]
		if err := s.repopulate(ctx, claim, &next, &report); err != nil {
			report.Failed++
			errs = append(errs, fmt.Errorf("%s: %w", id, err))
			// Deliberately not recorded: an unrecorded PVC reappears next tick,
			// which is exactly the retry the plan calls for.
			continue
		}
		next.current[id] = claim.handle
	}

	// Every other existing PVC is just refreshed.
	for id, handle := range seen {
		if _, isNew := appearedSet[id]; isNew {
			continue
		}
		if handle == "" {
			// Never downgrade a known handle to "": a PV read that missed is
			// likelier than a claim losing its volume, and the old handle is what
			// a later re-creation of this claim needs.
			handle = previous.current[id]
		}
		next.current[id] = handle
	}

	if err := s.save(ctx, next); err != nil {
		errs = append(errs, err)
	}
	return report, errors.Join(errs...)
}

// snapshot lists every PVC cluster-wide and resolves the Longhorn volume handle
// behind each one.
func (s *Scanner) snapshot(ctx context.Context) (map[string]*claimState, error) {
	claims, err := s.core.PersistentVolumeClaims(metav1.NamespaceAll).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("listing persistentvolumeclaims: %w", err)
	}
	volumes, err := s.core.PersistentVolumes().List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("listing persistentvolumes: %w", err)
	}

	handles := make(map[string]string, len(volumes.Items))
	for i := range volumes.Items {
		volume := &volumes.Items[i]
		if volume.Spec.CSI == nil {
			continue
		}
		if volume.Spec.CSI.Driver != LonghornDriver || volume.Spec.CSI.VolumeHandle == "" {
			continue
		}
		handles[volume.Name] = volume.Spec.CSI.VolumeHandle
	}

	out := make(map[string]*claimState, len(claims.Items))
	for i := range claims.Items {
		claim := &claims.Items[i]
		entry := &claimState{pvc: claim}
		// A claim without a bound PV has no handle yet; that is normal (and it is
		// still recorded, so the "appeared" edge only ever fires once).
		if claim.Spec.VolumeName != "" && claim.Status.Phase == corev1.ClaimBound {
			entry.handle = handles[claim.Spec.VolumeName]
		}
		out[pvcID(claim.Namespace, claim.Name)] = entry
	}
	return out, nil
}

// repopulate stamps a restore reference on one appeared PVC, when its name was
// previously bound to a volume and that volume has a completed backup.
func (s *Scanner) repopulate(ctx context.Context, claim *claimState, next *state, report *Report) error {
	id := pvcID(claim.pvc.Namespace, claim.pvc.Name)
	handle := next.deleted[id]
	if handle == "" {
		// Nothing was ever mapped under this namespace/name: a genuinely new PVC,
		// not a repopulation.
		return nil
	}
	if optedOut(claim.pvc) {
		report.Skipped++
		// The mapping is kept: the opt-out is a property of this PVC object, so a
		// later re-creation (whose label may differ) can still be restored.
		s.logf("claim %s: previously volume %s, skipped (%s=false)", id, handle, AutoRestoreLabel)
		return nil
	}

	backups, err := s.listBackups(ctx, handle)
	if err != nil {
		return err
	}
	latest, ok := selectLatestBackup(backups, handle)
	if !ok {
		report.Skipped++
		s.logf("claim %s: volume %s has no completed backup, nothing to restore", id, handle)
		return nil
	}

	reference, err := s.restoreReference(ctx, latest, handle)
	if err != nil {
		return err
	}
	if claim.pvc.Annotations[RestoreAnnotation] == reference {
		report.Skipped++
		return nil
	}
	if err := s.annotate(ctx, claim.pvc, reference); err != nil {
		return err
	}

	// Consumed: this name has been repopulated, so a later tick must not stamp
	// the same reference again (or mistake the new PVC for a repopulation).
	delete(next.deleted, id)
	report.Restored++
	s.logf("claim %s: restoring volume %s from backup %s", id, handle, latest.Name)
	return nil
}

// annotate merges the restore reference into the PVC's annotations.
//
// A merge patch carries no resourceVersion, so it cannot conflict with a
// concurrent writer, and applying it twice is a no-op.
func (s *Scanner) annotate(ctx context.Context, pvc *corev1.PersistentVolumeClaim, reference string) error {
	patch, err := json.Marshal(map[string]any{
		"metadata": map[string]any{
			"annotations": map[string]string{RestoreAnnotation: reference},
		},
	})
	if err != nil {
		return fmt.Errorf("building annotation patch: %w", err)
	}
	_, err = s.core.PersistentVolumeClaims(pvc.Namespace).Patch(
		ctx, pvc.Name, types.MergePatchType, patch, metav1.PatchOptions{},
	)
	if err != nil {
		return fmt.Errorf("annotating claim %s/%s: %w", pvc.Namespace, pvc.Name, err)
	}
	return nil
}

// listBackups reads every Longhorn Backup CR.
//
// The whole list is read and filtered in memory (selectLatestBackup) rather than
// server-side by label, because a Backup CR's own labels are Longhorn's to set
// and the selection rule is ours.
func (s *Scanner) listBackups(ctx context.Context, volumeName string) ([]backupRecord, error) {
	var lastErr error
	for _, version := range s.cfg.LonghornAPIVersions {
		gvr := schema.GroupVersionResource{Group: longhornGroup, Version: version, Resource: "backups"}
		list, err := s.dynamic.Resource(gvr).Namespace(s.cfg.LonghornNamespace).List(ctx, metav1.ListOptions{})
		if err != nil {
			// Most likely this CRD is served under a different version, so keep
			// trying; the caller retries the whole PVC on the next tick anyway.
			lastErr = err
			continue
		}
		backups := make([]backupRecord, 0, len(list.Items))
		for i := range list.Items {
			backups = append(backups, backupRecordOf(&list.Items[i]))
		}
		s.logf("volume %s: read %d backup(s) via %s", volumeName, len(backups), version)
		return backups, nil
	}
	if lastErr == nil {
		return nil, errors.New("no longhorn api version configured")
	}
	return nil, fmt.Errorf("listing longhorn backups: %w", lastErr)
}

// backupRecordOf normalizes one unstructured Backup CR.
func backupRecordOf(backup *unstructured.Unstructured) backupRecord {
	record := backupRecord{
		Name:      backup.GetName(),
		CreatedAt: backup.GetCreationTimestamp().Time,
	}
	record.VolumeName, _, _ = unstructured.NestedString(backup.Object, "status", "volumeName")
	if record.VolumeName == "" {
		record.VolumeName = backup.GetLabels()[backupVolumeLabel]
	}
	record.State, _, _ = unstructured.NestedString(backup.Object, "status", "state")
	record.URL, _, _ = unstructured.NestedString(backup.Object, "status", "url")
	record.BackupName = backup.GetLabels()[backupNameLabel]
	if record.BackupName == "" {
		record.BackupName = record.Name
	}
	return record
}

// restoreReference is the value of the restore-from-backup annotation: the
// backup's own URL, which is what Longhorn's fromBackup expects.
func (s *Scanner) restoreReference(ctx context.Context, backup backupRecord, volumeName string) (string, error) {
	if backup.URL != "" {
		return backup.URL, nil
	}
	// Longhorn only records status.url once a backup has settled, so compose the
	// same URL from the configured backup target when it is missing.
	target, err := s.backupTarget(ctx)
	if err != nil {
		return "", err
	}
	if target == "" {
		return "", fmt.Errorf(
			"backup %s carries no url and no longhorn backup target is configured", backup.Name,
		)
	}
	separator := "?"
	if strings.Contains(target, "?") {
		separator = "&"
	}
	return fmt.Sprintf(
		"%s%sbackup=%s&volume=%s",
		target, separator, url.QueryEscape(backup.BackupName), url.QueryEscape(volumeName),
	), nil
}

// backupTarget reads the configured Longhorn backupstore URL.
func (s *Scanner) backupTarget(ctx context.Context) (string, error) {
	var lastErr error
	for _, version := range s.cfg.LonghornAPIVersions {
		gvr := schema.GroupVersionResource{Group: longhornGroup, Version: version, Resource: "settings"}
		setting, err := s.dynamic.Resource(gvr).Namespace(s.cfg.LonghornNamespace).
			Get(ctx, backupTargetSetting, metav1.GetOptions{})
		if err != nil {
			lastErr = err
			continue
		}
		value, _, _ := unstructured.NestedString(setting.Object, "value")
		return value, nil
	}
	if lastErr == nil {
		return "", errors.New("no longhorn api version configured")
	}
	return "", fmt.Errorf("reading longhorn setting %s: %w", backupTargetSetting, lastErr)
}

// save writes the new state back into the ConfigMap, retrying on a lost update
// race rather than clobbering a concurrent writer.
func (s *Scanner) save(ctx context.Context, next state) error {
	data := next.encode()
	update := func() error {
		cm, err := s.core.ConfigMaps(s.cfg.Namespace).Get(ctx, s.cfg.ConfigMapName, metav1.GetOptions{})
		if err != nil {
			return err
		}
		if maps.Equal(cm.Data, data) {
			return nil
		}
		cm.Data = data
		_, err = s.core.ConfigMaps(s.cfg.Namespace).Update(ctx, cm, metav1.UpdateOptions{})
		return err
	}
	if err := retry.RetryOnConflict(retry.DefaultRetry, update); err != nil {
		return fmt.Errorf("updating configmap %s/%s: %w", s.cfg.Namespace, s.cfg.ConfigMapName, err)
	}
	return nil
}

// optedOut reports whether a PVC asked not to be restored automatically.
func optedOut(pvc *corev1.PersistentVolumeClaim) bool {
	value, ok := pvc.Labels[AutoRestoreLabel]
	if !ok {
		return false
	}
	return strings.EqualFold(strings.TrimSpace(value), "false")
}
