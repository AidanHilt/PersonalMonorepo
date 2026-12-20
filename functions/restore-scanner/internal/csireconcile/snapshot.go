package csireconcile

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restorestore"
)

const (
	// SnapshotAPIGroup and SnapshotAPIVersion address the CSI snapshot CRs. They
	// are read and written unstructured because this module depends on neither
	// the external-snapshotter client nor Longhorn's Go API types.
	SnapshotAPIGroup   = "snapshot.storage.k8s.io"
	SnapshotAPIVersion = "v1"
	// snapshotHandleScheme is Longhorn's backup URL scheme, which is exactly what
	// a CSI snapshotHandle carries for a pre-provisioned backup.
	snapshotHandleScheme = "bak://"
	// snapshotNamePrefix keeps everything this package creates identifiable, and
	// keeps a generated name starting with a letter.
	snapshotNamePrefix = "rs-"
	// snapshotNamePartLimit bounds the readable part of a generated name, so a
	// long claim name cannot push the name out of range.
	snapshotNamePartLimit = 40
	// snapshotIdentityLength is how many hex characters of the identity digest a
	// generated name carries.
	snapshotIdentityLength = 10

	// ManagedLabel marks the objects this package creates and is therefore what
	// tells them apart from anything else wearing the same name.
	ManagedLabel = "restore-csi.miura.io/managed"
	// managedValue is the value ManagedLabel carries on every managed object.
	managedValue = "true"
	// EnvironmentLabel scopes a managed object to one environment.
	EnvironmentLabel = "restore-csi.miura.io/environment"
	// ClaimLabel records the claim name a managed object was prepared for.
	ClaimLabel = "restore-csi.miura.io/claim"
	// BackupLabel records the backupstore backup a managed object was prepared
	// for.
	BackupLabel = "restore-csi.miura.io/backup"
	// SourceVolumeAnnotation records the volume generation a managed object's
	// backup came from.
	SourceVolumeAnnotation = "restore-csi.miura.io/source-volume"
	// BackupCreatedAtAnnotation records the backupstore creation time of a
	// managed object's backup.
	BackupCreatedAtAnnotation = "restore-csi.miura.io/backup-created-at"
	// ManagedByLabel and managedByValue are the conventional marker for objects
	// a controller created.
	ManagedByLabel = "app.kubernetes.io/managed-by"
	managedByValue = "restore-scanner"

	volumeSnapshotsResource        = "volumesnapshots"
	volumeSnapshotContentsResource = "volumesnapshotcontents"
)

// VolumeSnapshotGVR addresses the namespaced CSI snapshot a claim is restored
// from.
func VolumeSnapshotGVR() schema.GroupVersionResource {
	return schema.GroupVersionResource{
		Group: SnapshotAPIGroup, Version: SnapshotAPIVersion, Resource: volumeSnapshotsResource,
	}
}

// VolumeSnapshotContentGVR addresses the cluster-scoped pre-provisioned content.
func VolumeSnapshotContentGVR() schema.GroupVersionResource {
	return schema.GroupVersionResource{
		Group: SnapshotAPIGroup, Version: SnapshotAPIVersion, Resource: volumeSnapshotContentsResource,
	}
}

// backupID identifies one backup reference by the volume generation and
// backupstore name it is addressed as.
type backupID struct {
	volume string
	backup string
}

// backupIDOf is the identifier of one reference.
func backupIDOf(backup restoreindex.Backup) backupID {
	return backupID{volume: backup.VolumeName, backup: backup.BackupName}
}

// String renders the identifier for logs.
func (id backupID) String() string {
	return id.volume + "/" + id.backup
}

// SnapshotHandle is the CSI snapshot handle Longhorn restores one backup from.
func SnapshotHandle(volume, backup string) string {
	return snapshotHandleScheme + volume + "/" + backup
}

