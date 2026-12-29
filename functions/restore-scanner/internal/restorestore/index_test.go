package restorestore

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"strings"
	"testing"
)

func TestGetIndex(t *testing.T) {
	const bucketPath = "/longhorn-backups"
	const indexPath = bucketPath + "/restore-index-staging.json"
	oversized := strings.Repeat("a", MaxIndexBytes+1)

	okBucket := func() (*http.Response, error) { return okAnswer(), nil }

	tests := []struct {
		name string
		// bucket answers the accessibility check; nil means the bucket answers.
		bucket func() (*http.Response, error)
		// object answers the index read.
		object func() (*http.Response, error)
		// wantBucketChecks is how many accessibility checks may be made: an answer
		// that already denies absence must not be followed by one.
		wantBucketChecks int
		wantBody         string
		wantFound        bool
		wantErr          string
	}{
		{
			name:      "index present",
			object:    func() (*http.Response, error) { return objectAnswer(`{"schema":1}`), nil },
			wantBody:  `{"schema":1}`,
			wantFound: true,
		},
		{
			name: "malformed index is not a missing index",
			object: func() (*http.Response, error) {
				return objectAnswer("not-json"), nil
			},
			wantBody:  "not-json",
			wantFound: true,
		},
		{
			name:   "index confirmed absent by the service",
			bucket: okBucket,
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNoSuchKey), nil
			},
			wantBucketChecks: 1,
		},
		{
			name: "index absent from an accessible bucket",
			// The bodiless 404 the staging plane served: only an answering bucket
			// makes it an absence.
			bucket:           okBucket,
			object:           func() (*http.Response, error) { return absentAnswer(), nil },
			wantBucketChecks: 1,
		},
		{
			name: "index absence cannot be confirmed without the bucket",
			bucket: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNotFound), nil
			},
			object:           func() (*http.Response, error) { return absentAnswer(), nil },
			wantBucketChecks: 1,
			wantErr:          "bucket",
		},
		{
			name: "absence named while the bucket is unreadable",
			bucket: func() (*http.Response, error) {
				return errorAnswer(http.StatusForbidden, "AccessDenied"), nil
			},
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNoSuchKey), nil
			},
			wantBucketChecks: 1,
			wantErr:          "bucket",
		},
		{
			name: "authorization failure",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusForbidden, "AccessDenied"), nil
			},
			wantErr: "AccessDenied",
		},
		{
			name: "authorization failure contradicting a 404",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, "AccessDenied"), nil
			},
			wantErr: "AccessDenied",
		},
		{
			name: "absence code contradicting a forbidden status",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusForbidden, codeNoSuchKey), nil
			},
			wantErr: codeNoSuchKey,
		},
		{
			name: "absence code contradicting a server error",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusInternalServerError, codeNoSuchKey), nil
			},
			wantErr: codeNoSuchKey,
		},
		{
			name: "unrecognized code with a 404",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, "UnrecognizedFailure"), nil
			},
			wantErr: "UnrecognizedFailure",
		},
		{
			name: "no code and a status that is not a 404",
			object: func() (*http.Response, error) {
				return &http.Response{
					StatusCode: http.StatusInternalServerError,
					Status:     "500 Internal Server Error",
					Header:     http.Header{},
					Body:       io.NopCloser(strings.NewReader("")),
				}, nil
			},
			wantErr: "reading restore index object",
		},
		{
			name: "index larger than the bound",
			object: func() (*http.Response, error) {
				return objectAnswer(oversized), nil
			},
			wantErr: "larger than",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			bucket := tt.bucket
			if bucket == nil {
				bucket = okBucket
			}
			fake := &fakeBackupPlane{respond: func(request *http.Request) (*http.Response, error) {
				if request.URL.Path == bucketPath {
					return bucket()
				}
				return tt.object()
			}}
			backend := newFakeBackend(t, testConfig(), fake)

			body, found, err := backend.GetIndex(context.Background())

			if found != tt.wantFound {
				t.Errorf("found = %t, want %t", found, tt.wantFound)
			}
			switch {
			case tt.wantErr == "" && err != nil:
				t.Fatalf("GetIndex = %v, want no error", err)
			case tt.wantErr != "" && err == nil:
				t.Fatalf("GetIndex = nil, want an error mentioning %q", tt.wantErr)
			case tt.wantErr != "" && !strings.Contains(err.Error(), tt.wantErr):
				t.Fatalf("GetIndex = %v, want it to mention %q", err, tt.wantErr)
			}
			if tt.wantFound && string(body) != tt.wantBody {
				t.Errorf("body = %q, want %q", body, tt.wantBody)
			}
			if !tt.wantFound && body != nil {
				t.Errorf("body = %q, want nothing when the index is absent", body)
			}

			bucketChecks := 0
			for _, path := range fake.paths() {
				switch path {
				case bucketPath:
					bucketChecks++
				case indexPath:
				default:
					t.Errorf("requested %q, want only %q or %q", path, bucketPath, indexPath)
				}
			}
			if bucketChecks != tt.wantBucketChecks {
				t.Errorf(
					"made %d bucket checks, want %d: %v",
					bucketChecks, tt.wantBucketChecks, fake.paths(),
				)
			}
		})
	}
}

