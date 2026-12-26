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

### Accelerated arrow-key repeat (Hammerspoon)

Every managed Mac gets [Hammerspoon](https://www.hammerspoon.org/) as a
Homebrew cask (from `modules/roles/darwin/darwin-universal.nix`) plus an
`~/.hammerspoon/init.lua` (from `home-manager/modules/hammerspoon.nix`,
config in `home-manager/config-files/hammerspoon-init.lua`). Holding
**Left**/**Right** now *accelerates*: the caret sweeps faster the longer
the key is held, instead of macOS's fixed repeat rate (which has no
ramp-up setting). Plain, `Shift` (text selection) and `Option` (word
jump) variants are accelerated, each individually switchable, and
Up/Down plus everything else stay native. Timings and per-variant
toggles live in the `TUNING` table at the top of that Lua file — edit it
and reload Hammerspoon's config from its menu bar icon.

**One-time manual step per machine:** Hammerspoon needs **Accessibility**
permission (`System Settings` > `Privacy & Security` > `Accessibility`,
enable Hammerspoon) before it can watch key events. Until it's granted,
Hammerspoon shows an on-screen alert naming that pane and the accelerator
does nothing; grant it, then choose "Reload Config" from the Hammerspoon
menu bar icon.

**Migration note:** Hammerspoon 1.x is deprecated upstream and
Hammerspoon 2 is planned but not stable yet, so this deliberately stays
on the current `hammerspoon` cask. When v2 is stable, revisit both the
cask in `darwin-universal.nix` and the Lua config before migrating.

### linux-builder VM cleanup

linux-builder runs with `ephemeral = false`
(`modules/roles/darwin/personal.nix`), so its VM disk image
(`/var/lib/linux-builder/nixos.qcow2`, 120 GB max) persists across
restarts and the Nix store inside it grows until it fills the host disk.
`linux-builder-clean` from `nix/scripts` reclaims that space:

- `sudo linux-builder-clean` (default) garbage-collects inside the running
  VM, i.e. `ssh linux-builder -- nix-collect-garbage -d`.
- `--keep <days>` keeps the last `<days>` of store generations instead.
- `--reset` stops the builder, deletes the disk image, and restarts the
  daemon, which recreates the VM from scratch — everything inside the old
  VM is gone, and the next build starts from an empty store.
- `--dry-run` prints each step without running it.

It is scheduled weekly as a **system** launchd daemon
(`org.nixos.linux-builder-gc`, Sunday 03:00, in the same `personal.nix`),
logging to `/var/log/linux-builder-gc.log` and `.log.error`. Root is
required — and therefore a system daemon — because the builder's ssh key
`/etc/nix/builder_ed25519` is root-only. The timer only ever runs the GC
mode; resetting stays manual, since it destroys the VM. On machines
without linux-builder the script exits quietly, so the timer is harmless.

## Day-to-day updates

Every host gets an `update` command (from
`modules/roles/universal/_update.nix`, imported by `universal-base.nix`
on all hosts). Running `update` with no setup prompts you for a remote
(GitHub) or local flake source and a machine name, then runs
`nixos-rebuild switch` / `darwin-rebuild switch` accordingly; your
answers are cached in `~/.atils/update-config.env` for next time.

In local mode, sibling flakes from the same checkout are layered on top of
whatever `flake.lock` pins, each checked independently: `nix/scripts`
becomes `--override-input scripts` and `nix/pf2tools-nix` becomes
`--override-input pf2tools-nix`. A checkout that has one of them but not
the other still gets the one it has; a remote update overrides nothing.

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
  the cluster, by naming it in the intent file the host's
  `kind-lb-reconciler` service reads. It overrides the range
  `cluster-setup` otherwise takes from the cluster's own
  `metallb-config.yaml`; see [Remote mode](#remote-mode).
- `-h` / `--help` — usage.

There is deliberately **no flag** for the disposable-registry mirror:
**every** cluster `cluster-setup` creates gets a plain-HTTP containerd
mirror for a registry served from **the calling machine**, written into
the node's containerd hosts directory as a `hosts.toml` file right after
the cluster comes up, so the cluster's nodes can pull what
`operator-reconcile --registry-mode` pushes. It works in both local and
remote mode; see [Registry mode](#registry-mode).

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
  unspecified, and the host's own API server address), and then **writes an
  intent file — and nothing else**. Nothing in either script runs a
  privileged command: both reach the remote host as an ordinary user over
  plain `ssh` (no tty, so no `sudo` password could be supplied anyway), and
  `sysctl`, `ip route` and `docker inspect` are never invoked from the
  caller's side. The intent file is `~/.local/state/kind-<name>-lb.yaml` on
  the remote host and is a flat, hand-editable two-key format:

  ```yaml
  cluster: <name>
  ip: <pool address>
  ip: <pool address>
  ```

  It is consumed by that host's **`kind-lb-reconciler`** service
  (`kubernetesAdmin.lbReconciler.enable` in
  `modules/roles/universal/kubernetes-admin.nix`), which converges it as root
  every 15s:

  - `net.ipv4.ip_forward=1`, and `net.ipv4.conf.<if>.proxy_arp=1` on the
    interface holding the default route — the LAN segment the pool has to be
    answered on. Both are runtime-only (no `sysctl.d` entry), so a reboot
    clears them and the next pass sets them again;
  - one `ip route replace <pool-address>/32 via <kind-node-container-ip>` per
    address, with the node container's bridge address re-read on **every**
    pass, so a cluster recreated with a new bridge address converges instead
    of black-holing. The container is resolved by the `io.x-k8s.kind.*`
    labels kind stamps on its node containers (`docker ps` label filters), so
    both the current `<name>-control-plane` naming and the older
    `kind-<name>-control-plane` one work (the exact names are also probed as a
    fallback), and its IPv4 address is read per network instead of from one
    concatenating template. The routes are per `/32`, never a covering prefix:
    `proxy_arp` makes the host answer ARP for every address it routes, so a
    prefix would take over LAN traffic for addresses the pool does not own;
  - one `iptables -I DOCKER-USER -i <lan-if> -d <pool-address>/32 -j ACCEPT`
    per routed address, in the same interface the `proxy_arp` sysctl uses, so
    LAN traffic into the pool is allowed through docker's own firewall.
    Without it the routes are installed but unreachable: modern docker ends
    its `DOCKER-FORWARD` chain with a conntrack-gapped `DROP`, so a packet
    that enters a docker bridge without matching a published-port `DNAT` is
    discarded even though the `FORWARD` policy reads `ACCEPT`, and traffic
    the host originates itself bypasses that chain entirely via `OUTPUT` —
    which is why the same request succeeds on the host and times out from
    another machine. `DOCKER-USER` is docker's sanctioned user hook (evaluated
    ahead of docker's own rules, and left alone by daemon restarts), so the
    docker-managed chains and the `FORWARD` policy stay exactly as docker set
    them. The rule is idempotent (`iptables -C` first, insert only when
    missing), recorded per address and interface in
    `/run/kind-lb-reconciler/installed-iptables.txt`, and withdrawn together
    with its route once nothing asks for the address any more. This was
    diagnosed by hand with a single rule —
    `sudo iptables -I DOCKER-USER -i br0 -d 192.168.86.201 -j ACCEPT`, which
    turned a request that timed out from another machine into the expected
    response — so the reconciler owns that rule instead of a hand-maintained
    one; if `iptables` cannot be run at all the pass warns (naming the manual
    command) and keeps converging the routes, because a route without its
    rule is simply unreachable;
  - the installed set is recorded in
    `/run/kind-lb-reconciler/installed.txt` and anything no longer asked for
    is withdrawn with `ip route del`. That is what makes cleanup automatic:
    deleting the intent file (all `cluster-teardown` does), a cluster whose
    container is gone, and a reboot all end with the routes either removed or
    re-created to match the intent files that still exist;
  - it logs **only when a pass changes something** — routes installed or
    withdrawn, or a `DOCKER-USER` rule added or removed (which is also what a
    newly discovered cluster, an edited intent file, or a recreated node
    container looks like) and any warning —
    so `journalctl -u kind-lb-reconciler -f` shows convergence as it happens
    and a converged host is silent. A host with no intent files and nothing
    installed idles without logging at all.

  The service is opt-in — `kubernetesAdmin.lbReconciler.enable`, default
  `false` — because only a host that serves clusters to another machine wants
  to be a router. Enable it in **that host's** `configuration.nix` and
  `update`:

  ```nix
  kubernetesAdmin.lbReconciler.enable = true;
  ```

  If it is not enabled there, the intent file is simply never read: routing
  does nothing, and does it silently. `cluster-setup` prints that as a
  reminder, and `ssh <target> systemctl status kind-lb-reconciler` answers
  it. A cluster whose config has no `addresses:` list (or no config file at
  all) skips routing with a notice rather than failing; `--lb-route
  <addr-or-range>` overrides the config-file discovery and fails the run on
  unusable values instead.

  The remote host's sudo policy is untouched by all of this, which is the
  point of the split: the caller only ever writes or deletes a file, and the
  privileged work runs in a root unit that the host's own configuration
  declares.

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
- nothing privileged on the remote host: no passwordless `sudo` is needed
  (or wanted) — the LoadBalancer routing above is delegated to that host's
  `kind-lb-reconciler` service. That service does have to be enabled in the
  **remote host's** configuration (`kubernetesAdmin.lbReconciler.enable =
  true`; it runs `iproute2`/`iptables`/`procps` itself and reaches the docker
  socket as root, so `virtualisation.docker.enable` plus `kind` is all the host
  has to provide). Without it the intent file is ignored and the pool is simply
  not routed;
- the target's LAN address (and/or hostname) on the agent sandbox's
  `allow_domain` list in
  `nix/agentic-ai-stack/profiles/work.base.json` — the sandbox cannot
  reach a LAN API server that is not allow-listed.

`cluster-teardown --remote` deletes the cluster over SSH, then removes the
intent file `~/.local/state/kind-<name>-lb.yaml` on the host — no `sudo`, no
route commands — and `kind-lb-reconciler` withdraws that cluster's routes and
`DOCKER-USER` rules within ~15s. The two sysctls are runtime-only host state
and stay, which is harmless once no route points anywhere. It then does the
same caller-side kubeconfig cleanup as local mode.

### Registry mode

Every `kind` cluster `cluster-setup` creates carries a containerd mirror
pointing at a dev machine's disposable image registry, so that
[`operator-reconcile`](../../nix/scripts/scripts/operator-reconcile)
`--registry-mode` can deliver an operator image to a cluster whose node
is **not** on this machine (a remote `kind` cluster cannot be fed with
`kind load`, which only reaches a local `kind` binary). There is no flag
for it any more — it is always on, because the cost of having it is one
unused file in a cluster that never runs the loop, and a flag would just
be one more thing to forget before discovering the cluster cannot take a
push at all.

Mechanically it is a **`hosts.toml` file written into the node after the
cluster is up**, in both local and remote mode — not a
`containerdConfigPatches` entry in the generated kind config. kind's node
images (v0.27.0 and later) already set `/etc/containerd/certs.d` as
containerd's registry `config_path`, so all `cluster-setup` has to do is
`docker exec` a `mkdir -p` plus that file into
`<cluster>-control-plane`, at
`/etc/containerd/certs.d/<caller-lan-ip>:5000/hosts.toml`, whose host
entry is `[host."http://<ip>:5000"]`. containerd trusts unencrypted HTTP
for loopback only, which is what that file overrides. A config patch is
deliberately not used: the node images this creates (`kindest/node`
v1.35.0) run containerd 2.x, which **dropped** the containerd 1.x registry
config scheme (`[plugins."io.containerd.grpc.v1.cri".registry.*]`) such a
patch targets — a patch in that scheme keeps containerd from starting at
all, and `kubeadm init` then times out waiting for the kubelet. containerd
watches the hosts directory, so the file takes effect immediately: no
containerd restart, and the generated kind config is exactly what it was
before this feature existed.

Because the file lives in the node, an existing cluster lacks it (or
carries a stale address) until it is recreated: `kind` will not create
over an existing cluster, so `cluster-teardown`, then `cluster-setup`, is
what installs or refreshes it. A cluster created before this became the
default, or one whose mirror names an address this machine no longer
holds, has to be recreated that way before
`operator-reconcile --registry-mode` can deliver anything to it.

- the address is **this** machine's global IPv4 — the caller's, never the
  remote host's, because the registry is served from here — discovered
  the same way in both scripts (macOS: the default-route interface from
  `route -n get default` read with `ipconfig getifaddr`, then every other
  interface from `ifconfig` as a fallback; Linux: `ip -4 -o addr show
  scope global`). Loopback, link-local and non-IPv4 candidates are
  dropped. A run that finds nothing usable **still creates the cluster**:
  it prints a warning naming what was probed and what is lost, and simply
  leaves the mirror out. Now that the mirror is on by default, hard-failing
  would make cluster creation impossible on a machine whose LAN interface
  is momentarily down — for a feature most clusters never use;
- the port is a **fixed 5000**, never a flag. `cluster-setup` and
  `operator-reconcile` live in different flakes and share no constant, so
  the number is hand-synchronized between them (both say so in comments);
  it is also the registry convention. Anything else already listening on
  it — on macOS, usually the AirPlay Receiver — makes the sync fail with
  that hint rather than pick another port, because the node only ever
  looks at the address baked at creation;
- **no registry runs here.** `cluster-setup` writes the mirror and
  nothing else; `operator-reconcile --registry-mode` serves a disposable
  in-memory one (`crane registry serve`) from this machine for the
  length of a single sync cycle, pushes to it with `skopeo`, and stops it
  once the rollout is Ready. Between cycles nothing is listening;
- if this machine's LAN address changes, the baked mirror stops matching
  and pulls fail — recreate the cluster so it gains the new address (the
  address is discovered at creation, never re-resolved later);
- the dev machine's firewall has to allow inbound TCP 5000 from the
  cluster's node.

Delivery from the operators side is described in
[`kubernetes/operators/README.md`'s "Local dev loop"](../../kubernetes/operators/README.md#local-dev-loop).

## Local model server (`llama-server`)

`machines/x86_64-linux/big-boi-desktop/configuration.nix` imports
`modules/roles/nixos/server/llama-server.nix`, which runs `llama-swap`
(nixpkgs' `services.llama-swap`) in front of llama.cpp's `llama-server` on
the RTX 5080 (CUDA build, `--parallel 1`, q8_0 KV cache, GPU offload fitted
by llama.cpp, context default 65536). It is the model endpoint the `pi` sandbox
dispatches low-level subagents to:

- base URL `http://big-boi-desktop.lan:8010/v1`
- bearer token from the `llama-server-key` agenix secret
- model alias `qwen3.5-35b-a3b` (GGUF `unsloth/Qwen3.5-35B-A3B`, Q3_K_S)
- `-c` / `--port` / idle eviction via the role's `contextSize` / `port` /
  `idleTimeout` options, the remaining per-model flags via `extraFlags`

GPU layer offload is not pinned: the role passes no `--n-gpu-layers`, so
llama.cpp fits as many layers as the free VRAM allows and a model that no
longer fits loads partly on CPU instead of failing the allocation outright.

llama-swap owns port 8010 and serves each request from a `llama-server`
child on a private loopback port. The service itself is always on
(`wantedBy multi-user.target`); the model is not. A request for a model
that is not loaded swaps the child in, and `idleTimeout` (default 1800 s,
llama-swap's per-model `ttl`) unloads it again, so VRAM is held only while
something is actually being answered. `systemctl status llama-swap` and
`journalctl -u llama-swap -f` show the swaps; `systemctl stop llama-swap`
releases the GPU entirely and `systemctl start llama-swap` brings the
endpoint back.

llama-swap forwards client `Authorization` headers unmodified; the child
`llama-server` is what validates them (its `--api-key` is read from the
unit's credentials directory, so the token never reaches the Nix store).

One-time actions after the first deploy (the `.age` file is created
interactively, so it is not in the repo):

1. `openssl rand -hex 32` for the token, then `agenix -e
   llama-server-key.age` from `nix/mono-flake/secrets/` with that value
   (bare token, no `KEY=` prefix — `--api-key` takes one value).
2. Deploy big-boi-desktop and every pi host (hyperion included):
   `secrets.nix` grants the file to `user-machines`, and
   `modules/roles/universal/personal-development.nix` declares
   `age.secrets.llama-server-key`, so each host decrypts it to
   `/run/agenix/llama-server-key` at boot. The launchers in `nix/scripts`
   read that file for `LLAMA_API_KEY`; big-boi-desktop's unit loads the
   same file via `LoadCredential`.
3. Nothing else: the child fetches the model itself (`-hf
   unsloth/Qwen3.5-35B-A3B-GGUF:Q3_K_S`) on its first spawn, into
   `LLAMA_CACHE`, `/var/lib/llama-server`, which survives restarts and
   swaps. That first request therefore pulls ~17 GB before it answers —
   llama-swap waits on it (its health-check budget is an hour for exactly
   this) — so send one and leave it running; every later request loads the
   quant from disk instead.

## Pathfinder 2e tools

`modules/roles/universal/ttrpgs.nix` installs `pf2scribe` (homebrew document
editor) and `pf2monster` (creature/hazard builder) from the
[`nix/pf2tools-nix`](../pf2tools-nix) flake, which `flake.nix` consumes as an
input and applies as an overlay (so both are plain `pkgs.pf2scribe` /
`pkgs.pf2monster`). Only two hosts import the role:

- `hyperion` (aarch64-darwin) — both CLIs appear in the system profile's
  `bin`, with the `.app` bundles under its `Applications`, alongside the
  Homebrew casks in `modules/roles/darwin/personal.nix`.
- `big-boi-desktop` (x86_64-linux) — packages plus the `.desktop` entry and
  icon from upstream's `packaging/`.

Those are the only two platforms `nix/pf2tools-nix` declares support for, so
the role stays off every other host. `pf2scribe` wraps Ghostscript on its
`PATH` for PDF export; the fonts it embeds are OFL-licensed and installed
with the package, while commercially licensed Pathfinder fonts are not —
install those yourself for pixel-accurate rendering.

`pf2tools-nix` follows this flake's `nixpkgs`, so no second nixpkgs pin is
pulled in. Its input tracks the `project-clackety-clack/ports` branch of
this monorepo, so `nix/pf2tools-nix` has to exist there upstream for the
input to resolve. A local `update` overrides it from your checkout
regardless (see "Day-to-day updates").

Hyperion's `home.nix` also installs the statblock preview into VS Code, on
top of the extensions `home-manager/modules/vscode.nix` gives every host:
`pkgs.pf2monster-vscode-preview` from the same overlay, plus
`RicardoFrantz.pdf-preview-next` from the pinned `nix-vscode-extensions`
marketplace set — the viewer whose `pdf-preview-next.preview` editor id the
preview hands its PDF to. Remote `update` installs what `flake.lock` pins
for both inputs; only a local `update` layers your `nix/pf2tools-nix`
checkout on top.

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
