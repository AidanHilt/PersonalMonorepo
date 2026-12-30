package csireconcile

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	coordinationv1 "k8s.io/api/coordination/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	k8sfake "k8s.io/client-go/kubernetes/fake"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restorestore"
)

const (
	// testEnvironment is the environment every fixture belongs to.
	testEnvironment = "staging"
	// testClass is the VolumeSnapshotClass every fixture names.
	testClass = "restore-csi-longhorn"
	// testNamespace is where the fixtures' claims live.
	testNamespace = "miura"
	// testVolume is a claim's current volume generation.
	testVolume = "pvc-6c7ad0a3-0759-4510-9f52-cae8717a7f26"
	// olderVolume is a superseded generation of the same claim's volume.
	olderVolume = "pvc-1d0e4f22-5c31-4d7b-9b0e-2a6c8f5d3e11"
	// testClaimUID is the claim fixture's identity.
	testClaimUID = "8f14e45f-ceea-467a-9a5b-0bd1c9e7c1a0"
	// testBackupName is a completed backup of testVolume.
	testBackupName = "backup-11111111"
	// olderBackupName is a completed backup of olderVolume.
	olderBackupName = "backup-00000000"
	// testGroup is the recurring-job group the harness's volumes are labelled with.
	testGroup = "standard"
	// testJob is the enabled backup RecurringJob that selects testGroup.
	testJob = "longhorn-backup-standard"
)

// testNow is the clock every fixture is read at.
var testNow = time.Date(2026, time.March, 1, 12, 0, 0, 0, time.UTC)

// ptrTo is a pointer to value.
func ptrTo[T any](value T) *T {
	return &value
}

// microTime renders t as a lease timestamp.
func microTime(t time.Time) *metav1.MicroTime {
	value := metav1.NewMicroTime(t)
	return &value
}

// testTime is the fixture clock at one hour.
func testTime(hour int) time.Time {
	return time.Date(2026, time.March, 1, hour, 0, 0, 0, time.UTC)
}

// testListKinds registers the list kinds the fake dynamic client needs for every
// resource this package lists.
func testListKinds() map[schema.GroupVersionResource]string {
	listKinds := make(map[schema.GroupVersionResource]string, 6)
	for _, version := range []string{"v1beta2", "v1beta1"} {
		listKinds[schema.GroupVersionResource{
			Group: longhornGroup, Version: version, Resource: backupsResource,
		}] = "BackupList"
		listKinds[schema.GroupVersionResource{
			Group: longhornGroup, Version: version, Resource: volumesResource,
		}] = "VolumeList"
		listKinds[schema.GroupVersionResource{
			Group: longhornGroup, Version: version, Resource: recurringJobsResource,
		}] = "RecurringJobList"
	}
	listKinds[VolumeSnapshotGVR()] = "VolumeSnapshotList"
	listKinds[VolumeSnapshotContentGVR()] = "VolumeSnapshotContentList"
	return listKinds
}

// testConfig is the configuration every test starts from.
func testConfig() Config {
	return Config{
		Environment:       testEnvironment,
		Namespace:         testNamespace,
		LeaseName:         "restore-csi-reconcile",
		LonghornNamespace: "longhorn-system",
		SnapshotClassName: testClass,
		HolderIdentity:    "pod-a",
		RunTimeout:        30 * time.Second,
		RequestTimeout:    5 * time.Second,
		LeaseDuration:     2 * time.Minute,
	}
}

// runTokens hands every harness a distinct, deterministic run token, so two
// reconcilers of one test can never share an ownership by accident.
var (
	runTokenMu sync.Mutex
	runTokenN  int
)

// nextRunToken is the deterministic run token generator tests use.
func nextRunToken() (string, error) {
	runTokenMu.Lock()
	defer runTokenMu.Unlock()
	runTokenN++
	return fmt.Sprintf("token%d", runTokenN), nil
}