func TestPutIndex(t *testing.T) {
	const indexPath = "/longhorn-backups/restore-index-staging.json"

	t.Run("writes the index unconditionally", func(t *testing.T) {
		fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) { return okAnswer(), nil }}
		backend := newFakeBackend(t, testConfig(), fake)

		if err := backend.PutIndex(context.Background(), []byte(`{"schema":1}`)); err != nil {
			t.Fatalf("PutIndex: %v", err)
		}
		if len(fake.requests) != 1 {
			t.Fatalf("sent %d requests, want 1: %v", len(fake.requests), fake.paths())
		}
		request := fake.requests[0]
		if request.Method != http.MethodPut {
			t.Errorf("method = %s, want PUT", request.Method)
		}
		if request.URL.Path != indexPath {
			t.Errorf("path = %q, want %q", request.URL.Path, indexPath)
		}
		if contentType := request.Header.Get("Content-Type"); contentType != indexContentType {
			t.Errorf("Content-Type = %q, want %q", contentType, indexContentType)
		}
		if len(fake.bodies) != 1 || string(fake.bodies[0]) != `{"schema":1}` {
			t.Errorf("body = %q, want the index it was given", fake.bodies)
		}
	})

	t.Run("refuses an index larger than the bound", func(t *testing.T) {
		fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) { return okAnswer(), nil }}
		backend := newFakeBackend(t, testConfig(), fake)

		err := backend.PutIndex(context.Background(), bytes.Repeat([]byte("a"), MaxIndexBytes+1))
		if err == nil || !strings.Contains(err.Error(), "larger than") {
			t.Fatalf("PutIndex = %v, want an error mentioning the bound", err)
		}
		if len(fake.requests) != 0 {
			t.Errorf("sent %d requests, want none: %v", len(fake.requests), fake.paths())
		}
	})

	t.Run("reports an unwritable index", func(t *testing.T) {
		fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) {
			return errorAnswer(http.StatusForbidden, "AccessDenied"), nil
		}}
		backend := newFakeBackend(t, testConfig(), fake)

		err := backend.PutIndex(context.Background(), []byte(`{}`))
		if err == nil || !strings.Contains(err.Error(), "AccessDenied") {
			t.Fatalf("PutIndex = %v, want the service's error", err)
		}
	})
}

func TestIndexRequiresAConfiguredKey(t *testing.T) {
	fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) { return okAnswer(), nil }}
	cfg := testConfig()
	cfg.IndexKey = ""
	backend := newFakeBackend(t, cfg, fake)

	if _, found, err := backend.GetIndex(context.Background()); err == nil || found {
		t.Errorf("GetIndex = (found %t, %v), want an error and no index", found, err)
	}
	if err := backend.PutIndex(context.Background(), []byte(`{}`)); err == nil {
		t.Error("PutIndex = nil, want an error")
	}
	if len(fake.requests) != 0 {
		t.Errorf("sent %d requests, want none: %v", len(fake.requests), fake.paths())
	}
}
