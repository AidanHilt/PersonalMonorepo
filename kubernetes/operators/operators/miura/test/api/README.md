# miura API collection (Bruno)

A [Bruno](https://www.usebruno.com) collection with one request per valid
`Function` fixture in [`../fixtures/valid/`](../fixtures/valid/) — `minimal`,
`schedule`, `events`, `events-and-schedule` and `http-jwt`. Each request
calls the deployed function over HTTP and asserts the status the fixture's
`ko` package (`../../functions/`) replies with.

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

Nothing runs this collection automatically: it talks to a deployed miura
installation, which is not something the Nix checks have.

## Layout

| Path | What it is |
| --- | --- |
| `bruno.json` | Collection root marker (name, type, ignore list). |
| `fixtures/` | One request per valid fixture, named after the fixture. |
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
| `baseUrl` | `scheme://host[:port]` of the endpoint fronting the functions, with no trailing slash — e.g. the Istio `Gateway` miura routes through, a port-forward, or the cluster-local Knative gateway. It carries the scheme and the port, so there is no separate scheme/port variable. |
| `authToken` | Bearer token for the `http-jwt` request. Empty means "send the request unauthenticated"; only `http-jwt` reads it. |
| `hostHeader<Fixture>` | Value sent as the `Host` header for that fixture's request. miura's `VirtualService` routes on the `Host` header (see `../../IMPLEMENTERS.md`, "VirtualService routing choice"), so this is the function's own hostname, e.g. `minimal.example.internal`, not the gateway's. |
| `functionPath<Fixture>` | Path appended to `baseUrl` for that fixture's request. |

`<Fixture>` is one of `Minimal`, `Schedule`, `Events`, `EventsAndSchedule`,
`HttpJwt` — one pair of variables per request, twelve in all, matching the
twelve names every environment file declares.

Host and path are per request rather than one shared `hostHeader` and
`functionPath` because each `Function` is its own Knative `Service` with its
own URL, and (for the two with `triggers.http`) its own `VirtualService`
host: one environment can address all five functions at once.

The committed environments carry the non-secret routing values for the
environment they name — `staging.bru` points at the staging cluster's Istio
gateway and at the function hosts miura routes there — so a fresh clone can
run against that cluster without editing anything. An environment for
somewhere else (a different cluster, a port-forward, the cluster-local
Knative gateway) is a copy with different values; what one looks like (values
are illustrative — the hosts and the gateway address are placeholders):

```
vars {
  baseUrl: https://miura.example.internal
  authToken:
  hostHeaderMinimal: minimal.example.internal
  functionPathMinimal:
  hostHeaderSchedule: schedule.apps.example.internal
  functionPathSchedule:
  hostHeaderEvents: events.apps.example.internal
  functionPathEvents:
  hostHeaderEventsAndSchedule: events-and-schedule.apps.example.internal
  functionPathEventsAndSchedule:
  hostHeaderHttpJwt: http-jwt.example.internal
  functionPathHttpJwt:
}
```

The `functionPath<Fixture>` values are empty because routing is by the `Host`
header alone: the request URL is `{{baseUrl}}/{{functionPath<Fixture>}}`, so
an empty path is the single `/` at the gateway root, which the
`VirtualService` for that host matches. Only fill in a path if something in
front of the gateway needs one.

## Adding an environment

1. Copy `environments/staging.bru` to `environments/<name>.bru`.
2. Change values only — but leave `authToken` empty and put credentials in
   `<name>-private.bru` (see "Credentials"). Do not add, rename or drop
   variables, and never edit a file under `fixtures/`.
3. Select it with `bru run --env <name>`, or as the active environment in
   the GUI's environment selector.

`environments/local.bru` is the deliberate exception to "committed values
work as they are": its `baseUrl` is empty, because "local" means whatever
the operator points a port-forward or a cluster-local gateway at, and there
is no single right guess. Fill it in locally (or in a `local-private.bru`);
its `hostHeader<Fixture>` values are the same function hosts as `staging`.

## Credentials

Routing values are not secrets, and the committed environment files hold
them so a fresh clone works with no local edit: `baseUrl`, `hostHeader<Fixture>`
and `functionPath<Fixture>` are shared across machines and are expected in
git.

Credentials are different. `authToken` is empty in every committed file and
must stay that way; real values belong in

- `environments/<name>-private.bru` — ignored by
  [`.gitignore`](.gitignore), so a local copy with real values never shows up
  in `git status`; or
- the GUI's own environment, if you would rather keep it out of the tree
  entirely.

Leaving `authToken` empty in the committed files is not an accident: it is
the unauthenticated case the `http-jwt` request asserts (see below).

## What each request asserts

| Request | Fixture function | Expected |
| --- | --- | --- |
| `minimal` | `cmd/hello` | `200` |
| `http-jwt` | `cmd/hello` | `401` with an empty `authToken`, `200` with one |
| `schedule` | `cmd/cron-sink` | `204` |
| `events` | `cmd/event-sink` | `204` |
| `events-and-schedule` | `cmd/event-sink` | `204` |

The `204`s are not a typo: `cmd/event-sink`/`cmd/cron-sink` reply
`204 No Content` to every request (they only log the CloudEvent they were
handed), so a bare `GET` at their URL is what proves the function is served
and reachable.

`schedule`, `events` and `events-and-schedule` have no `triggers.http`, so
their Knative `Service` is cluster-local and miura generates no
`VirtualService` for them: point `baseUrl` at something that reaches the
cluster's internal network (a port-forward to the cluster-local Knative
gateway is the easy one) and set `hostHeader<Fixture>` for those requests to
the service's cluster-local hostname, `<name>.<namespace>.svc.cluster.local` — the same hostname miura
itself rewrites `Host` to.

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

- **Where does `authToken` come from?** Undecided, and deliberately not
  invented here. A caller needs a JWT whose audience/groups/scopes satisfy
  the fixture's `triggers.http.auth.jwt` block (`http-jwt-fixture`,
  `fixture-admins`, `fixture:read`), issued by the Authentik provider
  Terraform owns. Whether the collection should drive an OIDC flow itself
  (client credentials, device code, browser PKCE), or just consume a token
  pasted into `authToken`, is a question for a later discussion. Until it is
  answered, `http-jwt.bru` supports only an already-issued token.
- **JWT enforcement is reconciled.** `triggers.http.auth.mode: Jwt` now
  generates the `RequestAuthentication` and `DENY` `AuthorizationPolicy` for
  the Function's host (see `../../IMPLEMENTERS.md`, "JWT authentication"), so
  the `http-jwt` function really answers `401` with an empty `authToken` and
  `200` with a token that satisfies its `audiences`/`requiredGroups`/
  `requiredScopes`. That behavior depends on the operator having an effective
  issuer/JWKS pair — the Function's own `jwt.issuer`/`jwksUri`, or the
  operator-wide `--default-jwt-issuer`/`--default-jwt-jwks-uri`. Without one,
  the Function reports `AuthConfigured=False`/`IssuerMissing` and *no* auth
  object exists, so it would answer `200` unauthenticated: check that condition
  before reading a `200` as a passing JWT test.
