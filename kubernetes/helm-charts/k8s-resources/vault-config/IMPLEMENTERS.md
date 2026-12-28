# vault-config — Implementers

One `values.yaml` entry per credential family. For each enabled entry the chart
renders a `VaultAuth` and a `VaultStaticSecret` that sync one Vault KV-v2 secret
into a Kubernetes `Secret`, plus optional side resources (a CNPG role-password
`Secret`, a SeaweedFS credential `Secret`, a `Namespace`, a `ServiceAccount`).

See the [root IMPLEMENTERS.md](../../../../IMPLEMENTERS.md) and the shared chart
conventions in [kubernetes/helm-charts/IMPLEMENTERS.md](../../IMPLEMENTERS.md).
The Vault side of every entry — mount, KV secret, policy, Kubernetes auth role,
generated passwords — is emitted from the same entry by
[`nix/terraform/lib/vault-secret-generator.nix`](../../../../nix/terraform/lib/vault-secret-generator.nix)
(see [nix/terraform/IMPLEMENTERS.md](../../../../nix/terraform/IMPLEMENTERS.md)),
so an entry is a two-sided contract, not a chart-local file.

## What an entry renders

| Object | Gated on | Names |
| --- | --- | --- |
| `VaultAuth` | enabled, and `secretDestinationNamespace` set | `<resourceName>-auth` in `secretDestinationNamespace`; role `<resourceName>`; ServiceAccount `serviceAccount.name`, else `<resourceName>` |
| `VaultStaticSecret` | same | object and destination `<resourceName>-config-secret` (`secretName` overrides), reading `path` from `mount` |
| CNPG role password `VaultStaticSecret` | `postgresSecret: true` | `<resourceName>-postgres-user` (`postgresSecretName` overrides) in `postgresSecretNamespace` |
| SeaweedFS credential `VaultStaticSecret` | `seaweedfsSecret.enabled: true` | `<resourceName>-seaweedfs-creds`, mount `seaweedfs`, path `<resourceName>-creds` |
| `Namespace` | `createNamespace: true` | `secretDestinationNamespace` |
| `ServiceAccount` | `serviceAccount.create: true` | `serviceAccount.name` |

Defaults: `resourceName` = entry key, `mount` = `secretDestinationNamespace`,
`path` = `<resourceName>/config`.

## The CNPG role contract

`postgres-config`'s `Cluster` declares one managed role per `roles` item, and
reads that role's password from `<role>-postgres-user`
(`spec.managed.roles[].passwordSecret.name`) — a `kubernetes.io/basic-auth`
`Secret` in namespace `postgres` with keys `username` and `password`, labelled
`cnpg.io/reload` so CNPG re-reads it after every VSO sync. Until that `Secret`
exists, CNPG cannot reconcile the role.

`postgresSecret: true` is what produces it, so **the entry key (or
`postgresSecretName`) has to be the role name**:

- the entry's `data` carries `postgresUsername` (a literal, e.g. `prowlarr`) and
  `postgresPassword`, or `postgresSecretUsernameKey` / `postgresSecretPasswordKey`
  name the keys the Terraform side generates instead;
- the sync templates `username`/`password` out of those two keys and `excludes`
  them, so the `Secret` holds exactly the pair CNPG reads;
- a data key equal to `postgresPassword`, or any key carrying
  `postgresPassword: true`, is generated as an *alphanumeric* random string (the
  flag disables special characters — that is why it is also used on API keys and
  other generated secrets). A bare `{}` generates a value *with* special
  characters;
- VSO authenticates as ServiceAccount `postgres-cluster` in namespace `postgres`
  for this one object, and the Terraform side always adds that binding pair to
  the entry's auth role when `postgresSecret` is set.

`postgresSecret` must stay off for the `postgres` entry: that one is the
application superuser pair (`postgres-config-secret`, keys `username`/`password`)
read by `nix/scripts`' `psql-manager`, not a managed role.

### Role ⇄ entry audit

`postgres-config` roles against this chart's entries. All of these agree between
Helm and Terraform except where noted; "enabled by" is the flag that turns the
entry on in a cluster.

