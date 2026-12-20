package restorestore

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

// stagingMetadataKey is the key the staging backup plane served for a completed
// backup of this volume, which is what pins the derivation to Longhorn 1.7.0's
// layout.
const (
	stagingVolume = "pvc-6c7ad0a3-0759-4510-9f52-cae8717a7f26"
	stagingBackup = "backup-f9733285a7c044bf"
	stagingKey    = "backupstore/volumes/f3/89/" + stagingVolume + "/backups/backup_" + stagingBackup + ".cfg"
)

// fakeBackupPlane answers backup-plane requests from a script, so request
// construction and answer classification are tested without a network or a live
// bucket.
type fakeBackupPlane struct {
	respond  func(*http.Request) (*http.Response, error)
	requests []*http.Request
	// bodies holds what each request carried, captured the way a real client
	// would consume it.
	bodies [][]byte
}

// Do records the request the SDK built, then answers it.
func (f *fakeBackupPlane) Do(request *http.Request) (*http.Response, error) {
	f.requests = append(f.requests, request)
	if request.Body == nil {
		f.bodies = append(f.bodies, nil)
		return f.respond(request)
	}
	body, err := io.ReadAll(request.Body)
	if err != nil {
		return nil, err
	}
	f.bodies = append(f.bodies, body)
	return f.respond(request)
}

// paths is the request paths this plane was asked for, in order.
func (f *fakeBackupPlane) paths() []string {
	paths := make([]string, 0, len(f.requests))
	for _, request := range f.requests {
		paths = append(paths, request.URL.Path)
	}
	return paths
}

// okAnswer is a bodiless 200, which is what a successful HEAD looks like.
func okAnswer() *http.Response {
	return &http.Response{
		StatusCode: http.StatusOK,
		Status:     "200 OK",
		Header:     http.Header{},
		Body:       io.NopCloser(strings.NewReader("")),
	}
}

// objectAnswer is a 200 carrying an object body.
func objectAnswer(body string) *http.Response {
	return &http.Response{
		StatusCode: http.StatusOK,
		Status:     "200 OK",
		Header:     http.Header{},
		Body:       io.NopCloser(strings.NewReader(body)),
	}
}

// errorAnswer is an S3 XML error answer with the given status and code.
func errorAnswer(status int, code string) *http.Response {
	body := fmt.Sprintf("<Error><Code>%s</Code><Message>%s</Message></Error>", code, code)
	return &http.Response{
		StatusCode: status,
		Status:     fmt.Sprintf("%d %s", status, http.StatusText(status)),
		Header:     http.Header{"Content-Type": []string{"application/xml"}},
		Body:       io.NopCloser(strings.NewReader(body)),
	}
}

// absentAnswer is the bodiless answer a HEAD for a missing object gets, which
// names neither the object nor the bucket.
func absentAnswer() *http.Response {
	return &http.Response{
		StatusCode: http.StatusNotFound,
		Status:     "404 Not Found",
		Header:     http.Header{"Content-Type": []string{"application/xml"}},
		Body:       io.NopCloser(strings.NewReader("")),
	}
}

// testConfig is a backup target whose every request is answered by a fake.
func testConfig() Config {
	return Config{
		Endpoint:        "https://backup.example:8443",
		Bucket:          "longhorn-backups",
		Region:          "local",
		AccessKeyID:     "ACCESSKEYIDEXAMPLE",
		SecretAccessKey: "SECRETACCESSKEYEXAMPLE",
		IndexKey:        "restore-index-staging.json",
		Timeout:         5 * time.Second,
	}
}

// newFakeBackend builds a Backend over cfg whose transport is fake.
func newFakeBackend(t *testing.T, cfg Config, fake *fakeBackupPlane) *Backend {
	t.Helper()
	backend, err := newBackend(cfg, fake)
	if err != nil {
		t.Fatalf("building backend: %v", err)
	}
	return backend
}

func TestBackendPathStyleRequest(t *testing.T) {
	fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) { return okAnswer(), nil }}
	backend := newFakeBackend(t, testConfig(), fake)

	presence, err := backend.BackupPresence(context.Background(), BackupRef{
		VolumeName: stagingVolume,
		BackupName: stagingBackup,
	})
	if err != nil {
		t.Fatalf("BackupPresence: %v", err)
	}
	if presence != PresencePresent {
		t.Errorf("presence = %s, want present", presence)
	}
	if len(fake.requests) != 1 {
		t.Fatalf("sent %d requests, want 1: %v", len(fake.requests), fake.paths())
	}

	request := fake.requests[0]
	if request.Method != http.MethodHead {
		t.Errorf("method = %s, want HEAD", request.Method)
	}
	if request.URL.Scheme != "https" || request.URL.Host != "backup.example:8443" {
		t.Errorf("endpoint = %s://%s, want https://backup.example:8443", request.URL.Scheme, request.URL.Host)
	}
	wantPath := "/longhorn-backups/" + stagingKey
	if request.URL.Path != wantPath {
		t.Errorf("path = %q, want %q", request.URL.Path, wantPath)
	}
	authorization := request.Header.Get("Authorization")
	if !strings.HasPrefix(authorization, "AWS4-HMAC-SHA256 ") {
		t.Errorf("Authorization = %q, want an AWS4-HMAC-SHA256 signature", authorization)
	}
	if !strings.Contains(authorization, "Credential=ACCESSKEYIDEXAMPLE/") {
		t.Errorf("Authorization = %q, want it signed with the configured access key", authorization)
	}
	if request.Header.Get("X-Amz-Date") == "" {
		t.Error("X-Amz-Date is empty, want a signed request timestamp")
	}
}

func TestBackendAppliesTargetPrefix(t *testing.T) {
	fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) { return okAnswer(), nil }}
	cfg := testConfig()
	cfg.Prefix = "/longhorn-target/"
	backend := newFakeBackend(t, cfg, fake)

	if _, err := backend.BackupPresence(context.Background(), BackupRef{
		VolumeName: stagingVolume,
		BackupName: stagingBackup,
	}); err != nil {
		t.Fatalf("BackupPresence: %v", err)
	}

	wantPath := "/longhorn-backups/longhorn-target/" + stagingKey
	if got := fake.paths(); len(got) != 1 || got[0] != wantPath {
		t.Errorf("paths = %v, want [%q]", got, wantPath)
	}
}

func TestBackendSendsNoConditionalRequests(t *testing.T) {
	fake := &fakeBackupPlane{respond: func(request *http.Request) (*http.Response, error) {
		if request.Method == http.MethodGet {
			return objectAnswer(`{}`), nil
		}
		return okAnswer(), nil
	}}
	backend := newFakeBackend(t, testConfig(), fake)

	ctx := context.Background()
	if _, err := backend.BackupPresence(ctx, BackupRef{VolumeName: stagingVolume, BackupName: stagingBackup}); err != nil {
		t.Fatalf("BackupPresence: %v", err)
	}
	if _, _, err := backend.GetIndex(ctx); err != nil {
		t.Fatalf("GetIndex: %v", err)
	}
	if err := backend.PutIndex(ctx, []byte(`{}`)); err != nil {
		t.Fatalf("PutIndex: %v", err)
	}

	conditional := []string{
		"If-Match",
		"If-None-Match",
		"If-Modified-Since",
		"If-Unmodified-Since",
	}
	for _, request := range fake.requests {
		for _, header := range conditional {
			if value := request.Header.Get(header); value != "" {
				t.Errorf("%s %s carries %s=%q, want no conditional request", request.Method, request.URL.Path, header, value)
			}
		}
	}
}