// logSink records what a run logged.
type logSink struct {
	mu    sync.Mutex
	lines []string
}

// logf records one line.
func (s *logSink) logf(format string, args ...any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lines = append(s.lines, fmt.Sprintf(format, args...))
}

// text is everything logged, for an assertion on wording.
func (s *logSink) text() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return strings.Join(s.lines, "\n")
}

// fakeIndexStore answers the repository's store operations from a script.
type fakeIndexStore struct {
	// object, found and getErr are what an index read answers.
	object []byte
	found  bool
	getErr error
	// putErr is what an index write answers.
	putErr error
	// gets and puts record the traffic the run caused.
	gets int
	puts [][]byte
}

// GetIndex records the read and answers it.
func (f *fakeIndexStore) GetIndex(context.Context) ([]byte, bool, error) {
	f.gets++
	if f.getErr != nil {
		return nil, false, f.getErr
	}
	return f.object, f.found, nil
}

// PutIndex records the write and answers it.
func (f *fakeIndexStore) PutIndex(_ context.Context, data []byte) error {
	if f.putErr != nil {
		return f.putErr
	}
	f.puts = append(f.puts, data)
	return nil
}

// blockingIndexStore holds its read open until the test releases it, so one run
// can be caught mid-flight.
type blockingIndexStore struct {
	entered chan struct{}
	release chan struct{}
	once    sync.Once
	puts    [][]byte
}

// newBlockingIndexStore builds an index store a test can hold open.
func newBlockingIndexStore() *blockingIndexStore {
	return &blockingIndexStore{entered: make(chan struct{}), release: make(chan struct{})}
}

// GetIndex signals that the run reached the read, then waits to be released.
func (b *blockingIndexStore) GetIndex(ctx context.Context) ([]byte, bool, error) {
	b.once.Do(func() { close(b.entered) })
	select {
	case <-b.release:
		return nil, false, nil
	case <-ctx.Done():
		return nil, false, ctx.Err()
	}
}

// PutIndex records the write.
func (b *blockingIndexStore) PutIndex(_ context.Context, data []byte) error {
	b.puts = append(b.puts, data)
	return nil
}

// presenceAnswer is one fake backup-plane answer.
type presenceAnswer struct {
	presence restorestore.Presence
	err      error
}

// fakePresence answers backup presence from a script, one reference at a time.
// A reference the script does not name is answered as confirmed missing.
type fakePresence struct {
	answers map[string]presenceAnswer
	asked   []string
}

// newFakePresence builds a script with no answers.
func newFakePresence() *fakePresence {
	return &fakePresence{answers: map[string]presenceAnswer{}}
}

// present scripts a reference as present.
func (f *fakePresence) present(volume, backup string) {
	f.answers[volume+"/"+backup] = presenceAnswer{presence: restorestore.PresencePresent}
}

// missing scripts a reference as confirmed missing.
func (f *fakePresence) missing(volume, backup string) {
	f.answers[volume+"/"+backup] = presenceAnswer{presence: restorestore.PresenceMissing}
}

// unknown scripts a reference as unresolved.
func (f *fakePresence) unknown(volume, backup string) {
	f.answers[volume+"/"+backup] = presenceAnswer{
		presence: restorestore.PresenceUnknown,
		err:      fmt.Errorf("backup plane unavailable"),
	}
}

// BackupPresence answers one probe.
func (f *fakePresence) BackupPresence(
	_ context.Context, ref restorestore.BackupRef,
) (restorestore.Presence, error) {
	key := ref.VolumeName + "/" + ref.BackupName
	f.asked = append(f.asked, key)
	answer, scripted := f.answers[key]
	if !scripted {
		return restorestore.PresenceMissing, nil
	}
	return answer.presence, answer.err
}

// harness is one test's fake cluster, index store and reconciler.
type harness struct {
	kube       *k8sfake.Clientset
	dynamic    *dynamicfake.FakeDynamicClient
	store      restoreindex.Store
	presence   *fakePresence
	logs       *logSink
	reconciler *Reconciler
}