// SnapshotNames derives the VolumeSnapshot and VolumeSnapshotContent names for one
// backup of one claim. They are stable for a given environment, claim and backup
// identity, and unique across all three, so the same pair is found again on the
// next run instead of being duplicated.
//
// The claim's identity here is its namespace and name, not its UID: the point is
// to prepare the snapshot before any claim exists to reference it, and a UID
// changes with every creation while the name survives one.
func SnapshotNames(
	environment, namespace, claim string, backup restoreindex.Backup,
) (snapshotName, contentName string) {
	identity := sha256.Sum256([]byte(strings.Join([]string{
		environment,
		namespace,
		claim,
		backup.VolumeName,
		backup.BackupName,
	}, "\x00")))
	digest := hex.EncodeToString(identity[:])[:snapshotIdentityLength]
	base := snapshotNamePrefix + namePart(namespace+"-"+claim) + "-" + digest
	return base, base + "-content"
}

// namePart renders a value as the lower-case, dash-separated part of a resource
// name, bounded so a long claim name cannot push a generated name out of range.
func namePart(value string) string {
	var builder strings.Builder
	dash := false
	for _, r := range strings.ToLower(value) {
		switch {
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9':
			builder.WriteRune(r)
			dash = false
		default:
			if !dash {
				builder.WriteByte('-')
				dash = true
			}
		}
	}
	out := strings.Trim(builder.String(), "-")
	if len(out) > snapshotNamePartLimit {
		out = strings.Trim(out[:snapshotNamePartLimit], "-")
	}
	if out == "" {
		return "claim"
	}
	return out
}

// volumeSnapshotContent builds the pre-provisioned content for one backup: it
// carries the backup's handle directly and retains what that handle points at, so
// the wrapper is never what holds the backup.
func volumeSnapshotContent(
	cfg Config, claim claimRef, backup restoreindex.Backup, snapshotName, contentName string,
) *unstructured.Unstructured {
	return &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": SnapshotAPIGroup + "/" + SnapshotAPIVersion,
		"kind":       "VolumeSnapshotContent",
		"metadata": map[string]any{
			"name":        contentName,
			"labels":      managedLabels(cfg.Environment, claim, backup),
			"annotations": managedAnnotations(backup),
		},
		"spec": map[string]any{
			"volumeSnapshotRef": map[string]any{
				"namespace": claim.namespace,
				"name":      snapshotName,
			},
			"source": map[string]any{
				"snapshotHandle": SnapshotHandle(backup.VolumeName, backup.BackupName),
			},
			"driver":                  LonghornDriver,
			"deletionPolicy":          SnapshotRetainPolicy,
			"volumeSnapshotClassName": cfg.SnapshotClassName,
		},
	}}
}

// volumeSnapshot builds the namespaced snapshot a claim's dataSource names. It is
// pre-provisioned: its source is the content above, never a claim.
func volumeSnapshot(
	cfg Config, claim claimRef, backup restoreindex.Backup, snapshotName, contentName string,
) *unstructured.Unstructured {
	return &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": SnapshotAPIGroup + "/" + SnapshotAPIVersion,
		"kind":       "VolumeSnapshot",
		"metadata": map[string]any{
			"name":        snapshotName,
			"namespace":   claim.namespace,
			"labels":      managedLabels(cfg.Environment, claim, backup),
			"annotations": managedAnnotations(backup),
		},
		"spec": map[string]any{
			"volumeSnapshotClassName": cfg.SnapshotClassName,
			"source": map[string]any{
				"volumeSnapshotContentName": contentName,
			},
		},
	}}
}

// managedLabels are the labels both objects carry.
func managedLabels(environment string, claim claimRef, backup restoreindex.Backup) map[string]any {
	return map[string]any{
		ManagedLabel:     managedValue,
		EnvironmentLabel: environment,
		ClaimLabel:       claim.name,
		BackupLabel:      backup.BackupName,
		ManagedByLabel:   managedByValue,
	}
}

// managedAnnotations record the backup an object was prepared from.
func managedAnnotations(backup restoreindex.Backup) map[string]any {
	return map[string]any{
		SourceVolumeAnnotation:    backup.VolumeName,
		BackupCreatedAtAnnotation: backup.CreatedAt.UTC().Format(time.RFC3339),
	}
}

