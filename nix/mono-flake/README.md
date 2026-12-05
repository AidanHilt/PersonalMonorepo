# nix/mono-flake

NixOS, nix-darwin and home-manager configuration for every host in this
homelab, built from a single flake (`nix/mono-flake/flake.nix`).

See [IMPLEMENTERS.md](IMPLEMENTERS.md) if you're adding or modifying a
host/module instead of just using an existing one, and
[IMPROVEMENTS.md](IMPROVEMENTS.md) for known issues referenced below.

## What this is

The flake exposes `nixosConfigurations` and `darwinConfigurations`. Hosts
are auto-discovered: any directory `machines/<system>/<name>/` that
contains a `configuration.nix` becomes `<flake>#<name>` for that system.
There's no separate host registry to edit — adding the directory is
enough (see "Common tasks" below for the script that does this for you).

## Assumption: `PERSONAL_MONOREPO_LOCATION`

Most of the day-2 scripts referenced below (and `finish-setup` on Darwin)
expect a `PERSONAL_MONOREPO_LOCATION` environment variable pointing at a
local checkout of this monorepo (default `<home>/PersonalMonorepo`, set
up by `modules/roles/universal/_personal-monorepo-constants.nix` on
development machines, and directly by `modules/roles/darwin/personal.nix`
on Darwin). If it isn't set, the scripts' `require_monorepo` check will
tell you so.

## NixOS setup

1. Build a bootstrap ISO with
   [`nix/scripts/scripts/nixos/nixos-build-x86_64-iso`](../scripts/scripts/nixos/nixos-build-x86_64-iso)
   or
   [`nix/scripts/scripts/nixos/nixos-build-aarch64-iso`](../scripts/scripts/nixos/nixos-build-aarch64-iso)
   (these just `nix build` the `iso-image-x86_64` / `iso-image-aarch64`
   hosts, which are built from
   `modules/shared-machine-configs/bootstrap-image.nix` — root SSH
   access with a fixed set of authorized keys, passwordless sudo, no
   password required). Write the resulting ISO to a USB drive and boot
   the target machine from it.
2. Once it's booted and reachable over SSH, optionally pull its hardware
   configuration with
   [`nix/scripts/scripts/nixos/nixos-hardware-config-retrieval`](../scripts/scripts/nixos/nixos-hardware-config-retrieval).
3. Run
   [`nix/scripts/scripts/nixos/nixos-remote-install`](../scripts/scripts/nixos/nixos-remote-install)
   from a machine with your `PersonalMonorepo` checkout. It will prompt
   you to pick one of the machines listed above (or pass
   `--machine-name`), ask for the target IP (`--remote-ip`), and run
   [`nixos-anywhere`](https://github.com/nix-community/nixos-anywhere)
   against it. Key flags:
   - `--homelab-node` / `--desktop` — which extra-files/secrets bundle to
     generate for the new host.
   - `--cluster-name` — required for `--homelab-node`, used to find the
     right `rke-config-<cluster>.age` secret.
   - `--post-install-ip` — IP to reconnect to once the installed system
     reboots (defaults to prompting).
   - `--retrieve-kubeconfig` / `--cluster-endpoint` — for homelab nodes,
     fetch the new cluster's kubeconfig afterwards.
   - `--nixos-anywhere-args` — extra args passed through to
     `nixos-anywhere`.

   Read the script itself for the full flow. For `--homelab-node` /
   `--desktop`, it generates the new host's SSH host key (and, for
   homelab nodes, decrypts the right `rke-config-<cluster>.age` into
   `etc/rancher/rke2/config.yaml`) via the `generate_homelab_node_files`
   / `generate_desktop_files` library functions in
   `nix/scripts/scripts/libs/generate-node-files/lib.sh` (the identity used to
   decrypt the secret is your default OpenSSH ed25519 identity, overridable
   with `NODE_FILES_AGE_IDENTITY`). It then calls `nixos-key-retrieval` to
   add the new host's SSH key to `secrets/secrets.nix` and rekey, runs
   `nixos-anywhere` with `--extra-files`, and finishes by retrying SSH to
   the new machine and running `update`.