// options are what a test changes about the standard harness.
type options struct {
	config         Config
	kubeObjects    []runtime.Object
	dynamicObjects []runtime.Object
	store          restoreindex.Store
	presence       *fakePresence
}

// newHarness builds a reconciler over fakes, a fixed clock and a recorded log.
func newHarness(t *testing.T, opts options) *harness {
	t.Helper()

	cfg := opts.config
	if cfg.Environment == "" {
		cfg = testConfig()
	}
	logs := &logSink{}
	cfg.Logf = logs.logf
	if cfg.Now == nil {
		cfg.Now = func() time.Time { return testNow }
	}
	if cfg.RunToken == nil {
		cfg.RunToken = nextRunToken
	}
	store := opts.store
	if store == nil {
		store = &fakeIndexStore{}
	}
	presence := opts.presence
	if presence == nil {
		presence = newFakePresence()
	}
	kube := k8sfake.NewSimpleClientset(opts.kubeObjects...)
	dynamic := dynamicfake.NewSimpleDynamicClientWithCustomListKinds(
		runtime.NewScheme(), testListKinds(), opts.dynamicObjects...,
	)
	reconciler, err := New(cfg, Deps{
		Core:         kube.CoreV1(),
		Coordination: kube.CoordinationV1(),
		Dynamic:      dynamic,
		Index:        store,
		Presence:     presence,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return &harness{
		kube:       kube,
		dynamic:    dynamic,
		store:      store,
		presence:   presence,
		logs:       logs,
		reconciler: reconciler,
	}
}

// testNamespaceObject is one namespace.
func testNamespaceObject(name string) *corev1.Namespace {
	return &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name}}
}

// testVolumeObject is one Longhorn-backed PersistentVolume bound to one claim.
func testVolumeObject(pvName, handle, namespace, claim, uid string) *corev1.PersistentVolume {
	return &corev1.PersistentVolume{
		ObjectMeta: metav1.ObjectMeta{Name: pvName},
		Spec: corev1.PersistentVolumeSpec{
			PersistentVolumeSource: corev1.PersistentVolumeSource{
				CSI: &corev1.CSIPersistentVolumeSource{
					Driver:       LonghornDriver,
					VolumeHandle: handle,
				},
			},
			ClaimRef: &corev1.ObjectReference{
				Namespace: namespace,
				Name:      claim,
				UID:       types.UID(uid),
			},
		},
	}
}

// testOtherVolumeObject is one PersistentVolume another driver provisions.
func testOtherVolumeObject(pvName, driver string) *corev1.PersistentVolume {
	return &corev1.PersistentVolume{
		ObjectMeta: metav1.ObjectMeta{Name: pvName},
		Spec: corev1.PersistentVolumeSpec{
			PersistentVolumeSource: corev1.PersistentVolumeSource{
				CSI: &corev1.CSIPersistentVolumeSource{
					Driver:       driver,
					VolumeHandle: "handle-" + pvName,
				},
			},
		},
	}
}

// testClaimObject is one claim bound through pvName.
func testClaimObject(namespace, name, uid, pvName string) *corev1.PersistentVolumeClaim {
	return &corev1.PersistentVolumeClaim{
		ObjectMeta: metav1.ObjectMeta{Namespace: namespace, Name: name, UID: types.UID(uid)},
		Spec:       corev1.PersistentVolumeClaimSpec{VolumeName: pvName},
		Status:     corev1.PersistentVolumeClaimStatus{Phase: corev1.ClaimBound},
	}
}

