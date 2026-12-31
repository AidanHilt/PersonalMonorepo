// Package apitest is an in-memory stand-in for the parts of the Kubernetes API
// the audit reads: single-object reads, list with a resourceVersion, and a
// streaming watch. It exists so the audit's behaviour around ordering, gaps and
// expired resourceVersions is tested against a real HTTP handler rather than a
// mock of the client.
//
// The watch semantics follow an API server's: past events are replayed to a
// watcher that resumes from an older resourceVersion, and a resourceVersion
// older than the cluster's compaction point is refused with 410. Both are what
// make the audit's ordering proof testable.
//
// It is a test helper, not a client: it implements GET only, so a test that
// accidentally mutates the cluster fails instead of quietly passing.
package apitest

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
)

// Cluster is the fake API server's state.
type Cluster struct {
	mu sync.Mutex

	rv    uint64
	minRV uint64

	deny bool

	pvcs        map[string]kube.PVC
	snapshots   map[string]kube.VolumeSnapshot
	contents    map[string]kube.VolumeSnapshotContent
	lhSnapshots map[string]kube.LonghornSnapshot
	backups     map[string]kube.LonghornBackup

	watchers map[int]*watcher
	nextID   int

	// events is the watch history a resuming watcher replays, bounded by the
	// compaction point the way an API server's is.
	events []loggedEvent

	reads int
}

type loggedEvent struct {
	rv    uint64
	event kube.WatchEvent
}

type watcher struct {
	ch   chan kube.WatchEvent
	done chan struct{}
}

// New builds an empty cluster.
func New() *Cluster {
	return &Cluster{
		rv:          1,
		pvcs:        map[string]kube.PVC{},
		snapshots:   map[string]kube.VolumeSnapshot{},
		contents:    map[string]kube.VolumeSnapshotContent{},
		lhSnapshots: map[string]kube.LonghornSnapshot{},
		backups:     map[string]kube.LonghornBackup{},
		watchers:    map[int]*watcher{},
	}
}

// key names a namespaced object in the maps below.
func key(namespace, name string) string { return namespace + "/" + name }

// PutPVC installs a claim.
func (c *Cluster) PutPVC(pvc kube.PVC) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.bump()
	pvc.Metadata.ResourceVersion = strconv.FormatUint(c.rv, 10)
	c.pvcs[key(pvc.Metadata.Namespace, pvc.Metadata.Name)] = pvc
}

// PutSnapshot installs a VolumeSnapshot.
func (c *Cluster) PutSnapshot(snapshot kube.VolumeSnapshot) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.bump()
	snapshot.Metadata.ResourceVersion = strconv.FormatUint(c.rv, 10)
	c.snapshots[key(snapshot.Metadata.Namespace, snapshot.Metadata.Name)] = snapshot
}

// PutContent installs a VolumeSnapshotContent.
func (c *Cluster) PutContent(content kube.VolumeSnapshotContent) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.bump()
	content.Metadata.ResourceVersion = strconv.FormatUint(c.rv, 10)
	c.contents[content.Metadata.Name] = content
}

// AddLonghornSnapshot stores a snapshot CR and streams an ADDED event.
func (c *Cluster) AddLonghornSnapshot(snapshot kube.LonghornSnapshot) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.bump()
	snapshot.Metadata.ResourceVersion = strconv.FormatUint(c.rv, 10)
	c.lhSnapshots[key(snapshot.Metadata.Namespace, snapshot.Metadata.Name)] = snapshot
	c.broadcast("ADDED", snapshot)
}

// RemoveLonghornSnapshot deletes a snapshot CR and streams a DELETED event.
func (c *Cluster) RemoveLonghornSnapshot(namespace, name string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	snapshot, ok := c.lhSnapshots[key(namespace, name)]
	if !ok {
		return
	}
	c.bump()
	delete(c.lhSnapshots, key(namespace, name))
	snapshot.Metadata.ResourceVersion = strconv.FormatUint(c.rv, 10)
	c.broadcast("DELETED", snapshot)
}

// AddBackup stores a backup CR. Backups are not watched, so no event is sent.
func (c *Cluster) AddBackup(backup kube.LonghornBackup) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.bump()
	backup.Metadata.ResourceVersion = strconv.FormatUint(c.rv, 10)
	c.backups[key(backup.Metadata.Namespace, backup.Metadata.Name)] = backup
}

// Deny makes every request fail with 403, which is what an RBAC rejection
// looks like to the audit.
func (c *Cluster) Deny(deny bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.deny = deny
}

