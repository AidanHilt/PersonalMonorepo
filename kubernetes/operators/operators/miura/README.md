# miura

> **Status:** this README describes miura's API
> (`miura.io/v1alpha1`, `Function` / `FunctionRepository`). The `Function`
> Go types, CRD and reconciler are implemented for the HTTP serving path in
> both auth modes (`auth.mode: None` and `Jwt`, the latter as a generated
> `RequestAuthentication` + `DENY` `AuthorizationPolicy`), and
> `FunctionRepository` is implemented end-to-end (ref resolution, layout
> listing, validation and apply/prune; public repositories only). See
> [IMPLEMENTERS.md](IMPLEMENTERS.md) for the design, the decision log and the
> exact boundary of what reconciles today.

Miura turns a small spec into a running Knative function, fronted by
Istio with optional JWT authentication. Miura handles building Go code,
in addition to deploying knative functions.

## Prerequisites (the operator's contract)

Miura owns its Knative Serving instance: it creates and reconciles the
`KnativeServing` custom resource (namespace and name from
`--knative-serving-namespace`/`--knative-serving-name`, both `miura-serving`
by default) and is the *only* writer of that instance's configuration —
domains, the URL template and the Istio gateway wiring all come from miura's
own flags. No chart, and no hand edit, is expected to set Knative
configuration. `--knative-serving-version` picks the Knative release the
operator installs.

That leaves exactly three things miura requires from its environment
(the same contract is stated in [IMPLEMENTERS.md](IMPLEMENTERS.md)):

1. **The Knative operator** (`operator.knative.dev`) is installed and
   healthy. Miura *consumes* it — it never installs it.