// testBackupObject is one Longhorn Backup CR.
func testBackupObject(t *testing.T, name, volume, state string, createdAt time.Time) *unstructured.Unstructured {
	t.Helper()

	backup := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": longhornGroup + "/v1beta2",
		"kind":       "Backup",
		"metadata": map[string]any{
			"name":      name,
			"namespace": "longhorn-system",
			"labels": map[string]any{
				backupVolumeLabel: volume,
				backupNameLabel:   name,
			},
		},
		"status": map[string]any{
			"state":           state,
			"volumeName":      volume,
			"backupCreatedAt": createdAt.UTC().Format(time.RFC3339),
		},
	}}
	return backup
}

// testLonghornVolumeObject is one Longhorn Volume CR carrying labels, which are what
// decide the claim bound through it is backed up.
func testLonghornVolumeObject(
	t *testing.T, name string, labels map[string]string,
) *unstructured.Unstructured {
	t.Helper()

	volume := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": longhornGroup + "/v1beta2",
		"kind":       "Volume",
		"metadata": map[string]any{
			"name":      name,
			"namespace": "longhorn-system",
		},
	}}
	if len(labels) == 0 {
		return volume
	}
	if err := unstructured.SetNestedStringMap(volume.Object, labels, "metadata", "labels"); err != nil {
		t.Fatalf("labelling volume %s: %v", name, err)
	}
	return volume
}

// testRecurringJobObject is one Longhorn RecurringJob CR.
func testRecurringJobObject(
	t *testing.T, name, task string, enabled bool, groups ...string,
) *unstructured.Unstructured {
	t.Helper()

	job := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": longhornGroup + "/v1beta2",
		"kind":       "RecurringJob",
		"metadata": map[string]any{
			"name":      name,
			"namespace": "longhorn-system",
		},
		"spec": map[string]any{
			"name":    name,
			"task":    task,
			"enabled": enabled,
		},
	}}
	if err := unstructured.SetNestedStringSlice(job.Object, groups, "spec", "groups"); err != nil {
		t.Fatalf("grouping job %s: %v", name, err)
	}
	return job
}

// testEnrolledVolumeLabels are the labels on a volume a backup job maintains: they
// name the group that job selects.
func testEnrolledVolumeLabels() map[string]string {
	return map[string]string{groupLabelPrefix + "/" + testGroup: labelEnabled}
}

// testEnrollment is the RecurringJob plus one Volume CR per named volume that a
// claim bound through those volumes needs before history is recorded for it.
func testEnrollment(t *testing.T, volumes ...string) []runtime.Object {
	t.Helper()

	objects := make([]runtime.Object, 0, len(volumes)+1)
	objects = append(objects, testRecurringJobObject(t, testJob, backupTask, true, testGroup))
	for _, volume := range volumes {
		objects = append(objects, testLonghornVolumeObject(t, volume, testEnrolledVolumeLabels()))
	}
	return objects
}

// readyPair is the pair this package would have created for one reference, marked
// ready by the snapshot controller.
func readyPair(
	t *testing.T, claim claimRef, backup restoreindex.Backup, uid string,
) (snapshot, content *unstructured.Unstructured) {
	t.Helper()

	cfg := testConfig()
	snapshotName, contentName := SnapshotNames(cfg.Environment, claim.namespace, claim.name, backup)
	content = volumeSnapshotContent(cfg, claim, backup, snapshotName, contentName)
	snapshot = volumeSnapshot(cfg, claim, backup, snapshotName, contentName)
	content.SetUID(types.UID("content-" + uid))
	content.SetResourceVersion("1")
	snapshot.SetUID(types.UID("snapshot-" + uid))
	snapshot.SetResourceVersion("1")
	for _, object := range []*unstructured.Unstructured{content, snapshot} {
		if err := unstructured.SetNestedField(object.Object, true, "status", "readyToUse"); err != nil {
			t.Fatalf("marking %s ready: %v", object.GetName(), err)
		}
	}
	if err := unstructured.SetNestedField(
		snapshot.Object, contentName, "status", "boundVolumeSnapshotContentName",
	); err != nil {
		t.Fatalf("binding snapshot to its content: %v", err)
	}
	return snapshot, content
}

