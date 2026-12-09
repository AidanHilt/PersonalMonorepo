# miura API collection (Bruno)

A [Bruno](https://www.usebruno.com) collection with one request per `Function`
the test installation serves: the five user-authored fixtures (`minimal`,
`schedule`, `events`, `events-and-schedule`, `http-jwt`) and the six the
`FunctionRepository` reconciler generates from this repository's
[`functions/`](../../../../../../functions/) tree (`hello`, `override`, `hola`,
`events-sink`, `cron-sink`, `jwt-hello`). Three claim-level variants of
`http-jwt` (`http-jwt-no-scope`, `http-jwt-wrong-audience`, `http-jwt-no-groups`)
and three of `jwt-hello` pin one JWT enforcement rule each. Each request calls the
deployed function over HTTP and asserts the status the function's `ko` package —
or, for the JWT cases, the Istio auth layer in front of it — replies with.

The collection is *fully parameterized*: no request file carries a host, a
path or a credential. Every value comes from a Bruno environment, so moving
between clusters means picking a different environment, never editing a
request.

## Importing into the Bruno GUI

Bruno reads a collection straight from its directory — there is no import
file to generate and nothing in this repository updates the GUI for you:

1. Bruno → *Open Collection* (or *Create Collection* → *Open existing*).
2. Pick this directory: `kubernetes/operators/operators/miura/test/api`.
3. Pick an environment (`environments/staging.bru` or
   `environments/local.bru`) — the committed routing values work as they
   are for the environment they name — or use the GUI's environment editor;
   see "Configuration contract" below.

## Headless use

From this directory:

```sh
bru run --env local
```

`bru` is the Bruno CLI (`pkgs.bruno-cli`, installed by the
`personal-development` role; on macOS the GUI comes from the `bruno` Homebrew
cask, on NixOS desktops from `pkgs.bruno`). `bru run` exits non-zero if any
request's test fails, so it is what a future CI job would call; a JUnit
reporter (`bru run --env local --reporter-junit results.xml`) is the intended
shape for that, but no CI wiring exists yet and none is in scope here.

Minting all eight tokens and running the collection in one command is
`bruno-matrix` (see
[its README](../../../../../../nix/scripts/scripts/bruno-matrix/README.md)):

```sh
bruno-matrix --env staging
```

It reads `authentikUrl` from the same environment file, mints the eight tokens
through `authentik-test-token`, and passes them to `bru run` as `--env-var`
values, so nothing token-shaped is written anywhere. When the environment's
`internalUrl` is empty it also provisions the internal hop the five cluster-local
requests need (an exec-bridged forward of the
`knative-local-gateway`, see "What each request asserts"), so one command runs the
whole matrix. `--gui` seeds `environments/<name>-private.bru` with fresh values
and opens the GUI instead.

Nothing runs this collection automatically: it talks to a deployed miura
installation, which is not something the Nix checks have.

## Layout

| Path | What it is |
| --- | --- |
| `bruno.json` | Collection root marker (name, type, ignore list). |
| `fixtures/` | One request per fixture — the five user-authored ones and the six funcrepo-generated ones — plus the three claim-level `http-jwt` and three `jwt-hello` variants, named after the fixture or generated Function. |
| `environments/` | One `.bru` file per environment. Values only. |

`fixtures/` is a Bruno folder, not a fixtures directory in the
`operator-test-reconcile` sense — see "Relationship to `test/fixtures/`".

## Configuration contract

Every value a request needs is an environment variable. The variable *names*
are fixed: every environment file declares exactly the same set, and adding
a variable means adding it to every environment file at once (request files
are never edited to point somewhere else).

| Variable | Meaning |
| --- | --- |
| `baseUrl` | `scheme://host[:port]` of the endpoint fronting the functions, with no trailing slash — e.g. the dedicated miura gateway that fronts the function hosts (master-stack's `miura-gateway`, which an environment enables explicitly; its own load-balancer address) or a port-forward. It carries the scheme and the port, so there is no separate scheme/port variable. The cluster-local requests use `internalUrl` instead; see below. |
| `internalUrl` | `scheme://host[:port]` of an endpoint that reaches the cluster's **internal** network, with no trailing slash — the base URL for the cluster-local requests (`schedule`, `events`, `events-and-schedule`, `events-sink`, `cron-sink`), whose Knative `Service`s are `Visibility: ClusterLocal` and therefore have no external `VirtualService` at all. Empty (both committed environments) means "`bruno-matrix` provisions it": the script starts an exec-bridged forward to the `knative-local-gateway` in `istio-system` (a `socat` listener on `127.0.0.1:8081` whose connections become `kubectl exec … nc <podIP> 8081`), injects `http://127.0.0.1:8081`, and kills the bridge when the run ends. A value you set is used as-is and nothing is bridged — that is the user-managed case. No other request reads it. |
| `authentikUrl` | Base URL of the Authentik instance that issues this cluster's tokens, with no trailing slash — what token minting uses as the token endpoint's base. No request sends it: it is the environment's record of *which* IdP its tokens come from, so `bruno-matrix` can mint against the right one without a flag. |
| `authToken` | Bearer token for the `http-jwt` request: audience, `groups` and the required `fixture:read` scope all correct. Empty means "send the request unauthenticated". |
| `authTokenNoScope` | Bearer token for the `http-jwt-no-scope` request: audience and `groups` correct, but without the function's required `fixture:read` scope. Empty skips that request. |
| `authTokenNoGroups` | Bearer token for the `http-jwt-no-groups` request: the required `fixture:read` scope present, but minted without the `profile` scope, so it carries no `groups` claim at all. Empty skips that request. |
| `authTokenWrongAudience` | Bearer token for the `http-jwt-wrong-audience` request: a real Authentik token issued by a different provider, so its `aud` is not accepted. Empty skips that request. |
| `authTokenJwtHello` | Bearer token for the `jwt-hello` request: audience `jwt-hello-fixture`, `groups` and the required `fixture:read` scope all correct. Empty means "send the request unauthenticated". |
| `authTokenJwtHelloNoScope` | Bearer token for the `jwt-hello-no-scope` request: audience and `groups` correct, but without the function's required `fixture:read` scope. Empty skips that request. |
| `authTokenJwtHelloNoGroups` | Bearer token for the `jwt-hello-no-groups` request: the required `fixture:read` scope present, but minted without the `profile` scope, so it carries no `groups` claim at all. Empty skips that request. |
| `authTokenJwtHelloWrongAudience` | Bearer token for the `jwt-hello-wrong-audience` request: a token issued by a different provider (the same wrong-audience provider the `http-jwt` case uses), so its `aud` is not `jwt-hello-fixture`. Empty skips that request. |
| `hostHeader<Fixture>` | Value sent as the `Host` header for that fixture's request. The edge gateway routes on the `Host` header (see `../../IMPLEMENTERS.md`, "Routing: why miura publishes none"), so for a fixture with an HTTP trigger it is the function's own hostname — `<name>.<domain>`, where `<domain>` is the installation's `--default-domain` (`minimal.api.staging-cluster-lb.lan` on staging) — not the gateway's. A funcrepo-generated function additionally gets the labels its directory path contributes: `hola` lives at `functions/api/hola`, so its host is `hola.api.` + the whole domain `api.staging-cluster-lb.lan` → `hola.api.api.staging-cluster-lb.lan` (see `../../docs/funcrepo.md`, "Hostnames"). For `Schedule`, `Events`, `EventsAndSchedule`, `EventsSink` and `CronSink` it is the Service's cluster-local hostname instead, `<name>.<namespace>.svc.cluster.local`, matching the `Host` the mesh-mode `VirtualService` net-istio generates expects. |
| `functionPath<Fixture>` | Path appended to `baseUrl` for that fixture's request. |

`<Fixture>` is one of `Minimal`, `Schedule`, `Events`, `EventsAndSchedule`,
`HttpJwt`, `Hello`, `Override`, `Hola`, `EventsSink`, `CronSink` and `JwtHello` —
one host/path pair per fixture (the claim-level variants reuse their function's
pair). Tokens are not part of that pairing: each of the eight tokens belongs to
exactly one request (the same function, a different claim set per token — see
"What each request asserts"). Counting everything, every environment file
declares thirty-three names: `baseUrl`, `internalUrl`, `authentikUrl`, the eight
tokens, and twenty-two `hostHeader<Fixture>`/`functionPath<Fixture>` values.

Host and path are per fixture rather than one shared `hostHeader` and
`functionPath` because each `Function` is its own Knative `Service` with its
own URL, and (for those with `triggers.http`) its own `VirtualService`
host: one environment can address all eleven functions at once.

The committed environments carry the non-secret routing values for the
environment they name — `staging.bru` points `baseUrl` at the staging cluster's
dedicated miura gateway (master-stack's `miura-gateway`, on its own
load-balancer address), `authentikUrl` at that cluster's Authentik
(`https://iam.staging-cluster-lb.lan`), and leaves `internalUrl` empty so
`bruno-matrix` provisions the internal hop — so a fresh clone can run against
that cluster without editing anything. The `hostHeader<Fixture>` values are
split to match: the externally routed requests (`minimal`, `http-jwt`, `hello`,
`override`, `hola`, `jwt-hello`) name the hosts under `api.staging-cluster-lb.lan`
that miura serves — including `hola`'s doubled `api.api` label, which is exactly
what deriving its hostname from its `functions/api/hola` path produces — while
the five cluster-local ones name `<name>.miura-dev.svc.cluster.local` (`miura-dev`
is the namespace the fixtures are installed in). An environment for somewhere else (a
different cluster, a port-forward) is a copy with different values; what one
looks like (values are illustrative — the hosts and the gateway address are
placeholders):

```
vars {
  baseUrl: https://gateway.example.internal
  internalUrl:
  authentikUrl: https://iam.example.internal
  authToken:
  authTokenNoScope:
  authTokenNoGroups:
  authTokenWrongAudience:
  authTokenJwtHello:
  authTokenJwtHelloNoScope:
  authTokenJwtHelloNoGroups:
  authTokenJwtHelloWrongAudience:
  hostHeaderMinimal: minimal.example.internal
  functionPathMinimal:
  hostHeaderSchedule: schedule.functions.example.svc.cluster.local
  functionPathSchedule:
  hostHeaderEvents: events.functions.example.svc.cluster.local
  functionPathEvents:
  hostHeaderEventsAndSchedule: events-and-schedule.functions.example.svc.cluster.local
  functionPathEventsAndSchedule:
  hostHeaderHttpJwt: http-jwt.example.internal
  functionPathHttpJwt:
  hostHeaderHello: hello.example.internal
  functionPathHello:
  hostHeaderOverride: override.example.internal
  functionPathOverride:
  hostHeaderHola: hola.api.example.internal
  functionPathHola:
  hostHeaderEventsSink: events-sink.functions.example.svc.cluster.local
  functionPathEventsSink:
  hostHeaderCronSink: cron-sink.functions.example.svc.cluster.local
  functionPathCronSink:
  hostHeaderJwtHello: jwt-hello.example.internal
  functionPathJwtHello:
}
```

The `functionPath<Fixture>` values are empty because routing is by the `Host`
header alone: the request URL is `{{baseUrl}}/{{functionPath<Fixture>}}`, so
an empty path is the single `/` at the gateway root, which the
`VirtualService` for that host matches. Only fill in a path if something in
front of the gateway needs one. The five cluster-local requests build the same
URL shape from `internalUrl` (`{{internalUrl}}/`) and have no per-fixture path
at all — the `Host` header is the whole routing decision there too.

## Adding an environment

1. Copy `environments/staging.bru` to `environments/<name>.bru`.
2. Change values only — point `baseUrl` at that cluster's gateway and
   `authentikUrl` at that cluster's Authentik, leave `internalUrl` empty so
   `bruno-matrix` provisions the cluster-local hop (or set it to your own
   endpoint and manage it yourself), and leave the eight token
   variables empty — but put credentials in `<name>-private.bru` (see
   "Credentials"). Do not add, rename or drop variables, and never edit a file
   under `fixtures/`.
3. Select it with `bru run --env <name>`, or as the active environment in
   the GUI's environment selector.

`environments/local.bru` is the deliberate exception to "committed values
work as they are": its `baseUrl` is empty, because "local" means whatever
the operator points a port-forward at, and there is no single right guess — and
its `authentikUrl` is empty for the same reason, since which Authentik issues the
tokens depends on the cluster being pointed at (`bruno-matrix` asks for
`--authentik-url` when it is empty). Its `internalUrl` is empty like `staging`'s,
so `bruno-matrix` still provisions the cluster-local hop; fill it in (locally or
in a `local-private.bru`) only if you want to bring your own. Its
`hostHeader<Fixture>` values are the same function hosts as `staging`.

## Credentials

Routing values are not secrets, and the committed environment files hold
them so a fresh clone works with no local edit: `baseUrl`, `internalUrl`,
`authentikUrl`, `hostHeader<Fixture>` and `functionPath<Fixture>` are shared across
machines and are expected in git.

Credentials are different. `authToken`, `authTokenNoScope`, `authTokenNoGroups`,
`authTokenWrongAudience`, `authTokenJwtHello`, `authTokenJwtHelloNoScope`,
`authTokenJwtHelloNoGroups` and `authTokenJwtHelloWrongAudience` are empty in
every committed file and must stay that way; real values belong in

- `environments/<name>-private.bru` — ignored by
  [`.gitignore`](.gitignore), so a local copy with real values never shows up
  in `git status`; or
- the GUI's own environment, if you would rather keep it out of the tree
  entirely.

Leaving `authToken` empty in the committed files is not an accident: it is
the unauthenticated case the `http-jwt` request asserts (answered `403` by the
`DENY` policy — see below). The other seven token variables have no meaning when
empty — those requests simply skip their assertion.

## What each request asserts

| Request | Fixture function | Expected |
| --- | --- | --- |
| `minimal` | `cmd/hello` | `200` |
| `http-jwt` | `cmd/hello` | `403` with an empty `authToken`, `200` with one |
| `http-jwt-no-scope` | `cmd/hello` | `403` with an `authTokenNoScope` that lacks the required `fixture:read` scope; skipped when empty |
| `http-jwt-wrong-audience` | `cmd/hello` | `401` with an `authTokenWrongAudience` issued for another audience; skipped when empty |
| `http-jwt-no-groups` | `cmd/hello` | `403` with an `authTokenNoGroups` that has no `groups` claim; skipped when empty |
| `schedule` | `cmd/cron-sink` | `204` |
| `events` | `cmd/event-sink` | `204` |
| `events-and-schedule` | `cmd/event-sink` | `204` |
| `hello` | `cmd/hello` (funcrepo `hello`) | `200` whose body contains `hello from miura` |
| `override` | `cmd/hello` (funcrepo `override`) | `200` whose body contains `hello from miura` |
| `hola` | `cmd/hello` (funcrepo `hola`, derived hostname) | `200` whose body contains `hello from miura` |
| `events-sink` | `cmd/event-sink` (funcrepo `events-sink`) | `204` |
| `cron-sink` | `cmd/cron-sink` (funcrepo `cron-sink`) | `204` |
| `jwt-hello` | `cmd/hello` (funcrepo `jwt-hello`) | `403` with an empty `authTokenJwtHello`, `200` with one |
| `jwt-hello-no-scope` | `cmd/hello` (funcrepo `jwt-hello`) | `403` with an `authTokenJwtHelloNoScope` that lacks the required `fixture:read` scope; skipped when empty |
| `jwt-hello-wrong-audience` | `cmd/hello` (funcrepo `jwt-hello`) | `401` with an `authTokenJwtHelloWrongAudience` issued for another audience; skipped when empty |
| `jwt-hello-no-groups` | `cmd/hello` (funcrepo `jwt-hello`) | `403` with an `authTokenJwtHelloNoGroups` that has no `groups` claim; skipped when empty |

The three funcrepo-built copies of `cmd/hello` (`hello`, `override`, `hola`)
assert the body as well as the status, unlike `minimal`: a `200` alone would also
be what an edge answering on its own behalf returns. `override` differs from
`hello` only in its build env (`miura-defaults.yaml` cascade) and `hola` only in
its derived hostname, so the body is what proves each generated function is
really served at its own host.

The three `http-jwt-*` requests exist because `mode: Jwt` enforcement has three
independently deniable layers and a single `200` proves none of them (see
`../../IMPLEMENTERS.md`, "JWT authentication"):

- **`authTokenWrongAudience` → `401`.** `audiences` lives on the
  `RequestAuthentication`'s `jwtRule`, so a token minted by a *different*
  provider is not a valid token at all: no principal, and the DENY policy's
  `notRequestPrincipals` rule answers `401`. Getting `403` here would mean the
  audience went unchecked and the claim rules did the rejecting instead.
- **`authTokenNoScope` → `403`.** A valid token that is short one required
  scope: there *is* a principal, so the answer is `403` from the
  `requiredScopes` DENY rule, not `401`.
- **`authTokenNoGroups` → `403`.** A token with no `groups` claim. The
  `requiredGroups` rule is expressed as `notValues`, which an *absent* claim
  satisfies (an absent claim never matches the inner matcher, so the negation
  matches and the request is denied). A token minted without the `profile`
  scope has no `groups` claim at all, so this request is what pins the
  fail-closed reading.

The four `jwt-hello*` requests repeat exactly those three cases against a second
Function whose JWT spec comes from the repository rather than a user-authored
fixture: `functions/jwt-hello/miura.yaml` declares `mode: Jwt` with audience
`jwt-hello-fixture`, the same `fixture-admins` group and the same `fixture:read`
scope, so the operator generates that edge pair through the ordinary Function
pipeline and the same three statuses must come back. A `403` where `401` is
expected (or the reverse) means the rejection moved between layers there too —
which is why each function gets its own four tokens rather than one shared set.

The status a rejection comes back with is itself meaningful, because two layers
can reject: a request carrying **no token at all** is denied by the `DENY`
policy's "no principal" rule, and the gateway answers `403 RBAC: access denied`;
a token the `RequestAuthentication` rejects (wrong audience, issuer, signature,
malformed) is an authentication failure, answered `401`. `http-jwt` asserts the
first with an empty `authToken`, `http-jwt-wrong-audience` the second — a `401`
where `403` is expected (or the reverse) means the rejection moved to the other
layer.

Each token goes out the standard way, as an `Authorization: Bearer <token>`
header, set by the request's pre-request script: the objects that validate it
attach to the dedicated miura gateway, which serves function hosts and nothing
else, so there is no custom token header to know about (see
`../../IMPLEMENTERS.md`, the decision log's "Dedicated function gateway").

Each of the four `http-jwt*` tokens has its own variable even though all four
requests address the same function through the same host and path: the difference
between them is the token's claim set, not the request, and one variable per
claim set is what lets the whole collection pass in a single `bru run`. Sharing
a variable between `http-jwt` and `http-jwt-no-groups` would not: those two want
opposite tokens (one *with* the `groups` claim, one without it), so either one
of them fails depending on which token was pasted in. The `jwt-hello*` quartet is
the same shape against another audience, and `jwt-hello-wrong-audience`
deliberately reuses `http-jwt`'s wrong-audience provider: a token that is valid
for *neither* function is what makes the `401` meaningful. Mint all eight with
`authentik-test-token` (see "Where do the tokens come from?" below).

The `204`s are not a typo: `cmd/event-sink`/`cmd/cron-sink` reply
`204 No Content` to every request (they only log the CloudEvent they were
handed), so a bare `GET` at their URL is what proves the function is served
and reachable.

`schedule`, `events`, `events-and-schedule`, `events-sink` and `cron-sink` have
no `triggers.http`, so their Knative `Service` is cluster-local (`Visibility:
ClusterLocal`) and net-istio generates no external `VirtualService` for them: no
load balancer can reach them, by design, which is why they are the only five
requests that use `internalUrl` instead of `baseUrl`. Their `Host` header is the
service's cluster-local hostname, `<name>.<namespace>.svc.cluster.local` —
`<name>.miura-dev.svc.cluster.local` for the committed values — which is the host
Knative serves them under. (`events-sink` and `cron-sink` are the two
funcrepo-generated ones; their cluster-locality comes from the manifest having no
http trigger, exactly like the user-authored three.)

That hop is **`bruno-matrix`'s job, not yours**. The internal entry point is the
`knative-local-gateway` `Service` in `istio-system` (port 8081; its `Gateway`
listens on 8081 with `hosts: *` and selects the edge pods), and when `internalUrl`
is empty — which is how both committed environments leave it — the script
provisions the hop itself: its exec-bridged forward (a listener on
`127.0.0.1:8081` whose connections are dialed from *inside* a gateway pod, see
[`bruno-matrix`'s README](../../../../../../nix/scripts/scripts/bruno-matrix/README.md),
"The cluster-local fixtures", for the mechanism and for why a plain
`kubectl port-forward` no longer passes the edge's authorization), a wait for the
port to accept, `internalUrl=http://127.0.0.1:8081` injected into the run, and a
kill on exit (an `EXIT` trap, so Ctrl-C leaves nothing behind either). Setting
`internalUrl` yourself takes the hop over: a set value is used as-is and the
script provisions nothing. The forward is needed for those five requests *only* —
`minimal`, `hello`, `override`, `hola` and the eight `http-jwt*`/`jwt-hello*`
requests route externally through `baseUrl`
and never touch it. Running `bru run` directly, without `bruno-matrix`, means
provisioning `internalUrl` yourself; left empty it makes those five requests
fail at the transport layer.

## Relationship to `test/fixtures/`

`operator-test-reconcile` (`nix/scripts`) `kubectl apply`s every regular file
under `test/fixtures/valid/` and server-side-dry-runs every file under
`test/fixtures/invalid/`. A `.bru` file anywhere under `fixtures/` would be
applied as YAML and break the loop, which is why this collection lives in
`test/api/`, a sibling of `fixtures/` that the script never looks at.

The four "heavy" fixtures (`events`, `events-and-schedule`, `http-jwt`,
`schedule`) used to live in a separate `test/fixtures/valid-but-heavy/`
directory that the script ignored, so they never reconciled. They now sit in
`test/fixtures/valid/`, which holds all five valid fixtures
(`minimal.yaml` plus these four) and is also what `../../IMPLEMENTERS.md`
already described. Nothing referenced the old path.

## Open questions

- **Where do the tokens come from?** Resolved — `authentik-test-token`
  (`nix/scripts`, see its
  [README](../../../../../../nix/scripts/scripts/authentik-test-token/README.md))
  mints one from the OAuth2 client credentials the `miura-auth` Terraform module
  writes to Vault, so the collection itself stays credential-free and no
  request drives an OIDC flow:

  ```sh
  # 200 for http-jwt: the audience, the groups claim, and the required scope
  authentik-test-token --entry http-jwt-fixture --authentik-url https://iam.example.internal \
    --scopes "openid profile fixture:read"
  # 403 for http-jwt-no-scope: groups present (profile), fixture:read absent
  authentik-test-token --entry http-jwt-fixture --authentik-url https://iam.example.internal
  # 403 for http-jwt-no-groups: fixture:read present, no profile => no groups claim
  authentik-test-token --entry http-jwt-fixture --authentik-url https://iam.example.internal \
    --scopes fixture:read
  # 401 for http-jwt-wrong-audience: any other fixture's provider
  authentik-test-token --entry <some-other-audience> --authentik-url https://iam.example.internal
  ```

  The `jwt-hello*` quartet is the same four mints against the repository-declared
  function's audience — `jwt-hello-fixture` instead of `http-jwt-fixture`, with
  the same scopes and the same wrong-audience provider for the `401`:

  ```sh
  # 200 for jwt-hello
  authentik-test-token --entry jwt-hello-fixture --authentik-url https://iam.example.internal \
    --scopes "openid profile fixture:read"
  # 403 for jwt-hello-no-scope
  authentik-test-token --entry jwt-hello-fixture --authentik-url https://iam.example.internal
  # 403 for jwt-hello-no-groups
  authentik-test-token --entry jwt-hello-fixture --authentik-url https://iam.example.internal \
    --scopes fixture:read
  # 401 for jwt-hello-wrong-audience (the same wrong-audience provider)
  authentik-test-token --entry <some-other-audience> --authentik-url https://iam.example.internal
  ```

  Feed the results to `bru run` with `--env-var authToken=<token>`
  (plus `--env-var authTokenNoScope=...`, `--env-var authTokenNoGroups=...`,
  `--env-var authTokenWrongAudience=...`, `--env-var authTokenJwtHello=...`,
  `--env-var authTokenJwtHelloNoScope=...`, `--env-var authTokenJwtHelloNoGroups=...`,
  `--env-var authTokenJwtHelloWrongAudience=...`),
  or paste them into an ignored `environments/<name>-private.bru`. Either way
  nothing token-shaped is committed; `--env-var` keeps it out of the tree at the
  cost of leaving it in shell history, which is why the private env file is the
  better home for a token you expect to reuse.

  `bruno-matrix` (see
  [its README](../../../../../../nix/scripts/scripts/bruno-matrix/README.md))
  automates exactly that: all eight mints above plus the `bru run` that consumes
  them, taking `--authentik-url` from the environment's `authentikUrl`.
- **JWT enforcement is reconciled.** `triggers.http.auth.mode: Jwt` now
  generates the `RequestAuthentication` and `DENY` `AuthorizationPolicy` for
  the Function's host (see `../../IMPLEMENTERS.md`, "JWT authentication"), so
  both `http-jwt` and the funcrepo-generated `jwt-hello` really answer `403` with
  an empty token and `200` with one that satisfies their
  `audiences`/`requiredGroups`/`requiredScopes`. That behavior depends on the operator having an effective
  issuer/JWKS pair — the Function's own `jwt.issuer`/`jwksUri`, or the
  operator-wide `--default-jwt-issuer`/`--default-jwt-jwks-uri`. Without one,
  the Function reports `AuthConfigured=False`/`IssuerMissing` and *no* auth
  object exists, so it would answer `200` unauthenticated: check that condition
  before reading a `200` as a passing JWT test.
