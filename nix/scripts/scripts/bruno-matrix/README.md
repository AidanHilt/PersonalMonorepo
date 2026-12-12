# bruno-matrix

Mints every token the miura Bruno collection needs and runs the collection
against one environment — the whole JWT matrix in one command:

```sh
bruno-matrix --env staging
```

That is eight mints (via
[authentik-test-token](../authentik-test-token/README.md), which owns the
minting contract) plus one `bru run` with all eight tokens injected. There is no
token to copy, no environment file to edit and no shell history full of
credentials. See the collection's own
[README](../../../../kubernetes/operators/operators/miura/test/api/README.md)
for what the collection is and what each request asserts.

## Where the values come from

The environment name *is* the cluster key: `--env staging` reads
`kubernetes/operators/operators/miura/test/api/environments/staging.bru`, the
committed environment file that already carries that cluster's non-secret
routing values. Three of its variables matter here:

| Variable | Used for |
| --- | --- |
| `authentikUrl` | The Authentik base URL to mint against (e.g. `https://iam.staging-cluster-lb.lan`). |
| `baseUrl` | Printed for context only, so a run that fails at the transport layer is obvious before `bru` reports it. |
| `internalUrl` | The base URL for the cluster-local requests (`schedule`, `events`, `events-and-schedule`, `events-sink`, `cron-sink`). Empty means "this script provisions it": it bridges the cluster-local gateway with `socat` + `kubectl exec` and injects the loopback URL (see "The cluster-local fixtures" below). A set value is used as-is and nothing is bridged. |

Nothing else is read, and nothing is written to the collection on the headless
path.

## The eight mints

One token per JWT request in the collection, four for each of the two JWT
functions: the user-authored `http-jwt` fixture (audience `http-jwt-fixture`) and
the repository-declared `jwt-hello` function (audience `jwt-hello-fixture`, from
`functions/jwt-hello/miura.yaml`). The entry names are test-artifact names owned
by the `miura-auth` Terraform module: the two no-manifest fixtures
(`http-jwt-fixture`, `http-jwt-wrong`) are hand-listed in
[data.yaml](../../../terraform/modules/miura-auth/data.yaml), while
`jwt-hello-fixture` is derived from its manifest's declared audience. The scopes
are what make each token's claim set different.