// identityMismatch reports why an existing object's own metadata does not mark it
// as this environment's managed object for claim and backup, and "" when it does.
func identityMismatch(
	environment string, object *unstructured.Unstructured, claim claimRef, backup restoreindex.Backup,
) string {
	labels := object.GetLabels()
	for _, field := range []struct {
		label string
		want  string
	}{
		{ManagedLabel, managedValue},
		{EnvironmentLabel, environment},
		{ClaimLabel, claim.name},
		{BackupLabel, backup.BackupName},
	} {
		if got := labels[field.label]; got != field.want {
			return fmt.Sprintf("label %s is %q, want %q", field.label, got, field.want)
		}
	}
	if got := object.GetAnnotations()[SourceVolumeAnnotation]; got != backup.VolumeName {
		return fmt.Sprintf("annotation %s is %q, want %q", SourceVolumeAnnotation, got, backup.VolumeName)
	}
	return ""
}

// contentMismatch reports why an existing content is not this reconciler's object
// for exactly this reference, and "" when it is.
func contentMismatch(
	cfg Config, claim claimRef, backup restoreindex.Backup, snapshotName string, content *unstructured.Unstructured,
) string {
	if reason := identityMismatch(cfg.Environment, content, claim, backup); reason != "" {
		return reason
	}
	driver, _, _ := unstructured.NestedString(content.Object, "spec", "driver")
	if driver != LonghornDriver {
		return fmt.Sprintf("driver is %q, want %q", driver, LonghornDriver)
	}
	policy, _, _ := unstructured.NestedString(content.Object, "spec", "deletionPolicy")
	if policy != SnapshotRetainPolicy {
		return fmt.Sprintf("deletion policy is %q, want %q", policy, SnapshotRetainPolicy)
	}
	handle, _, _ := unstructured.NestedString(content.Object, "spec", "source", "snapshotHandle")
	if want := SnapshotHandle(backup.VolumeName, backup.BackupName); handle != want {
		return fmt.Sprintf("snapshot handle is %q, want %q", handle, want)
	}
	namespace, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotRef", "namespace")
	name, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotRef", "name")
	if namespace != claim.namespace || name != snapshotName {
		return fmt.Sprintf("it references snapshot %s/%s", namespace, name)
	}
	class, _, _ := unstructured.NestedString(content.Object, "spec", "volumeSnapshotClassName")
	if class != cfg.SnapshotClassName {
		return fmt.Sprintf("snapshot class is %q, want %q", class, cfg.SnapshotClassName)
	}
	return ""
}

// snapshotMismatch reports why an existing snapshot is not this reconciler's
// object for exactly this reference, and "" when it is.
func snapshotMismatch(
	cfg Config, claim claimRef, backup restoreindex.Backup, contentName string, snapshot *unstructured.Unstructured,
) string {
	if reason := identityMismatch(cfg.Environment, snapshot, claim, backup); reason != "" {
		return reason
	}
	source, _, _ := unstructured.NestedString(snapshot.Object, "spec", "source", "volumeSnapshotContentName")
	if source != contentName {
		return fmt.Sprintf("it is bound to content %q, want %q", source, contentName)
	}
	class, _, _ := unstructured.NestedString(snapshot.Object, "spec", "volumeSnapshotClassName")
	if class != cfg.SnapshotClassName {
		return fmt.Sprintf("snapshot class is %q, want %q", class, cfg.SnapshotClassName)
	}
	return ""
}

// pairReadiness reports whether a pair already validated as this reconciler's can
// back a restore, and why not when it cannot.
//
// The snapshot's recorded binding is what an admission decision leans on, so it has
// to name exactly the content that was validated: an empty, unreadable or other
// content denies rather than being read as "not decided yet".
func pairReadiness(snapshot, content *unstructured.Unstructured) (bool, string) {
	contentReady, _, _ := unstructured.NestedBool(content.Object, "status", "readyToUse")
	if !contentReady {
		return false, "the snapshot content is not ready"
	}
	bound, _, err := unstructured.NestedString(snapshot.Object, "status", "boundVolumeSnapshotContentName")
	switch {
	case err != nil:
		return false, fmt.Sprintf("the snapshot's bound content cannot be read: %v", err)
	case bound == "":
		return false, "the snapshot is bound to no content"
	case bound != content.GetName():
		return false, fmt.Sprintf("the snapshot is bound to content %q", bound)
	}
	snapshotReady, _, _ := unstructured.NestedBool(snapshot.Object, "status", "readyToUse")
	if !snapshotReady {
		return false, "the snapshot is not ready"
	}
	return true, ""
}

