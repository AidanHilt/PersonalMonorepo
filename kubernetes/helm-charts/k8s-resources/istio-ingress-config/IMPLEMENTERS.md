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
`jellyfin`, `immich`, …) plus three chart-wide settings that are *not* ingress
entries — the `hostnames` list, `internalPodCIDRs` and `internalNodeCIDRs` (see
["AuthorizationPolicy layering"](#authorizationpolicy-layering)). Every template
that ranges over `.Values` names all three in its skip guard (`main.yaml`,
`auth.yaml`, and three loops in `multihost.yaml`), so a fourth chart-wide setting
has to be added to all five or those loops will treat it as an ingress and fail
to render — the loop bodies assume a map. `master-stack` renders it as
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
| `templates/multihost.yaml` | the one `internal-gateway` `Gateway` (port-80 union server plus one 443 server per root hostname), one aggregated `Issuer`/`Certificate` per root hostname, plus one `VirtualService` per hostname per ingress — and, when `main.yaml` will not, the `cert-issuer` ServiceAccount/Role/RoleBinding in `istio-system` | `enabled && destinationSvc && multiHost` (identity trio: see Gotchas) |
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
  ingress binds all of its VirtualServices to that single Gateway, and this
  file mints its own certificates for it — one aggregated
  `Issuer`/`Certificate` per *root* hostname rather than `main.yaml`'s one per
  FQDN (see "HTTPS: one aggregated certificate per root hostname").

The `multiHost` split is implemented by the same expression in `main.yaml`
and `auth.yaml`:

```gotemplate
{{- $create := not (hasKey $ingress "multiHost" | ternary $ingress.multiHost false) }}
```

In `main.yaml` it hides the whole body, so an ingress with `multiHost: true`
gets **no** certs and **no** per-hostname Gateway from that file. In `auth.yaml`
it now only selects the *path-scoped* variant of the `ALLOW` policy (see
Gotchas) — `multiHost` ingresses do get policies there. Anything the cert/gateway
side needs has to be provided by `multihost.yaml` — which is how the missing
Gateway was fixed (see below), and now also how the certificates behind its 443
servers are minted.

## AuthorizationPolicy layering

`auth-static.yaml` renders the three namespace-wide policies that set the mesh's
baseline — `explicit-deny-all` (`spec: {}`, nothing allowed until an `ALLOW`
matches), `allow-intra-cluster` (the in-cluster `ALLOW`) and
`allow-cluster-local` (the ClusterLocal host `ALLOW`, see
["`allow-cluster-local`"](#allow-cluster-local-the-clusterlocal-admit-path)) —
plus the authentik outpost policies. They live in `istio-system` because that is
the mesh's **root namespace**, so a selector-less policy there is enforced
cluster-wide, not just on this namespace's workloads (`allow-cluster-local` is
the one exception: it selects the shared edge). Everything else this chart
renders (`auth.yaml`'s per-ingress `ALLOW`/`CUSTOM` policies, and the
per-hostname outpost pair in the same file) is the per-host layer stacked on top
of those.

`allow-intra-cluster` therefore carries a **two-tier source rule — mesh identity
OR in-cluster CIDR** — in a single `rules` entry, so the two are OR'd:

1. `from[0].source.principals: ["cluster.local/*"]` — any mTLS-authenticated
   mesh workload.
2. `from[1].source.ipBlocks` — the cluster's pod CIDRs, from
   `.Values.internalPodCIDRs` (default `10.244.0.0/16`, the kind/kubeadm pod
   CIDR; a cluster whose pod network differs overrides it through
   `configuration.enabled: true` on `master-stack`'s `ingress-config`
   dependentApp plus a `configuration-data/<cluster>/ingress-config.yaml` —
   `staging-cluster` is the worked example, see "The pod CIDR is per cluster").

Tier 2 exists because tier 1 alone silently drops every caller with no sidecar,
and therefore no SPIFFE identity. That assumption broke when the Knative control
plane stopped being injected (2026-12-06 — see the sidecar-injection gotcha in
[helm-charts/IMPLEMENTERS.md](../../IMPLEMENTERS.md)): activator, autoscaler and
`net-istio-*` have no identity, so the revision pods' inbound sidecars answered
their probes `403 RBAC: access denied` and the probes hung in flight. Confirmed
live 2026-12-12 on a revision pod: the activator logged
`Failed probing pods ... got 403`, net-istio's ingress probes failed the same way
(the ingress never went Ready), and `curl 127.0.0.1:8012` returned 200 from
*inside* the pod while `curl <podIP>:8012` through the sidecar returned exactly
`403 RBAC: access denied`.

Tier 2 does not widen the edge: an external client's source IP is outside the
pod CIDR, so it still has to match a per-host `ALLOW` policy
(`<ingress>-ingress-istio` from `auth.yaml`, which is where `hosts:`/`paths:`
narrowing lives) and remains deny-by-default. Two consequences worth knowing:

- Anything that *adds* un-injected in-cluster callers is a values change here
  (`internalPodCIDRs`), not a policy rewrite — the failure mode otherwise is
  `403`s that look like broken networking.
- An empty/omitted `internalPodCIDRs` drops the tier entirely rather than
  rendering `source: {}`, which Istio reads as *match every source* — i.e. it
  would allow the whole cluster through every sidecar. The `with` guard in the
  template is what prevents that.

### The pod CIDR is per cluster, and staging overrides it

The chart default (`10.244.0.0/16`) is the kind/kubeadm pod network. Staging runs
Calico with an explicitly configured `default-ipv4-ippool` of `10.42.0.0/16`, so
`.Values.internalPodCIDRs` is `10.42.0.0/16` there — set in
`kubernetes/argocd/configuration-data/staging-cluster/ingress-config.yaml`, wired
in by `configuration.enabled: true` on that cluster's `ingress-config`
dependentApp. A node's own `spec.podCIDR` (`10.42.0.0/24`) is a slice of that
pool, so it is not a usable stand-in: a pod outside the node's slice is still
in-cluster and still needs admitting.

The live caller this tier exists for is the same class as the Knative control
plane above, not an external client: the PingSource adapter that delivers the
`restore-scanner` function's tick is un-injected, so its POST to the revision's
sidecar is source-IP-matched and nothing else. With the chart default it is
`403 RBAC: access denied`, and the only symptom is a `restore-mappings`
ConfigMap that never changes.

### Verifying the rendered policies

`helm lint` covers only the chart's own `values.yaml`, so a per-cluster override
has to be checked by rendering it. From the repository root (the dependency on
`lib/k8s-resources-common` has to be resolved first):

```sh
chart=kubernetes/helm-charts/k8s-resources/istio-ingress-config
helm dependency build "$chart"

# The two source-scoped policies, with staging's override applied.
helm template ingress-config "$chart" --set authentik.enabled=true \
  -f kubernetes/argocd/configuration-data/staging-cluster/ingress-config.yaml |
  grep -A 14 -E 'name: (allow-intra-cluster|allow-cluster-local)$'

# The same chart defaults, for contrast (10.244.0.0/16).
helm template ingress-config "$chart" --set authentik.enabled=true |
  grep -A 14 'name: allow-intra-cluster$'

# An empty list must drop the tier, never render `source: {}`.
helm template ingress-config "$chart" --set authentik.enabled=true \
  --set-json 'internalPodCIDRs=[]' |
  grep -A 8 'name: allow-intra-cluster$'
```

The last one is the load-bearing check: `source: {}` is Istio's *match every
source*, so a rendered `- source:` with nothing under it is a chart-wide
allow-all rather than an empty tier. `auth-static.yaml`'s three `with` guards
are what keep that from being reachable.

### `allow-cluster-local`: the ClusterLocal admit path

`allow-intra-cluster` admits *callers*, not hosts — its rules carry no `to` —
so it does not give the shared edge an inbound path to a particular hostname.
That is invisible for every published app (each has its own per-host `ALLOW`
in `auth.yaml`), but a ClusterLocal Knative Service has none: net-istio
publishes no VirtualService for `Visibility: ClusterLocal`, so no per-host
policy exists and no load balancer can reach it at all — `explicit-deny-all`
answers `403` before net-istio's local route ever forwards anything.
`auth-static.yaml` therefore renders a third policy, `allow-cluster-local`, in
`istio-system`:

- **Selector.** `matchLabels: {app: istio-gateway}`, i.e. the shared edge — the
  same key every other policy here uses, and deliberately not `istio` (that key
  is single-valued and pinned to Knative's `ingressgateway`; see
  [`master-stack/values.yaml`](../master-stack/values.yaml)).
- **`to`.** One operation with `hosts: ["*.svc.cluster.local"]`.
- **`from`.** The same three-tier source rule as `allow-intra-cluster`, in one
  rule so the tiers are OR'd: `principals: [cluster.local/*]`, then
  `.Values.internalPodCIDRs` and `.Values.internalNodeCIDRs` as `ipBlocks`, each
  behind its own `with` guard (an empty list drops that tier instead of
  rendering `source: {}`, which Istio reads as *match every source*).

The hosts wildcard is not host-per-Service on purpose: ClusterLocal hostnames
churn with every miura fixture (`<name>.<ns>.svc.cluster.local` per Knative
Service), so an explicit list would mean editing this chart per function. The
policy is additive — folding the host clause into `allow-intra-cluster` instead
would narrow that policy's existing hostless semantics, which other callers
depend on.

The node-IP tier is the one that actually fires for the documented consumer,
`bruno-matrix`'s `internalUrl` hop (see
[its README, "The cluster-local fixtures"](../../../../nix/scripts/scripts/bruno-matrix/README.md)):
`kubectl port-forward svc/knative-local-gateway -n istio-system 8081:80`. The
TCP connection envoy terminates there comes from the kubelet, not a client —
the gateway pods are not sidecar-managed, so there is no SPIFFE identity to
match — and its source address is the node's (`172.20.0.2` on staging), outside
the pod CIDR (`10.42.0.0/16` on staging; see "The pod CIDR is per cluster"
above). Live evidence, staging 2026-12-08: the `0.0.0.0_8081` listener's
envoy reported `rbac.denied: 3`, exactly the three ClusterLocal fixtures
(`schedule`, `events`, `events-and-schedule`).

Tradeoff, accepted deliberately: source-scoping keeps crafted-`Host` requests
off the LAN without exposing a wildcard host rule to it, but the node CIDR has
to be maintained per cluster — a different node network overrides
`internalNodeCIDRs` in that cluster's `ingress-config.yaml` (the same mechanism
`internalPodCIDRs` uses), and DHCP node-IP drift silently re-breaks this path
as `403`s rather than as an error. Overriding it means enabling `configuration`
on `master-stack`'s `ingress-config` dependentApp and adding
`configuration-data/<cluster>/ingress-config.yaml`.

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
- **Hosts.** Computed once in the pass that feeds the VirtualServices, into
  three dicts: `$ingressHosts` (per ingress), `$gatewayHosts` (the union, which
  backs the port-80 server) and `$rootHosts` (the same hosts grouped by root
  hostname, which back the 443 servers and certificates). The Gateway's
  `hosts:`, the Certificates' `dnsNames:` and the VirtualServices' `hosts:`
  therefore cannot drift apart. A subdomain-qualified ingress cannot serve a
  bare IP hostname, so IPs are dropped for those.
- **Port 80 and 443.** One plaintext server serves the whole union of hosts;
  each root additionally gets a 443 server with its own `credentialName`. See
  "HTTPS: one aggregated certificate per root hostname" below.
- **Rendered only when used.** An `enabled: false` `multiHost` ingress
  contributes neither hosts, certificates nor a Gateway — the file does not
  leave a dead object behind when the feature is off.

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

### HTTPS: one aggregated certificate per root hostname

`main.yaml`'s `Issuer`/`Certificate` blocks are behind the `$create` guard, so
the `multiHost` path mints its own — but **aggregated per root**, not per FQDN:
one `Issuer`/`Certificate` pair covers every `multiHost` FQDN under a root, and
the Gateway exposes one 443 server per root. Reusing `main.yaml`'s
`shared-<root>-tls` Secret was rejected: it only exists when some
non-`multiHost`, subdomain-less ingress happens to be enabled for the same root
hostname, which is incidental, not guaranteed.

- **Grouping.** `$rootHosts` (built alongside `$gatewayHosts`, in the same
  single computation site) maps `safeRoot` → the *set* of `multiHost` FQDNs
  under that root. The Certificate's `dnsNames`, the 443 server's `hosts` and
  the VirtualServices' `hosts` all read from it, so SANs and Gateway hosts
  cannot drift. The port-80 server still serves the plain union of every host.
- **Names.** `multihost-<safeRoot>` for the Certificate (and its
  `secretName`/`credentialName`, `multihost-<safeRoot>-tls`),
  `multihost-<safeRoot>-issuer` for the Issuer, `https-multihost-<safeRoot>` for
  the 443 server's port name. The `multihost-` prefix keeps them distinct from
  `main.yaml`'s `shared-<safeRoot>` (subdomain-less) and
  `<ingress>-<safeRoot>` (subdomain-qualified) objects.
- **Shape.** The same Vault Issuer shape `main.yaml` uses, derived from the
  root hostname with no values inputs:
  `http://hashi-vault.vault.svc.cluster.local:8200`,
  `pki_int_<safeRoot>/sign/cert-manager`, kubernetes auth role
  `cert-manager-<safeRoot>`, `serviceAccountRef: cert-issuer`, where
  `safeRoot` is the root hostname with dots replaced by dashes.
- **Namespace.** The Issuer/Certificate live in `istio-system` beside the
  Gateway, because Istio resolves `credentialName` in the gateway workload's
  own namespace — a certificate minted in the ingress's namespace would not be
  found.
- **Bare IPs get no certificate.** An IP literal is not a valid Vault PKI
  `dNSName` (it would need `ipAddresses`, which `main.yaml` only ever borrows
  from a real certificate), so a bare-IPv4 root stays off `$rootHosts` and is
  served plaintext by the port-80 server only. The IP hostnames a
  subdomain-qualified ingress drops entirely are unaffected by this.
- **Renewal blast radius.** One issuance per root means one renewal re-issues
  every `multiHost` FQDN under that root at once. Accepted: the only such family
  today (`homepage`) is a stable, low-churn set of names under a single root.

## The `homepage` / `homepage-config` flow

`homepage` is the only `multiHost: true` entry. Because its links embed the
hostname, it runs as one release *per hostname*, which is why
`master-stack/templates/multihost.yaml` (not `main.yaml`) renders it and its
`homepage-config` dependentApp. It is also the only consumer of the aggregated
per-root certificates: `multihost-<safeRoot>-tls` covers every hostname
`homepage` releases an instance for, so TLS needs no per-ingress opt-in.

That has two consequences for how the VirtualService is built:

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
- Add a `multiHost: true` ingress: it automatically gets the aggregated per-root
  `Issuer`/`Certificate` and its root's 443 server from `multihost.yaml`, but no
  per-hostname Gateway and no `AuthorizationPolicy` — see Gotchas.
- `helm lint` is the only check. Its dependency on `lib/k8s-resources-common`
  must be resolved first (`helm dependency build .`); without that, linting
  fails on the undefined `common.mergeGroupOverrides`.

## Gotchas

- **`multiHost` hosts get an `ALLOW` policy, but never the path-scoped one.**
  `auth.yaml` renders `<ingress>-ingress-istio` for every enabled ingress with a
  `destinationSvc`, `multiHost` ones included, and its `hosts` are computed the
  same way `multihost.yaml` computes them, so `auth-static.yaml`'s namespace-wide
  `explicit-deny-all` in `istio-system` does not 403 them. The `$create` guard
  still gates the `paths:` block, so `multiHost` `ALLOW` policies are host-only
  and cannot be narrowed by path — the price of one virtual host carrying every
  hostname of its family. (An earlier revision of this file claimed these
  ingresses had no policy at all and would 403; that predates the current
  `auth.yaml`.) The authentik `CUSTOM` policy is gated on
  `auth.proxy.enabled` like everywhere else, so a `multiHost` app that wants
  SSO has to opt in.
- **`multiHost` entries bypass `k8s-resources-common`.** `multihost.yaml` reads
  a `multiHost` ingress's own values directly (`$ingress.enabled`,
  `$ingress.prefixes`, …) and never calls
  `common.isItemEnabled`/`common.mergeGroupOverrides` for *it*, unlike
  `main.yaml`/`auth.yaml`. So a `multiHost` ingress cannot be enabled through a
  `groupName` and group-level overrides do not apply to it. Nothing needs
  either today (`homepage` is the only such entry), but adopting `multiHost`
  for a grouped app would silently drop them. (The one place this file does call
  those helpers is the cert-issuer predicate, which evaluates the other,
  non-`multiHost` ingresses — see the identity gotcha below.)
