package restorestore

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/s3"
)

const (
	// MaxIndexBytes bounds what an index read will accept and what an index write
	// will send, so a wrong or hostile object cannot exhaust the function's
	// memory.
	MaxIndexBytes = 4 << 20
	// indexContentType is what an index write declares.
	indexContentType = "application/json"
)

// errNoIndexKey is returned when the deployment configured no index object.
var errNoIndexKey = errors.New("no restore index key is configured")

// indexKey is the restore index object's full key.
func (b *Backend) indexKey() (string, error) {
	if b.cfg.IndexKey == "" {
		return "", errNoIndexKey
	}
	return b.objectKey(b.cfg.IndexKey), nil
}

// GetIndex reads the restore index object.
//
// found is false only when the object is confirmed absent from a bucket that
// answered for itself: that is the one state that means "no history yet".
// Content is returned verbatim and unparsed, so a caller's decode failure stays
// distinguishable from an absent index instead of being reported as a fresh one,
// and anything the backup plane does not answer unambiguously is an error.
func (b *Backend) GetIndex(ctx context.Context) ([]byte, bool, error) {
	key, err := b.indexKey()
	if err != nil {
		return nil, false, err
	}
	operationCtx, cancel := b.withTimeout(ctx)
	defer cancel()

	object, getErr := b.client.GetObject(operationCtx, &s3.GetObjectInput{
		Bucket: aws.String(b.cfg.Bucket),
		Key:    aws.String(key),
	})
	if getErr != nil {
		missingErr := b.confirmIndexMissing(operationCtx, key, getErr)
		return nil, false, missingErr
	}
	defer object.Body.Close()

	body, readErr := io.ReadAll(io.LimitReader(object.Body, MaxIndexBytes+1))
	if readErr != nil {
		return nil, false, fmt.Errorf("reading restore index object %q: %w", key, readErr)
	}
	if len(body) > MaxIndexBytes {
		return nil, false, fmt.Errorf(
			"restore index object %q is larger than %d bytes", key, MaxIndexBytes,
		)
	}
	return body, true, nil
}

// PutIndex writes the restore index object.
//
// The write is unconditional. The backup plane ignores conditional writes, so
// there is no compare-and-swap here and none is claimed: a stale writer can
// overwrite a newer index, and a lease held around this call would be
// best-effort serialization rather than a guarantee.
func (b *Backend) PutIndex(ctx context.Context, data []byte) error {
	key, err := b.indexKey()
	if err != nil {
		return err
	}
	if len(data) > MaxIndexBytes {
		return fmt.Errorf(
			"restore index object %q is larger than %d bytes", key, MaxIndexBytes,
		)
	}
	operationCtx, cancel := b.withTimeout(ctx)
	defer cancel()

	_, err = b.client.PutObject(operationCtx, &s3.PutObjectInput{
		Bucket:      aws.String(b.cfg.Bucket),
		Key:         aws.String(key),
		Body:        bytes.NewReader(data),
		ContentType: aws.String(indexContentType),
	})
	if err != nil {
		return fmt.Errorf("writing restore index object %q: %w", key, err)
	}
	return nil
}

// confirmIndexMissing is nil exactly when the backup plane confirmed that the
// index object is absent, which is the only state that means "no history yet".
func (b *Backend) confirmIndexMissing(ctx context.Context, key string, readErr error) error {
	if classifyAbsence(readErr) != absenceReported {
		return fmt.Errorf("reading restore index object %q: %w", key, readErr)
	}
	// As with any object, a reported absence is acted on only once the bucket
	// answers for itself.
	return b.requireBucket(ctx, key)
}
