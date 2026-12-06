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
3. Copy an environment (`environments/staging.bru` or
   `environments/local.bru`) and fill in the values, or use the GUI's
   environment editor — see "Configuration contract" below.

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

The committed environments are empty on purpose, so a fresh clone fails
until it is configured. What a filled-in environment looks like (values are
illustrative — the function names below are the fixture names, the hosts and
paths are placeholders):

```
vars {
  baseUrl: https://miura.example.internal
  authToken:
  hostHeaderMinimal: minimal.example.internal
  functionPathMinimal: minimal
  hostHeaderSchedule: schedule.my-namespace.svc.cluster.local
  functionPathSchedule: schedule
  hostHeaderEvents: events.my-namespace.svc.cluster.local
  functionPathEvents: events
  hostHeaderEventsAndSchedule: events-and-schedule.my-namespace.svc.cluster.local
  functionPathEventsAndSchedule: events-and-schedule
  hostHeaderHttpJwt: http-jwt.example.internal
  functionPathHttpJwt: http-jwt
}
```

## Adding an environment

1. Copy `environments/staging.bru` to `environments/<name>.bru`.
2. Change values only. Do not add, rename or drop variables, and never edit
   a file under `fixtures/`.
3. Select it with `bru run --env <name>`, or as the active environment in
   the GUI's environment selector.

## Credentials

The committed environment files hold empty placeholders and must stay that
way: `authToken` in particular is a credential. Real values belong in

- `environments/<name>-private.bru` — ignored by
  [`.gitignore`](.gitignore), so a local copy with real values never shows up
  in `git status`; or
- the GUI's own environment, if you would rather keep it out of the tree
  entirely.

Leaving `authToken` empty is not an accident in either case: it is the
unauthenticated case the `http-jwt` request asserts (see below).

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
- **JWT enforcement is not reconciled yet.** The `Function` API accepts
  `triggers.http.auth.mode: Jwt`, but this implementation round does not
  generate the `RequestAuthentication`/`AuthorizationPolicy` for it (see
  `../../IMPLEMENTERS.md`, "Scope of this round"). Today the `http-jwt`
  function therefore answers `200` even with an empty `authToken`, so that
  request fails until the auth half of the reconciler lands. The assertion
  encodes the intended behavior, not today's.