| Variable | Mint | Expected answer |
| --- | --- | --- |
| `authToken` | `--entry http-jwt-fixture --scopes "openid profile fixture:read"` | `200` — audience, `groups` claim and the required scope all present. |
| `authTokenNoScope` | `--entry http-jwt-fixture` (scopes from the entry's Vault `default_scopes`) | `403` — valid token, missing `fixture:read`. |
| `authTokenNoGroups` | `--entry http-jwt-fixture --scopes fixture:read` | `403` — valid token with no `groups` claim at all. |
| `authTokenWrongAudience` | `--entry http-jwt-wrong` | `401` — the `RequestAuthentication` rejects the audience outright. |
| `authTokenJwtHello` | `--entry jwt-hello-fixture --scopes "openid profile fixture:read"` | `200` — same claim set, `jwt-hello`'s audience. |
| `authTokenJwtHelloNoScope` | `--entry jwt-hello-fixture` (its `default_scopes`) | `403` — valid token, missing `fixture:read`. |
| `authTokenJwtHelloNoGroups` | `--entry jwt-hello-fixture --scopes fixture:read` | `403` — valid token with no `groups` claim at all. |
| `authTokenJwtHelloWrongAudience` | `--entry http-jwt-wrong` | `401` — the same wrong-audience provider the `http-jwt` case uses. |

The matrix is printed before the run: the `200`s (`minimal`, `hello`, `override`,
`hola`), the eight JWT cases, and a note that `schedule`, `events`,
`events-and-schedule`, `events-sink` and `cron-sink` are cluster-local (`204` only
through the exec-bridged forward the script provisions) — see "The cluster-local
fixtures" below for how that hop is provisioned.

Two status semantics worth keeping straight, since they are two different
rejection layers: an absent token is denied by the `DENY` policy (`403 RBAC:
access denied`), while a token the `RequestAuthentication` rejects — wrong
audience, issuer, signature, malformed — is answered `401`. The collection
asserts both, and the README's "What each request asserts" explains why.

## The cluster-local fixtures (the exec-bridged forward this script owns)

Three of the user-authored requests — `schedule`, `events` and
`events-and-schedule` — address Knative `Service`s with no HTTP trigger, and the
two funcrepo-generated ones (`events-sink`, `cron-sink`) are in exactly the same
position. Those are `Visibility: ClusterLocal`, so
net-istio publishes no external `VirtualService` for them and no load balancer can
reach them at all: `baseUrl` cannot answer them however the cluster is set up.
They are addressed through the collection's `internalUrl` variable instead, with a
`Host` header naming the Service's cluster-local hostname
(`<name>.miura-dev.svc.cluster.local` for the committed values).

The internal entry point is the `knative-local-gateway` `Service` in
`istio-system` (ports 80 and 443; its `Gateway` listens on 8081 with `hosts: *` and
selects the shared edge pods), and this script owns that hop:

- **`internalUrl` empty** — how both committed environments leave it, so it is
  the default: the script starts an exec bridge listening on `127.0.0.1:8081`,
  waits until the port accepts (a bash `/dev/tcp` probe, ~15s budget), passes
  `internalUrl=http://127.0.0.1:8081` to `bru run`, and kills the bridge on exit.
  The kill is an `EXIT` trap, so the normal path, a failing assertion, `errexit`
  and Ctrl-C all clean up identically — no orphaned `kubectl`.
- **`internalUrl` set** — used as-is and nothing is bridged. That is the
  user-managed case: a forward of your own, an address reachable from inside the
  cluster, whatever you have.

### Why it is an exec bridge, not a `kubectl port-forward`

`kubectl port-forward` used to be this script's transport and no longer passes the
cluster's edge authorization. It is served by containerd, which makes the
terminating connection *inside the edge pod's own network namespace*, so envoy's
accepted socket peer is `127.0.0.1` — observed on staging, 2026-12-08, in the
pod's TCP table during an active forward (`127.0.0.1:33678 → 127.0.0.1:8081`).
The edge is deny-by-default (`explicit-deny-all`, plus the `allow-intra-cluster`
and `allow-cluster-local` tiers), and no tier admits a loopback source, so all
five cluster-local fixtures answered `403 RBAC: access denied`. The edge policy
is deliberately unchanged: a port-forward bypasses envoy's authorization layer by
construction (anyone with `pods/portforward` rights can dial any pod directly,
whatever the policy says), so a loopback tier would buy no security while
widening the edge.

The bridge dials the endpoint's **pod IP** from inside the pod instead — the
source the pod-CIDR tier admits:

```
bruno → 127.0.0.1:8081 (socat TCP-LISTEN, host side)
      → per accepted connection: kubectl exec -i <edge-pod> -c istio-proxy -- nc <podIP> <port>
      → envoy listener, source = the pod's own IP   ← admitted by the pod-CIDR tier
```

The script resolves the dial target at start-up and then runs, in the background:

```sh
socat TCP-LISTEN:8081,fork,reuseaddr \
  EXEC:'kubectl exec -i -n istio-system <pod> -c istio-proxy -- nc <podIP> <port>'
```

- **The endpoint** comes from the Service's `EndpointSlice` (the `v1 Endpoints`
  API is deprecated since 1.33): its first ready endpoint's first address,
  indexed (`addresses[0]`) rather than the bare jsonpath current-node form —
  observed 2026-12-08: `{range .addresses[*]}{.}` printed an empty field.
  Dual-stack endpoints would offer more addresses, but the pod tier the edge
  allows matches the node's v4 pod IP, so the first entry is the right dial
  target.
- **The port** is selected by the Service's plaintext port name (`http2`), because
  the slice's port order is not the Service's — observed 2026-12-08: the single
  slice lists `https`/8444 first and `http2`/8081 second, so picking a port by
  position dials the TLS listener. The endpoint listens on 8081, while the
  Service's `80` is only a mapping onto it — which is also why the older
  `8081:8081`/`8081:80` port-forward specs are gone.
