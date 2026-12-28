package csireconcile

import (
	"fmt"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
)

// RestoreSource verifies that snapshot and content are this environment's managed
// pair for exactly one backup of one claim, and that the pair is ready to restore
// from. It reports the first fact that contradicts that, and nil when every one
// holds.
//
// It reads objects the caller fetched live: a reconciler run's report is not
// evidence about the cluster as it is now, so an admission decision validates the
// pair itself. The pair's names are not an input: they are derived from the same
// environment, claim and backup identity SnapshotNames derives, so a pair stored
// under another name cannot stand in for this one.
func RestoreSource(
	environment, snapshotClassName, namespace, claim string,
	backup restoreindex.Backup,
	snapshot, content *unstructured.Unstructured,
) error {
	if snapshot == nil || content == nil {
		return fmt.Errorf("the prepared pair for backup %s is incomplete", backup.BackupName)
	}
	cfg := Config{Environment: environment, SnapshotClassName: snapshotClassName}
	target := claimRef{namespace: namespace, name: claim}
	snapshotName, contentName := snapshot.GetName(), content.GetName()
	if wantSnapshot, wantContent := SnapshotNames(environment, namespace, claim, backup); snapshotName != wantSnapshot || contentName != wantContent {
		return fmt.Errorf(
			"the prepared pair is named %s/%s, want %s/%s",
			snapshotName, contentName, wantSnapshot, wantContent,
		)
	}
	if reason := contentMismatch(cfg, target, backup, snapshotName, content); reason != "" {
		return fmt.Errorf(
			"volumesnapshotcontent %s is not this backup's managed object: %s", contentName, reason,
		)
	}
	if reason := snapshotMismatch(cfg, target, backup, contentName, snapshot); reason != "" {
		return fmt.Errorf(
			"volumesnapshot %s is not this backup's managed object: %s", snapshotName, reason,
		)
	}
	if ready, reason := pairReadiness(snapshot, content); !ready {
		return fmt.Errorf(
			"the prepared pair for backup %s is not ready to restore from: %s", backup.BackupName, reason,
		)
	}
	return nil
}