- **Server settings are shared per port.** All `multiHost` ingresses land on
  one port-80 server with a single combined `hosts` list; TLS is the one
  setting that is split out, into one 443 server per *root* hostname. Per-host
  redirects or per-host TLS modes still cannot be expressed without splitting
  further.
- **Who renders `istio-system`'s `cert-issuer` identity is a computed, cross-template
  predicate.** `multihost.yaml`'s Issuers authenticate as the `cert-issuer`
  ServiceAccount, which needs the `cert-manager-token-request` Role/RoleBinding
  that lets cert-manager mint tokens for it. `main.yaml` renders that trio only
  for the namespaces of its own (non-`multiHost`) ingresses — a cluster whose
  only istio ingresses were `multiHost` ones would have no identity to
  authenticate as and never get a certificate. So `multihost.yaml` renders the
  trio for `istio-system` itself, but **only when `main.yaml` would not**: it
  first computes `$standardCertIssuerNamespaces`, the set of namespaces that have
  at least one enabled, `destinationSvc`-bearing, non-`multiHost` ingress (the
  same `$enabled` / `$create` / `destinationSvc` guard and
  `namespace | default "istio-system"` resolution `main.yaml` uses), and emits
  the trio only if `istio-system` is not in it (and at least one non-IP root
  hostname exists). The two templates cannot coordinate, so the predicate *is*
  the coordination: exactly one of them renders the trio in any values state, so
  the release never carries duplicate objects. If `main.yaml`'s guard or
  namespace resolution changes, that predicate has to change with it.
- **`hostname` values are shared with the VirtualService.** Both sides come from
  `$ingressHosts`, so changing the hostname computation changes the Gateway and
  the VirtualService together — but also changes the VS *name* (`safeHostname`)
  and the rewritten destination service name, which is how per-hostname
  releases are addressed.
- **`main.yaml`'s `shared-*` objects are per root hostname.** They exist only
  for subdomain-less ingresses, so “some ingress serves that host” is not a
  guarantee that `shared-<root>-tls` or `shared-<root>-gateway` exists. The
  `multiHost` path does not rely on them: its own `multihost-<safeRoot>-tls`
  exists for every root that has at least one enabled `multiHost` ingress.
