package decision

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	storagev1 "k8s.io/api/storage/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynamicfake "k8s.io/client-go/dynamic/fake"
	k8sfake "k8s.io/client-go/kubernetes/fake"
	storagev1client "k8s.io/client-go/kubernetes/typed/storage/v1"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/csireconcile"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restoreindex"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restorestore"
)

const (
	// testEnvironment is the environment every fixture belongs to.
	testEnvironment = "staging-cluster"
	// testClass is the VolumeSnapshotClass every fixture names.
	testClass = "restore-csi-longhorn"
	// testNamespace and testClaim are the claim every fixture asks about.
	testNamespace = "claims"
	testClaim     = "data"
	// testVolume is the claim's recorded volume generation.
	testVolume = "pvc-6c7ad0a3-0759-4510-9f52-cae8717a7f26"
	// testBackup and olderBackup are completed backups of that volume.
	testBackup  = "backup-11111111"
	olderBackup = "backup-00000000"
)

// testNow is the newest backup's creation time, and testEarlier is the older one's.
var (
	testNow     = time.Date(2026, time.March, 1, 12, 0, 0, 0, time.UTC)
	testEarlier = testNow.Add(-24 * time.Hour)
)

// logSink records what a decision logged.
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

// text is everything logged.
func (s *logSink) text() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return strings.Join(s.lines, "\n")
}

// fakeStore is the backup plane as the index repository sees it.
type fakeStore struct {
	object []byte
	found  bool
	getErr error
	// gets and puts record the traffic one decision caused.
	gets int
	puts int
}

// GetIndex records the read and answers it from the script.
func (f *fakeStore) GetIndex(context.Context) ([]byte, bool, error) {
	f.gets++
	if f.getErr != nil {
		return nil, false, f.getErr
	}
	return f.object, f.found, nil
}

// PutIndex records the write. A decision must never cause one.
func (f *fakeStore) PutIndex(context.Context, []byte) error {
	f.puts++
	return nil
}

// presenceAnswer is one scripted backup-plane answer.
type presenceAnswer struct {
	presence restorestore.Presence
	err      error
}

// fakePresence answers presence probes from a script. A reference the script does
// not name is answered as confirmed missing.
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

