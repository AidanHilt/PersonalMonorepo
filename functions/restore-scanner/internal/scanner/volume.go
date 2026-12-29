package scanner

import (
	"encoding/json"
	"fmt"
	"strings"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

const (
	// volumeNamePrefix is the prefix Kubernetes' CSI external-provisioner puts in
	// front of a claim's UID when it names the PersistentVolume it provisions
	// (`pvc-<uid>`). That is a CSI-wide convention, not a Longhorn one: the
	// provisioner passes the resulting name to the driver as the CSI volume name,
	// and Longhorn names the Volume CR after the CSI volume name, so the CR a
	// claim's volume will carry is `pvc-<claim uid>`.
	volumeNamePrefix = "pvc-"
	// fromBackupField is the Volume CR spec field a restore is initiated from.
	// Longhorn 1.8 has no PVC-annotation restore mechanism: the volume controller
	// keys RequestedBackupRestore off spec.fromBackup at attach time, which is why
	// the field has to be set before the volume attaches.
	fromBackupField = "fromBackup"
	// claimNameLabel is the label CSI's external-provisioner metadata convention
	// puts on objects it creates for a claim. It is consulted defensively only
	// (see claimNameMismatch): whether a given Longhorn version stamps it on the
	// Volume CR is not something this scanner relies on.
	claimNameLabel = "kubernetes.io/pvc-name"

	// pre-attach volume states. A volume parked in one of these has not started
	// attaching yet, so spec.fromBackup can still be set and will be honored.
	volumeStateCreating = "creating"
	volumeStateDetached = "detached"
)

// volumeNameForClaim derives the Longhorn Volume CR name that a claim's
// volume will be created under.
func volumeNameForClaim(pvc *corev1.PersistentVolumeClaim) (string, error) {
	if pvc.UID == "" {
		return "", fmt.Errorf(
			"claim %s/%s has no uid, so its volume name cannot be derived",
			pvc.Namespace, pvc.Name,
		)
	}
	return volumeNamePrefix + string(pvc.UID), nil
}

// volumeState is the subset of a longhorn.io Volume CR this scanner acts on.
type volumeState struct {
	// FromBackup is spec.fromBackup: the backup URL a restore is initiated from,
	// empty when the volume has never been asked to restore.
	FromBackup string
	// State is status.state ("creating", "detached", "attaching", "attached",
	// "detaching", "deleting"), or "" when Longhorn has not reported one yet.
	State string
	// ClaimNameLabel is the advisory kubernetes.io/pvc-name label, if present.
	ClaimNameLabel string
}

// volumeStateOf normalizes one unstructured Volume CR.
func volumeStateOf(volume *unstructured.Unstructured) volumeState {
	state := volumeState{ClaimNameLabel: volume.GetLabels()[claimNameLabel]}
	state.FromBackup, _, _ = unstructured.NestedString(volume.Object, "spec", fromBackupField)
	state.State, _, _ = unstructured.NestedString(volume.Object, "status", "state")
	state.State = strings.ToLower(strings.TrimSpace(state.State))
	return state
}

// claimNameMismatch reports the advisory label value when it contradicts the
// claim it is expected to point at, and "" otherwise. The name check is what
// decides where a patch goes; this only surfaces a future naming drift in the
// logs.
func claimNameMismatch(volume volumeState, pvc *corev1.PersistentVolumeClaim) string {
	if volume.ClaimNameLabel == "" || volume.ClaimNameLabel == pvc.Name {
		return ""
	}
	return volume.ClaimNameLabel
}

// restoreAction is what the scanner should do about an existing Volume CR.
type restoreAction int

const (
	// actionPatch: the volume is still pre-attach and carries no restore
	// reference, so spec.fromBackup can be set now.
	actionPatch restoreAction = iota
	// actionAlreadySet: spec.fromBackup already carries exactly the reference
	// this tick computed, so the work is done.
	actionAlreadySet
	// actionTooLate: the volume has moved past detach with no spec.fromBackup,
	// so Longhorn will never initiate the restore. Patching now would at best be
	// ignored, so this is a manual-intervention case.
	actionTooLate
	// actionConflict: spec.fromBackup is set to something else. Not ours to
	// overwrite.
	actionConflict
)

// decideRestore classifies an existing Volume CR against the restore reference
// the scanner computed for it.
func decideRestore(volume volumeState, reference string) restoreAction {
	switch {
	case volume.FromBackup == reference:
		return actionAlreadySet
	case volume.FromBackup != "":
		return actionConflict
	case !preAttach(volume.State):
		return actionTooLate
	default:
		return actionPatch
	}
}

// preAttach reports whether a volume is still parked in a state where setting
// spec.fromBackup can influence the attach that follows.
func preAttach(state string) bool {
	switch state {
	case "", volumeStateCreating, volumeStateDetached:
		return true
	default:
		return false
	}
}

// fromBackupPatch renders the merge patch that sets spec.fromBackup on a Volume
// CR. A merge patch carries no resourceVersion, so it cannot conflict with a
// concurrent writer, and applying it twice is a no-op.
func fromBackupPatch(reference string) ([]byte, error) {
	patch, err := json.Marshal(map[string]any{
		"spec": map[string]any{fromBackupField: reference},
	})
	if err != nil {
		return nil, fmt.Errorf("building fromBackup patch: %w", err)
	}
	return patch, nil
}
