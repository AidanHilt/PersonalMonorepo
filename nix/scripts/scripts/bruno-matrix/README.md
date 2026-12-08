# bruno-matrix

Mints every token the miura Bruno collection needs and runs the collection
against one environment — the whole JWT matrix in one command:

```sh
bruno-matrix --env staging
```

That is four mints (via
[authentik-test-token](../authentik-test-token/README.md), which owns the
minting contract) plus one `bru run` with all four tokens injected. There is no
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
| `internalUrl` | The base URL for the three cluster-local requests. Empty means "this script provisions it": it forwards the cluster-local gateway and injects the loopback URL (see "The cluster-local fixtures" below). A set value is used as-is and nothing is forwarded. |

Nothing else is read, and nothing is written to the collection on the headless
path.

## The four mints

One token per JWT request in the collection. The entry names are test-artifact
names owned by the `miura-auth` Terraform module
([data.yaml](../../../terraform/modules/miura-auth/data.yaml)); the scopes are
what make each token's claim set different.

| Variable | Mint | Expected answer |
| --- | --- | --- |
| `authToken` | `--entry http-jwt-fixture --scopes "openid profile fixture:read"` | `200` — audience, `groups` claim and the required scope all present. |
| `authTokenNoScope` | `--entry http-jwt-fixture` (scopes from the entry's Vault `default_scopes`) | `403` — valid token, missing `fixture:read`. |
| `authTokenNoGroups` | `--entry http-jwt-fixture --scopes fixture:read` | `403` — valid token with no `groups` claim at all. |
| `authTokenWrongAudience` | `--entry http-jwt-wrong` | `401` — the `RequestAuthentication` rejects the audience outright. |

The matrix is printed before the run, including the `minimal` request's `200`
and a note that `schedule`, `events` and `events-and-schedule` are cluster-local
(`204` only through the script's own forward) — see "The cluster-local
fixtures" below for how that hop is provisioned.

Two status semantics worth keeping straight, since they are two different
rejection layers: an absent token is denied by the `DENY` policy (`403 RBAC:
access denied`), while a token the `RequestAuthentication` rejects — wrong
audience, issuer, signature, malformed — is answered `401`. The collection
asserts both, and the README's "What each request asserts" explains why.

## The cluster-local fixtures (the forward this script owns)

Three of the requests — `schedule`, `events` and `events-and-schedule` — address
Knative `Service`s with no HTTP trigger. Those are `Visibility: ClusterLocal`, so
net-istio publishes no external `VirtualService` for them and no load balancer can
reach them at all: `baseUrl` cannot answer them however the cluster is set up.
They are addressed through the collection's `internalUrl` variable instead, with a
`Host` header naming the Service's cluster-local hostname
(`<name>.miura-dev.svc.cluster.local` for the committed values).

The internal entry point is the `knative-local-gateway` `Service` in
`istio-system` (ports 80 and 443; its `Gateway` listens on 8081 with `hosts: *` and
selects the shared edge pods), and this script owns that hop:

- **`internalUrl` empty** — how both committed environments leave it, so it is
  the default: the script starts
  `kubectl port-forward svc/knative-local-gateway -n istio-system 8081:80` in the
  background (local 8081 onto the Service's `80`, its only HTTP port — the Gateway's
  8081 is an envoy listener, not a Service port), waits until `127.0.0.1:8081`
  accepts (a bash `/dev/tcp` probe, ~15s budget), passes
  `internalUrl=http://127.0.0.1:8081` to `bru run`, and kills the forward on exit.
  The kill is an `EXIT` trap, so the normal path, a failing assertion, `errexit`
  and Ctrl-C all clean up identically — no orphaned `kubectl`.
- **`internalUrl` set** — used as-is and nothing is forwarded. That is the
  user-managed case: your own `kubectl port-forward`, an address reachable from
  inside the cluster, whatever you have.

The forward needs `kubectl` on `PATH` and a `KUBECONFIG` pointing at the cluster
being tested — the same ambient context the sibling scripts assume, since no
`--context` is passed. It is needed *only* for those three cases: the JWT requests
and `minimal` route externally through `baseUrl` and never touch it.

Both failure modes are non-fatal by design — the external cases still assert, and
`bru`'s exit code is what reflects the run:

| Failure | What happens |
| --- | --- |
| `kubectl` not on `PATH` | A warning naming the three cases that will fail. |
| Port 8081 already bound (typically another forward) | `kubectl` exits at once with its own `bind: address already in use` message, which the script prints. `internalUrl` is then left unset for the run rather than pointed at whatever else holds the port, so a foreign listener never receives these requests. |

`--gui` is the documented exception: the forward only lives as long as a headless
run, so a GUI session needs `internalUrl` filled in — the script warns when it is
empty rather than leaving three requests silently broken.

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

`--gui` mints the same four tokens, writes them into
`environments/<name>-private.bru` and opens Bruno. It runs no request.

The private file is the mechanism, not a convenience: the GUI cannot reliably be
handed an `--env`/`--env-var` pair on any platform, while a
`<name>-private.bru` is layered over the committed `<name>.bru` for that
environment and is picked up by the GUI's environment selector. It is
[gitignored](../../../../kubernetes/operators/operators/miura/test/api/.gitignore),
holds the committed routing values with the four token values added, and is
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

A direct `bru run` has no forward behind it, so add
`--env-var internalUrl=http://127.0.0.1:8081` (with a
`kubectl port-forward svc/knative-local-gateway -n istio-system 8081:80` of your
own running) if you also want the three cluster-local requests to assert —
otherwise they fail at the transport layer, which is the same trade the empty
`internalUrl` convention describes above.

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
  that cluster (Authentik providers `http-jwt-fixture`/`http-jwt-wrong`, their
  service accounts and their Vault entries). A missing one is reported by the
  mint as a failure naming exactly that, never as an empty token.
- `bru` (Bruno CLI, `pkgs.bruno-cli`) on `PATH` for the headless path; for
  `--gui`, the desktop app (`pkgs.bruno` on NixOS desktops, the `bruno` Homebrew
  cask on macOS).
- The environment's `baseUrl` must actually reach the cluster — that is the
  committed gateway address for `staging`, but `local`'s `baseUrl` is deliberately
  empty until you fill it in (a port-forward). The script warns when it is empty.
- `kubectl` on `PATH` with a `KUBECONFIG` for the cluster under test, unless the
  environment sets `internalUrl` itself: the three cluster-local fixtures need the
  forward described above, and without it the script warns and those three fail.