// wrappers is what one claim's retained references currently have on the cluster.
type wrappers struct {
	// ready holds the references whose pair is validated as restorable.
	ready map[backupID]bool
	// blocked holds, per reference, why it has no usable pair.
	blocked map[backupID]string
	// created is how many objects this run created.
	created int
}

// ensureWrappers makes a pair exist for every reference the record retains, and
// reports which pairs are usable.
//
// Nothing is ever replaced: each reference's objects are named after its own
// identity, so a reference that has no usable pair cannot take the place of one
// that has.
func (r *Reconciler) ensureWrappers(
	ctx context.Context, claim claimRef, record restoreindex.ClaimRecord,
) (wrappers, error) {
	out := wrappers{
		ready:   make(map[backupID]bool, len(record.Backups)),
		blocked: make(map[backupID]string, len(record.Backups)),
	}
	var errs []error
	for _, backup := range record.Backups {
		id := backupIDOf(backup)
		snapshotName, contentName := SnapshotNames(r.cfg.Environment, claim.namespace, claim.name, backup)
		created, ready, reason, err := r.ensurePair(ctx, claim, backup, snapshotName, contentName)
		out.created += created
		out.ready[id] = ready
		if !ready && reason != "" {
			out.blocked[id] = reason
		}
		if err != nil {
			errs = append(errs, err)
		}
	}
	return out, errors.Join(errs...)
}

// ensurePair makes one pre-provisioned pair exist and reports whether it is
// usable.
//
// An object already under the pair's name is reused only after it is validated as
// this environment's managed object for exactly this reference: a same-named
// object that does not validate is left untouched and reported, never adopted,
// never overwritten and never pointed at.
func (r *Reconciler) ensurePair(
	ctx context.Context, claim claimRef, backup restoreindex.Backup, snapshotName, contentName string,
) (created int, ready bool, reason string, err error) {
	content, contentFound, err := r.getSnapshotObject(ctx, VolumeSnapshotContentGVR(), "", contentName)
	if err != nil {
		return 0, false, "", fmt.Errorf("reading volumesnapshotcontent %s: %w", contentName, err)
	}
	snapshot, snapshotFound, err := r.getSnapshotObject(
		ctx, VolumeSnapshotGVR(), claim.namespace, snapshotName,
	)
	if err != nil {
		return 0, false, "", fmt.Errorf("reading volumesnapshot %s/%s: %w", claim, snapshotName, err)
	}
	if contentFound {
		if mismatch := contentMismatch(r.cfg, claim, backup, snapshotName, content); mismatch != "" {
			return 0, false, fmt.Sprintf(
				"existing volumesnapshotcontent %s is not this backup's managed object: %s",
				contentName, mismatch,
			), nil
		}
	}
	if snapshotFound {
		if mismatch := snapshotMismatch(r.cfg, claim, backup, contentName, snapshot); mismatch != "" {
			return 0, false, fmt.Sprintf(
				"existing volumesnapshot %s is not this backup's managed object: %s",
				snapshotName, mismatch,
			), nil
		}
	}

	if !contentFound {
		object := volumeSnapshotContent(r.cfg, claim, backup, snapshotName, contentName)
		if err := r.createSnapshotObject(ctx, VolumeSnapshotContentGVR(), "", object); err != nil {
			return created, false, "", err
		}
		created++
	}
	if !snapshotFound {
		object := volumeSnapshot(r.cfg, claim, backup, snapshotName, contentName)
		if err := r.createSnapshotObject(ctx, VolumeSnapshotGVR(), claim.namespace, object); err != nil {
			return created, false, "", err
		}
		created++
	}
	if created > 0 {
		return created, false,
			"the pair was created and the snapshot controller has not reported it ready", nil
	}
	ready, reason = pairReadiness(snapshot, content)
	return 0, ready, reason, nil
}

