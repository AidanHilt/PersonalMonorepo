// Package restorestore addresses the Longhorn backup plane directly: it names
// backup metadata objects in the backupstore layout, reads and writes the
// restore index object, and answers whether a backup's metadata exists. The
// scanner uses it only when its deployment enables CSI reconciliation.
package restorestore

import (
	"errors"
	"fmt"
	"net/url"
	"strings"
	"time"
)

const (
	// DefaultRegion is the SigV4 signing region used when the deployment names
	// none. The backup plane is not an AWS region; the value only has to agree
	// with what the signer is told and what the backup plane accepts.
	DefaultRegion = "us-east-1"
	// DefaultTimeout bounds one backup-plane request end to end.
	DefaultTimeout = 30 * time.Second
)

// Config addresses one backup target.
type Config struct {
	// Endpoint is the backup plane's base URL, e.g. http://seaweedfs:8333.
	// Empty means the endpoint the SDK derives from Region.
	Endpoint string
	// Bucket is the bucket the backup target names (the s3://<bucket>@<region>
	// part), never the backupstore directory inside it.
	Bucket string
	// Prefix is the backup target's directory, e.g. "longhorn" for a target of
	// s3://<bucket>@<region>/longhorn. Empty means the bucket root.
	Prefix string
	// Region is the SigV4 signing region.
	Region string
	// AccessKeyID and SecretAccessKey are the backup plane's static key pair.
	AccessKeyID     string
	SecretAccessKey string
	// IndexKey is the restore index object's key, relative to Prefix.
	IndexKey string
	// Timeout bounds one request end to end.
	Timeout time.Duration
}

// String renders the configuration with the key pair redacted, so a Config that
// reaches a log line or an error cannot leak it.
func (c Config) String() string {
	return fmt.Sprintf(
		"restorestore.Config{endpoint=%q bucket=%q prefix=%q region=%q access_key_id=%s secret_access_key=%s index_key=%q timeout=%s}",
		c.Endpoint,
		c.Bucket,
		c.Prefix,
		c.Region,
		redacted(c.AccessKeyID),
		redacted(c.SecretAccessKey),
		c.IndexKey,
		c.Timeout,
	)
}

// redacted renders one credential field without its value.
func redacted(credential string) string {
	if credential == "" {
		return "<unset>"
	}
	return "<redacted>"
}

// validated fills in defaults and rejects a target that cannot be addressed.
func (c Config) validated() (Config, error) {
	if c.Bucket == "" {
		return Config{}, errors.New("backup target bucket is required")
	}
	if strings.ContainsAny(c.Bucket, `/\`) || strings.TrimSpace(c.Bucket) != c.Bucket {
		return Config{}, fmt.Errorf("backup target bucket %q is not a plain bucket name", c.Bucket)
	}
	if c.AccessKeyID == "" || c.SecretAccessKey == "" {
		return Config{}, errors.New("backup target access key pair is required")
	}
	if c.Region == "" {
		c.Region = DefaultRegion
	}
	if c.Timeout <= 0 {
		c.Timeout = DefaultTimeout
	}
	prefix, err := normalizeObjectPath("backup target prefix", c.Prefix)
	if err != nil {
		return Config{}, err
	}
	c.Prefix = prefix
	indexKey, err := normalizeObjectPath("restore index key", c.IndexKey)
	if err != nil {
		return Config{}, err
	}
	c.IndexKey = indexKey
	if c.Endpoint == "" {
		return c, nil
	}
	endpoint, err := url.Parse(c.Endpoint)
	if err != nil {
		return Config{}, fmt.Errorf("parsing backup target endpoint %q: %w", c.Endpoint, err)
	}
	if endpoint.Scheme != "http" && endpoint.Scheme != "https" {
		return Config{}, fmt.Errorf(
			"backup target endpoint %q must be an http or https URL", c.Endpoint,
		)
	}
	if endpoint.Host == "" {
		return Config{}, fmt.Errorf("backup target endpoint %q has no host", c.Endpoint)
	}
	return c, nil
}

// normalizeObjectPath reduces a prefix or key to plain, slash-separated path
// elements: no leading, trailing or repeated separators, and no relative ones.
func normalizeObjectPath(what, path string) (string, error) {
	trimmed := strings.Trim(strings.TrimSpace(path), "/")
	if trimmed == "" {
		return "", nil
	}
	for _, element := range strings.Split(trimmed, "/") {
		switch element {
		case "":
			return "", fmt.Errorf("%s %q has an empty path element", what, path)
		case ".", "..":
			return "", fmt.Errorf("%s %q has a relative path element", what, path)
		}
	}
	return trimmed, nil
}