// unresolved scripts a reference as unanswerable.
func (f *fakePresence) unresolved(volume, backup string) {
	f.answers[volume+"/"+backup] = presenceAnswer{
		presence: restorestore.PresenceUnknown,
		err:      fmt.Errorf("the backup plane is unreachable"),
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

// scriptedPairs answers one prepared pair without a cluster.
type scriptedPairs struct {
	snapshot string
	err      error
	calls    []string
}

// ReadyPair answers the script and records the reference it was asked about.
func (p *scriptedPairs) ReadyPair(
	_ context.Context, namespace, claim string, backup restoreindex.Backup,
) (string, error) {
	p.calls = append(p.calls, namespace+"/"+claim+"/"+backup.BackupName)
	if p.err != nil {
		return "", p.err
	}
	return p.snapshot, nil
}

// blockingPresence holds a presence probe open until its own deadline, which is
// how a decision's request bound is exercised.
type blockingPresence struct{}

// BackupPresence waits for the request to be cut off.
func (blockingPresence) BackupPresence(
	ctx context.Context, _ restorestore.BackupRef,
) (restorestore.Presence, error) {
	<-ctx.Done()
	return restorestore.PresenceUnknown, ctx.Err()
}

// fixture is one decider and everything behind it.
type fixture struct {
	cfg      Config
	classes  []runtime.Object
	reader   storagev1client.StorageClassInterface
	store    *fakeStore
	presence Presence
	probes   *fakePresence
	pairs    *scriptedPairs
	logs     *logSink
	decider  *Decider
}

// longhornClass is a StorageClass Longhorn provisions through.
func longhornClass(name string, isDefault bool) *storagev1.StorageClass {
	class := &storagev1.StorageClass{
		ObjectMeta:  metav1.ObjectMeta{Name: name},
		Provisioner: "driver.longhorn.io",
	}
	if isDefault {
		class.Annotations = map[string]string{
			"storageclass.kubernetes.io/is-default-class": "true",
		}
	}
	return class
}

// otherClass is a StorageClass another provisioner owns.
func otherClass(name string) *storagev1.StorageClass {
	return &storagev1.StorageClass{
		ObjectMeta:  metav1.ObjectMeta{Name: name},
		Provisioner: "example.com/other",
	}
}

// otherDefaultClass is a StorageClass another provisioner owns that the cluster
// marks default.
func otherDefaultClass(name string) *storagev1.StorageClass {
	class := otherClass(name)
	class.Annotations = map[string]string{
		"storageclass.kubernetes.io/is-default-class": "true",
	}
	return class
}

// storageClassWithoutProvisioner is a class marked default that names no
// provisioner at all.
var storageClassWithoutProvisioner = storagev1.StorageClass{
	ObjectMeta: metav1.ObjectMeta{
		Name:        "broken",
		Annotations: map[string]string{"storageclass.kubernetes.io/is-default-class": "true"},
	},
}

// failingClasses is a class reader whose reads all fail.
type failingClasses struct {
	storagev1client.StorageClassInterface
	err error
}

// Get answers the scripted failure.
func (f failingClasses) Get(
	context.Context, string, metav1.GetOptions,
) (*storagev1.StorageClass, error) {
	return nil, f.err
}

// List answers the scripted failure.
func (f failingClasses) List(
	context.Context, metav1.ListOptions,
) (*storagev1.StorageClassList, error) {
	return nil, f.err
}

// newFixture builds a decider over the standard fixture, then lets configure
// change it before it is built.
func newFixture(t *testing.T, configure func(*fixture)) *fixture {
	t.Helper()

	f := &fixture{
		cfg: Config{
			Environment:       testEnvironment,
			SnapshotClassName: testClass,
			Target: restorestore.Config{
				Bucket:          "backups",
				AccessKeyID:     "ACCESSKEY",
				SecretAccessKey: "secretkey",
			},
		},
		classes:  []runtime.Object{longhornClass("longhorn", true)},
		store:    &fakeStore{},
		probes:   newFakePresence(),
		pairs:    &scriptedPairs{snapshot: "rs-data-0123456789"},
		logs:     &logSink{},
		presence: nil,
	}
	if configure != nil {
		configure(f)
	}
	f.cfg.Logf = f.logs.logf
	if f.presence == nil {
		f.presence = f.probes
	}

	repository, err := restoreindex.New(f.store, f.cfg.Environment, f.cfg.Logf)
	if err != nil {
		t.Fatalf("building the index repository: %v", err)
	}
	classes := f.reader
	if classes == nil {
		classes = k8sfake.NewSimpleClientset(f.classes...).StorageV1().StorageClasses()
	}
	decider, err := New(f.cfg, Deps{
		Classes:  classes,
		Indexes:  repository,
		Presence: f.presence,
		Pairs:    f.pairs,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	f.decider = decider
	return f
}

// backup is one reference of the fixture volume.
func backup(name string, createdAt time.Time) restoreindex.Backup {
	return restoreindex.Backup{VolumeName: testVolume, BackupName: name, CreatedAt: createdAt}
}

// record is one claim's recorded history.
func record(backups ...restoreindex.Backup) restoreindex.ClaimRecord {
	if backups == nil {
		backups = []restoreindex.Backup{}
	}
	return restoreindex.ClaimRecord{
		Namespace: testNamespace,
		Claim:     testClaim,
		UID:       "uid-1",
		Backups:   backups,
	}
}

// indexDocument encodes a document for environment holding records, and stores it
// in the fixture's backup plane.
func (f *fixture) indexDocument(t *testing.T, environment string, records ...restoreindex.ClaimRecord) {
	t.Helper()

	claims := records
	if claims == nil {
		claims = []restoreindex.ClaimRecord{}
	}
	document, err := restoreindex.Encode(restoreindex.Index{
		Version:     restoreindex.Version,
		Environment: environment,
		Claims:      claims,
	})
	if err != nil {
		t.Fatalf("encoding the index document: %v", err)
	}
	f.store.object, f.store.found = document, true
}

// ask is the standard question: the fixture claim, with no storage class of its own.
func (f *fixture) ask(t *testing.T) Response {
	t.Helper()
	return f.decider.Decide(context.Background(), Request{Namespace: testNamespace, Claim: testClaim})
}

// wantAction fails unless the answer carries the expected action.
func wantAction(t *testing.T, response Response, want Action) {
	t.Helper()
	if response.Action != want {
		t.Fatalf("action = %q (%s), want %q", response.Action, response.Reason, want)
	}
}

// wantDenied fails unless the answer is a refusal naming want.
func wantDenied(t *testing.T, response Response, want string) {
	t.Helper()
	wantAction(t, response, ActionDeny)
	if !strings.Contains(response.Reason, want) {
		t.Fatalf("reason = %q, want it to name %q", response.Reason, want)
	}
}

// managedPair is the pair the reconciler would have prepared for one backup of the
// fixture claim, marked ready by the snapshot controller.
func managedPair(
	t *testing.T, claim string, backup restoreindex.Backup,
) (snapshot, content *unstructured.Unstructured) {
	t.Helper()

	snapshotName, contentName := csireconcile.SnapshotNames(
		testEnvironment, testNamespace, claim, backup,
	)
	labels := map[string]interface{}{
		csireconcile.ManagedLabel:     "true",
		csireconcile.EnvironmentLabel: testEnvironment,
		csireconcile.ClaimLabel:       claim,
		csireconcile.BackupLabel:      backup.BackupName,
		csireconcile.ManagedByLabel:   "restore-scanner",
	}
	annotations := map[string]interface{}{
		csireconcile.SourceVolumeAnnotation:    backup.VolumeName,
		csireconcile.BackupCreatedAtAnnotation: backup.CreatedAt.Format(time.RFC3339),
	}
	apiVersion := csireconcile.SnapshotAPIGroup + "/" + csireconcile.SnapshotAPIVersion
	content = &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": apiVersion,
		"kind":       "VolumeSnapshotContent",
		"metadata": map[string]interface{}{
			"name":        contentName,
			"labels":      labels,
			"annotations": annotations,
		},
		"spec": map[string]interface{}{
			"volumeSnapshotRef": map[string]interface{}{
				"namespace": testNamespace,
				"name":      snapshotName,
			},
			"source": map[string]interface{}{
				"snapshotHandle": csireconcile.SnapshotHandle(backup.VolumeName, backup.BackupName),
			},
			"driver":                  csireconcile.LonghornDriver,
			"deletionPolicy":          csireconcile.SnapshotRetainPolicy,
			"volumeSnapshotClassName": testClass,
		},
		"status": map[string]interface{}{"readyToUse": true},
	}}
	snapshot = &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": apiVersion,
		"kind":       "VolumeSnapshot",
		"metadata": map[string]interface{}{
			"name":        snapshotName,
			"namespace":   testNamespace,
			"labels":      labels,
			"annotations": annotations,
		},
		"spec": map[string]interface{}{
			"volumeSnapshotClassName": testClass,
			"source": map[string]interface{}{
				"volumeSnapshotContentName": contentName,
			},
		},
		"status": map[string]interface{}{
			"readyToUse":                     true,
			"boundVolumeSnapshotContentName": contentName,
		},
	}}
	return snapshot, content
}

// livePairReader is a reader over a fake cluster holding objects.
func livePairReader(objects ...runtime.Object) *livePairs {
	return &livePairs{
		dynamic: dynamicfake.NewSimpleDynamicClientWithCustomListKinds(
			runtime.NewScheme(), map[schema.GroupVersionResource]string{}, objects...,
		),
		environment:    testEnvironment,
		snapshotClass:  testClass,
		requestTimeout: time.Second,
	}
}
