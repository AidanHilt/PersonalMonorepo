// Package kube is the minimal Kubernetes client the audit needs: read-only
// object access and list/watch streaming over the REST API.
//
// It is hand-rolled on net/http on purpose. The audit must build and test with
// no module dependencies at all, so the image is reproducible offline and its
// test suite runs in the flake's check without a module proxy. Everything used
// here -- in-cluster credentials, JSON, chunked watch streams -- is part of that
// small surface.
package kube

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// In-cluster credential paths.
const (
	serviceAccountDir = "/var/run/secrets/kubernetes.io/serviceaccount"
	tokenFile         = serviceAccountDir + "/token"
	caFile            = serviceAccountDir + "/ca.crt"
)

// RequestTimeout bounds a single non-streaming request.
const RequestTimeout = 30 * time.Second

// ErrNotFound reports a 404.
var ErrNotFound = errors.New("object not found")

// ErrForbidden reports a 403.
var ErrForbidden = errors.New("access forbidden")

// ErrExpired reports a resourceVersion the API server no longer serves, or a
// watch that ended because the requested history is gone. The audit treats it
// as an ordering gap, never as a fresh start.
var ErrExpired = errors.New("resourceVersion expired")

// Config is everything needed to address one API server.
type Config struct {
	BaseURL    string
	Token      string
	CAFile     string
	Insecure   bool
	HTTPClient *http.Client
}

// InCluster builds a Config from the pod's service account.
func InCluster() (Config, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	switch {
	case host == "":
		return Config{}, errors.New("kube: KUBERNETES_SERVICE_HOST is not set")
	case port == "":
		port = os.Getenv("KUBERNETES_SERVICE_PORT_HTTPS")
	}
	if port == "" {
		return Config{}, errors.New("kube: no Kubernetes service port is set")
	}
	token, err := os.ReadFile(tokenFile)
	if err != nil {
		return Config{}, fmt.Errorf("kube: read service account token: %w", err)
	}
	config := Config{
		BaseURL: "https://" + net.JoinHostPort(host, port),
		Token:   strings.TrimSpace(string(token)),
	}
	if _, err := os.Stat(caFile); err == nil {
		config.CAFile = caFile
	}
	if config.Token == "" {
		return Config{}, errors.New("kube: service account token is empty")
	}
	return config, nil
}

// Client reads objects from one API server.
type Client struct {
	base  *url.URL
	token string
	http  *http.Client
}

// New builds a client from cfg.
func New(cfg Config) (*Client, error) {
	base, err := url.Parse(cfg.BaseURL)
	if err != nil {
		return nil, fmt.Errorf("kube: parse base URL: %w", err)
	}
	if base.Scheme == "" || base.Host == "" {
		return nil, fmt.Errorf("kube: base URL %q is not absolute", cfg.BaseURL)
	}

	client := cfg.HTTPClient
	if client == nil {
		transport := &http.Transport{
			Proxy: http.ProxyFromEnvironment,
			TLSClientConfig: &tls.Config{
				MinVersion:         tls.VersionTLS12,
				InsecureSkipVerify: cfg.Insecure,
			},
		}
		if cfg.CAFile != "" {
			pem, err := os.ReadFile(cfg.CAFile)
			if err != nil {
				return nil, fmt.Errorf("kube: read CA file: %w", err)
			}
			pool := x509.NewCertPool()
			if !pool.AppendCertsFromPEM(pem) {
				return nil, fmt.Errorf("kube: CA file %s holds no certificate", cfg.CAFile)
			}
			transport.TLSClientConfig.RootCAs = pool
		}
		client = &http.Client{Transport: transport}
	}
	return &Client{base: base, token: cfg.Token, http: client}, nil
}

// PVC is the claim the audit follows.
type PVC struct {
	Metadata ObjectMeta `json:"metadata"`
	Spec     PVCSpec    `json:"spec"`
	Status   PVCStatus  `json:"status"`
}

// PVCSpec holds only the fields the audit reads.
type PVCSpec struct {
	VolumeName    string   `json:"volumeName"`
	DataSource    *TypeRef `json:"dataSource,omitempty"`
	DataSourceRef *TypeRef `json:"dataSourceRef,omitempty"`
}

// PVCStatus is the claim's phase.
type PVCStatus struct {
	Phase string `json:"phase"`
}

// TypeRef is a typed object reference.
type TypeRef struct {
	APIGroup string `json:"apiGroup,omitempty"`
	Kind     string `json:"kind"`
	Name     string `json:"name"`
}