- **The pod** is the one carrying that endpoint IP (`--field-selector
  status.podIP=…`), and `istio-proxy` must be among its containers; the name is
  checked before exec'ing, and a pod that lacks it is reported (naming the
  containers it does have) instead of failing once per connection.
- **The mechanics:** `EXEC` (not `EXECUTE`, and no `pty`) hands the accepted
  socket to the child's stdin/stdout, and that two-way pipe through
  `kubectl exec -i` is the whole bridge. `fork` gives every connection its own
  exec child; `reuseaddr` keeps a re-run from tripping over the previous run's
  `TIME_WAIT`. Killing `socat` closes the pipe, the remote `nc` sees EOF and the
  exec child exits — which is why the trap leaves no orphaned `kubectl`. The
  readiness probe opens and closes one connection, i.e. spawns one no-op child.

The bridge needs `socat` and `kubectl` on `PATH` and a `KUBECONFIG` pointing at
the cluster being tested — the same ambient context the sibling scripts assume,
since no `--context` is passed. It is needed *only* for those five cases: the
plain HTTP requests (`minimal`, `hello`, `override`, `hola`) and the JWT requests
route externally through `baseUrl` and never touch it.

Every failure is non-fatal by design — the external cases still assert, and
`bru`'s exit code is what reflects the run. Each one warns, names what will fail,
and leaves `internalUrl` unset rather than pointing it at the loopback port:

| Failure | What happens |
| --- | --- |
| `socat` not on `PATH` | A warning naming the five cases that will fail. |
| `kubectl` not on `PATH`, or it cannot read the `EndpointSlice` | The same warning, with `kubectl`'s own message above it. |
| No ready endpoint, no endpoint port named `http2` (the Service's plaintext port name), no pod carrying that IP, or no `istio-proxy` container | A warning naming the step that failed and what it found there. |
| Port 8081 already bound (typically another forward) | `socat` exits at once with its own `bind …: Address already in use` message, which the script prints. `internalUrl` is then left unset for the run rather than pointed at whatever else holds the port, so a foreign listener never receives these requests. |

`--gui` is the documented exception: the bridge only lives as long as a headless
run, so a GUI session needs `internalUrl` filled in — the script warns when it is
empty rather than leaving five requests silently broken.

## Usage

```sh
bruno-matrix [OPTIONS] --env NAME

Options:

      --env NAME          Bruno environment name, i.e. environments/NAME.bru (required)
      --cluster NAME      Alias of --env: in this collection the environment name
                          IS the cluster key
  -u, --authentik-url URL Authentik base URL to mint against, overriding the
                          environment file's authentikUrl (default: $AUTHENTIK_URL,
                          else the environment file's value)
      --no-mint           Do not mint; reuse the token values already in
                          environments/NAME-private.bru (for manually managed tokens)
      --gui               Seed environments/NAME-private.bru with fresh tokens and
                          open the Bruno GUI instead of running the collection
  -h, --help              Show this help message and exit
```

Headless (the CI-shaped path):

```sh
bruno-matrix --env staging
# 403 on a JWT request means the DENY rules denied what they should deny; a 200
# where the matrix says 403 means a rule is not being enforced.
```

GUI (seed fresh tokens, then eyeball each request by hand):

```sh
bruno-matrix --env staging --gui
```

## The GUI variant

`--gui` mints the same eight tokens, writes them into
`environments/<name>-private.bru` and opens Bruno. It runs no request.

The private file is the mechanism, not a convenience: the GUI cannot reliably be
handed an `--env`/`--env-var` pair on any platform, while a
`<name>-private.bru` is layered over the committed `<name>.bru` for that
environment and is picked up by the GUI's environment selector. It is
[gitignored](../../../../kubernetes/operators/operators/miura/test/api/.gitignore),
holds the committed routing values with the eight token values added, and is
re-seeded on every run — its tokens are short-lived, so regenerating is the
point. The collection itself stays credential-free: no request file and no
committed environment ever carries a token.

Two caveats, stated rather than papered over:

- Pick the environment (`<name>`, layered with `<name>-private`) in the GUI's
  environment selector; `--gui` cannot set it for you.
- Opening the *collection* may still need `Open Collection` →
  `kubernetes/operators/operators/miura/test/api` by hand. On macOS the script
  tries `open -a Bruno <dir>` first and falls back to a bare launch; on Linux it
  launches `pkgs.bruno` with the directory as its argument. The script only
  launches the GUI — it does not configure or automate it.

## `--no-mint`

For tokens you manage yourself: skips minting and reuses whatever the
`environments/<name>-private.bru` already carries. Empty token values are not an
error — they are the collection's own "skip this assertion" convention, and an
empty `authToken` is the unauthenticated case `http-jwt` asserts — so the script
warns about each empty one instead of failing. With `--gui`, the file is still
rewritten from the committed environment, so the routing values are refreshed
and your manually supplied tokens are preserved.

## Passing extra `bru` flags

This script's flag parser accepts only the options above; there is no
pass-through, because `bru`'s own flags (`--reporter-junit results.xml`,
`--bail`, a folder selection) start with dashes too and would be ambiguous. To
use them, either run `bru` directly from the collection directory with
`--env-var` values, or mint with `authentik-test-token` and then:

