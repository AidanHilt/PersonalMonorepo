# authentik-test-token

Mints an Authentik `client_credentials` access token for one miura fixture
audience and prints **only the token** on stdout, so it can be captured
straight into an environment variable:

```sh
TOKEN="$(authentik-test-token --entry http-jwt-fixture --authentik-url https://iam.example.internal \
  --scopes "openid profile fixture:read")"
```

That token is what the miura Bruno collection's `authToken` variable wants;
see
[test/api/README.md](../../../../kubernetes/operators/operators/miura/test/api/README.md)
for where each of the eight token variables goes and what status each request
asserts with it. This script does not talk to the cluster, does not write to
Vault, and is not run by any Nix check — it exists so minting a fixture token
is a command instead of a set of UI steps.

## The contract it reads

Three names, one string:

| Name | Role |
| --- | --- |
| `--entry <audience>` | The Vault KV path, the Authentik application/provider slug whose credentials it holds, and the audience the fixture's `triggers.http.auth.jwt.audiences` expects. All the same string. |

The Vault side is a single KV entry per audience on mount `miura-auth`,
path `<entry>`, with these keys:

| Key | Meaning |
| --- | --- |
| `client_id` | The Authentik provider's client ID — equal to the audience string by convention, so `aud` comes out right. |
| `client_secret` | That provider's client secret. Never echoed; passed to `curl` only. |
| `default_scopes` | Optional. The scopes to request when `--scopes` is not given, as a string (`openid,profile`) or a list. Absent means `openid profile`. |

That mount and those entries are provisioned by the `miura-auth` Terraform
module (an Authentik provider + service account + scope mappings per fixture,
with the credentials written to Vault). If the mount does not exist yet, this
script fails with a `vault read` error saying so, on purpose: it does not
create the objects itself.

## The token URL has no slug in it

The endpoint this script POSTs to is the **global** one,
`<authentik-url>/application/o/token/`, and it carries no provider slug: the
`client_id`/`client_secret` sent in the request body are what identify the
provider. That is what Authentik's machine-to-machine documentation specifies
(`grant_type=client_credentials`, the credentials as form parameters, no slug
in the token path). The per-slug form `/application/o/<entry>/token/` is
**not** used — on the Authentik build deployed on staging it answers `405`
with an empty body for a POST (live run, 2026-12-08), even though the route
resolves.

The per-slug prefix *is* correct for the other OAuth2 discovery surfaces
(`/application/o/<slug>/` issuer, `.../jwks/`, `.../authorize/`,
`.../.well-known/...`). Those are separate URLs, they are unchanged, and the
miura operator's issuer/JWKS flags and the cluster's
`RequestAuthentication` still use the per-slug form. `--entry` therefore still
names the provider — it selects the Vault entry (and so the credentials), it
just does not appear in the token URL.

## The credentials go in the form body, not a Basic header

The POST carries `grant_type=client_credentials`, `client_id`, `client_secret`
and `scope`, all urlencoded form fields in the body — the **provider-secret**
shape in Authentik's machine-to-machine docs, which is the one that matches the
`miura-auth` module: a confidential provider with an auto-issued service
account named `ak-<entry>-client_credentials`, whose
`client_id`/`client_secret` Vault holds. There is deliberately **no**
`--user`/Basic auth header: Authentik
reads a Basic header in this flow as `username:app-password`, finds no
app-password for that username, and answers `400 invalid_grant` (live staging
run, 2026-12-08 — the second stage of the first real mint, after the token URL
shape above). Authentik also supports `username:app-password` (and a
`client_assertion` JWT) as alternative M2M shapes, but the Vault entry carries
the provider's `client_id`/`client_secret` rather than app-password tokens, so
this script uses the provider-secret form.

## Usage