// ObjectMeta is the metadata subset the audit reads.
type ObjectMeta struct {
	Name              string            `json:"name"`
	Namespace         string            `json:"namespace"`
	UID               string            `json:"uid"`
	ResourceVersion   string            `json:"resourceVersion"`
	CreationTimestamp string            `json:"creationTimestamp"`
	Labels            map[string]string `json:"labels"`
	DeletionTimestamp string            `json:"deletionTimestamp,omitempty"`
}

// VolumeSnapshot is the CSI snapshot the claim's dataSource names.
type VolumeSnapshot struct {
	Metadata ObjectMeta           `json:"metadata"`
	Spec     VolumeSnapshotSpec   `json:"spec"`
	Status   VolumeSnapshotStatus `json:"status"`
}

// VolumeSnapshotSpec is the snapshot's source.
type VolumeSnapshotSpec struct {
	VolumeSnapshotContentName string               `json:"volumeSnapshotContentName,omitempty"`
	Source                    VolumeSnapshotSource `json:"source"`
}

// VolumeSnapshotSource is either a claim or a pre-provisioned content.
type VolumeSnapshotSource struct {
	VolumeSnapshotContentName string `json:"volumeSnapshotContentName,omitempty"`
	PersistentVolumeClaimName string `json:"persistentVolumeClaimName,omitempty"`
}

// VolumeSnapshotStatus is the bound content and readiness.
type VolumeSnapshotStatus struct {
	BoundVolumeSnapshotContentName string `json:"boundVolumeSnapshotContentName,omitempty"`
	ReadyToUse                     *bool  `json:"readyToUse,omitempty"`
}

// VolumeSnapshotContent is the cluster-scoped half of the pair.
type VolumeSnapshotContent struct {
	Metadata ObjectMeta                `json:"metadata"`
	Spec     VolumeSnapshotContentSpec `json:"spec"`
}

// VolumeSnapshotContentSpec carries the Longhorn backup handle.
type VolumeSnapshotContentSpec struct {
	Driver            string          `json:"driver"`
	VolumeSnapshotRef SnapshotRef     `json:"volumeSnapshotRef"`
	Source            SnapshotContent `json:"source"`
}

// SnapshotRef points back at the snapshot that owns the content.
type SnapshotRef struct {
	Namespace string `json:"namespace"`
	Name      string `json:"name"`
	UID       string `json:"uid"`
}

// SnapshotContent is the driver-specific content.
type SnapshotContent struct {
	SnapshotHandle *string `json:"snapshotHandle,omitempty"`
	VolumeHandle   *string `json:"volumeHandle,omitempty"`
}

// LonghornSnapshot is one snapshot CR of the longhorn.io group.
type LonghornSnapshot struct {
	Metadata ObjectMeta             `json:"metadata"`
	Spec     LonghornSnapshotSpec   `json:"spec"`
	Status   LonghornSnapshotStatus `json:"status"`
}

// LonghornSnapshotSpec says which volume the snapshot is of and whether the
// snapshot was taken.
type LonghornSnapshotSpec struct {
	Volume         string            `json:"volume"`
	CreateSnapshot bool              `json:"createSnapshot"`
	Labels         map[string]string `json:"labels,omitempty"`
}

// LonghornSnapshotStatus is readiness and the recurring job that made it.
type LonghornSnapshotStatus struct {
	ReadyToUse bool              `json:"readyToUse"`
	Parent     string            `json:"parent,omitempty"`
	Labels     map[string]string `json:"labels,omitempty"`
}

// LonghornBackup is one backup CR of the longhorn.io group.
type LonghornBackup struct {
	Metadata ObjectMeta           `json:"metadata"`
	Status   LonghornBackupStatus `json:"status"`
}

// LonghornBackupStatus names the exact volume and snapshot a backup covers.
type LonghornBackupStatus struct {
	VolumeName   string            `json:"volumeName"`
	SnapshotName string            `json:"snapshotName"`
	State        string            `json:"state"`
	Error        string            `json:"error,omitempty"`
	Progress     int               `json:"progress,omitempty"`
	Labels       map[string]string `json:"labels,omitempty"`
}

// BackupStateCompleted is the Longhorn state a backup must reach before it can
// be associated with a proved-new snapshot.
const BackupStateCompleted = "Completed"

// List is the generic list envelope.
type List[T any] struct {
	Metadata ListMeta `json:"metadata"`
	Items    []T      `json:"items"`
}

// ListMeta carries the resourceVersion a watch must resume from.
type ListMeta struct {
	ResourceVersion string `json:"resourceVersion"`
}

// WatchEvent is one streamed change.
type WatchEvent struct {
	Type   string          `json:"type"`
	Object json.RawMessage `json:"object"`
}

// API paths.
func PVCAPIPath(namespace, name string) string {
	return "/api/v1/namespaces/" + namespace + "/persistentvolumeclaims/" + name
}