```sh
cd kubernetes/operators/operators/miura/test/api
bru run --env staging --reporter-junit results.xml \
  --env-var "authToken=$(authentik-test-token --entry http-jwt-fixture \
    --authentik-url https://iam.staging-cluster-lb.lan --scopes 'openid profile fixture:read')"
```

A direct `bru run` has no bridge behind it, so add
`--env-var internalUrl=http://127.0.0.1:8081` (with a forward of your own
running — the `socat` + `kubectl exec` line above, since a plain
`kubectl port-forward` no longer passes the edge's authorization) if you also
want the cluster-local requests to assert — otherwise they fail at the
transport layer, which is the same trade the empty `internalUrl` convention
describes above.

No CI job runs any of this: it talks to a deployed miura installation, which the
Nix checks have no access to.

## Prerequisites

- `PERSONAL_MONOREPO_LOCATION` set (the standard monorepo environment variable;
  every path this script touches is resolved from it).
- `authentik-test-token` on `PATH` — it lives in this same flake, so run inside
  `nix develop nix/scripts` or install it from the overlay
  (`pkgs.ahilt-scripts.authentik-test-token`).
- An active Vault context with `VAULT_ADDR`/`VAULT_TOKEN` that can read the
  `miura-auth` KV mount, and the `miura-auth` Terraform module already applied on
  that cluster (Authentik providers
  `http-jwt-fixture`/`jwt-hello-fixture`/`http-jwt-wrong`, their service accounts
  and their Vault entries). A missing one is reported by the
  mint as a failure naming exactly that, never as an empty token.
- `bru` (Bruno CLI, `pkgs.bruno-cli`) on `PATH` for the headless path; for
  `--gui`, the desktop app (`pkgs.bruno` on NixOS desktops, the `bruno` Homebrew
  cask on macOS).
- The environment's `baseUrl` must actually reach the cluster — that is the
  committed gateway address for `staging`, but `local`'s `baseUrl` is deliberately
  empty until you fill it in (a port-forward). The script warns when it is empty.
- `kubectl` on `PATH` with a `KUBECONFIG` for the cluster under test, unless the
  environment sets `internalUrl` itself: the cluster-local fixtures need the
  bridge described above, and without it the script warns and those five fail.
  It also needs the RBAC that bridge uses — `create` on `pods/exec` in
  `istio-system`, plus `get` on `pods` and `endpointslice` there (the
  port-forward it replaced needed `pods/portforward` instead).
- `socat` on `PATH` for the same fixtures: it is the host end of that
  bridge. Without it the script warns and those five fail, exactly like a
  missing `kubectl`.