// selectRestorable picks the backup a claim can be restored from: the newest
// recorded reference whose metadata the backup plane confirms present and whose
// pair is ready.
//
// The record's references are in the index's canonical newest-first order. A
// reference is skipped only when the backup plane confirms its metadata missing,
// which is what makes falling back to an older backup safe. A newer reference
// whose metadata is present but whose pair is not ready denies the claim, and so
// does a presence that cannot be established at all: falling back there would
// restore a volume to a state the operator did not ask for.
func (r *Reconciler) selectRestorable(
	ctx context.Context, record restoreindex.ClaimRecord, ready map[backupID]bool,
) (*restoreindex.Backup, string) {
	if len(record.Backups) == 0 {
		return nil, "the index records no completed backup for this claim"
	}
	for at := range record.Backups {
		backup := record.Backups[at]
		id := backupIDOf(backup)
		presence, err := r.backupPresence(ctx, backup)
		if err != nil {
			r.logf("claim %s: backup %s: presence is unknown: %v",
				claimRef{namespace: record.Namespace, name: record.Claim}, id, err,
			)
			return nil, fmt.Sprintf("backup %s of volume %s: presence is unknown: %v",
				backup.BackupName, backup.VolumeName, err,
			)
		}
		switch presence {
		case restorestore.PresencePresent:
			if !ready[id] {
				return nil, fmt.Sprintf("backup %s of volume %s has no ready snapshot",
					backup.BackupName, backup.VolumeName,
				)
			}
			selected := record.Backups[at]
			return &selected, ""
		case restorestore.PresenceMissing:
			r.logf("claim %s/%s: backup %s of volume %s is missing from the backup plane",
				record.Namespace, record.Claim, backup.BackupName, backup.VolumeName,
			)
			continue
		default:
			return nil, fmt.Sprintf("backup %s of volume %s: presence is unknown",
				backup.BackupName, backup.VolumeName,
			)
		}
	}
	return nil, "the backup plane holds no metadata for any backup this claim records"
}

// backupPresence asks the backup plane whether one reference's metadata exists.
func (r *Reconciler) backupPresence(
	ctx context.Context, backup restoreindex.Backup,
) (restorestore.Presence, error) {
	requestCtx, cancel := r.request(ctx)
	defer cancel()

	return r.presence.BackupPresence(requestCtx, restorestore.BackupRef{
		VolumeName: backup.VolumeName,
		BackupName: backup.BackupName,
		CreatedAt:  backup.CreatedAt,
	})
}

// namespaceExists reports whether a namespace is present, so a snapshot is only
// prepared once there is somewhere to put it. A cold cluster re-creates
// namespaces from GitOps, so a missing one is a wait rather than a failure.
func (r *Reconciler) namespaceExists(ctx context.Context, name string) (bool, error) {
	requestCtx, cancel := r.request(ctx)
	defer cancel()

	_, err := r.core.Namespaces().Get(requestCtx, name, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("reading namespace %s: %w", name, err)
	}
	return true, nil
}

// snapshotResource is the dynamic client for one snapshot resource, namespaced or
// cluster-scoped: an empty namespace addresses the cluster-scoped one.
func (r *Reconciler) snapshotResource(
	gvr schema.GroupVersionResource, namespace string,
) dynamic.ResourceInterface {
	if namespace == "" {
		return r.dynamic.Resource(gvr)
	}
	return r.dynamic.Resource(gvr).Namespace(namespace)
}

// getSnapshotObject reads one snapshot object, reporting a missing one as
// found=false.
func (r *Reconciler) getSnapshotObject(
	ctx context.Context, gvr schema.GroupVersionResource, namespace, name string,
) (*unstructured.Unstructured, bool, error) {
	requestCtx, cancel := r.request(ctx)
	defer cancel()

	object, err := r.snapshotResource(gvr, namespace).Get(requestCtx, name, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	return object, true, nil
}

// createSnapshotObject creates one snapshot object. An object that appeared under
// the name since it was read is reported rather than adopted: it was not validated
// as this backup's managed object.
func (r *Reconciler) createSnapshotObject(
	ctx context.Context, gvr schema.GroupVersionResource, namespace string, object *unstructured.Unstructured,
) error {
	requestCtx, cancel := r.request(ctx)
	defer cancel()

	if _, err := r.snapshotResource(gvr, namespace).Create(requestCtx, object, metav1.CreateOptions{}); err != nil {
		return fmt.Errorf("creating %s %s/%s: %w", gvr.Resource, namespace, object.GetName(), err)
	}
	return nil
}