```sh
authentik-test-token [OPTIONS] --entry ENTRY --authentik-url URL

Options:
  -e, --entry ENTRY       Audience, Vault KV entry and Authentik application
                          slug -- all the same string (required)
  -u, --authentik-url URL Base URL of the Authentik instance, with no trailing
                          slash (default: $AUTHENTIK_URL)
  -s, --scopes SCOPES     Scopes to request, comma- or space-separated; replaces
                          the default (default: the Vault entry's
                          default_scopes, else 'openid profile')
  -h, --help              Show this help message and exit
```

The base URL is the cluster's Authentik access URL — for the staging cluster
that is the `authentik_access_url` in
[terragrunt/staging-cluster/authentik/terragrunt.hcl](../../../../terragrunt/staging-cluster/authentik/terragrunt.hcl),
reachable on the LAN. There is no default: a wrong guess would produce a
confusing DNS error instead of a usage error.

Examples:

```sh
# 200 for http-jwt: the audience, the `groups` claim (from `profile`) and the
# required `fixture:read` scope, so every rule passes.
authentik-test-token --entry http-jwt-fixture --authentik-url https://iam.example.internal \
  --scopes "openid profile fixture:read"

# 403 for http-jwt-no-scope: the default scopes give the audience and the
# `groups` claim but not `fixture:read`, so the requiredScopes rule denies it.
authentik-test-token --entry http-jwt-fixture --authentik-url https://iam.example.internal

# 403 for http-jwt-no-groups: `fixture:read` only, so no `profile` scope and no
# `groups` claim at all (the audience is still correct) -- the fail-closed DENY
# rule must still fire.
authentik-test-token --entry http-jwt-fixture --authentik-url https://iam.example.internal \
  --scopes fixture:read

# 401 for http-jwt-wrong-audience: a token from a provider whose client_id is
# some *other* audience, so the RequestAuthentication's audiences reject it
# outright.
authentik-test-token --entry some-other-audience --authentik-url https://iam.example.internal
```

Those four mints map one-to-one onto the `http-jwt` request's four collection
token variables:
`authToken` is the main mint (`--entry http-jwt-fixture --scopes "openid profile
fixture:read"`), `authTokenNoScope` the default mint (`--entry
http-jwt-fixture`, scopes from the entry's `default_scopes` in Vault),
`authTokenNoGroups` the scope-only mint (`--entry http-jwt-fixture --scopes
fixture:read`) and `authTokenWrongAudience` the mint from the other fixture's
provider (`--entry http-jwt-wrong`). The collection's `jwt-hello` request and its
three claim-level variants want the same four claim sets for the
repository-declared function's audience, so they are the same four commands with
`--entry jwt-hello-fixture` in place of `http-jwt-fixture` (and the same
wrong-audience provider for the `401`). Each variable feeds exactly one request;
see
[test/api/README.md](../../../../kubernetes/operators/operators/miura/test/api/README.md),
"What each request asserts".

## Why stdout carries only the token

Every status/diagnostic line goes to stderr, so `TOKEN="$(...)"` cannot pick
up anything but the token, and a failure cannot be mistaken for success. The
last stderr line of a successful run is an `[INFO]` line naming the entry the
token was minted for and the token URL it came from, which makes the issuing
provider part of the record — the entry, since the URL itself is provider-
agnostic.

## Failure modes

Exit is non-zero, with a message naming the step that failed, for: a missing
`--entry`/`--authentik-url` (exit 2, usage error), the `vault` read (including
the "mount not provisioned yet" case), a Vault entry without
`client_id`/`client_secret`, a transport-level `curl` failure, a non-200 token
response (the body, which is Authentik's error JSON, is included), and a
response with no `access_token` or no JSON at all.

## Prerequisites

- `vault` on `PATH`, with `VAULT_ADDR`/`VAULT_TOKEN` (or whatever other auth
  method your Vault CLI is configured with) that can read `miura-auth/*`.
- `curl` and `jq` on `PATH`.
- The `miura-auth` Terraform module applied, so the mount, entry and provider
  exist.