## Darwin setup

tl;dr:
`curl https://raw.githubusercontent.com/AidanHilt/PersonalMonorepo/refs/heads/staging-cluster-k8s-work/nix/mono-flake/darwin-install.sh -o /tmp/installer && /tmp/installer`

This runs [`darwin-install.sh`](darwin-install.sh), which installs Nix
(via the [Determinate Nix
installer](https://install.determinate.systems/)) and Homebrew, lists the
hostnames under `machines/aarch64-darwin` on GitHub, and runs
`darwin-rebuild switch` against this flake. Afterwards, open a new
terminal and run `finish-setup` (installed by
`modules/roles/darwin/_guided-setup.nix`) to set up your Firefox profile,
agenix secrets, and an rclone sync of a couple of personal directories.

**Known issues** (see [IMPROVEMENTS.md](IMPROVEMENTS.md) for the full
list and more detail):

- The hostname selection prompt is cosmetic only — `darwin-install.sh`
  always installs the *first* hostname returned by the GitHub API
  (`${hostnames[@]:0:1}`) regardless of what you select.
- The flake reference it rebuilds from is hardcoded to the
  `staging-cluster-k8s-work` branch, not `main`/`master`.
  `darwin-install.sh`'s own `branch` variable (used only for listing
  hostnames) defaults to `master`, despite a comment next to it saying
  "Default branch is main".
- It has no shebang and uses `zsh`-only array syntax
  (`"${(f)$(...)}"`), so it must be run with `zsh` even though nothing
  marks that requirement.
- It unconditionally installs Determinate Nix. The previous version of
  this README said "do NOT install determinate nix, it breaks...
  something" — that note was never reconciled with what the script
  actually does; treat the note as unverified and the script's current
  behavior (installing Determinate Nix) as what will actually happen if
  you run it.

Given the above, treat the tl;dr command as "this is what currently
ships", not as a recommendation — read `darwin-install.sh` before running
it on a new machine, and expect to need to edit the hostname/branch by
hand.

## Day-to-day updates

Every host gets an `update` command (from
`modules/roles/universal/_update.nix`, imported by `universal-base.nix`
on all hosts). Running `update` with no setup prompts you for a remote
(GitHub) or local flake source and a machine name, then runs
`nixos-rebuild switch` / `darwin-rebuild switch` accordingly; your
answers are cached in `~/.atils/update-config.env` for next time.

Homelab nodes (anything importing
`modules/shared-machine-configs/homelab-node.nix`) additionally run
[comin](https://github.com/nlewo/comin)
(`modules/roles/nixos/server/gitops-updater.nix`), which polls this
repo's `nix/mono-flake` subdirectory and auto-switches: its `main` branch
tracks the `master` branch of this repo, and its `testing` branch tracks
whatever `globals.personalMonorepoBranch` is currently set to (`main`,
hardcoded in `flake.nix`) with a `switch` operation. See
[IMPROVEMENTS.md](IMPROVEMENTS.md) for the branch-naming inconsistency
this creates.

## Local and remote `kind` dev clusters

`cluster-setup` / `cluster-teardown` come from
`modules/roles/universal/kubernetes-admin.nix`, installed by the
`kubernetes-admin` role. They create/destroy the `kind` dev cluster the
`terragrunt/qa-cluster` stack and the agent sandbox talk to. Both take:

- `--cluster-name <name>` — kind cluster name, default `qa-cluster`.
  kind still writes its own kubeconfig cluster/user/context entries as
  `kind-<name>`, but both modes rename them to the bare cluster name
  right after creation (and, in remote mode, after fetching the admin
  kubeconfig), so the context you type — and the one
  `terragrunt/qa-cluster`'s `kubeconfig_context` inputs name — is
  `qa-cluster`, never `kind-qa-cluster`.
- `--remote <ssh-target>` — manage the cluster on another host over SSH
  (e.g. `aidan@big-boi-desktop`) instead of locally.
- `--remote-ip <addr>` — `cluster-setup` only: pin the remote host's LAN
  IPv4 address instead of discovering it over SSH. `cluster-teardown`
  takes no such flag, since it resolves nothing.
- `--lb-route <addr-or-range>` — `cluster-setup` only, repeatable: route
  that address (or `a-b` range inside one `/24`) from the remote host to
  the cluster. It overrides the range `cluster-setup` otherwise takes from
  the cluster's own `metallb-config.yaml`; see [Remote mode](#remote-mode).
- `-h` / `--help` — usage.

### Local mode (default)

A bare `cluster-setup` creates the `qa-cluster` dev cluster locally with
the API server pinned to `127.0.0.1:6443` (the sandbox's
`network.open_port` grant in
`nix/agentic-ai-stack/profiles/work.base.json` matches that port, so the
pin must move together with it), renames kind's `kind-qa-cluster`
kubeconfig entries to `qa-cluster`, then runs `gen-kubeconfig` against
the `qa-cluster` context to (re)write the sandbox's per-cluster scoped
kubeconfig (`kubeconfig-qa-cluster.yaml` in
`${PI_SANDBOX__KUBECONFIG_DIR:-~/.config/pi-sandbox/kubeconfigs}`, plus
the merged `agent-kubeconfig.yaml` view rebuilt from every
`kubeconfig-*.yaml` there — see `nix/agentic-ai-stack/README.md`'s
"Sandbox kubeconfig layout"). `PERSONAL_MONOREPO_LOCATION` must be set
for that last step.

`cluster-teardown` deletes the cluster, removes the locally cached
`~/.kube/<name>.yaml` (if any) and strips the `<name>` cluster/user/
context entries from `~/.kube/config` (plus any leftover `kind-<name>`
ones from before the prefix-stripping convention). It deliberately
leaves the sandbox kubeconfigs alone — `gen-kubeconfig` owns that
directory (one `kubeconfig-<context>.yaml` per cluster plus the merged
`agent-kubeconfig.yaml`) and rewrites this cluster's file on every
`cluster-setup` run, so re-run `cluster-setup` to regenerate it.

### Remote mode

`cluster-setup --remote aidan@big-boi-desktop` creates the cluster on
that host instead of locally. The differences from local mode:

- the API server listens on every interface (`0.0.0.0:6443`), so the
  caller — and the agent sandbox — reach it directly over the LAN at
  `https://<lan-ip>:6443`. No tunnel or forwarder process is involved;
- the manifest is piped in over stdin, so nothing needs to exist on the
  remote side except `kind` and its container runtime;
- the API server's IPv4 address is enumerated on the **remote** host over
  SSH, preferring `ip -4 -o addr show scope global` and falling back to
  `hostname -I` (legacy, and not portable — some hosts reject `-I`), taking
  the first candidate that is neither loopback nor link-local;
  `--remote-ip <addr>` pins the address instead of discovering it. The
  remote host is asked first because the caller's resolver is not
  authoritative for the homelab's `.lan` names — macOS answers NXDOMAIN
  for them and `getaddrinfo` then synthesizes a loopback alias
  (`127.0.0.2`) that nothing can dial. Caller-side `getent`/`dig -4` is
  only a fallback, and an answer that is loopback or unspecified
  (`127.0.0.0/8`, `0.0.0.0`, `::1`) is ignored rather than trusted. If
  neither strategy yields a usable address the script hard-fails instead
  of writing an unreachable URL. The kubeadm patch puts both the host
  part after `@` (e.g. `big-boi-desktop.lan`) and that address into
  `apiServerCertSANs`; the `ingress-ready=true` node label and host ports
  80/443 stanza are the same as local mode's;
- `kind` bakes `https://0.0.0.0:6443` into the remote admin kubeconfig
  (the API server listens on `0.0.0.0`), and away from the remote host
  `0.0.0.0` means loopback — leaving it alone would make a caller-side
  `kubectl` silently talk to its own local API server, or fail
  certificate validation. The fetched kubeconfig's cluster entry is
  repointed at `https://<lan-ip>:6443` before the import;
- that fetched kubeconfig's `kind-<name>` cluster/user/context entries
  are renamed to `<name>` (the same strip as local mode), then it is
  written to `~/.kube/<name>.yaml` (mode 600) and merged into
  `~/.kube/config` with `kubectl config view --flatten`, so existing
  clusters/contexts are kept. If `~/.kube/config` does not exist yet, the
  fetched file simply becomes it;
- the import replaces rather than appends: before the flatten, any
  existing `<name>` cluster/user/context entries are deleted from the
  merged result (`kubectl config delete-cluster`/`-context`/`-user`), so
  the freshly fetched values always win. That is what purges a stale,
  broken entry — e.g. an earlier run's `https://127.0.0.2:6443` — on the
  next `cluster-setup` instead of letting the first-file precedence of
  the flatten keep it;
- `gen-kubeconfig` is then run against the `<name>` context with
  `--server https://<lan-ip>:6443 --tls-server-name big-boi-desktop.lan`,
  which is what lets the sandbox's scoped kubeconfig validate the
  certificate without relying on the SAN matching the address it dials;
- the **LoadBalancer pool is routed to the cluster by the remote host**,
  which acts as an L2 router for it. metallb's L2 mode announces onto the
  segment its speakers sit on, and kind's nodes are containers on a private
  docker bridge — the speakers can never ARP for a pool address out on the
  host's LAN NIC, so the pool only answers inside the remote host. Remote
  mode therefore reads the pool from the cluster's own
  `kubernetes/argocd/configuration-data/<name>/metallb-config.yaml`
  `addresses:` list (single addresses or `a-b` ranges, expanded; no `yq`
  needed), drops what the host cannot own (loopback, link-local,
  unspecified, and the host's own API server address), and installs **on
  the remote host**: `net.ipv4.ip_forward=1`,
  `net.ipv4.conf.<lan-if>.proxy_arp=1` on the interface holding the API
  server address, and one
  `ip route replace <pool-address>/32 via <kind-node-container-ip>` per
  pool address. The routes are **per `/32`, never a covering prefix**:
  `proxy_arp` makes the host answer ARP for every address it routes, so a
  prefix would take over LAN traffic for addresses the pool does not own.
  A cluster whose config has no `addresses:` list (or no config file at
  all) skips routing with a notice rather than failing;
  `--lb-route <addr-or-range>` overrides the config-file discovery and
  fails the run on unusable values instead. Routing needs passwordless
  `sudo` on the remote host (`wheel`, per the bootstrap's `security.sudo`
  settings), and — because the next hop is the kind node container's
  bridge address, minted fresh on every cluster recreate — the commands
  that were applied are recorded there in
  `~/.local/state/kind-<name>-lb-routes.txt` for teardown to reverse.
  Both sysctls are runtime-only (not persisted) and stay in place after
  teardown, where they are harmless without the routes.

```sh
cluster-setup --remote aidan@big-boi-desktop
# or pin the address (authoritative when the host has bonded/odd interfaces):
cluster-setup --remote aidan@big-boi-desktop --remote-ip 192.168.86.40
cluster-teardown --remote aidan@big-boi-desktop
```

Remote-mode prerequisites:

- passwordless (key-based) `ssh <target>` from the calling machine;
- `kind` **on the remote host**, plus the container runtime it needs.
  This machine's `configuration.nix` has to include the `kubernetes-admin`
  role (`modules/roles/universal/development-machine.nix` imports it) or
  otherwise install `kind`, and be `update`d, before remote mode works;
- an address enumeration that works over SSH on the target: `ip`
  (iproute2, preferred) with `hostname -I` as a legacy fallback — that is
  where the address the kubeconfigs carry comes from, unless `--remote-ip`
  pins it. The caller-side resolver entry (this flake's
  `modules/roles/universal/_hosts.nix` `dnsHosts`, installed into
  `/etc/hosts` by `modules/roles/nixos/hosts.nix`) is only a fallback,
  and loopback/unspecified answers are ignored. If neither path yields a
  usable address the script hard-fails rather than write a kubeconfig
  nothing can dial;
- `PERSONAL_MONOREPO_LOCATION` set on the caller;
- passwordless `sudo` on the remote host (the `wheel` group the bootstrap
  sets up), used by the LoadBalancer routing above for `sysctl`,
  `ip route` and `docker inspect`. When it is unavailable the routing is
  skipped with a warning, unless `--lb-route` was passed explicitly;
- the target's LAN address (and/or hostname) on the agent sandbox's
  `allow_domain` list in
  `nix/agentic-ai-stack/profiles/work.base.json` — the sandbox cannot
  reach a LAN API server that is not allow-listed.

`cluster-teardown --remote` deletes the cluster over SSH, reverses the
LoadBalancer routes recorded on the host (`ip route del <pool-address>/32`
per entry, then the state file is removed), and then does the same
caller-side kubeconfig cleanup as local mode.

## Common tasks

Prefer these scripts (all under `nix/scripts/scripts/`, all require
`PERSONAL_MONOREPO_LOCATION`) over hand-editing files:

- **New machine**:
  [`mono-flake-new-machine`](../scripts/scripts/mono-flake/mono-flake-new-machine)
  — scaffolds `machines/<system>/<name>/` from `templates/blank-machine`
  (`-s`/`--system`, `-m`/`--machine` to skip the interactive prompts).
- **Copy an existing machine**:
  [`mono-flake-copy-machine`](../scripts/scripts/mono-flake/mono-flake-copy-machine)
  — `-s`/`--source`, `-d`/`--destination`, `-t`/`--target-system`.
- **New module**:
  [`mono-flake-new-module`](../scripts/scripts/mono-flake/mono-flake-new-module)
  — scaffolds a new module from `templates/module.nix` (or
  `templates/home-manager-module.nix` with `--home-manager`) at
  `--module-path`, or interactively under `modules/`.
- **Pull a remote machine's hardware config**:
  [`nixos-hardware-config-retrieval`](../scripts/scripts/nixos/nixos-hardware-config-retrieval).
- **Build a bootstrap ISO**:
  [`nixos-build-x86_64-iso`](../scripts/scripts/nixos/nixos-build-x86_64-iso) /
  [`nixos-build-aarch64-iso`](../scripts/scripts/nixos/nixos-build-aarch64-iso).
- **Install NixOS on a new machine**:
  [`nixos-remote-install`](../scripts/scripts/nixos/nixos-remote-install) (see
  "NixOS setup" above).
- **Add a host's SSH key to `secrets/secrets.nix` and rekey**:
  [`nixos-key-retrieval`](../scripts/scripts/nixos/nixos-key-retrieval).
- **Retrieve a homelab node's kubeconfig**:
  [`nixos-kubeconfig-retrieval`](../scripts/scripts/nixos/nixos-kubeconfig-retrieval).
- **Generate a hashed password** (for a machine's `values.nix` /
  `modules/shared-values/*.nix`):
  [`system-tasks-generate-hashed-password`](../scripts/scripts/system-tasks/system-tasks-generate-hashed-password).
- **Commit your changes**: `kommit` (see the root
  [IMPLEMENTERS.md](../../IMPLEMENTERS.md) for repo-wide tooling).

For anything not covered by a script (e.g. adding a brand-new agenix
secret *file*), see [IMPLEMENTERS.md](IMPLEMENTERS.md#secrets).