| Role | Entry | KV secret | CNPG `Secret` | Enabled by |
| --- | --- | --- | --- | --- |
| `authentik` | `authentik` | `authentik/config` | `authentik-postgres-user` | `authentik.enabled` |
| `bazarr` | `bazarr` | `bazarr/config` | `bazarr-postgres-user` | `bazarr.enabled` |
| `firefly-iii` | `firefly-iii` | `firefly-iii/config` | `firefly-iii-postgres-user` | `firefly-iii.enabled` |
| `immich` | `immich` | `immich/config` | `immich-postgres-user` | `immich.enabled` |
| `lidarr` | `lidarr` | `lidarr/config` | `lidarr-postgres-user` | `lidarr.enabled` |
| `n8n` | `n8n-config` | `n8n-config/config` | `n8n-postgres-user` | `n8n.enabled` (via `groupName`) |
| `nextcloud` | `nextcloud` | `nextcloud/config` | `nextcloud-postgres-user` | `nextcloud.enabled` |
| `paperless` | `paperless` | `paperless/config` | `paperless-postgres-user` | `paperless.enabled` |
| `prowlarr` | `prowlarr` | `prowlarr/config` | `prowlarr-postgres-user` | `prowlarr.enabled` |
| `radarr` | `radarr` | `radarr/config` | `radarr-postgres-user` | `radarr.enabled` |
| `romm` | `romm` | `romm/config` | `romm-postgres-user` | `romm.enabled` |
| `rxresu` | `rxresu` | `rxresu/config` | `rxresu-postgres-user` | `rxresu.enabled` |
| `sonarr` | `sonarr` | `sonarr/config` | `sonarr-postgres-user` | `sonarr.enabled` |
| `tandoor` | `tandoor` | `tandoor/config` | `tandoor-postgres-user` | `tandoor.enabled` |

Two entries need an override to stay on that contract:

- `n8n-config` is keyed differently from its role, so it sets `postgresSecretName:
  n8n-postgres-user` and `groupName: n8n` (the entry key and the `n8n` app name
  differ, and enablement follows the app name).
- `bazarr` publishes its username as `postgresUsername` because that is the key
  bazarr's chart reads from `<release>-config-secret`; the CNPG `Secret` is
  templated from the same key.

Every CNPG role `Secret` is created in namespace `postgres`, while each entry's
config `Secret` stays in the app's namespace — they are separate objects.

## Helm ⇄ Terraform agreement

Both sides read the same entry, but their defaults differ:

| Field | Chart default | Generator default |
| --- | --- | --- |
| `mount` | `secretDestinationNamespace` | entry key |
| `path` (KV secret name) | `<resourceName>/config` | `<key>/config` |
| auth role name | `resourceName` | entry key |
| bound service accounts | `serviceAccount.name`, else `resourceName` | `serviceAccounts`, else `[key]` |
| bound namespaces | `secretDestinationNamespace` | `namespaces`, else `[mount]` |

So `mount` has to be declared explicitly whenever it differs from
`secretDestinationNamespace`, and `namespaces`/`serviceAccounts` whenever the
chart authenticates as anything other than an entry-named ServiceAccount in the
entry-named namespace. The snake_case `namespace` / `service_account` keys some
older entries carry are documentation only — nothing reads them; the generator
reads `namespaces` and `serviceAccounts` (plural).

The `vault` module merges each cluster's `configuration-data/<cluster>/master-stack.yaml`
over this chart's `values.yaml` (`loadMergedValues`), so an enabled app name also
arrives as an entry of its own. An entry that must not follow its app name (the
`rclone-bridge` consumers, `n8n-config`) names the app in `groupName` instead of
relying on its own key.

## Enablement

Three cases, one rule on both sides (the chart's inline copy of
`common.isItemEnabled`: own `enabled`, or the `enabled` of the entry named in
`groupName`):

- **own flag** — `master-stack` mirrors each app's switch into these values
  (`common.generateEnabledValues`), so `prowlarr.enabled: true` in a cluster's
  `master-stack.yaml` enables the `prowlarr` entry, both from VSO's side and from
  the Terraform side.
- **group** — `longhorn-backup`, `postgres-backup`, `seaweedfs-remote` and
  `restore-csi` name `rclone-bridge` in `groupName`; `n8n-config` names `n8n`.
  Enabling the named entry provisions the whole family.
- **disabled** — an entry that is neither switched on nor grouped stays inert:
  no VSO objects, no Vault resources. A disabled postgres entry means its role's
  `-postgres-user` `Secret` does not exist, so `postgres-config` roles have to
  track the apps a cluster actually runs.

