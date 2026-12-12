// Package scanner implements the restore-scanner function's body: it keeps a
// last-known map of PersistentVolumeClaims to the Longhorn volume handle each
// one is bound through, and repopulates a freshly created PVC from the newest
// Longhorn backup of the volume that PVC's name used to hold — by setting
// spec.fromBackup on the Longhorn Volume CR the recreated claim's volume will
// carry, before that volume attaches.
//
// The state lives in a ConfigMap that the function does not own (it is
// provisioned alongside the function's ServiceAccount and RBAC), so the
// encoding here is deliberately additive: keys the scanner does not recognize
// are preserved verbatim on every write.
package scanner

import (
	"sort"
	"strings"
)

const (
	// currentPrefix and deletedPrefix namespace the two key families this
	// scanner owns inside the ConfigMap.
	//
	// A ConfigMap key may only hold alphanumerics, '-', '_' and '.', so the "/"
	// that reads naturally in memory is not available on the wire. "_" is used
	// as the namespace/claim separator because it is unambiguous: a namespace
	// name is a DNS-1123 *label* (no dots, no underscores), while a PVC name is
	// a subdomain (dots allowed, underscores still not).
	currentPrefix = "pvc."
	deletedPrefix = "deleted."
	keySeparator  = "_"
	idSeparator   = "/"
)

// state is the restore-mappings ConfigMap's data, split into the two key
// families the scanner owns plus everything else it must leave alone.
type state struct {
	// current is the last-known mapping for a PVC that still exists, keyed by
	// "<namespace>/<claim>". A "" value means the PVC is known but has no
	// Longhorn volume yet (it is Pending, or not Longhorn-backed at all); it
	// still counts as known, which is what keeps a claim from being treated as
	// newly created on every tick.
	current map[string]string
	// deleted holds the volume handle a vanished PVC was last bound through. It
	// is what makes a later PVC of the same name restorable, and it is dropped
	// once that PVC has been repopulated.
	deleted map[string]string
	// foreign is every key the scanner does not own, preserved as-is so the
	// ConfigMap can outlive this function (or be shared with another writer).
	foreign map[string]string
}

// pvcID is the in-memory key for one claim.
func pvcID(namespace, claim string) string {
	return namespace + idSeparator + claim
}

// encodeKey renders an in-memory id as a ConfigMap-legal key.
func encodeKey(prefix, id string) string {
	return prefix + strings.ReplaceAll(id, idSeparator, keySeparator)
}

// decodeKey parses one ConfigMap key back into an in-memory id, reporting false
// for keys outside the given key family (or keys that do not decompose into a
// namespace and a claim).
func decodeKey(prefix, key string) (string, bool) {
	rest, ok := strings.CutPrefix(key, prefix)
	if !ok {
		return "", false
	}
	namespace, claim, ok := strings.Cut(rest, keySeparator)
	if !ok || namespace == "" || claim == "" {
		return "", false
	}
	return pvcID(namespace, claim), true
}

// parseState splits the ConfigMap's data into the scanner's two key families
// and everything it must preserve.
func parseState(data map[string]string) state {
	st := state{
		current: make(map[string]string, len(data)),
		deleted: make(map[string]string),
		foreign: make(map[string]string, len(data)),
	}
	for key, value := range data {
		if id, ok := decodeKey(currentPrefix, key); ok {
			st.current[id] = value
			continue
		}
		if id, ok := decodeKey(deletedPrefix, key); ok {
			st.deleted[id] = value
			continue
		}
		st.foreign[key] = value
	}
	return st
}

// encode renders the state back into ConfigMap data.
func (s state) encode() map[string]string {
	data := make(map[string]string, len(s.foreign)+len(s.current)+len(s.deleted))
	for key, value := range s.foreign {
		data[key] = value
	}
	for id, value := range s.current {
		data[encodeKey(currentPrefix, id)] = value
	}
	for id, value := range s.deleted {
		data[encodeKey(deletedPrefix, id)] = value
	}
	return data
}

// diffIDs reports which PVCs appeared since the last scan (present now, not
// known before) and which vanished (known before, absent now). Both are sorted
// so a tick's work has a deterministic order.
func diffIDs(current, known map[string]string) (appeared, vanished []string) {
	for id := range current {
		if _, ok := known[id]; !ok {
			appeared = append(appeared, id)
		}
	}
	for id := range known {
		if _, ok := current[id]; !ok {
			vanished = append(vanished, id)
		}
	}
	sort.Strings(appeared)
	sort.Strings(vanished)
	return appeared, vanished
}

// pendingRestoreIDs returns the claims whose restore is still outstanding and
// worth looking at again this tick: they have an archived volume mapping, they
// exist, this tick did not already handle them, and they are not bound to a
// Longhorn volume yet — so their replacement volume simply has not been
// provisioned when the scanner last looked.
//
// A claim that is already bound is deliberately left out: its volume exists, so
// looking again would either be a no-op or, worse, point a volume that has been
// in use at an old backup. The mapping is still kept for a later re-creation.
func pendingRestoreIDs(
	deleted map[string]string, claims map[string]*claimState, handled map[string]struct{},
) []string {
	ids := make([]string, 0, len(deleted))
	for id, handle := range deleted {
		if handle == "" {
			continue
		}
		claim, exists := claims[id]
		if !exists || claim.handle != "" {
			continue
		}
		if _, done := handled[id]; done {
			continue
		}
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}
