# istio-ingress-config — Implementers

The Istio `Gateway`/`VirtualService` (and `AuthorizationPolicy`) objects that
publish cluster apps through the single istio ingress workload, minted from the
cluster's `hostnames` list.

See the [root IMPLEMENTERS.md](../../../../IMPLEMENTERS.md) for the repo-wide
convention, and
[kubernetes/helm-charts/IMPLEMENTERS.md](../../IMPLEMENTERS.md) for the shared
chart conventions.

## Overview

The chart is driven by one `values.yaml` entry per published app (`argocd`,
`jellyfin`, `immich`, …) plus the `hostnames` list. `master-stack` renders it as
its `istio` dependentApp `ingress-config` with `followMasterConfig: true` (see
[`master-stack/values.yaml`](../master-stack/values.yaml)), which expands to
`common.generateEnabledValues` from
[`master-stack/templates/_helpers.tpl`](../master-stack/templates/_helpers.tpl):
it passes `hostnames` through unchanged and writes `enabled: <flag>` for every
master-config app that declares a `destinationNamespace`. So per-app *routing*
detail (`prefixes`, `subdomain`, `destinationSvc`, `destinationPort`, `rewrite`,
`headers`) comes from this chart's `values.yaml`, while *which* apps are on comes
from the cluster's `master-stack.yaml`. (`master-stack/templates/multihost.yaml`
has its own inline copy of the same idea that narrows `hostnames` to one
hostname — that one feeds the per-hostname `homepage`/`homepage-config` apps,
not this chart.)

| File | Renders | Gated on |
| --- | --- | --- |
| `templates/main.yaml` | per-hostname `Issuer`/`Certificate` (Vault PKI), shared or per-ingress `Gateway`s, one `VirtualService` per hostname, plus the `cert-issuer` ServiceAccount/Role/RoleBinding per namespace | `enabled && destinationSvc && !multiHost` |
| `templates/multihost.yaml` | the one `internal-gateway` `Gateway`, plus one `VirtualService` per hostname per ingress | `enabled && destinationSvc && multiHost` |
| `templates/auth.yaml` | per-ingress `AuthorizationPolicy`s (authentik `CUSTOM` policy and an `ALLOW` policy) | `enabled && destinationSvc && !multiHost`, authentik policies need `authentik.enabled` too |
| `templates/auth-static.yaml` | the namespace-wide deny-all/intra-cluster `ALLOW` policies and the authentik outpost policies | `authentik.enabled` only |

### Two gateway-rendering templates

`main.yaml` and `multihost.yaml` are two different Gateway layouts, selected
per ingress by the `multiHost` key, and they share no code:

- **`main.yaml` — per-hostname gateways.** Each ingress gets a Gateway named
  `<ingress>-<host>`-ish (`shared-<host>-gateway` when it has no `subdomain`, so
  every ingress asking for the bare root hostname shares one). Each Gateway
  carries exactly one hostname, and `cert-manager` + Vault PKI
  (`Issuer`/`Certificate` in the same file) produce the `credentialName` its
  HTTPS server references.
- **`multihost.yaml` — one shared `internal-gateway`.** Every `multiHost`
  ingress binds all of its VirtualServices to that single Gateway.

The `multiHost` split is implemented the same way in `main.yaml` and
`auth.yaml`:

```gotemplate
{{- $create := not (hasKey $ingress "multiHost" | ternary $ingress.multiHost false) }}
```

i.e. an ingress with `multiHost: true` gets **no** certs, **no** per-hostname
Gateway and **no** `AuthorizationPolicy` from those two files. Anything such an
ingress needs has to be provided by `multihost.yaml`, which is exactly the bug
described below.

## `internal-gateway`

`templates/multihost.yaml` renders a single `Gateway` named `internal-gateway`
in `istio-system`, and every VirtualService it renders binds to it. Nothing
else in the repository defines that Gateway, so this template has to.

- **Why here.** `multiHost` ingresses are invisible to `main.yaml` (see the
  `$create` guard above), so their gateways cannot live there without moving
  gateway creation across files. The binding site is this file, so the object
  is defined here.