// Expire declares every resourceVersion before the current one unservable and
// pushes one 410 ERROR event into each open watch. This is the compaction case:
// the audit re-lists, and anything it did not see becomes ambiguous.
func (c *Cluster) Expire() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.bump()
	c.minRV = c.rv
	status := map[string]any{"kind": "Status", "code": 410, "reason": "Expired", "message": "too old resource version"}
	raw, _ := json.Marshal(status)
	event := kube.WatchEvent{Type: "ERROR", Object: raw}
	for _, open := range c.watchers {
		select {
		case open.ch <- event:
		default:
		}
	}
}

// StopWatches ends every open watch with a clean EOF, which is what a server
// timeout looks like.
func (c *Cluster) StopWatches() {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, open := range c.watchers {
		c.closeWatcher(open)
	}
	c.watchers = map[int]*watcher{}
}

// Watchers is the number of open watches.
func (c *Cluster) Watchers() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.watchers)
}

// Reads is the number of requests served.
func (c *Cluster) Reads() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.reads
}

// SnapshotNames are the stored Longhorn snapshot names, sorted.
func (c *Cluster) SnapshotNames() []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	names := make([]string, 0, len(c.lhSnapshots))
	for full := range c.lhSnapshots {
		names = append(names, full[strings.Index(full, "/")+1:])
	}
	sort.Strings(names)
	return names
}

func (c *Cluster) bump() {
	c.rv++
}

func (c *Cluster) closeWatcher(w *watcher) {
	select {
	case <-w.done:
	default:
		close(w.done)
	}
}

func (c *Cluster) broadcast(eventType string, object any) {
	raw, err := json.Marshal(object)
	if err != nil {
		return
	}
	event := kube.WatchEvent{Type: eventType, Object: raw}
	c.record(event)
	for _, open := range c.watchers {
		select {
		case open.ch <- event:
		case <-open.done:
		default:
		}
	}
}

// record appends an event to the replayable history.
func (c *Cluster) record(event kube.WatchEvent) {
	c.events = append(c.events, loggedEvent{rv: c.rv, event: event})
	kept := c.events[:0]
	for _, entry := range c.events {
		if entry.rv > c.minRV {
			kept = append(kept, entry)
		}
	}
	c.events = kept
}

// ServeHTTP routes one request.
func (c *Cluster) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "the fake API is read-only", http.StatusMethodNotAllowed)
		return
	}
	c.mu.Lock()
	c.reads++
	deny := c.deny
	c.mu.Unlock()
	if deny {
		writeStatus(w, http.StatusForbidden, "Forbidden", "access denied by the fake cluster")
		return
	}

	segments := splitPath(r.URL.Path)
	switch {
	case len(segments) == 6 && segments[0] == "api" && segments[1] == "v1" &&
		segments[2] == "namespaces" && segments[4] == "persistentvolumeclaims":
		c.servePVC(w, segments[3], segments[5])
	case len(segments) == 7 && segments[0] == "apis" && segments[1] == "snapshot.storage.k8s.io" &&
		segments[2] == "v1" && segments[3] == "namespaces" && segments[5] == "volumesnapshots":
		c.serveSnapshot(w, segments[4], segments[6])
	case len(segments) == 5 && segments[0] == "apis" && segments[1] == "snapshot.storage.k8s.io" &&
		segments[2] == "v1" && segments[3] == "volumesnapshotcontents":
		c.serveContent(w, segments[4])
	case len(segments) == 6 && segments[0] == "apis" && segments[1] == "longhorn.io" &&
		segments[2] == "v1beta2" && segments[3] == "namespaces" && segments[5] == "snapshots":
		c.serveLonghornSnapshots(w, r, segments[4])
	case len(segments) == 6 && segments[0] == "apis" && segments[1] == "longhorn.io" &&
		segments[2] == "v1beta2" && segments[3] == "namespaces" && segments[5] == "backups":
		c.serveBackups(w, segments[4])
	case len(segments) == 7 && segments[0] == "apis" && segments[1] == "longhorn.io" &&
		segments[2] == "v1beta2" && segments[3] == "namespaces" && segments[5] == "backups":
		c.serveBackup(w, segments[4], segments[6])
	default:
		writeStatus(w, http.StatusNotFound, "NotFound", "no route for "+r.URL.Path)
	}
}

func (c *Cluster) servePVC(w http.ResponseWriter, namespace, name string) {
	c.mu.Lock()
	object, ok := c.pvcs[key(namespace, name)]
	c.mu.Unlock()
	writeObject(w, object, ok, "PersistentVolumeClaim")
}

func (c *Cluster) serveSnapshot(w http.ResponseWriter, namespace, name string) {
	c.mu.Lock()
	object, ok := c.snapshots[key(namespace, name)]
	c.mu.Unlock()
	writeObject(w, object, ok, "VolumeSnapshot")
}

