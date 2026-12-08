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
routing values. Two of its variables matter here:

| Variable | Used for |
| --- | --- |
| `authentikUrl` | The Authentik base URL to mint against (e.g. `https://iam.staging-cluster-lb.lan`). |
| `baseUrl` | Printed for context only, so a run that fails at the transport layer is obvious before `bru` reports it. |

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
(`204` only from the cluster's internal network) and are therefore not asserted
by an external run.

Two status semantics worth keeping straight, since they are two different
rejection layers: an absent token is denied by the `DENY` policy (`403 RBAC:
access denied`), while a token the `RequestAuthentication` rejects — wrong
audience, issuer, signature, malformed — is answered `401`. The collection
asserts both, and the README's "What each request asserts" explains why.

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
  empty until you fill it in (a port-forward, the cluster-local gateway). The
  script warns when it is empty.
