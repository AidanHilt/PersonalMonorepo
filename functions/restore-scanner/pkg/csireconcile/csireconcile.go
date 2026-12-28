// Package csireconcile is the CSI restore pair contract as importers outside this
// module consume it: the names a prepared pair carries, and the verification that
// a live pair is this environment's ready source for one backup of one claim. The
// implementation lives in internal/csireconcile, so every name here is an alias of
// it and there is exactly one implementation.
package csireconcile

import (
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"

	internal "github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/csireconcile"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
)

const (
	// SnapshotAPIGroup and SnapshotAPIVersion address the CSI snapshot CRs.
	SnapshotAPIGroup   = internal.SnapshotAPIGroup
	SnapshotAPIVersion = internal.SnapshotAPIVersion
	// LonghornDriver is the CSI driver of a Longhorn-backed volume and of the
	// snapshot objects derived from its backups.
	LonghornDriver = internal.LonghornDriver
	// SnapshotRetainPolicy is the deletion policy a content carries, so deleting
	// the wrapper never deletes the backup behind it.
	SnapshotRetainPolicy = internal.SnapshotRetainPolicy

	// ManagedLabel marks the objects this package creates.
	ManagedLabel = internal.ManagedLabel
	// EnvironmentLabel scopes a managed object to one environment.
	EnvironmentLabel = internal.EnvironmentLabel
	// ClaimLabel records the claim name a managed object was prepared for.
	ClaimLabel = internal.ClaimLabel
	// BackupLabel records the backupstore backup a managed object was prepared
	// for.
	BackupLabel = internal.BackupLabel
	// SourceVolumeAnnotation records the volume generation a managed object's
	// backup came from.
	SourceVolumeAnnotation = internal.SourceVolumeAnnotation
	// BackupCreatedAtAnnotation records the backupstore creation time of a
	// managed object's backup.
	BackupCreatedAtAnnotation = internal.BackupCreatedAtAnnotation
	// ManagedByLabel is the conventional marker for objects a controller created.
	ManagedByLabel = internal.ManagedByLabel
)

// VolumeSnapshotGVR addresses the namespaced CSI snapshot a claim is restored
// from.
func VolumeSnapshotGVR() schema.GroupVersionResource {
	return internal.VolumeSnapshotGVR()
}

// VolumeSnapshotContentGVR addresses the cluster-scoped pre-provisioned content.
func VolumeSnapshotContentGVR() schema.GroupVersionResource {
	return internal.VolumeSnapshotContentGVR()
}

// SnapshotHandle is the CSI snapshot handle Longhorn restores one backup from.
func SnapshotHandle(volume, backup string) string {
	return internal.SnapshotHandle(volume, backup)
}

// SnapshotNames derives the VolumeSnapshot and VolumeSnapshotContent names for one
// backup of one claim.
func SnapshotNames(
	environment, namespace, claim string, backup restoreindex.Backup,
) (snapshotName, contentName string) {
	return internal.SnapshotNames(environment, namespace, claim, backup)
}

// RestoreSource verifies that snapshot and content are this environment's managed,
// ready pair for exactly backup of one claim.
func RestoreSource(
	environment, snapshotClassName, namespace, claim string,
	backup restoreindex.Backup,
	snapshot, content *unstructured.Unstructured,
) error {
	return internal.RestoreSource(
		environment, snapshotClassName, namespace, claim, backup, snapshot, content,
	)
}
