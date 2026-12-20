package scanner

import (
	"maps"
	"reflect"
	"slices"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

func TestParseStateSplitsKeyFamilies(t *testing.T) {
	data := map[string]string{
		// A claim name may contain dots (PVC names are DNS subdomains).
		"pvc.media_jellyfin.config": "pvc-1111",
		"deleted.media_old.config":  "pvc-2222",
		// Keys the scanner does not own are preserved, not interpreted.
		"unrelated":       "keep me",
		"pvc.a":           "malformed: no separator",
		"deleted.":        "malformed: empty id",
		"pvc._jellyfin":   "malformed: empty namespace",
		"pvc.media_":      "malformed: empty claim",
		"notes-from-user": "also keep me",
	}

	st := parseState(data)

	wantCurrent := map[string]string{"media/jellyfin.config": "pvc-1111"}
	wantDeleted := map[string]string{"media/old.config": "pvc-2222"}
	if !reflect.DeepEqual(st.current, wantCurrent) {
		t.Errorf("current = %v, want %v", st.current, wantCurrent)
	}
	if !reflect.DeepEqual(st.deleted, wantDeleted) {
		t.Errorf("deleted = %v, want %v", st.deleted, wantDeleted)
	}
	for _, key := range []string{"unrelated", "pvc.a", "deleted.", "pvc._jellyfin", "pvc.media_", "notes-from-user"} {
		if _, ok := st.foreign[key]; !ok {
			t.Errorf("foreign is missing %q: %v", key, st.foreign)
		}
	}
}

func TestStateEncodeRoundTrips(t *testing.T) {
	data := map[string]string{
		"pvc.media_jellyfin.config": "pvc-1111",
		"deleted.media_old.config":  "pvc-2222",
		"unrelated":                 "keep me",
	}

	got := parseState(data).encode()
	if !maps.Equal(got, data) {
		t.Errorf("encode(parseState(data)) = %v, want %v", got, data)
	}
}

func TestStateEncodeIsConfigMapLegal(t *testing.T) {
	st := state{
		current: map[string]string{"media/jellyfin.config": "pvc-1111"},
		deleted: map[string]string{},
		foreign: map[string]string{},
	}

	for key := range st.encode() {
		for _, r := range key {
			legal := r == '-' || r == '_' || r == '.' ||
				(r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')
			if !legal {
				t.Fatalf("key %q holds %q, which kubernetes rejects in ConfigMap data", key, r)
			}
		}
	}
}

func TestDiffIDs(t *testing.T) {
	tests := []struct {
		name     string
		current  map[string]string
		known    map[string]string
		wantNew  []string
		wantGone []string
	}{
		{
			name:     "everything is new on the first tick",
			current:  map[string]string{"a/x": "", "a/y": "pvc-1"},
			known:    map[string]string{},
			wantNew:  []string{"a/x", "a/y"},
			wantGone: []string{},
		},
		{
			name:     "a claim whose volume handle changed is not new",
			current:  map[string]string{"a/x": "pvc-2"},
			known:    map[string]string{"a/x": "pvc-1"},
			wantNew:  []string{},
			wantGone: []string{},
		},
		{
			name:     "appeared and vanished at once",
			current:  map[string]string{"a/x": "pvc-1", "b/z": ""},
			known:    map[string]string{"a/x": "pvc-1", "a/y": "pvc-2"},
			wantNew:  []string{"b/z"},
			wantGone: []string{"a/y"},
		},
		{
			name:     "nothing changed",
			current:  map[string]string{"a/x": "pvc-1"},
			known:    map[string]string{"a/x": "pvc-1"},
			wantNew:  []string{},
			wantGone: []string{},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			appeared, vanished := diffIDs(tc.current, tc.known)
			if !slices.Equal(appeared, tc.wantNew) {
				t.Errorf("appeared = %v, want %v", appeared, tc.wantNew)
			}
			if !slices.Equal(vanished, tc.wantGone) {
				t.Errorf("vanished = %v, want %v", vanished, tc.wantGone)
			}
		})
	}
}

func TestPendingRestoreIDs(t *testing.T) {
	deleted := map[string]string{
		// Unbound claim: its replacement volume has not been provisioned yet, so
		// this is the retry case.
		"media/awaiting": "pvc-old-1",
		// Already bound: not a retry (and not safe to look at again).
		"media/bound": "pvc-old-2",
		// Handled earlier this tick as an appeared claim.
		"media/handled": "pvc-old-3",
		// No such claim any more: stays archived for a future re-creation.
		"media/gone": "pvc-old-4",
		// An empty mapping is not a restore source.
		"media/empty": "",
	}
	claims := map[string]*claimState{
		"media/awaiting": {handle: ""},
		"media/bound":    {handle: "pvc-new"},
		"media/handled":  {handle: ""},
		"media/empty":    {handle: ""},
	}
	handled := map[string]struct{}{"media/handled": {}}

	got := pendingRestoreIDs(deleted, claims, handled)
	want := []string{"media/awaiting"}
	if !slices.Equal(got, want) {
		t.Errorf("pendingRestoreIDs() = %v, want %v", got, want)
	}
}

func TestOptedOut(t *testing.T) {
	tests := []struct {
		name   string
		labels map[string]string
		want   bool
	}{
		{name: "no labels", labels: nil, want: false},
		{name: "unrelated label", labels: map[string]string{"team": "media"}, want: false},
		{name: "opted out", labels: map[string]string{AutoRestoreLabel: "false"}, want: true},
		{name: "opted out, odd casing", labels: map[string]string{AutoRestoreLabel: " False "}, want: true},
		{name: "opted in explicitly", labels: map[string]string{AutoRestoreLabel: "true"}, want: false},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			pvc := &corev1.PersistentVolumeClaim{ObjectMeta: metav1.ObjectMeta{Labels: tc.labels}}
			if got := optedOut(pvc); got != tc.want {
				t.Errorf("optedOut() = %v, want %v", got, tc.want)
			}
		})
	}
}
