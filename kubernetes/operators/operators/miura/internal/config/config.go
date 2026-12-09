// Package config holds the operator-wide defaults for miura, parsed from
// command-line flags with environment-variable fallbacks. These are the
// "op default" values referenced throughout docs/function.md: values a
// Function may override per-instance, but which must be configured once
// at the operator level when a Function's spec leaves them unset.
package config

import (
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

// Config carries the operator-wide defaults supplied at startup.
type Config struct {
	// DefaultRegistry is the container registry used for ko builds when
	// spec.build.registry is unset.
	DefaultRegistry string
	// DefaultPushSecret is the Secret name (in the Function's namespace)
	// holding registry push credentials when spec.build.pushSecretRef is
	// unset. Expected to be of type kubernetes.io/dockerconfigjson (key
	// .dockerconfigjson).
	DefaultPushSecret string
	// DefaultDomain is appended to a Function's name to form the default
	// hostname when spec.triggers.http.hostname is unset.
	DefaultDomain string
	// DefaultGatewayName is the Istio Gateway name used when
	// spec.triggers.http.gateway.name is unset. Since 2026-12-12 routing is
	// net-istio's job, so this no longer names a Gateway object miura
	// creates or binds a VirtualService to; it is only the gateway
	// reference a Function's edge allow rule is (not) written for (see
	// DefaultGatewayNamespace).
	DefaultGatewayName string
	// DefaultGatewayNamespace is the Istio Gateway namespace used when
	// spec.triggers.http.gateway.namespace is unset. It is also the
	// namespace the operator puts its generated AuthorizationPolicies and
	// RequestAuthentications in: an Istio security object attaches to
	// workloads in its own namespace, and since 2026-12-07 the workloads
	// that terminate Functions' requests are the dedicated miura gateway
	// (master-stack's `miura-gateway` dependentApp), not the shared edge.
	DefaultGatewayNamespace string
	// DefaultGatewaySelector identifies the gateway workload(s) that
	// implement the edge gateway, as a comma-separated list of key=value
	// label pairs (e.g. "app=miura-gateway"). It is rendered into every
	// generated AuthorizationPolicy's spec.selector.matchLabels and
	// RequestAuthentication's spec.selector, so the operator's objects
	// attach to exactly the pods that serve the Functions. It is
	// deliberately not an input to the owned KnativeServing's config-istio
	// any more: net-istio rejects a selector on an external-gateways entry
	// and derives its ingress Gateway's selector from the backing Service
	// (see platform.go and IMPLEMENTERS.md, "Knative platform ownership").
	// It never changes which workloads get deployed — the operator selects
	// whatever the stack runs there (see IMPLEMENTERS.md).
	// The default names the *dedicated* gateway rather than the shared edge
	// because istio can only scope a RequestAuthentication to a workload:
	// attached to the shared edge pods it would parse (and reject) every
	// other host's standard Authorization header too. The default selects
	// on `app` rather than the `istio` label key because that key is
	// single-valued and the shared edge pins it to `ingressgateway`;
	// `app` is what the upstream gateway chart derives from its release
	// name, which is the miura gateway's release name here.
	DefaultGatewaySelector string
	// EnsureFunctionGateway enables the operator's management of the edge
	// allow rules: one ALLOW AuthorizationPolicy per HTTP Function. When
	// false, no object in the gateway namespace is created, updated or
	// deleted, and the operator's behavior is otherwise unchanged. It no
	// longer covers an Istio Gateway object: miura stopped managing one on
	// 2026-12-12, when routing moved to net-istio (see IMPLEMENTERS.md,
	// "Knative platform ownership").
	EnsureFunctionGateway bool
	// DefaultJWTIssuer is the JWT issuer a Function's tokens are validated
	// against when spec.triggers.http.auth.jwt.issuer is unset. Together
	// with DefaultJWKSURI it is the "op default" pair docs/function.md
	// refers to: a value a Function may override per-instance, but which has
	// to be configured once at the operator level (the issuer must match the
	// Authentik provider Terraform owns — miura does not create it). Both are
	// empty by default because there is no portable correct value; a Jwt
	// Function whose effective pair is incomplete settles at
	// AuthConfigured=False/IssuerMissing instead of failing its reconcile,
	// and auth.go writes no auth object for it.
	DefaultJWTIssuer string
	// DefaultJWKSURI is the JWKS endpoint the edge fetches the issuer's
	// signing keys from when spec.triggers.http.auth.jwt.jwksUri is unset.
	// It is resolved as a pair with DefaultJWTIssuer: one without the other
	// cannot validate a token, so an incomplete pair is reported as
	// IssuerMissing rather than half-applied.
	DefaultJWKSURI string
	// KnativeServingNamespace is the namespace miura creates and owns its
	// KnativeServing instance in. Miura is the single writer of that
	// instance's spec.config (see IMPLEMENTERS.md, "Knative platform
	// ownership") — no chart or hand edit sets Knative configuration any
	// more, which is why the namespace is operator-configurable rather than
	// a constant: an install that already runs its own KnativeServing can
	// move miura's instance instead of colliding with it.
	KnativeServingNamespace string
	// KnativeServingName is the name of the KnativeServing instance miura
	// owns, in KnativeServingNamespace.
	KnativeServingName string
	// KnativeServingVersion is the Knative release miura asks the
	// knative-operator to install (spec.version on the KnativeServing CR).
	// It is a flag rather than a constant because the version has to track
	// the installed knative-operator's supported manifests, and an upgrade
	// should not require rebuilding the operator.
	KnativeServingVersion string
	// EdgeGatewayService is the LB-exposed Service in front of the Istio
	// edge gateway workload, in
	// <Service>.<namespace>.svc.cluster.local form. It is rendered into the
	// owned KnativeServing's config-istio entry as the gateway's
	// serviceName, which is how net-istio learns where to send traffic for
	// a Function's public host: miura no longer publishes an edge
	// VirtualService of its own (2026-12-12), so the serviceName here is the
	// only thing that connects net-istio's generated ingress route to the
	// workload that terminates external connections.
	// It defaults to the dedicated miura gateway's Service, in its own
	// namespace, so function hosts are served by the proxy miura's JWT
	// objects attach to and by nothing else (see
	// DefaultGatewaySelector) — and so that gateway's LoadBalancer address
	// is the one function-host DNS points at.
	EdgeGatewayService string
	// PlatformReadyTimeout bounds how long startup waits, after writing the
	// KnativeServing CR, for the knative-operator to install the Knative
	// Serving CRDs (serving.knative.dev/v1) miura's watches need. The
	// manager cannot start a controller whose watch sources cannot start, so
	// the process exits with an explicit error naming the operator rather
	// than crash-looping on controller-runtime's own message (see
	// IMPLEMENTERS.md, "Startup order"). It is a flag because how long a
	// serving install takes is an environment property: a slow or
	// registry-throttled cluster needs a bigger number, and a wrong one
	// should not need a rebuild.
	PlatformReadyTimeout time.Duration
	// DefaultPollInterval is used when spec.source.pollInterval is unset.
	DefaultPollInterval time.Duration
	// DefaultBaseImage is the ko base image used when spec.build.baseImage
	// is unset.
	DefaultBaseImage string
	// KoImage is the image used to run `ko build` inside the build Job.
	KoImage string
	// GitImage is the image used to clone source inside the build Job's
	// init container.
	GitImage string
	// BuildResultImage is the image of the build Job's "record" container,
	// which records the image reference `ko build` produced into the
	// Job's result ConfigMap. It needs a Kubernetes API client, which the
	// ko and git images do not carry, so it is its own operator-wide
	// image rather than something either of those could do. See
	// IMPLEMENTERS.md, "Build Job design".
	BuildResultImage string
	// DefaultMaxScale is used when spec.runtime.maxScale is unset.
	DefaultMaxScale int32
	// BuildHistoryLimit caps the number of entries kept in
	// status.builds.
	BuildHistoryLimit int
}

// defaults holds the hardcoded fallback values used when neither a flag
// nor its corresponding environment variable is set.
var defaults = Config{
	DefaultRegistry:         "",
	DefaultPushSecret:       "",
	DefaultDomain:           "",
	DefaultGatewayName:      "",
	DefaultGatewayNamespace: "miura-gateway",
	DefaultGatewaySelector:  "app=miura-gateway",
	EnsureFunctionGateway:   true,
	DefaultJWTIssuer:        "",
	DefaultJWKSURI:          "",
	KnativeServingNamespace: "miura-serving",
	KnativeServingName:      "miura-serving",
	KnativeServingVersion:   "1.21.1",
	EdgeGatewayService:      "miura-gateway.miura-gateway.svc.cluster.local",
	PlatformReadyTimeout:    5 * time.Minute,
	DefaultPollInterval:     5 * time.Minute,
	DefaultBaseImage:        "cgr.dev/chainguard/static:latest",
	KoImage:                 "ghcr.io/ko-build/ko:latest",
	GitImage:                "alpine/git:latest",
	BuildResultImage:        "bitnami/kubectl:latest",
	DefaultMaxScale:         10,
	BuildHistoryLimit:       5,
}

// envString returns the value of the named environment variable, or def
// if it is unset or empty.
func envString(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

// envDuration returns the named environment variable parsed as a
// time.Duration, or def if it is unset, empty, or fails to parse.
func envDuration(name string, def time.Duration) time.Duration {
	v := os.Getenv(name)
	if v == "" {
		return def
	}
	d, err := time.ParseDuration(v)
	if err != nil {
		return def
	}
	return d
}

// envInt32 returns the named environment variable parsed as an int32, or
// def if it is unset, empty, or fails to parse.
func envInt32(name string, def int32) int32 {
	v := os.Getenv(name)
	if v == "" {
		return def
	}
	n, err := strconv.ParseInt(v, 10, 32)
	if err != nil {
		return def
	}
	return int32(n)
}

// envBool returns the named environment variable parsed as a bool, or def
// if it is unset, empty, or fails to parse.
func envBool(name string, def bool) bool {
	v := os.Getenv(name)
	if v == "" {
		return def
	}
	b, err := strconv.ParseBool(v)
	if err != nil {
		return def
	}
	return b
}

// envInt returns the named environment variable parsed as an int, or def
// if it is unset, empty, or fails to parse.
func envInt(name string, def int) int {
	v := os.Getenv(name)
	if v == "" {
		return def
	}
	n, err := strconv.Atoi(v)
	if err != nil {
		return def
	}
	return n
}

// GatewaySelectorLabels splits DefaultGatewaySelector into the label map
// rendered into the generated AuthorizationPolicies' spec.selector.matchLabels
// and the RequestAuthentications' spec.selector. An entry that is not
// a non-empty key=value pair, or an entirely empty selector, is an error:
// silently falling back to an empty selector would attach the generated
// policies to every pod in the namespace.
func (c *Config) GatewaySelectorLabels() (map[string]string, error) {
	labels := map[string]string{}
	for _, pair := range strings.Split(c.DefaultGatewaySelector, ",") {
		pair = strings.TrimSpace(pair)
		if pair == "" {
			continue
		}
		key, value, ok := strings.Cut(pair, "=")
		key = strings.TrimSpace(key)
		value = strings.TrimSpace(value)
		if !ok || key == "" || value == "" {
			return nil, fmt.Errorf("invalid --default-gateway-selector entry %q: want key=value", pair)
		}
		labels[key] = value
	}
	if len(labels) == 0 {
		return nil, fmt.Errorf("--default-gateway-selector is empty: want at least one key=value pair")
	}
	return labels, nil
}

// int32Value implements flag.Value so an int32 field can be registered
// with fs.Var alongside the string/duration/int flags above.
type int32Value int32

func (v *int32Value) String() string {
	if v == nil {
		return "0"
	}
	return strconv.FormatInt(int64(*v), 10)
}

func (v *int32Value) Set(s string) error {
	n, err := strconv.ParseInt(s, 10, 32)
	if err != nil {
		return err
	}
	*v = int32Value(n)
	return nil
}

// ParseFlags registers miura's operator-wide flags on fs (each with an
// environment-variable fallback, applied before flag.Parse so an explicit
// flag always wins) and returns a Config populated once fs.Parse(args) is
// called by the caller.
//
// Flag/env pairs:
//
//	--default-registry          MIURA_DEFAULT_REGISTRY
//	--default-push-secret       MIURA_DEFAULT_PUSH_SECRET
//	--default-domain            MIURA_DEFAULT_DOMAIN
//	--default-gateway-name      MIURA_DEFAULT_GATEWAY_NAME
//	--default-gateway-namespace MIURA_DEFAULT_GATEWAY_NAMESPACE
//	--default-gateway-selector  MIURA_DEFAULT_GATEWAY_SELECTOR
//	--ensure-function-gateway   MIURA_ENSURE_FUNCTION_GATEWAY
//	--default-jwt-issuer        MIURA_DEFAULT_JWT_ISSUER
//	--default-jwt-jwks-uri      MIURA_DEFAULT_JWKS_URI
//	--knative-serving-namespace MIURA_KNATIVE_SERVING_NAMESPACE
//	--knative-serving-name      MIURA_KNATIVE_SERVING_NAME
//	--knative-serving-version   MIURA_KNATIVE_SERVING_VERSION
//	--edge-gateway-service      MIURA_EDGE_GATEWAY_SERVICE
//	--platform-ready-timeout    MIURA_PLATFORM_READY_TIMEOUT
//	--default-poll-interval     MIURA_DEFAULT_POLL_INTERVAL
//	--default-base-image        MIURA_DEFAULT_BASE_IMAGE
//	--ko-image                  MIURA_KO_IMAGE
//	--git-image                 MIURA_GIT_IMAGE
//	--build-result-image        MIURA_BUILD_RESULT_IMAGE
//	--default-max-scale         MIURA_DEFAULT_MAX_SCALE
//	--build-history-limit       MIURA_BUILD_HISTORY_LIMIT
func ParseFlags(fs *flag.FlagSet) *Config {
	cfg := &Config{}

	fs.StringVar(&cfg.DefaultRegistry, "default-registry",
		envString("MIURA_DEFAULT_REGISTRY", defaults.DefaultRegistry),
		"Default container registry for ko builds when spec.build.registry is unset.")
	fs.StringVar(&cfg.DefaultPushSecret, "default-push-secret",
		envString("MIURA_DEFAULT_PUSH_SECRET", defaults.DefaultPushSecret),
		"Default registry push Secret name when spec.build.pushSecretRef is unset.")
	fs.StringVar(&cfg.DefaultDomain, "default-domain",
		envString("MIURA_DEFAULT_DOMAIN", defaults.DefaultDomain),
		"Default domain appended to a Function's name when spec.triggers.http.hostname is unset.")
	fs.StringVar(&cfg.DefaultGatewayName, "default-gateway-name",
		envString("MIURA_DEFAULT_GATEWAY_NAME", defaults.DefaultGatewayName),
		"Default Istio Gateway name when spec.triggers.http.gateway.name is unset.")
	fs.StringVar(&cfg.DefaultGatewayNamespace, "default-gateway-namespace",
		envString("MIURA_DEFAULT_GATEWAY_NAMESPACE", defaults.DefaultGatewayNamespace),
		"Default Istio Gateway namespace when spec.triggers.http.gateway.namespace is unset. "+
			"Also the namespace of the generated per-Function AuthorizationPolicies.")
	fs.StringVar(&cfg.DefaultGatewaySelector, "default-gateway-selector",
		envString("MIURA_DEFAULT_GATEWAY_SELECTOR", defaults.DefaultGatewaySelector),
		"Comma-separated key=value label pairs selecting the gateway workload(s) the managed "+
			"Gateway and the generated AuthorizationPolicies attach to (e.g. app=miura-gateway).")
	fs.BoolVar(&cfg.EnsureFunctionGateway, "ensure-function-gateway",
		envBool("MIURA_ENSURE_FUNCTION_GATEWAY", defaults.EnsureFunctionGateway),
		"Manage the external serving network: reconcile one ALLOW AuthorizationPolicy per HTTP "+
			"Function, plus the RequestAuthentication/DENY pair of a Jwt trigger. "+
			"Set to false to opt out entirely.")
	fs.StringVar(&cfg.DefaultJWTIssuer, "default-jwt-issuer",
		envString("MIURA_DEFAULT_JWT_ISSUER", defaults.DefaultJWTIssuer),
		"Default JWT issuer for triggers.http.auth.mode: Jwt when spec.triggers.http.auth.jwt.issuer is "+
			"unset; must be set together with --default-jwt-jwks-uri.")
	fs.StringVar(&cfg.DefaultJWKSURI, "default-jwt-jwks-uri",
		envString("MIURA_DEFAULT_JWKS_URI", defaults.DefaultJWKSURI),
		"Default JWKS URI for triggers.http.auth.mode: Jwt when spec.triggers.http.auth.jwt.jwksUri is "+
			"unset; must be set together with --default-jwt-issuer.")
	fs.StringVar(&cfg.KnativeServingNamespace, "knative-serving-namespace",
		envString("MIURA_KNATIVE_SERVING_NAMESPACE", defaults.KnativeServingNamespace),
		"Namespace of the KnativeServing instance miura creates and owns.")
	fs.StringVar(&cfg.KnativeServingName, "knative-serving-name",
		envString("MIURA_KNATIVE_SERVING_NAME", defaults.KnativeServingName),
		"Name of the KnativeServing instance miura creates and owns.")
	fs.StringVar(&cfg.KnativeServingVersion, "knative-serving-version",
		envString("MIURA_KNATIVE_SERVING_VERSION", defaults.KnativeServingVersion),
		"Knative release installed by the KnativeServing instance miura owns (spec.version).")
	fs.StringVar(&cfg.EdgeGatewayService, "edge-gateway-service",
		envString("MIURA_EDGE_GATEWAY_SERVICE", defaults.EdgeGatewayService),
		"The edge gateway's Service, in <service>.<namespace>.svc.cluster.local form, that net-istio "+
			"sends a Function's public host to (config-istio gateway serviceName).")
	fs.DurationVar(&cfg.PlatformReadyTimeout, "platform-ready-timeout",
		envDuration("MIURA_PLATFORM_READY_TIMEOUT", defaults.PlatformReadyTimeout),
		"How long startup waits for the knative-operator to install the serving.knative.dev CRDs before "+
			"exiting with an error (the manager cannot start the Function reconciler's watches without them).")
	fs.DurationVar(&cfg.DefaultPollInterval, "default-poll-interval",
		envDuration("MIURA_DEFAULT_POLL_INTERVAL", defaults.DefaultPollInterval),
		"Default source poll interval when spec.source.pollInterval is unset.")
	fs.StringVar(&cfg.DefaultBaseImage, "default-base-image",
		envString("MIURA_DEFAULT_BASE_IMAGE", defaults.DefaultBaseImage),
		"Default ko base image when spec.build.baseImage is unset.")
	fs.StringVar(&cfg.KoImage, "ko-image",
		envString("MIURA_KO_IMAGE", defaults.KoImage),
		"Image used to run `ko build` inside the build Job.")
	fs.StringVar(&cfg.GitImage, "git-image",
		envString("MIURA_GIT_IMAGE", defaults.GitImage),
		"Image used to clone source inside the build Job's init container.")
	fs.StringVar(&cfg.BuildResultImage, "build-result-image",
		envString("MIURA_BUILD_RESULT_IMAGE", defaults.BuildResultImage),
		"Image used by the build Job's record container to write the built image reference into the "+
			"Job's result ConfigMap (needs kubectl, so it is not the ko or git image).")
	cfg.DefaultMaxScale = envInt32("MIURA_DEFAULT_MAX_SCALE", defaults.DefaultMaxScale)
	fs.Var((*int32Value)(&cfg.DefaultMaxScale), "default-max-scale",
		"Default spec.runtime.maxScale when unset.")
	fs.IntVar(&cfg.BuildHistoryLimit, "build-history-limit",
		envInt("MIURA_BUILD_HISTORY_LIMIT", defaults.BuildHistoryLimit),
		"Number of entries kept in status.builds.")

	return cfg
}
