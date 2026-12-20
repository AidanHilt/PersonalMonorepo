package restorestore

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
)

func TestBackupPresence(t *testing.T) {
	const bucketPath = "/longhorn-backups"
	objectPath := bucketPath + "/" + stagingKey

	okBucket := func() (*http.Response, error) { return okAnswer(), nil }

	tests := []struct {
		name string
		// bucket answers the accessibility check; nil means the bucket answers.
		bucket func() (*http.Response, error)
		// object answers the metadata read.
		object func() (*http.Response, error)
		want   Presence
		// wantErr is a substring the returned error must carry.
		wantErr string
		// wantBucketChecks is how many accessibility checks may be made: an answer
		// that already denies absence must not be followed by one.
		wantBucketChecks int
	}{
		{
			name:   "metadata object present",
			object: func() (*http.Response, error) { return okAnswer(), nil },
			want:   PresencePresent,
		},
		{
			name: "object absent from an accessible bucket",
			// The bodiless 404 the staging plane served: it names neither the object
			// nor the bucket, so only an answering bucket makes it an absence.
			bucket:           okBucket,
			object:           func() (*http.Response, error) { return absentAnswer(), nil },
			want:             PresenceMissing,
			wantBucketChecks: 1,
		},
		{
			name:   "object absence named by the service",
			bucket: okBucket,
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNoSuchKey), nil
			},
			want:             PresenceMissing,
			wantBucketChecks: 1,
		},
		{
			name:   "absence named by the generic not-found code",
			bucket: okBucket,
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNotFound), nil
			},
			want:             PresenceMissing,
			wantBucketChecks: 1,
		},
		{
			name: "absence named while the bucket is unreadable",
			bucket: func() (*http.Response, error) {
				return errorAnswer(http.StatusForbidden, "AccessDenied"), nil
			},
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNoSuchKey), nil
			},
			want:             PresenceUnknown,
			wantErr:          "bucket",
			wantBucketChecks: 1,
		},
		{
			name: "bucket absent",
			bucket: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNotFound), nil
			},
			object:           func() (*http.Response, error) { return absentAnswer(), nil },
			want:             PresenceUnknown,
			wantErr:          "bucket",
			wantBucketChecks: 1,
		},
		{
			name: "object read reports the bucket absent",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, codeNoSuchBucket), nil
			},
			want:    PresenceUnknown,
			wantErr: "NoSuchBucket",
		},
		{
			name: "authorization failure",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusForbidden, "AccessDenied"), nil
			},
			want:    PresenceUnknown,
			wantErr: "AccessDenied",
		},
		{
			name: "authorization failure contradicting a 404",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, "AccessDenied"), nil
			},
			want:    PresenceUnknown,
			wantErr: "AccessDenied",
		},
		{
			name: "absence code contradicting a forbidden status",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusForbidden, codeNoSuchKey), nil
			},
			want:    PresenceUnknown,
			wantErr: codeNoSuchKey,
		},
		{
			name: "absence code contradicting a server error",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusInternalServerError, codeNoSuchKey), nil
			},
			want:    PresenceUnknown,
			wantErr: codeNoSuchKey,
		},
		{
			name: "unrecognized code with a 404",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusNotFound, "UnrecognizedFailure"), nil
			},
			want:    PresenceUnknown,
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
			want:    PresenceUnknown,
			wantErr: "reading object",
		},
		{
			name: "backup plane outage",
			object: func() (*http.Response, error) {
				return errorAnswer(http.StatusInternalServerError, "InternalError"), nil
			},
			want:    PresenceUnknown,
			wantErr: "InternalError",
		},
		{
			name: "malformed answer",
			object: func() (*http.Response, error) {
				response := errorAnswer(http.StatusBadRequest, "InvalidRequest")
				response.Body = io.NopCloser(strings.NewReader("<Error><Code"))
				return response, nil
			},
			want:    PresenceUnknown,
			wantErr: "reading object",
		},
		{
			name: "transport failure",
			object: func() (*http.Response, error) {
				return nil, errors.New("connection reset by peer")
			},
			want:    PresenceUnknown,
			wantErr: "connection reset",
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

			presence, err := backend.BackupPresence(context.Background(), BackupRef{
				VolumeName: stagingVolume,
				BackupName: stagingBackup,
			})

			if presence != tt.want {
				t.Errorf("presence = %s, want %s", presence, tt.want)
			}
			switch {
			case tt.wantErr == "" && err != nil:
				t.Fatalf("BackupPresence = %v, want no error", err)
			case tt.wantErr != "" && err == nil:
				t.Fatalf("BackupPresence = nil, want an error mentioning %q", tt.wantErr)
			case tt.wantErr != "" && !strings.Contains(err.Error(), tt.wantErr):
				t.Fatalf("BackupPresence = %v, want it to mention %q", err, tt.wantErr)
			}

			bucketChecks := 0
			for _, path := range fake.paths() {
				switch path {
				case bucketPath:
					bucketChecks++
				case objectPath:
				default:
					t.Errorf("requested %q, want only %q or %q", path, bucketPath, objectPath)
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

func TestBackupPresenceRejectsUnaddressableBackup(t *testing.T) {
	tests := []struct {
		name string
		ref  BackupRef
	}{
		{name: "no volume name", ref: BackupRef{BackupName: stagingBackup}},
		{name: "no backup name", ref: BackupRef{VolumeName: stagingVolume}},
		{name: "volume name escapes the layout", ref: BackupRef{VolumeName: "../../etc", BackupName: stagingBackup}},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			fake := &fakeBackupPlane{respond: func(*http.Request) (*http.Response, error) { return okAnswer(), nil }}
			backend := newFakeBackend(t, testConfig(), fake)

			presence, err := backend.BackupPresence(context.Background(), tt.ref)
			if presence != PresenceUnknown {
				t.Errorf("presence = %s, want unknown", presence)
			}
			if err == nil {
				t.Fatal("BackupPresence = nil, want an error")
			}
			if len(fake.requests) != 0 {
				t.Errorf("sent %d requests, want none: %v", len(fake.requests), fake.paths())
			}
		})
	}
}
