package decision

import (
	"context"
	"fmt"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/csireconcile"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restoreindex"
)

// livePairs reads a claim's prepared snapshot pair out of the cluster on every
// call and validates it as a restore source, so an answer never leans on a
// reconciler run's report.
type livePairs struct {
	dynamic        dynamic.Interface
	environment    string
	snapshotClass  string
	requestTimeout time.Duration
}

// NewLivePairs builds a reader over the cluster's CSI snapshot objects.
func NewLivePairs(
	dynamicClient dynamic.Interface, environment, snapshotClass string, requestTimeout time.Duration,
) PairReader {
	return &livePairs{
		dynamic:        dynamicClient,
		environment:    environment,
		snapshotClass:  snapshotClass,
		requestTimeout: requestTimeout,
	}
}

// ReadyPair returns the VolumeSnapshot one backup of one claim is restored from,
// after validating the snapshot and its content against the cluster.
func (p *livePairs) ReadyPair(
	ctx context.Context, namespace, claim string, backup restoreindex.Backup,
) (string, error) {
	snapshotName, contentName := csireconcile.SnapshotNames(p.environment, namespace, claim, backup)
	snapshot, err := p.get(ctx, csireconcile.VolumeSnapshotGVR(), namespace, snapshotName)
	if err != nil {
		return "", err
	}
	content, err := p.get(ctx, csireconcile.VolumeSnapshotContentGVR(), "", contentName)
	if err != nil {
		return "", err
	}
	if err := csireconcile.RestoreSource(
		p.environment, p.snapshotClass, namespace, claim, backup, snapshot, content,
	); err != nil {
		return "", err
	}
	return snapshotName, nil
}

// get reads one snapshot object. A missing object is an error: a pair that is not
// there is not a restore source, and waiting for one is the reconciler's job.
func (p *livePairs) get(
	ctx context.Context, gvr schema.GroupVersionResource, namespace, name string,
) (*unstructured.Unstructured, error) {
	requestCtx, cancel := context.WithTimeout(ctx, p.requestTimeout)
	defer cancel()

	var resource dynamic.ResourceInterface = p.dynamic.Resource(gvr)
	if namespace != "" {
		resource = p.dynamic.Resource(gvr).Namespace(namespace)
	}
	object, err := resource.Get(requestCtx, name, metav1.GetOptions{})
	switch {
	case apierrors.IsNotFound(err):
		return nil, fmt.Errorf(
			"%s %s does not exist: no prepared snapshot pair names this backup", gvr.Resource, name,
		)
	case err != nil:
		return nil, fmt.Errorf("reading %s %s: %w", gvr.Resource, name, err)
	case object == nil:
		return nil, fmt.Errorf("%s %s came back empty", gvr.Resource, name)
	}
	return object, nil
}
