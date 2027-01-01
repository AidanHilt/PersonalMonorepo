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
`curl https://raw.githubusercontent.com/AidanHilt/PersonalMonorepo/refs/heads/main/nix/mono-flake/darwin-install.sh -o /tmp/installer && bash /tmp/installer`

This runs [`darwin-install.sh`](darwin-install.sh), a `bash` script that
installs Nix (via the [official Nix
installer](https://nixos.org/nix/), multi-user daemon mode) and Homebrew
when they aren't already present, lists the hostnames under
`machines/aarch64-darwin` on GitHub, and runs `darwin-rebuild switch` for
the host you select. Selection and rebuild both come from the same place:
the GitHub flake reference
`github:AidanHilt/PersonalMonorepo/<branch>?dir=nix/mono-flake`, where
`<branch>` is the script's first argument, defaulting to `main` (the same
branch used to list hostnames). To install from another branch, pass it as
that argument: `bash /tmp/installer <branch>`. The argument selects the
branch nix reads, not the branch the script was downloaded from — the URL
above fetches the script from `main`, so change its `refs/heads/` path if
you need a different revision of the script itself. Afterwards, open a new
terminal and run `finish-setup` to set up your Firefox profile, agenix
secrets, and an rclone sync of a couple of personal directories. The script
lives in `nix/scripts` (`scripts/finish-setup`), and
`modules/roles/darwin/_guided-setup.nix` installs it from the `scripts`
flake input.

**Known issues** (see [IMPROVEMENTS.md](IMPROVEMENTS.md) for the full
list and more detail):

- The rebuild resolves the GitHub flake reference, not a local checkout,
  so the branch has to be pushed to GitHub for an install to work, and
  uncommitted local edits are not picked up.
- That includes the `nix/scripts` and `nix/pf2tools-nix` inputs, which are
  relative paths into the fetched tree: an install gets whatever those two
  directories hold at the selected branch's commit. Resolving them from a
  fetched tree has not been exercised end to end since they became
  relative, so a first install from a branch is the acceptance check.

### Accelerated arrow-key repeat (Hammerspoon)

Every managed Mac gets [Hammerspoon](https://www.hammerspoon.org/) as a
Homebrew cask (from `modules/roles/darwin/darwin-universal.nix`) plus an
`~/.hammerspoon/init.lua` (from
`modules/home-manager/modules/hammerspoon.nix`, config in
`modules/home-manager/config-files/hammerspoon-init.lua`). Holding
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

Both modes evaluate the same sibling inputs, because `nix/scripts` and
`nix/pf2tools-nix` are relative-path inputs into the tree being built
(see [IMPLEMENTERS.md](IMPLEMENTERS.md#sibling-inputs)) rather than separate
pins. A local update therefore rebuilds with your checkout's `nix/scripts`
and `nix/pf2tools-nix` as they stand on disk — uncommitted edits included,
no `--override-input` flags — and a remote update uses the copies committed
on the branch it fetches. Nothing is layered on top of `flake.lock`: it pins
no revision for either. The trade-offs are that a checkout without those two
directories cannot be evaluated at all, and that a Git-fetched evaluation
sees only committed files, so a script or package that exists solely as an
untracked file is available locally and missing remotely.

Homelab nodes (anything importing
`modules/shared-machine-configs/homelab-node.nix`) additionally run
[comin](https://github.com/nlewo/comin)
(`modules/roles/nixos/server/gitops-updater.nix`), which polls this
repo's `nix/mono-flake` subdirectory and auto-switches: its `main` branch
tracks the `main` branch of this repo, and its `testing` branch tracks
whatever `globals.personalMonorepoBranch` is currently set to
(`project-rockhard/backup-audit`, hardcoded in `flake.nix`) with a
`switch` operation. Deployed homelab nodes therefore follow remote `main`
unless `testing` is selected. See [IMPROVEMENTS.md](IMPROVEMENTS.md) for
the remaining `testing` branch question.

## Local `kind` dev cluster (`qa-cluster`)

`cluster-setup` / `cluster-teardown` create and destroy the `kind` dev
cluster the `terragrunt/qa-cluster` stack and the agent sandbox talk to.
Both are **scripts-flake programs** now:
[`nix/scripts/scripts/cluster-setup`](../scripts/scripts/cluster-setup) and
[`nix/scripts/scripts/cluster-teardown`](../scripts/scripts/cluster-teardown).
The `kubernetes-admin` role
(`modules/roles/universal/kubernetes-admin.nix`) still installs both — from
`inputs.scripts`, so the invocation is plain `cluster-setup` /
`cluster-teardown` on `PATH` — but the code lives in the scripts flake so it
can use that flake's shared libs and be checked by its shellcheck/flake
checks, and can also be run straight from a `nix/scripts` dev shell. (That
makes `inputs.scripts` a hard requirement, satisfied by the same tree: a
local update installs them from your checkout as soon as the files exist,
and a remote update once the branch it fetches carries them — there is no
pin to bump. A tree whose `nix/scripts` predates them still evaluates clean
— `host-evaluation` reads each host's toplevel *name*, which never forces
`environment.systemPackages` — and fails only on a real host build, with
`attribute 'cluster-setup' missing`.) Both
take:

- `--cluster-name <name>` — kind cluster name, default `qa-cluster`.
  kind writes its own kubeconfig cluster/user/context entries as
  `kind-<name>`, but both scripts rename those to the bare cluster name
  right after creation, so the context you type — and the one
  `terragrunt/qa-cluster`'s `kubeconfig_context` inputs name — is
  `qa-cluster`, never `kind-qa-cluster`.
- `-h` / `--help` — usage.

**Local mode only.** The old `cluster-setup --remote <ssh-target>` flow —
with its `--remote-ip` / `--lb-route` flags, the LoadBalancer intent file it
wrote and the `kind-lb-reconciler` service that consumed it — is gone. The
staging cluster it existed for now runs on RKE2 directly on
`big-boi-desktop`; see [Staging
cluster](#staging-cluster-rke2-single-node-on-big-boi-desktop) and its
`staging-cluster-setup` / `staging-cluster-teardown` scripts, which are the
replacement for the kind staging path. `kubernetesAdmin.lbReconciler` and
its `kind-lb-reconciler` unit only ever served that flow's LoadBalancer
intent files, so they were removed with it.

There is deliberately **no flag** for the disposable-registry mirror:
**every** cluster `cluster-setup` creates gets a plain-HTTP containerd
mirror for a registry served from **the calling machine**, written into
the node's containerd hosts directory as a `hosts.toml` file right after
the cluster comes up, so the cluster's nodes can pull what
`operator-reconcile --registry-mode` pushes; see
[Registry mode](#registry-mode).

Every node in the generated `kind` config also mounts the host's
`/nix/store`, so a storage provider that attaches devices over iSCSI
(Longhorn) finds `iscsi_tcp` and its companions instead of failing the
attach the moment the kernel module lookup runs. `kind` already
bind-mounts the host's booted-kernel modules at `/lib/modules` into
linux node containers by itself (adding an extraMount for it collides
with that automatic mount: `Duplicate mount point: /lib/modules`), so
only the store is declared here — the NixOS kernel module tree is a web
of symlinks into store paths and those symlinks only resolve inside the
node if the store is present. The store mount is read-write, since
`kind` extraMounts has no read-only flag.

The store only puts the kernel half in place, though: the node also needs
an iSCSI daemon before Longhorn's V1 engine can bring its frontend up.
`kindest/node` images ship `open-iscsi` (`iscsiadm`, `iscsid`, an
`/etc/iscsi/initiatorname.iscsi`) since kind v0.16.0, but never enable
it — the Debian debconf install leaves `iscsid.service` wanted by
nothing, so only containerd and kubelet come up at boot. `cluster-setup`
therefore enables and starts `iscsid.socket` plus `iscsid.service`
inside `<cluster>-control-plane` right after creation and reports it as a
one-line summary. A failure there is a
warning, never a failed creation (start the daemon by hand, or recreate
the cluster). Without it a Longhorn engine exits at frontend startup
with `can not connect to iSCSI daemon`, and every volume mount on the
cluster crash-loops through attach and remount.

### What a run does

A bare `cluster-setup` creates the `qa-cluster` dev cluster locally with
the API server pinned to `127.0.0.1:6443` (the sandbox's
`network.open_port` grant in
`nix/agentic-ai-stack/personas/work/profile.base.json` matches that port, so the
pin must move together with it), renames kind's `kind-qa-cluster`
kubeconfig entries to `qa-cluster`, then runs `gen-kubeconfig` against
the `qa-cluster` context to (re)write the sandbox's per-cluster scoped
kubeconfig (`kubeconfig-qa-cluster.yaml` in
`${PI_SANDBOX__KUBECONFIG_DIR:-~/.config/pi-sandbox/kubeconfigs}`, plus
the merged `agent-kubeconfig.yaml` view rebuilt from every
`kubeconfig-*.yaml` there — see `nix/agentic-ai-stack/README.md`'s
"Sandbox kubeconfig layout"). `PERSONAL_MONOREPO_LOCATION` must be set
for that last step.

`cluster-teardown` deletes the cluster and strips the `<name>` cluster/
user/context entries from `~/.kube/config` (plus any leftover
`kind-<name>` ones from before the prefix-stripping convention — `kind
delete cluster` only removes those). It deliberately
leaves the sandbox kubeconfigs alone — `gen-kubeconfig` owns that
directory (one `kubeconfig-<context>.yaml` per cluster plus the merged
`agent-kubeconfig.yaml`) and rewrites this cluster's file on every
`cluster-setup` run, so re-run `cluster-setup` to regenerate it.

### Registry mode

Every `kind` cluster `cluster-setup` creates carries a containerd mirror
pointing at a dev machine's disposable image registry, so that
[`operator-reconcile`](../../nix/scripts/scripts/operator-reconcile)
`--registry-mode` can deliver an operator image by pulling it from this
machine instead of pushing it into the node (`kind load` only works against
a `kind` binary and node on the same machine). There is no flag
for it any more — it is always on, because the cost of having it is one
unused file in a cluster that never runs the loop, and a flag would just
be one more thing to forget before discovering the cluster cannot take a
push at all.

Mechanically it is a **`hosts.toml` file written into the node after the
cluster is up** — not a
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

- the address is **this** machine's global IPv4, because the registry is
  served from here, discovered the same way `operator-reconcile` does it
  (macOS: the default-route interface from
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

## Staging cluster (RKE2, single node on `big-boi-desktop`)

`staging-cluster` moves off `kind` and onto a **single-node RKE2 server
running directly as a systemd service** on `big-boi-desktop`, defined by
`modules/roles/nixos/server/staging-rke2.nix` and imported (disabled) by
`machines/x86_64-linux/big-boi-desktop/configuration.nix`. The reason is
storage, not preference: Longhorn's V1 data engine cannot run in `kind` at
all — its frontend attaches volumes over an iSCSI session, and the kernel's
iSCSI netlink support is not network-namespace aware, so the `iscsid` inside
a `kind` node dies with `sendmsg: bug? ctrl_fd 5` (open-iscsi#214, wontfix
upstream). A real host running `openiscsi` (the same `_longhorn.nix` fragment
the prod clusters use) is what the engine expects. This is the staging
cluster now: the kind-based one it replaced is gone (see [Local `kind` dev
cluster](#local-kind-dev-cluster-qa-cluster)), and a successful
`staging-cluster-setup` also gives the agent sandbox a scoped kubeconfig for
it.

**The option is `kubernetesAdmin.stagingRke2.enable`, and it defaults to
`false`.** Importing the module installs nothing: the flag is an *install and
update knob* for the unit, the ArgoCD bootstrap manifests, and the
`/etc/staging-rke2-helper` script with its single passwordless sudo rule.
Turning it on (or rebuilding the host again later, to update any of that) puts
the machinery on disk and nothing else — **the cluster never starts at boot**:
the module forces `rke2-server` out of the boot set, so a rebuild, a switch or
a reboot leaves it down. It only runs once `staging-cluster-setup` is invoked,
and only until `staging-cluster-teardown` is invoked.

A plain reboot therefore leaves the cluster down by design, with its data
intact: `/var/lib/rancher/rke2` and `/var/lib/longhorn` are untouched by a
reboot, so the next `staging-cluster-setup` resumes the same etcd and the same
volumes. Only `staging-cluster-teardown` deletes those directories, and that is
what makes the next setup a brand-new cluster.

Lifecycle, over SSH against `aidan@big-boi-desktop.lan` by default (both take
`-t`/`--target user@host`):

- **`staging-cluster-setup`** (`nix/scripts`) — re-creates the RKE2 bootstrap
  manifests, enables and starts the server plus the iSCSI socket Longhorn
  needs, then waits (up to 5 minutes) for the node to report `Ready`. It then
  generates the agent sandbox's RBAC-scoped kubeconfig for the cluster — the
  same `gen-kubeconfig` run `cluster-setup` does for `kind`, fed the host's
  admin kubeconfig through `--kubeconfig-file` and pointed at the LAN address
  with `--server` — and prints the API address, the sandbox kubeconfig path,
  where ArgoCD is bootstrapping from, and where Longhorn's single-node values
  live. Its first check is that the helper exists and is
  passwordless-sudoable, so an un-rebuilt host fails with that reason instead
  of a confusing wait; if the cluster comes up but the kubeconfig step fails,
  it says so, still reports the cluster as up, and exits non-zero.
- **`staging-cluster-teardown`** — asks the helper's read-only `status`
  subcommand first, and succeeds without doing anything when the host reports
  nothing left of the cluster (server not up, no leftover rke2 process, neither
  `/var/lib/rancher/rke2` nor `/var/lib/longhorn` present). Otherwise it stops the
  server, then deletes `/var/lib/rancher/rke2` and `/var/lib/longhorn`. A stopped
  server with either directory still there is a half-finished teardown, and that
  is refused with nothing deleted, as is any answer the helper could not give.

**Teardown is destructive on purpose: the cluster is ephemeral.** Every
Longhorn replica, and therefore every PVC's data on `staging-cluster`, is
deleted with those two directories. Only what
`kubernetes/argocd/configuration-data/staging-cluster/` declares comes back on
the next `staging-cluster-setup`; anything a workload stored in a PVC does
not.

Every root operation goes through `/etc/staging-rke2-helper`
(`status` / `start` / `stop` / `teardown` / `kubectl`), which the module installs
and for which it writes exactly one `NOPASSWD` sudo rule. That is deliberate: the
scripts reach the host as an ordinary user over SSH, where a sudo password
cannot be typed, and the alternative — sudoers wildcards over `systemctl` and
`rm` — would be far wider than one script that validates its own subcommands.
`status` is the read-only one: it reports the service state, any leftover rke2
process and whether the two data directories exist, and stops, kills and deletes
nothing.

Because the helper is part of the host build, that build has to be **activated**
(`kubernetesAdmin.stagingRke2.enable = true`, `nixos-rebuild switch`) before the
teardown can use it: a host still running the helper from before `status` existed
answers `unknown subcommand: status`, and the teardown refuses rather than
guessing. The refusal names the rebuild, so the fix is a host rebuild, not a
weaker teardown.

**A started cluster tracks the branch you are on, not `main`.** The
bootstrap manifest's ArgoCD `master-stack` Application pins its sources to
the module's `globals.personalMonorepoBranch`, which is baked in at host
build time and cannot know the caller's checkout, so `staging-cluster-setup`
patches every one of its sources' `targetRevision` to
`git rev-parse --abbrev-ref HEAD` of `$PERSONAL_MONOREPO_LOCATION` — the same
invariant the kind flow enforces with
`nix/scripts/scripts/argocd/argocd-update-master-stack-revision`. It retries
for up to 4 minutes while ArgoCD installs itself, warns (and leaves the
cluster up) if the Application never appears, and warns up front when the
branch is not on `origin`: ArgoCD can only serve what that branch's remote
actually has, so an unpushed branch syncs nothing.

Known gaps, left to follow-up work:

- the `kind` path is local-only and lives outside this flake:
  `cluster-setup` / `cluster-teardown` are scripts-flake programs
  (`nix/scripts`), see [Local `kind` dev cluster](#local-kind-dev-cluster-qa-cluster);
- teardown runs without a confirmation prompt, matching `cluster-teardown`'s
  behaviour.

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
   `/run/agenix/llama-server-key` at boot. The pi sandbox launcher
   (`nix/agentic-ai-stack`, via each persona's `launch.json`) reads that file
   for `LLAMA_API_KEY`; big-boi-desktop's unit
   loads the same file via `LoadCredential`.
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
pulled in. Its input is the sibling directory `nix/pf2tools-nix` of whatever
tree is being built (`path:../pf2tools-nix`), so that directory has to exist
there — a local update uses your checkout's copy, a remote one the copy
committed on the branch it fetches (see "Day-to-day updates").

Hyperion's `home.nix` also installs the statblock preview into VS Code, on
top of the extensions `modules/home-manager/modules/vscode.nix` gives every
host:
`pkgs.pf2monster-vscode-preview` from the same overlay, plus
`RicardoFrantz.pdf-preview-next` from the pinned `nix-vscode-extensions`
marketplace set — the viewer whose `pdf-preview-next.preview` editor id the
preview hands its PDF to. Both update modes install the `pf2tools-nix` copy
from the tree they build: a local one your checkout, a remote one the
branch's committed copy. `flake.lock` pins nothing for that input.

## Common tasks

Prefer these scripts (all under `nix/scripts/scripts/`, all require
`PERSONAL_MONOREPO_LOCATION`) over hand-editing files:

- **New machine**:
  [`mono-flake-new-machine`](../scripts/scripts/mono-flake/mono-flake-new-machine)
  — scaffolds `machines/<system>/<name>/` from
  [`blank-machine/`](../scripts/scripts/mono-flake/mono-flake-new-machine/blank-machine),
  the templates beside the script
  (`-s`/`--system`, `-m`/`--machine` to skip the interactive prompts).
- **Copy an existing machine**:
  [`mono-flake-copy-machine`](../scripts/scripts/mono-flake/mono-flake-copy-machine)
  — `-s`/`--source`, `-d`/`--destination`, `-t`/`--target-system`.
- **New module**:
  [`mono-flake-new-module`](../scripts/scripts/mono-flake/mono-flake-new-module)
  — scaffolds a new module from `module.nix.tmpl` (or
  `home-manager-module.nix.tmpl` with `--home-manager`) beside the script, at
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
- **Reclaim Docker disk space**: `docker-reset` — prunes stopped
  containers, then unused images, then the build cache, stopping at the
  first failure. It lives at
  [`docker-reset`](../scripts/scripts/docker-reset) and is installed by
  `modules/roles/universal/development-machine.nix` from `inputs.scripts`, so
  a host has the command only when the `nix/scripts` of the tree being
  rebuilt contains it: a local `update` provides it straight away from your
  checkout, a remote one once the branch it fetches carries it (see
  "Day-to-day updates").
- **Commit your changes**: `kommit` (see the root
  [IMPLEMENTERS.md](../../IMPLEMENTERS.md) for repo-wide tooling).

For anything not covered by a script (e.g. adding a brand-new agenix
secret *file*), see [IMPLEMENTERS.md](IMPLEMENTERS.md#secrets).