// VolumeSnapshotAPIPath is the namespaced CSI snapshot path.
func VolumeSnapshotAPIPath(namespace, name string) string {
	return "/apis/snapshot.storage.k8s.io/v1/namespaces/" + namespace + "/volumesnapshots/" + name
}

// VolumeSnapshotContentAPIPath is the cluster-scoped content path.
func VolumeSnapshotContentAPIPath(name string) string {
	return "/apis/snapshot.storage.k8s.io/v1/volumesnapshotcontents/" + name
}

// LonghornSnapshotsAPIPath is the namespaced Longhorn snapshot collection.
func LonghornSnapshotsAPIPath(namespace string) string {
	return "/apis/longhorn.io/v1beta2/namespaces/" + namespace + "/snapshots"
}

// LonghornBackupsAPIPath is the namespaced Longhorn backup collection.
func LonghornBackupsAPIPath(namespace string) string {
	return "/apis/longhorn.io/v1beta2/namespaces/" + namespace + "/backups"
}

// Get reads one object. A 404 is reported as false, not as an error, so a
// missing object can be distinguished from an unreadable API.
func (c *Client) Get(ctx context.Context, path string, out any) (bool, error) {
	ctx, cancel := context.WithTimeout(ctx, RequestTimeout)
	defer cancel()

	resp, err := c.do(ctx, path, nil)
	if err != nil {
		return false, err
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode == http.StatusNotFound {
		return false, nil
	}
	if err := statusError(resp); err != nil {
		return false, err
	}
	if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
		return false, fmt.Errorf("kube: decode %s: %w", path, err)
	}
	return true, nil
}

// List reads a collection with its resourceVersion.
func (c *Client) List(ctx context.Context, path string, query url.Values, out any) error {
	ctx, cancel := context.WithTimeout(ctx, RequestTimeout)
	defer cancel()

	resp, err := c.do(ctx, path, query)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()

	if err := statusError(resp); err != nil {
		return err
	}
	if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
		return fmt.Errorf("kube: decode %s: %w", path, err)
	}
	return nil
}

// Watch opens a stream of changes after resourceVersion. The caller must close
// the returned body. An expired history is reported as ErrExpired once the
// stream is closed, and mid-stream error events are surfaced the same way.
func (c *Client) Watch(
	ctx context.Context, path, resourceVersion string, timeout time.Duration,
) (io.ReadCloser, error) {
	query := url.Values{}
	query.Set("watch", "true")
	query.Set("allowWatchBookmarks", "true")
	query.Set("resourceVersion", resourceVersion)
	if timeout > 0 {
		query.Set("timeoutSeconds", strconv.Itoa(int(timeout.Seconds())))
	}
	resp, err := c.do(ctx, path, query)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode == http.StatusGone {
		_ = resp.Body.Close()
		return nil, ErrExpired
	}
	if err := statusError(resp); err != nil {
		_ = resp.Body.Close()
		return nil, err
	}
	return resp.Body, nil
}

// StatusError carries the API server's Status message.
type StatusError struct {
	Code    int
	Reason  string
	Message string
}

// Error renders the status.
func (e *StatusError) Error() string {
	return fmt.Sprintf("kube: api error %d %s: %s", e.Code, e.Reason, e.Message)
}

func statusError(resp *http.Response) error {
	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		return nil
	}
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 8*1024))
	status := &StatusError{Code: resp.StatusCode}
	var decoded struct {
		Reason  string `json:"reason"`
		Message string `json:"message"`
		Code    int    `json:"code"`
	}
	if err := json.Unmarshal(body, &decoded); err == nil {
		status.Reason = decoded.Reason
		status.Message = decoded.Message
		if decoded.Code != 0 {
			status.Code = decoded.Code
		}
	}
	if status.Message == "" {
		status.Message = strings.TrimSpace(string(body))
	}
	switch {
	case status.Code == http.StatusNotFound:
		return fmt.Errorf("%w: %s", ErrNotFound, status.Message)
	case status.Code == http.StatusForbidden:
		return fmt.Errorf("%w: %s", ErrForbidden, status.Message)
	case status.Code == http.StatusGone || status.Reason == "Expired":
		return fmt.Errorf("%w: %s", ErrExpired, status.Message)
	default:
		return status
	}
}

func (c *Client) do(ctx context.Context, path string, query url.Values) (*http.Response, error) {
	target := *c.base
	target.Path = strings.TrimSuffix(c.base.Path, "/") + path
	target.RawQuery = query.Encode()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target.String(), nil)
	if err != nil {
		return nil, fmt.Errorf("kube: build request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "pvc-restore-audit")
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("kube: request %s: %w", path, err)
	}
	return resp, nil
}