- **Selector.** `app: istio-gateway` — the same selector `main.yaml`'s Gateways
  and the `AuthorizationPolicy`s use, and deliberately not `istio: ...`; see the
  rationale comment at the `istio-gateway` dependentApp in
  [`master-stack/values.yaml`](../master-stack/values.yaml) (that label key is
  single-valued and is pinned to Knative's `ingressgateway`).
- **Hosts.** The union of the hostnames of every enabled `multiHost` ingress,
  computed once in the same pass that feeds the VirtualServices
  (`$ingressHosts`/`$gatewayHosts`), so the Gateway's `hosts:` and the
  VirtualServices' `hosts:` cannot drift apart. A subdomain-qualified ingress
  cannot serve a bare IP hostname, so IPs are dropped for those.
- **Rendered only when used.** An `enabled: false` `multiHost` ingress
  contributes neither hosts nor a Gateway — the file does not leave a dead
  object behind when the feature is off.
- **HTTP only.** The Gateway serves port 80 and nothing else: this template
  mints no certificates, so there is no `credentialName` an HTTPS server could
  name. See "HTTPS is not wired" below.

### The 2026-12-06 discovery

Before this, `multihost.yaml` hard-coded `gateways: [internal-gateway]` on every
VirtualService it rendered while no `Gateway` of that name existed anywhere in
the repository (nor in the cluster it was checked against). Istio accepts such
a binding silently: the VirtualService is valid, is programmed, and matches no
workload, so traffic to those hosts dies with nothing reporting an error. It
was assumed dormant because this chart's `values.yaml` leaves `homepage`
disabled — but the per-cluster values files
(`kubernetes/argocd/configuration-data/*/master-stack.yaml`) enable `homepage`
for `prod-cluster` and `external-user-1-cluster`, and `followMasterConfig`
carries that flag into this chart, so on those clusters it was live, not
latent. (Both of those files also pin `gitRevision` to a feature branch, so
what they actually rendered depends on that branch's state.) Fix: render the
missing Gateway here rather than rebinding `multiHost` VirtualServices to
`main.yaml`'s per-hostname gateways (which do not exist for them — see above).

### HTTPS is not wired

The Gateway is HTTP-only on purpose. The `multiHost` path has no cert issuance
at all: `main.yaml`'s `Issuer`/`Certificate` blocks are behind the `$create`
guard, and reproducing them here would mean duplicating Vault path/role
derivation per hostname *and* per `subdomain`. Reusing `main.yaml`'s
`shared-<host>-tls` Secret is not safe either — it only exists when some
non-`multiHost`, subdomain-less ingress happens to be enabled for the same root
hostname, which is incidental, not guaranteed. So `multiHost` routes are
plaintext HTTP today; adding HTTPS/mTLS to them is an open design decision, not
an oversight (deliberately not guessed at: a `credentialName` pointing at a
Secret that may not exist is the same class of dangling reference this
IMPLEMENTERS.md exists to document).

## The `homepage` / `homepage-config` flow

`homepage` is the only `multiHost: true` entry. Because its links embed the
hostname, it runs as one release *per hostname*, which is why
`master-stack/templates/multihost.yaml` (not `main.yaml`) renders it and its
`homepage-config` dependentApp. That has two consequences for this chart:

- The VirtualService for a `multiHost` ingress does **not** route to
  `destinationSvc` verbatim; it rewrites the name to
  `<svc>-<hostname-with-dashes>.<namespace>.svc.cluster.local`
  (`homepage` + `homepage-<host>.misc.svc.cluster.local`), matching the
  per-hostname `<app>-<hostname>` release/service names.
- The per-hostname `Application` name is `<ingress>-<safeHostname>`, where
  `safeHostname` is the *root* hostname with dots replaced by dashes (not the
  subdomain-prefixed FQDN) — preserved from before this file was restructured.

## Making changes

- Publish a new app through the ingress: add an entry to `values.yaml` here
  **and** an `enabled` flag for the same key in the cluster's
  `master-stack.yaml` (that is what the `followMasterConfig` rewrite copies in).
- Add a `multiHost: true` ingress: expect no certs, no per-hostname Gateway and
  no `AuthorizationPolicy` unless you extend `multihost.yaml` — see Gotchas.
- `helm lint` is the only check. Its dependency on `lib/k8s-resources-common`
  must be resolved first (`helm dependency build .`); without that, linting
  fails on the undefined `common.mergeGroupOverrides`.

## Gotchas

- **`multiHost` ingresses get no `AuthorizationPolicy`.** `auth.yaml` skips them
  entirely (the `$create` guard), so if `authentik.enabled` is set — which turns
  on `auth-static.yaml`'s namespace-wide `explicit-deny-all` in `istio-system` —
  a `multiHost` host has no `ALLOW` policy covering it and the mesh returns 403
  even once the Gateway exists. Reasoned from the two templates, not observed
  live. Whoever wires HTTPS should wire this at the same time.
- **`multiHost` entries bypass `k8s-resources-common`.** `multihost.yaml` reads
  an ingress's own values directly (`$ingress.enabled`, `$ingress.prefixes`, …)
  and never calls `common.isItemEnabled`/`common.mergeGroupOverrides`, unlike
  `main.yaml`/`auth.yaml`. So a `multiHost` ingress cannot be enabled through a
  `groupName` and group-level overrides do not apply to it. Nothing needs
  either today (`homepage` is the only such entry), but adopting `multiHost`
  for a grouped app would silently drop them.
- **The Gateway is shared and its hosts are global.** All `multiHost` ingresses
  land on one port-80 server with a single combined `hosts` list, so per-host
  server settings (TLS, per-host redirects) cannot be expressed without
  splitting it into per-host servers.
- **`hostname` values are shared with the VirtualService.** Both sides come from
  `$ingressHosts`, so changing the hostname computation changes the Gateway and
  the VirtualService together — but also changes the VS *name* (`safeHostname`)
  and the rewritten destination service name, which is how per-hostname
  releases are addressed.
- **`main.yaml`'s `shared-*` objects are per root hostname.** They exist only
  for subdomain-less ingresses, so “some ingress serves that host” is not a
  guarantee that `shared-<root>-tls` or `shared-<root>-gateway` exists.