2. **A dedicated, LB-exposed Istio edge gateway for Functions.** Miura
   writes one `ALLOW` `AuthorizationPolicy` (and, for `Jwt`, one
   `RequestAuthentication` plus one `DENY` `AuthorizationPolicy`) per Function,
   into the namespace of a gateway workload whose pods are selected by
   `--default-gateway-selector` (default `app=miura-gateway`), with its Service
   named by `--edge-gateway-service` (default
   `miura-gateway.miura-gateway.svc.cluster.local`, which is also what net-istio
   points a Function's public host at). Miura selects that workload, never
   deploys or configures it: in this repository the `kubernetes/helm-charts`
   master-stack provides it as the `miura-gateway` dependentApp (the upstream
   istio `gateway` chart, in namespace `miura-gateway`, off unless an
   environment enables it — staging does). Point the DNS records for function
   hosts at that gateway's own load-balancer address, not at the shared edge's.
   Why a second, function-only gateway exists: istio can only scope JWT
   validation to a workload, so on the shared edge miura's
   `RequestAuthentication` would also parse and reject other hosts' bearer
   tokens — see [IMPLEMENTERS.md](IMPLEMENTERS.md), "Dedicated function
   gateway".
3. **A container registry reachable from the cluster**, configured
   operator-wide (`build.registry`'s default). Miura ships no in-chart
   registry; the effective push secret (`build.pushSecretRef`, else the
   operator-wide default) is attached to each `Function`'s Knative Service as
   `imagePullSecrets`, so private registry packages work as long as that
   credential can pull as well as push.

For `triggers.http.auth.mode: Jwt`, Authentik is the identity provider miura
validates tokens from; the Authentik-side objects it needs are Terraform's job,
not miura's — see "Authentik objects required for JWT mode" below.

Knative Eventing is installed **on demand**: the first time a `Function`
asks for `triggers.events` or `triggers.schedules`, miura creates the
`KnativeEventing` instance (namespace `miura-eventing`) and reports the
result on the `EventingReady` condition. Nothing else in the repository
needs to install it, and a failing eventing install never blocks a
Function's build or HTTP serving.

Miura creates the `miura-serving` and `miura-eventing` namespaces itself.
Both are excluded from the `default-istio-injection` Kyverno policy, because
a Knative control plane's admission webhooks are dialed directly by
kube-apiserver and that TLS stream does not survive an injected sidecar.

**Shared-name caveat.** net-istio generates fixed-name ingress plumbing in
`istio-system` (notably the `knative-local-gateway` Service), so two
concurrent net-istio-based KnativeServing instances in one cluster collide.
Miura's isolation therefore holds only while it is the sole net-istio
consumer in the cluster.

After a fresh cluster sync expect: namespace `miura-serving` and the
`miura-serving` KnativeServing CR; `config-domain` containing your
`--default-domain`; Function Knative Service URLs of the form
`http://<name>.<domain>`; and net-istio-generated external VirtualServices for
those hosts, bound to the `miura-serving/knative-ingress-gateway` Gateway the
dedicated function gateway workload implements. `Function.status.url` mirrors the
Knative Service's own URL.

## Function contract

A function is a Go `main` package in a git repository that runs a plain
HTTP server listening on the port given in the `PORT` environment
variable — the standard Knative Serving contract. Ordinary HTTP
requests arrive as normal HTTP requests. Events (`triggers.events`) and
schedules (`triggers.schedules`) also arrive as HTTP requests: specifically,
`POST` requests carrying a CloudEvent.

Functions are Go-only and are built with [`ko`](https://ko.build/) — no
Dockerfile is needed or used. The git repository's module root
corresponds to `source.path`, and the package to build corresponds to
`build.mainPackage` (relative to `source.path`).

A minimal function:

```go
package main

import (
	"fmt"
	"net/http"
	"os"
)

func main() {
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, "hello from miura")
	})
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	http.ListenAndServe(":"+port, nil)
}
```

## Example Function manifests

### Public HTTP function

```yaml
apiVersion: miura.io/v1alpha1
kind: Function
metadata:
  name: hello
spec:
  source:
    url: https://github.com/example/hello-fn
  build:
    mainPackage: ./cmd/hello
  triggers:
    http:
      auth:
        mode: None
```

### JWT-protected HTTP function

```yaml
apiVersion: miura.io/v1alpha1
kind: Function
metadata:
  name: billing-api
spec:
  source:
    url: https://github.com/example/billing-fn
  build:
    mainPackage: ./cmd/billing
  triggers:
    http:
      hostname: billing.example.internal
      auth:
        mode: Jwt
        jwt:
          audiences:
            - billing-api
          requiredGroups:
            - billing-admins
```

The issuer and JWKS URI come from the operator-wide
`--default-jwt-issuer`/`--default-jwt-jwks-uri` unless the Function overrides
them as a pair:

```yaml
        jwt:
          audiences:
            - billing-api
          issuer: https://authentik.example.internal/application/o/billing/
          jwksUri: https://authentik.example.internal/application/o/billing/jwks/
```

With neither the spec pair nor the operator flags in place the Function gets no
auth objects and reports `AuthConfigured=False` with reason `IssuerMissing`
(and therefore `Ready=False`) until one of them is set.

### Event/schedule-only function (no HTTP)

```yaml
apiVersion: miura.io/v1alpha1
kind: Function
metadata:
  name: nightly-report
spec:
  source:
    url: https://github.com/example/report-fn
  build:
    mainPackage: ./cmd/report
  triggers:
    events:
      - broker: default
        filter:
          type: com.example.report.requested
    schedules:
      - cron: "0 2 * * *"
```

This function has no `triggers.http`, so its Knative Service is
cluster-local — it receives no ingress traffic and needs no JWT
configuration.

## Authentik objects required for JWT mode

Miura does not create or manage any object in Authentik. For a function
using `triggers.http.auth.mode: Jwt`, Terraform must provision, ahead of
time:

- An OAuth2/OIDC provider in Authentik whose issuer matches either the
  operator-wide default issuer, or the function's
  `triggers.http.auth.jwt.issuer` override.
- Clients/scopes that issue the audience(s) listed in
  `triggers.http.auth.jwt.audiences`.
- Group and scope claims in the issued token matching any
  `requiredGroups` / `requiredScopes` the function specifies.

Miura only validates incoming JWTs against this configuration (via a
generated `RequestAuthentication` + `DENY` `AuthorizationPolicy` in the
dedicated function gateway's namespace, next to the host's `ALLOW` policy); it
has no API integration with Authentik. Clients present the token the standard
way, in the `Authorization: Bearer <token>` header: the gateway those objects
attach to serves Function hosts only, so nothing there has to move the token to
a custom header. The operator-wide pair
`--default-jwt-issuer`/`--default-jwt-jwks-uri` (or the Function's own
`jwt.issuer`/`jwt.jwksUri`) is what ties the two sides together: the issuer must
be the one Terraform configured in Authentik, and the JWKS URI is where the edge
fetches its signing keys.

Two rejection statuses are part of that client contract: a `Jwt` function answers
`403 RBAC: access denied` when the request carries **no token at all** (the
`DENY` policy's no-principal rule), and `401 Unauthorized` when it carries a token
the `RequestAuthentication` rejects — wrong audience, issuer or signature. The
test collection pins both ends; see
[test/api/README.md](test/api/README.md), "What each request asserts".

## Reading status

- `status.conditions` — check `Ready` for overall health; `PlatformReady`,
  `SourceResolved`, `Built`, `Routed`, `AuthConfigured` (only for
  `auth.mode: Jwt`) and (when the Function asks for events or
  schedules) `EventingReady` narrow down which stage is failing.
  - `PlatformReady` is miura's view of the Knative Serving instance it owns.
    While it is `False`, no Knative Service is applied — but builds keep
    running, so a `Built=True` Function that is waiting on an install is
    expected.
  - `Routed` reports the `RoutesReady` condition of the Function's Knative
    Service (net-istio owns the route; see below), not anything miura
    generated itself.
  - `AuthConfigured` reports the generated JWT objects: `Configured` when both
    are reconciled, `IssuerMissing` when neither the spec nor the operator
    flags supply an issuer/JWKS pair (nothing is written in that case), and
    `Failed` if the write itself failed.
- `status.source.resolvedCommit` / `status.source.lastPolledTime` — what
  commit is currently built, and when it was last checked.
- `status.image` — the built image reference (with digest) currently
  deployed.
- `status.url` — the externally reachable URL, mirroring the Knative
  Service's own `status.url` (`http://<name>.<domain>`), so it stays empty
  until Knative reports one. Only set when `triggers.http` is configured.
- `status.builds` — recent build history (commit, image, timing, result,
  backing `Job` name), capped to a small number of entries.

Status never echoes auth configuration (audiences, groups, scopes,
issuer, JWKS URI) — check the spec for that.

### Who owns routing

Miura does not create an Istio `VirtualService` or `Gateway` for a Function.
The route comes from net-istio, generated from the Knative Serving instance
miura configures, bound to the dedicated function gateway workload and routed
straight at the Function's revision. Miura's remaining edge objects are one
`ALLOW` `AuthorizationPolicy` per HTTP Function in that gateway's namespace, so
that the edge lets the Function's host through, plus — for `auth.mode: Jwt` —
one `RequestAuthentication` and one host-scoped `DENY` `AuthorizationPolicy`
there, which require and validate a token on that host. Two consequences visible
in the `Function` API:

- `triggers.http.pathPrefix` is no longer enforced: net-istio routes the whole
  host to the Function's Knative Service, and `status.url` therefore carries no
  path.
- `triggers.http.gateway.name`/`.namespace` no longer influence routing. They
  only decide whether miura writes the Function's edge allow rule: for the
  gateway it is configured for, it does; for any other Gateway it leaves the
  allow rule to that Gateway's owner.

## FunctionRepository

`FunctionRepository` (generating `Function` objects from a repo's
directory layout) is implemented for public repositories — see
[docs/funcrepo.md](docs/funcrepo.md) for the full field reference, the
layout contract and the sync mechanics.

## Further reading

- [docs/function.md](docs/function.md) — full `Function` field reference
- [docs/funcrepo.md](docs/funcrepo.md) — full `FunctionRepository` field reference and layout contract
- [IMPLEMENTERS.md](IMPLEMENTERS.md) — design rationale and conventions