// testBackup is one reference of one volume generation.
func testBackup(volume, backup string, hour int) restoreindex.Backup {
	return restoreindex.Backup{
		VolumeName: volume,
		BackupName: backup,
		CreatedAt:  testTime(hour),
	}
}

// claimObservation is one claim's recorded history.
func claimObservation(
	namespace, claim, uid, sourceVolume string,
	volumes []string,
	backups ...restoreindex.Backup,
) restoreindex.Observation {
	return restoreindex.Observation{
		Namespace:    namespace,
		Claim:        claim,
		UID:          uid,
		SourceVolume: sourceVolume,
		Volumes:      volumes,
		Backups:      backups,
	}
}

// stagedIndex is the canonical document an environment's index holds after the
// given observations.
func stagedIndex(t *testing.T, observations ...restoreindex.Observation) []byte {
	t.Helper()

	index, err := restoreindex.Merge(restoreindex.Empty(testEnvironment), observations)
	if err != nil {
		t.Fatalf("building the staged index: %v", err)
	}
	encoded, err := restoreindex.Encode(index)
	if err != nil {
		t.Fatalf("encoding the staged index: %v", err)
	}
	return encoded
}

// decodeStored decodes the last document a run wrote.
func decodeStored(t *testing.T, store *fakeIndexStore) restoreindex.Index {
	t.Helper()

	if len(store.puts) == 0 {
		t.Fatal("the run wrote no index")
	}
	index, err := restoreindex.Decode(store.puts[len(store.puts)-1], testEnvironment)
	if err != nil {
		t.Fatalf("decoding the written index: %v", err)
	}
	return index
}

// wantNoWrite fails when a run wrote the index.
func wantNoWrite(t *testing.T, store *fakeIndexStore) {
	t.Helper()

	if len(store.puts) != 0 {
		t.Fatalf("the run wrote %d index document(s), want none", len(store.puts))
	}
}

// wantContains fails when got does not contain want.
func wantContains(t *testing.T, got, want string) {
	t.Helper()

	if !strings.Contains(got, want) {
		t.Fatalf("%q does not contain %q", got, want)
	}
}

// wantObjects fails when the fake cluster holds a different number of one
// resource.
func wantObjects(t *testing.T, h *harness, gvr schema.GroupVersionResource, want int) {
	t.Helper()

	list, err := h.dynamic.Resource(gvr).List(context.Background(), metav1.ListOptions{})
	if err != nil {
		t.Fatalf("listing %s: %v", gvr.Resource, err)
	}
	if len(list.Items) != want {
		t.Fatalf("%s holds %d object(s), want %d", gvr.Resource, len(list.Items), want)
	}
}

// getObject reads one snapshot object, failing the test when it is absent.
func getObject(
	t *testing.T, h *harness, gvr schema.GroupVersionResource, namespace, name string,
) *unstructured.Unstructured {
	t.Helper()

	resource := h.dynamic.Resource(gvr)
	var (
		object *unstructured.Unstructured
		err    error
	)
	if namespace == "" {
		object, err = resource.Get(context.Background(), name, metav1.GetOptions{})
	} else {
		object, err = resource.Namespace(namespace).Get(context.Background(), name, metav1.GetOptions{})
	}
	if err != nil {
		t.Fatalf("reading %s %s/%s: %v", gvr.Resource, namespace, name, err)
	}
	return object
}

// leaseRead reads the lease the run works through, failing the test when it is
// absent.
func leaseRead(t *testing.T, h *harness) *coordinationv1.Lease {
	t.Helper()

	lease, err := h.kube.CoordinationV1().Leases(testNamespace).
		Get(context.Background(), "restore-csi-reconcile", metav1.GetOptions{})
	if err != nil {
		t.Fatalf("reading the lease: %v", err)
	}
	return lease
}
