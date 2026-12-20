package restorestore

import (
	"context"
	"errors"
	"fmt"
	"net/http"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/smithy-go"
)

const (
	// codeNoSuchKey and codeNotFound are the two codes a service uses to report
	// an absent object; which one arrives depends on the operation and on the
	// implementation.
	codeNoSuchKey = "NoSuchKey"
	codeNotFound  = "NotFound"
	// codeNoSuchBucket is the service reporting the bucket itself as absent,
	// which confirms nothing about any object in it.
	codeNoSuchBucket = "NoSuchBucket"
	// codeUnknown is the sentinel the SDK substitutes for an error code it could
	// not read, so it carries no information beyond the HTTP status.
	codeUnknown = "UnknownError"
)

// httpDoer is the whole of the SDK's HTTP client contract.
type httpDoer interface {
	Do(*http.Request) (*http.Response, error)
}

// Backend is a path-style S3 client for one backup target.
//
// Every request is bounded by the configured timeout and signed with the
// configured static key pair; no request is conditional, because the backup
// plane ignores conditional writes and nothing here pretends otherwise.
type Backend struct {
	cfg    Config
	client *s3.Client
}

// String renders the backend's target with the key pair redacted.
func (b *Backend) String() string {
	return fmt.Sprintf("restorestore.Backend{%s}", b.cfg)
}

// New builds a Backend over cfg's backup target.
func New(cfg Config) (*Backend, error) {
	return newBackend(cfg, nil)
}

// newBackend is New with an injectable transport, so tests exercise the SDK's
// request construction without a network or a live bucket.
func newBackend(cfg Config, transport httpDoer) (*Backend, error) {
	cfg, err := cfg.validated()
	if err != nil {
		return nil, err
	}
	if transport == nil {
		transport = &http.Client{Timeout: cfg.Timeout}
	}
	sdkConfig := aws.Config{
		Region:      cfg.Region,
		Credentials: credentials.NewStaticCredentialsProvider(cfg.AccessKeyID, cfg.SecretAccessKey, ""),
		HTTPClient:  transport,
	}
	client := s3.NewFromConfig(sdkConfig, func(options *s3.Options) {
		options.UsePathStyle = true
		if cfg.Endpoint != "" {
			options.BaseEndpoint = aws.String(cfg.Endpoint)
		}
	})
	return &Backend{cfg: cfg, client: client}, nil
}

// objectKey places a backupstore-relative key under the target's directory.
func (b *Backend) objectKey(key string) string {
	if b.cfg.Prefix == "" {
		return key
	}
	return b.cfg.Prefix + "/" + key
}

// withTimeout bounds one operation end to end.
func (b *Backend) withTimeout(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(ctx, b.cfg.Timeout)
}

// objectPresence answers whether one object exists.
func (b *Backend) objectPresence(ctx context.Context, key string) (Presence, error) {
	operationCtx, cancel := b.withTimeout(ctx)
	defer cancel()

	_, err := b.client.HeadObject(operationCtx, &s3.HeadObjectInput{
		Bucket: aws.String(b.cfg.Bucket),
		Key:    aws.String(key),
	})
	if err == nil {
		return PresencePresent, nil
	}
	if classifyAbsence(err) != absenceReported {
		return PresenceUnknown, fmt.Errorf("reading object %q: %w", key, err)
	}
	// A reported absence is acted on only once the bucket answers for itself, so
	// an unreadable or missing bucket is never read as an absent object.
	if bucketErr := b.requireBucket(operationCtx, key); bucketErr != nil {
		return PresenceUnknown, bucketErr
	}
	return PresenceMissing, nil
}

// requireBucket confirms the target bucket answers, so an answer that cannot
// name the absent object is not read as one when the bucket itself is missing
// or unreadable.
func (b *Backend) requireBucket(ctx context.Context, key string) error {
	_, err := b.client.HeadBucket(ctx, &s3.HeadBucketInput{Bucket: aws.String(b.cfg.Bucket)})
	if err != nil {
		return fmt.Errorf(
			"confirming object %q is absent: bucket %q is not readable: %w",
			key, b.cfg.Bucket, err,
		)
	}
	return nil
}

// apiErrorCode is the service error code carried by err, or "" when it carries
// none.
func apiErrorCode(err error) string {
	var apiErr smithy.APIError
	if errors.As(err, &apiErr) {
		return apiErr.ErrorCode()
	}
	return ""
}

// objectAbsence is what one failed object read establishes about the object.
type objectAbsence int

const (
	// absenceUnresolved means the read established nothing: the answer is
	// contradictory, names a different failure, or carries no usable status.
	absenceUnresolved objectAbsence = iota
	// absenceReported means the service named the object as absent without
	// contradicting itself. The bucket still has to answer before a caller acts
	// on it.
	absenceReported
)

// classifyAbsence reads one failed object answer. Absence is the only answer a
// caller may act on, so it is reported only when the code and the status agree:
// a status contradicting the code, a code naming a different failure, a bucket
// failure, a transport error and an answer with no status are all unresolved.
func classifyAbsence(err error) objectAbsence {
	status, hasStatus := httpStatusOf(err)
	switch apiErrorCode(err) {
	case codeNoSuchKey, codeNotFound:
		// The service named the object as absent, so a status saying otherwise is
		// a contradiction rather than a trustworthy absence.
		if hasStatus && status == http.StatusNotFound {
			return absenceReported
		}
		return absenceUnresolved
	case codeNoSuchBucket:
		// Confirms nothing about the object: the bucket it would live in is the
		// thing that is missing.
		return absenceUnresolved
	case "", codeUnknown:
		// A HEAD answer carries no body, so some implementations report absence as
		// an unclassified 404. A status is then the only signal, and absence needs
		// one: an answer carrying none is unresolved.
		if hasStatus && status == http.StatusNotFound {
			return absenceReported
		}
		return absenceUnresolved
	default:
		// Any other code is the service naming a different failure, which a status
		// cannot override.
		return absenceUnresolved
	}
}

// httpStatusError is the shape the SDK's response-error wrapper exposes: the
// HTTP answer that produced err.
type httpStatusError interface {
	error
	HTTPStatusCode() int
}

// httpStatusOf is the HTTP status of the answer that produced err, and whether
// err carries one at all.
func httpStatusOf(err error) (int, bool) {
	var statusErr httpStatusError
	if !errors.As(err, &statusErr) {
		return 0, false
	}
	return statusErr.HTTPStatusCode(), true
}