## Checks

`helm lint` is the only automated check; these render checks are what confirm the
wiring:

```sh
chart=kubernetes/helm-charts/k8s-resources/vault-config

# base render: miura is the only entry enabled in values.yaml
helm template vault-config "$chart" | grep -E 'name: (miura|.*-postgres-user)'

# single app: the CNPG Secret follows the role name, not the entry key
helm template vault-config "$chart" --set n8n.enabled=true \
  | grep -E 'n8n-postgres-user|n8n-config-config-secret|n8n-config-auth|n8n-auth'

# group: the bridge switch provisions the whole backup family
helm template vault-config "$chart" --set rclone-bridge.enabled=true \
  | grep -c 'kind: VaultStaticSecret'

# role list the Cluster asks for, versus the Secrets this chart produces for the
# same enabled apps: the second list has to cover the first
helm template postgres-config kubernetes/helm-charts/k8s-resources/postgres-config \
  --set staging-cluster.enabled=true | grep -oE '[a-z0-9-]+-postgres-user' | sort -u
helm template vault-config "$chart" --set prowlarr.enabled=true \
  --set tandoor.enabled=true --set authentik.enabled=true \
  | grep -oE '[a-z0-9-]+-postgres-user' | sort -u
```

Against a live cluster, the same contract is visible as:

```sh
kubectl get secret -n postgres -o name | grep -- -postgres-user
kubectl get vaultstaticsecret -n postgres
kubectl get cluster postgres-cluster -n postgres -o jsonpath='{.status.managedRolesStatus}'
```

Ordering matters when an entry is switched on: the Vault resources (mount, KV
secret with the generated password, auth role) have to exist before VSO can sync
the `Secret`, and CNPG reconciles the role only after that. Concretely, per
cluster: `terragrunt apply` the `vault` module (it reads `vault-config` through
the pinned `personalMonorepo` input, so the change must be pushed first), then
let `hashi-vault`/`vault-config` sync, then wait for the CNPG `Cluster` to pick
up the new `Secret`.

## Known divergences

Recorded, not fixed here — each needs either a renamed resource (a Vault identity
change) or an app-chart edit:

- **`transmission` and `vpn` split one credential across two entries.**
  `transmission` sets `resourceName: vpn`, so the chart reads mount `videos`,
  path `vpn/config` (the `vpn` entry's data) under auth role `vpn`, while the
  generator emits that entry's own mount, policy, role and KV secret at
  `transmission/config` under role `transmission`. The `vpn` entry has no
  `secretDestinationNamespace`, so the chart never renders it — and while it
  stays disabled no cluster provisions the `vpn/config` secret the app reads.
- **Entry-named ServiceAccounts vs `serviceAccount.name`.** `firefly-iii`,
  `immich`, `paperless`, `postgres` and `video-stack-configuration` authenticate
  as a ServiceAccount other than the entry key without declaring
  `serviceAccounts`, and none of them declares `namespaces` either, so the
  Terraform auth role binds a ServiceAccount the chart does not use. Declaring
  those two keys is the fix; it changes the role's bindings, so it belongs with
  whoever validates those apps.
- **`your-spotify` splits its namespace and ServiceAccount.** The chart syncs
  into `your-spotify` as ServiceAccount `default`, while the Terraform side binds
  `your-spotify` in namespace `misc` (its `mount` is `misc`). The entry's
  `service_account` key is the snake_case spelling nothing reads, which is how the
  two sides drifted apart.
- **`video-stack-configuration` vs `video_stack_configuration`.** The hyphenated
  entry (resourceName `setup-job`, no data) and the underscored one (mount
  `argocd`, path `video_stack_configuration`, the KV data AVP reads) are separate
  entries; only the underscored one carries values, and the hyphenated one's role
  and ServiceAccount names (`setup-job` on the chart side,
  `video-stack-configuration` in the generator) disagree.
- **The n8n app side is not wired to its config `Secret`.** This chart produces
  `n8n-config-config-secret` (keys `postgresUsername`/`postgresPassword`) in
  namespace `n8n`, but `master-stack`'s `n8n` entry has no `defaultValues` and
  the per-cluster `n8n.yaml` only sets chart config, so nothing points the n8n
  chart's external-PostgreSQL settings at it. That wiring lives in
  `master-stack`, not here.
