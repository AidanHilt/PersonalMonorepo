package scanner

import (
	"encoding/json"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/types"
)

// newClaim builds a PVC with the identity fields the volume-name derivation reads.
func newClaim(namespace, name, uid string) *corev1.PersistentVolumeClaim {
	pvc := &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{Namespace: namespace, Name: name},
	}
	pvc.UID = types.UID(uid)
	return pvc
}

// volumeCR builds an unstructured Volume CR as the dynamic client would return
// it: spec.fromBackup and status.state are the only fields the scanner reads,
// plus the advisory claim-name label.
func volumeCR(name, fromBackup, state, claimName string) *unstructured.Unstructured {
	volume := &unstructured.Unstructured{Object: map[string]any{
		"metadata": map[string]any{"name": name, "namespace": "longhorn-system"},
		"spec":     map[string]any{},
		"status":   map[string]any{},
	}}
	if fromBackup != "" {
		volume.Object["spec"].(map[string]any)[fromBackupField] = fromBackup
	}
	if state != "" {
		volume.Object["status"].(map[string]any)["state"] = state
	}
	if claimName != "" {
		volume.SetLabels(map[string]string{claimNameLabel: claimName})
	}
	return volume
}

func TestVolumeNameForClaim(t *testing.T) {
	const uid = "0f3d9b7e-1111-2222-3333-444455556666"

	got, err := volumeNameForClaim(newClaim("media", "jellyfin-config", uid))
	if err != nil {
		t.Fatalf("volumeNameForClaim() error = %v", err)
	}
	if want := "pvc-" + uid; got != want {
		t.Errorf("volumeNameForClaim() = %q, want %q", got, want)
	}

	// Without a UID there is no name to derive, which is an error rather than an
	// absence to retry on.
	if _, err := volumeNameForClaim(newClaim("media", "no-uid", "")); err == nil {
		t.Error("volumeNameForClaim() with an empty uid = nil error, want an error")
	}
}

func TestVolumeStateOf(t *testing.T) {
	full := volumeStateOf(volumeCR(
		"pvc-abc",
		"s3://bucket@region/?backup=backup-1&volume=old",
		"Detached",
		"jellyfin-config",
	))
	if full.FromBackup != "s3://bucket@region/?backup=backup-1&volume=old" {
		t.Errorf("FromBackup = %q", full.FromBackup)
	}
	// status.state is normalized: Longhorn's states are compared lowercased.
	if full.State != "detached" {
		t.Errorf("State = %q, want %q", full.State, "detached")
	}
	if full.ClaimNameLabel != "jellyfin-config" {
		t.Errorf("ClaimNameLabel = %q, want %q", full.ClaimNameLabel, "jellyfin-config")
	}

	// A CR with nothing but a name is still usable: no restore reference, no
	// state, no label.
	sparse := volumeStateOf(volumeCR("pvc-sparse", "", "", ""))
	if sparse.FromBackup != "" || sparse.State != "" || sparse.ClaimNameLabel != "" {
		t.Errorf("sparse state = %+v, want empty fromBackup, state and label", sparse)
	}
}

func TestDecideRestore(t *testing.T) {
	const reference = "s3://bucket@region/?backup=backup-new&volume=old"

	tests := []struct {
		name   string
		volume volumeState
		want   restoreAction
	}{
		{
			name:   "detached volume with no reference is patched",
			volume: volumeState{State: volumeStateDetached},
			want:   actionPatch,
		},
		{
			name:   "a volume still being created is patched",
			volume: volumeState{State: volumeStateCreating},
			want:   actionPatch,
		},
		{
			name:   "a volume with no reported state yet is patched",
			volume: volumeState{},
			want:   actionPatch,
		},
		{
			name:   "the expected reference is already set",
			volume: volumeState{State: "attached", FromBackup: reference},
			want:   actionAlreadySet,
		},
		{
			name:   "a different reference is left alone",
			volume: volumeState{State: volumeStateDetached, FromBackup: "s3://other/?backup=x"},
			want:   actionConflict,
		},
		{
			name:   "an attached volume with no reference is too late",
			volume: volumeState{State: "attached"},
			want:   actionTooLate,
		},
		{
			name:   "an attaching volume with no reference is too late",
			volume: volumeState{State: "attaching"},
			want:   actionTooLate,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := decideRestore(tc.volume, reference); got != tc.want {
				t.Errorf("decideRestore() = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestPreAttach(t *testing.T) {
	tests := map[string]bool{
		"":          true,
		"creating":  true,
		"detached":  true,
		"attaching": false,
		"attached":  false,
		"detaching": false,
		"deleting":  false,
	}
	for state, want := range tests {
		if got := preAttach(state); got != want {
			t.Errorf("preAttach(%q) = %v, want %v", state, got, want)
		}
	}
}

func TestClaimNameMismatch(t *testing.T) {
	pvc := newClaim("media", "jellyfin-config", "abc")

	tests := []struct {
		name  string
		label string
		want  string
	}{
		{name: "no label at all", label: "", want: ""},
		{name: "label agrees", label: "jellyfin-config", want: ""},
		{name: "label contradicts", label: "something-else", want: "something-else"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := claimNameMismatch(volumeState{ClaimNameLabel: tc.label}, pvc)
			if got != tc.want {
				t.Errorf("claimNameMismatch() = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestFromBackupPatch(t *testing.T) {
	const reference = "s3://bucket@region/?backup=backup-new&volume=old"

	patch, err := fromBackupPatch(reference)
	if err != nil {
		t.Fatalf("fromBackupPatch() error = %v", err)
	}

	var decoded map[string]map[string]string
	if err := json.Unmarshal(patch, &decoded); err != nil {
		t.Fatalf("unmarshalling patch %s: %v", patch, err)
	}
	if got := decoded["spec"][fromBackupField]; got != reference {
		t.Errorf("patch spec.%s = %q, want %q", fromBackupField, got, reference)
	}
	// The patch carries nothing else, so it cannot clobber metadata (or a
	// resourceVersion, which is what keeps it conflict-free).
	if len(decoded) != 1 || len(decoded["spec"]) != 1 {
		t.Errorf("patch = %s, want only spec.%s", patch, fromBackupField)
	}
}