func (c *Cluster) serveContent(w http.ResponseWriter, name string) {
	c.mu.Lock()
	object, ok := c.contents[name]
	c.mu.Unlock()
	writeObject(w, object, ok, "VolumeSnapshotContent")
}

func (c *Cluster) serveBackup(w http.ResponseWriter, namespace, name string) {
	c.mu.Lock()
	object, ok := c.backups[key(namespace, name)]
	c.mu.Unlock()
	writeObject(w, object, ok, "Backup")
}

func (c *Cluster) serveLonghornSnapshots(w http.ResponseWriter, r *http.Request, namespace string) {
	if r.URL.Query().Get("watch") == "true" {
		c.serveWatch(w, r)
		return
	}
	c.mu.Lock()
	items := make([]kube.LonghornSnapshot, 0, len(c.lhSnapshots))
	for _, object := range c.lhSnapshots {
		if object.Metadata.Namespace == namespace {
			items = append(items, object)
		}
	}
	resourceVersion := strconv.FormatUint(c.rv, 10)
	c.mu.Unlock()
	sort.Slice(items, func(i, j int) bool { return items[i].Metadata.Name < items[j].Metadata.Name })
	writeJSON(w, map[string]any{
		"kind":     "SnapshotList",
		"metadata": map[string]string{"resourceVersion": resourceVersion},
		"items":    items,
	})
}

func (c *Cluster) serveBackups(w http.ResponseWriter, namespace string) {
	c.mu.Lock()
	items := make([]kube.LonghornBackup, 0, len(c.backups))
	for _, object := range c.backups {
		if object.Metadata.Namespace == namespace {
			items = append(items, object)
		}
	}
	resourceVersion := strconv.FormatUint(c.rv, 10)
	c.mu.Unlock()
	sort.Slice(items, func(i, j int) bool { return items[i].Metadata.Name < items[j].Metadata.Name })
	writeJSON(w, map[string]any{
		"kind":     "BackupList",
		"metadata": map[string]string{"resourceVersion": resourceVersion},
		"items":    items,
	})
}

// serveWatch streams events from the requested resourceVersion. Events after
// that version are replayed from the history first, so resuming a watch never
// loses a change -- exactly what the audit's ordering proof relies on.
func (c *Cluster) serveWatch(w http.ResponseWriter, r *http.Request) {
	since, err := strconv.ParseUint(r.URL.Query().Get("resourceVersion"), 10, 64)
	if err != nil {
		writeStatus(w, http.StatusBadRequest, "BadRequest", "watch needs a numeric resourceVersion")
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		writeStatus(w, http.StatusInternalServerError, "InternalError", "no flusher")
		return
	}

	c.mu.Lock()
	if since < c.minRV {
		resourceVersion := c.minRV
		c.mu.Unlock()
		writeStatus(w, http.StatusGone, "Expired",
			fmt.Sprintf("resourceVersion %d is older than %d", since, resourceVersion))
		return
	}
	c.nextID++
	open := &watcher{ch: make(chan kube.WatchEvent, 1024), done: make(chan struct{})}
	id := c.nextID
	// Queue the backlog before the watcher is registered, still under the
	// lock, so replayed events cannot interleave with live ones.
	for _, entry := range c.events {
		if entry.rv <= since {
			continue
		}
		select {
		case open.ch <- entry.event:
		default:
		}
	}
	c.watchers[id] = open
	c.mu.Unlock()

	header := w.Header()
	header.Set("Content-Type", "application/json")
	header.Set("Transfer-Encoding", "chunked")
	w.WriteHeader(http.StatusOK)
	flusher.Flush()

	encoder := json.NewEncoder(w)
	for {
		select {
		case <-r.Context().Done():
			c.forget(id)
			return
		case <-open.done:
			c.forget(id)
			return
		case event := <-open.ch:
			if err := encoder.Encode(event); err != nil {
				c.forget(id)
				return
			}
			flusher.Flush()
		}
	}
}

func (c *Cluster) forget(id int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	delete(c.watchers, id)
}

func splitPath(path string) []string {
	trimmed := strings.Trim(path, "/")
	if trimmed == "" {
		return nil
	}
	return strings.Split(trimmed, "/")
}

func writeObject(w http.ResponseWriter, object any, ok bool, kind string) {
	if !ok {
		writeStatus(w, http.StatusNotFound, "NotFound", kind+" not found")
		return
	}
	writeJSON(w, object)
}

func writeJSON(w http.ResponseWriter, object any) {
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(object); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
	}
}

func writeStatus(w http.ResponseWriter, code int, reason, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"kind": "Status", "code": code, "reason": reason, "message": message,
	})
}
