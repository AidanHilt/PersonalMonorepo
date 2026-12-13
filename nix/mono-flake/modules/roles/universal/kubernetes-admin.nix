# This stores common configuration for running kubernetes. Note that this will not have shell configurations, as we like doing those in Home Manager.
# That configuration is located here:

{
  inputs,
  globals,
  pkgs,
  lib,
  machine-config,
  machineDir,
  config,
  ...
}:

let
  # Whether this host is a NixOS one. lib-internal/builders.nix builds
  # `aarch64-darwin` with darwinSystem and everything else with nixosSystem,
  # and machineDir is "<system>/<name>", so this is equivalent to asking
  # "is stdenv darwin?" without the two things that cannot be consulted here:
  # `pkgs` and `config` are both infinite-recursion traps when a module's
  # `config` shape depends on them (nix/mono-flake/IMPLEMENTERS.md), and this
  # has to be a shape question -- see the kubernetesAdmin.lbReconciler option
  # below, whose unit may not even be *defined* on a host without systemd.
  isNixOS = !(lib.hasPrefix "aarch64-darwin/" machineDir);

  clear-namespace = pkgs.writeShellScriptBin "clear-namespace" ''
    # Get the namespace to delete resources from
    NAMESPACE="$1"

    # Verify that the namespace argument was provided
    if [ -z "$NAMESPACE" ]; then
      echo "Usage: $0 <namespace>"
      exit 1
    fi

    # Verify that the namespace exists
    if ! kubectl get namespace "$NAMESPACE" > /dev/null 2>&1; then
      echo "Namespace $NAMESPACE does not exist"
      exit 1
    fi

    # Get all resource types available on the cluster
    RESOURCE_TYPES=$(kubectl api-resources --verbs=delete --namespaced=true -o name | sort)

    # Delete all resources in the namespace
    for RESOURCE_TYPE in $RESOURCE_TYPES; do
      kubectl delete --all "$RESOURCE_TYPE" --namespace="$NAMESPACE"
    done
  '';

  # The cluster name deliberately defaults to "qa-cluster" rather than
  # kind's bare default ("kind" / context "kind-kind") -- see
  # nix/agentic-ai-stack/README.md's "Kubernetes access against a local
  # `kind` cluster" section and terragrunt/qa-cluster's kubeconfig_context
  # inputs, which hardcode "qa-cluster" to match. `--cluster-name <name>`
  # overrides it.
  #
  # kind always writes its own kubeconfig cluster/user/context entries under
  # "kind-<name>". Both flows below rename those to the BARE cluster name
  # right after they appear (after `kind create cluster` locally, and after
  # fetching the admin kubeconfig in remote mode), so the context everyone
  # types is "qa-cluster", never "kind-qa-cluster". `--remote <ssh-target>`
  # creates the cluster on a remote NixOS host instead of locally, with its
  # API server exposed on that host's LAN address; `--remote-ip <addr>` pins
  # that address instead of discovering it over SSH. EVERY cluster this script
  # creates gets a plain-HTTP containerd mirror for a disposable registry
  # served from the CALLER machine (fixed port 5000, address discovered here)
  # written into its node as a containerd hosts.toml AFTER the cluster comes
  # up -- there is no flag for it -- which is what makes the registry pushes
  # `operator-reconcile --registry-mode` makes pullable; see
  # kubernetes/operators/README.md's "Local dev loop". A hosts-dir file rather
  # than a kind containerdConfigPatches entry on purpose: these node images run
  # containerd 2.x, which dropped the containerd 1.x registry config scheme a
  # patch used to target (see install_registry_hostsmirror below). Remote
  # mode also asks the
  # remote host to route the cluster's metallb LoadBalancer pool onto the LAN
  # (see the "LAN routing for the LoadBalancer pool" comment in the script),
  # taking the range from the cluster's own metallb-config.yaml unless
  # `--lb-route <addr-or-range>` overrides it. Nothing privileged happens on
  # the caller's side of that: cluster-setup only writes an intent file over
  # plain ssh, and the kind-lb-reconciler service the remote host can enable
  # (kubernetesAdmin.lbReconciler.enable, defined below and scheduled only on
  # NixOS hosts) converges that intent into host state -- sysctls, /32
  # routes -- as root, on a 15s loop. See
  # nix/mono-flake/README.md ("Local and remote kind dev clusters") for both
  # flows.
  cluster-setup = pkgs.writeShellScriptBin "cluster-setup" ''
    set -euo pipefail

    CLUSTER_NAME="qa-cluster"
    REMOTE_TARGET=""
    REMOTE_IP=""
    # Space-separated `--lb-route` values, in the order they were given; the
    # flag is repeatable. LB_ROUTE_EXPLICIT stays 0 until one is seen, which
    # is what separates "the caller asked for these exactly" (bad value =
    # hard failure) from "the cluster's own metallb-config.yaml supplied
    # them" (bad value = ignored with a warning).
    LB_ROUTE_ARGS=""
    LB_ROUTE_EXPLICIT=0

    usage() {
      cat <<EOF
    usage: cluster-setup [--cluster-name <name>] [--remote <ssh-target>]
                         [--remote-ip <addr>] [--lb-route <addr-or-range>]...

      --cluster-name <name>  kind cluster name (default: qa-cluster); the
                             kubeconfig context is the bare cluster name
      --remote <ssh-target>  create the cluster over SSH on <ssh-target>
                             (e.g. aidan@big-boi-desktop), with the API
                             server exposed on that host's LAN address
      --remote-ip <addr>     pin the remote host's LAN IPv4 address instead
                             of discovering it over SSH (requires --remote)
      --lb-route <addr-or-range>
                             remote mode only, repeatable: make the remote
                             host route this LoadBalancer address (or an a-b
                             range inside one /24) to the cluster, instead of
                             taking the range from the cluster's
                             metallb-config.yaml addresses list
      -h, --help             show this help

    Every cluster created here gets a plain-HTTP containerd mirror pointing at
    a disposable registry served from THIS machine at <lan-ip>:5000 -- the LAN
    address is discovered here, the port is a fixed convention. That is what
    lets 'operator-reconcile --registry-mode' push an image here and the
    cluster's nodes pull it, which matters most for a remote cluster, where
    'kind load' cannot reach the node. The mirror is a hosts.toml file written
    into the node's /etc/containerd/certs.d/<lan-ip>:5000/ AFTER the cluster
    comes up -- deliberately not a kind config patch, because these nodes run
    containerd 2.x, which dropped the containerd 1.x registry config scheme
    such a patch targets. containerd watches that hosts directory, so it picks
    the file up live and no restart is involved. A cluster created by an older
    cluster-setup carries no such file, and kind will not create over an
    existing cluster, so gaining it (or a different address) means recreating:
    cluster-teardown, then cluster-setup.

    Every cluster created here also loses kind's own default StorageClass
    annotation: kind ships StorageClass 'standard' (rancher.io/local-path)
    marked default, and Longhorn -- which this repo runs as THE default class --
    creates a second default, so an unqualified PVC would bind to either. The
    annotation is stripped from 'standard' right after creation, leaving
    Longhorn's class as the only default. That does not help a cluster created
    before this existed; the same patch by hand is:
      kubectl patch storageclass standard --type=merge -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":null}}}'
    EOF
    }

    while [ $# -gt 0 ]; do
      case "$1" in
      --cluster-name)
        shift
        CLUSTER_NAME="''${1:?--cluster-name requires a value}"
        shift
        ;;
      --cluster-name=*)
        CLUSTER_NAME="''${1#--cluster-name=}"
        shift
        ;;
      --remote)
        shift
        REMOTE_TARGET="''${1:?--remote requires an ssh target}"
        shift
        ;;
      --remote=*)
        REMOTE_TARGET="''${1#--remote=}"
        shift
        ;;
      --remote-ip)
        shift
        REMOTE_IP="''${1:?--remote-ip requires an IPv4 address}"
        shift
        ;;
      --remote-ip=*)
        REMOTE_IP="''${1#--remote-ip=}"
        shift
        ;;
      --lb-route)
        shift
        LB_ROUTE_ARGS="$LB_ROUTE_ARGS ''${1:?--lb-route requires an IPv4 address or an a-b range}"
        LB_ROUTE_EXPLICIT=1
        shift
        ;;
      --lb-route=*)
        LB_ROUTE_ARGS="$LB_ROUTE_ARGS ''${1#--lb-route=}"
        LB_ROUTE_EXPLICIT=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        echo "error: unknown argument: $1" >&2
        usage >&2
        exit 1
        ;;
      esac
    done

    # --remote-ip only has a meaning for a cluster that lives on another
    # host: local mode pins the API server to loopback on purpose.
    if [ -n "$REMOTE_IP" ] && [ -z "$REMOTE_TARGET" ]; then
      echo "error: --remote-ip requires --remote <ssh-target>; local mode always uses the loopback pin." >&2
      exit 1
    fi

    # Same reasoning for --lb-route: a LoadBalancer route is installed on the
    # host the cluster lives on, and local mode's metallb pool already sits
    # on the same docker bridge as its kind nodes, so nothing needs routing.
    if [ -n "$LB_ROUTE_ARGS" ] && [ -z "$REMOTE_TARGET" ]; then
      echo "error: --lb-route requires --remote <ssh-target>; local mode's LoadBalancer pool is already reachable on the docker bridge." >&2
      exit 1
    fi

    # ---- disposable LAN registry mirror (always on) --------------------
    # The registry itself is not created here: `operator-reconcile
    # --registry-mode` serves one from THIS machine for the length of a single
    # sync cycle. All this script contributes is the containerd mirror that
    # lets a node pull from it over plain HTTP, because containerd only trusts
    # unencrypted HTTP for localhost by default.
    #
    # The mirror is a hosts.toml file dropped into the node's containerd
    # hosts directory AFTER the cluster is up (see
    # install_registry_hostsmirror below), never a containerdConfigPatches
    # entry in the kind config: kind v0.27+ node images already set
    # /etc/containerd/certs.d as containerd's registry config_path, and the
    # node images this creates (kindest/node v1.35.0) run containerd 2.x,
    # which REMOVED the containerd 1.x registry config scheme
    # ([plugins."io.containerd.grpc.v1.cri".registry.*]) that a patch would
    # have to target. A patch in that scheme is not merely ignored -- it keeps
    # containerd from starting at all, and `kubeadm init` then times out
    # waiting for the kubelet. The hosts-dir file avoids the whole problem and
    # is the mechanism containerd 2.x documents and kind's own local-registry
    # guide uses; containerd picks files in that directory up live, so nothing
    # has to be restarted.
    #
    # It is installed unconditionally, with no opt-in flag, so that a cluster
    # is always ready for a registry-mode dev loop -- a flag would just be one
    # more thing to forget before discovering the cluster has no mirror. The
    # cost of having it on is one unused file in a cluster that never runs the
    # loop.
    #
    # The port is a fixed convention (5000) rather than a flag: this file and
    # nix/scripts' operator-reconcile live in different flakes and share no
    # constant, so the number is hand-synchronized. It is also the port the
    # registry convention (and `crane registry serve`) uses.
    REGISTRY_PORT=5000
    REGISTRY_ADDR=""
    REGISTRY_SUMMARY="omitted (no usable caller LAN IPv4 discovered)"

    # Candidate global IPv4 addresses of THIS machine (the caller, never the
    # remote host -- the registry runs here), one per line, best guess first.
    # Unprivileged and read-only, and deliberately the same probe shape as
    # operator-reconcile's copy of this logic: route(8)+ipconfig(8) (then
    # ifconfig(8)) on macOS, whose default-route interface is the segment the
    # kind node dials, and iproute2 on Linux -- the same `ip -4 -o addr show
    # scope global` form the remote probe below uses.
    list_caller_ipv4() {
      case "$(uname -s)" in
      Darwin)
        local iface
        iface="$(route -n get default 2>/dev/null | awk '$1 == "interface:" { print $2; exit }')"
        if [ -n "$iface" ]; then
          ipconfig getifaddr "$iface" 2>/dev/null || true
        fi
        # Every other configured interface, as a fallback: the default route
        # is not necessarily the segment the cluster is on (a VPN can be up,
        # or this machine can be on Wi-Fi while the cluster's host is wired).
        ifconfig 2>/dev/null | awk '/^[[:space:]]*inet / { print $2 }'
        ;;
      *)
        ip -4 -o addr show scope global 2>/dev/null | awk '{ print $4 }'
        ;;
      esac
    }

    # An address that is loopback, link-local or unspecified reaches some
    # machine's own stack, never the LAN, so it can never be the address a kind
    # node pulls from. IPv6 is rejected too: the mirror is written as a bare
    # host:port.
    is_unusable_registry_ip() {
      case "$1" in
      "" | 0.0.0.0 | "::" | ::1 | 127.* | 169.254.*) return 0 ;;
      esac
      printf '%s\n' "$1" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || return 0
      return 1
    }

    # Unquoted on purpose: the probe prints one address per line and this loop
    # is what splits them.
    for registry_candidate in $(list_caller_ipv4); do
      registry_candidate="''${registry_candidate%%/*}" # `ip -o` prints 192.168.86.40/24
      if is_unusable_registry_ip "$registry_candidate"; then
        continue
      fi
      REGISTRY_ADDR="''${registry_candidate}:$REGISTRY_PORT"
      break
    done
    # A missing address is NOT fatal. The mirror is on by default now, so
    # aborting would make cluster creation impossible on a machine whose LAN
    # interface is momentarily down -- for a feature most clusters never use.
    # Warn loudly with the reasoning and everything that was probed, then carry
    # on and create the cluster without a mirror file: the only thing lost is
    # `operator-reconcile --registry-mode` against this cluster, and that can
    # be had later by recreating the cluster once the address is discoverable
    # (the file is written straight after creation).
    if [ -z "$REGISTRY_ADDR" ]; then
      echo "warning: could not discover a global IPv4 address on this machine, so the disposable-registry containerd mirror is being OMITTED: no hosts.toml will be written into $CLUSTER_NAME's node." >&2
      echo "warning: probed 'route -n get default' + 'ipconfig getifaddr <iface>' + 'ifconfig' on macOS, and 'ip -4 -o addr show scope global' on Linux; every candidate was loopback, link-local, IPv6 or absent." >&2
      echo "warning: consequences: 'operator-reconcile --registry-mode' cannot deliver to this cluster (its nodes have nowhere to pull from). kind-load delivery is unaffected. To fix it later, bring up the interface on the same LAN as the kind node and recreate the cluster (cluster-teardown, then cluster-setup) -- the file is written into the node right after creation." >&2
    else
      REGISTRY_SUMMARY="$REGISTRY_ADDR (plain-HTTP containerd mirror via a hosts.toml written into the node after creation)"
      echo "==> disposable registry address $REGISTRY_ADDR (port $REGISTRY_PORT is fixed; the mirror is written into the node after creation)."
    fi

    # The hosts.toml body, in exactly the shape kind's local-registry guide and
    # the containerd 2.x docs use for a plain-HTTP registry: one host entry and
    # no TLS material. Printed rather than written inline so it can be piped
    # into `docker exec -i ... cp /dev/stdin` unchanged, on either machine, and
    # so the indentation of the second line is exactly what lands in the file.
    print_registry_hosts_toml() {
      printf '[host."http://%s"]\n' "$REGISTRY_ADDR"
      printf '  capabilities = ["pull", "resolve"]\n'
    }

    # Write that file into the cluster's control-plane node container, which is
    # the whole mirror installation -- see the "disposable LAN registry mirror"
    # comment above for why it is a hosts-dir file and not a kind config patch.
    #
    # kind names node containers <cluster>-control-plane and this flow always
    # creates exactly one control-plane node, so the file only has to land in
    # that one. Remote mode reaches the same docker daemon over ssh, with the
    # payload piped through the ssh stdin -- the same transport shape the
    # LoadBalancer intent write below uses.
    #
    # A failure here is NEVER fatal: a cluster without the mirror file is still
    # a created cluster, and every other delivery path (kind load) is
    # unaffected. It warns with the consequences and leaves the retry to a
    # recreate (kind refuses to create over an existing cluster, so there is no
    # cheaper way to re-run this write until cluster-teardown has run).
    install_registry_hostsmirror() {
      local node_container hosts_dir installed

      # Discovery already warned when this is empty; nothing to install.
      [ -n "$REGISTRY_ADDR" ] || return 0

      node_container="$CLUSTER_NAME-control-plane"
      hosts_dir="/etc/containerd/certs.d/$REGISTRY_ADDR"
      installed=0

      if [ -n "$REMOTE_TARGET" ]; then
        if ssh "$REMOTE_TARGET" "docker exec $node_container mkdir -p $hosts_dir" &&
          print_registry_hosts_toml |
            ssh "$REMOTE_TARGET" "docker exec -i $node_container cp /dev/stdin $hosts_dir/hosts.toml"; then
          installed=1
        fi
      else
        if docker exec "$node_container" mkdir -p "$hosts_dir" &&
          print_registry_hosts_toml |
            docker exec -i "$node_container" cp /dev/stdin "$hosts_dir/hosts.toml"; then
          installed=1
        fi
      fi

      if [ "$installed" -eq 1 ]; then
        REGISTRY_SUMMARY="$REGISTRY_ADDR (hosts.toml written into the node at $hosts_dir/hosts.toml after creation)"
        echo "==> Registry mirror for $REGISTRY_ADDR installed in $node_container at $hosts_dir/hosts.toml."
        echo "    containerd watches that hosts directory, so it picks the file up live (no restart). No registry runs on it right now: 'operator-reconcile --registry-mode' serves a disposable one for each sync cycle."
      else
        REGISTRY_SUMMARY="$REGISTRY_ADDR (hosts.toml NOT written into the node; 'operator-reconcile --registry-mode' pulls will not resolve)"
        echo "warning: could not write $hosts_dir/hosts.toml into $node_container, so $CLUSTER_NAME has no plain-HTTP registry mirror." >&2
        echo "         'operator-reconcile --registry-mode' pulls will not resolve against it (containerd refuses plain HTTP for a non-loopback registry); kind-load delivery is unaffected, and the cluster itself is fine." >&2
        echo "         recreate the cluster (cluster-teardown, then cluster-setup) to write the file once 'docker exec' works on the node." >&2
      fi
    }

    # kindest/node images have shipped open-iscsi (iscsiadm, iscsid and an
    # /etc/iscsi/initiatorname.iscsi) since kind v0.16.0, but nothing ever
    # enables the daemon: the Debian debconf install that puts it there does
    # not mark iscsid.service wanted by multi-user.target (only containerd and
    # kubelet are). Longhorn's V1 engine brings its frontend up over iSCSI, so
    # without iscsid running the engine exits at startup with "can not connect
    # to iSCSI daemon (111)" and every volume on the cluster cycles
    # attach -> DetachedUnexpectedly -> remount -> pod deleted forever.
    #
    # Starting it in the node container right after creation is the whole fix,
    # and there is no cheaper moment: kind refuses to create over an existing
    # cluster, so a cluster that comes up without it needs a manual
    # `docker exec` or a recreate. Same node container name and the same
    # local/remote docker split as install_registry_hostsmirror above.
    #
    # A failure here is NEVER fatal, exactly like the registry mirror: the
    # cluster is still a created cluster, and the daemon only has to be up by
    # the time Longhorn's first engine starts.
    enable_node_iscsid() {
      local node_container started active

      node_container="$CLUSTER_NAME-control-plane"
      started=0
      active=0

      # open-iscsi is what puts iscsid in the image, so the binary is the
      # feature probe. A node without it (a pre-0.16 kindest/node, or a custom
      # image) has nothing to enable: no-op quietly, no warning.
      if [ -n "$REMOTE_TARGET" ]; then
        ssh "$REMOTE_TARGET" "docker exec $node_container sh -c 'command -v iscsid >/dev/null 2>&1'" || return 0
      else
        docker exec "$node_container" sh -c 'command -v iscsid >/dev/null 2>&1' || return 0
      fi

      # enable --now does both halves in one shot: it wires the units into
      # multi-user.target (so a restarted node comes back with the daemon
      # already running) and starts them for this boot.
      if [ -n "$REMOTE_TARGET" ]; then
        if ssh "$REMOTE_TARGET" "docker exec $node_container systemctl enable --now iscsid.socket iscsid.service" >/dev/null 2>&1; then
          started=1
        fi
      else
        if docker exec "$node_container" systemctl enable --now iscsid.socket iscsid.service >/dev/null 2>&1; then
          started=1
        fi
      fi

      # `docker exec` can land while the node is still activating its own
      # default.target, and the enable half then takes the whole call down with
      # it. One plain `start` retry covers that ordering; if it fails too, the
      # warning below is the honest answer.
      if [ "$started" -eq 0 ]; then
        if [ -n "$REMOTE_TARGET" ]; then
          if ssh "$REMOTE_TARGET" "docker exec $node_container systemctl start iscsid.socket iscsid.service" >/dev/null 2>&1; then
            started=1
          fi
        else
          if docker exec "$node_container" systemctl start iscsid.socket iscsid.service >/dev/null 2>&1; then
            started=1
          fi
        fi
      fi

      # Verify rather than trust the exit status: what Longhorn needs is a
      # daemon it can talk to, so ask systemd whether the unit is active (its
      # runtime directory is the fallback for the beat between socket
      # activation and the service).
      if [ "$started" -eq 1 ]; then
        if [ -n "$REMOTE_TARGET" ]; then
          if ssh "$REMOTE_TARGET" "docker exec $node_container sh -c 'systemctl is-active iscsid >/dev/null 2>&1 || [ -e /run/iscsid ]'"; then
            active=1
          fi
        else
          if docker exec "$node_container" sh -c 'systemctl is-active iscsid >/dev/null 2>&1 || [ -e /run/iscsid ]'; then
            active=1
          fi
        fi
      fi

      if [ "$active" -eq 1 ]; then
        echo "==> iSCSI daemon (iscsid.socket + iscsid.service) enabled and running in $node_container, so Longhorn engines in $CLUSTER_NAME can bring their iSCSI frontend up and attach volumes."
      else
        echo "warning: iscsid is installed in $node_container but could not be started, so Longhorn V1 engines in $CLUSTER_NAME will exit while bringing up their iSCSI frontend and every volume mount will crash-loop (can not connect to iSCSI daemon)." >&2
        echo "         start it by hand ('systemctl start iscsid.socket iscsid.service' inside the node container), or recreate the cluster (cluster-teardown, then cluster-setup) so this runs right after creation." >&2
      fi
    }

    # kind writes its own cluster/user/context entries under "kind-<name>"
    # (all three share that name). Rename them to the bare cluster name, so
    # the context people type -- and the one terragrunt/<cluster>'s
    # kubeconfig_context inputs name -- carries no kind- prefix. No-op
    # (exit 0, file untouched) when there are no "kind-<name>" entries, so
    # it is safe on an already-renamed kubeconfig. Uses kubectl and jq, both
    # installed by this module.
    strip_kind_prefix() {
      local kubeconfig_file="$1"
      local prefixed="kind-$CLUSTER_NAME"
      local current stripped rewritten

      [ -f "$kubeconfig_file" ] || return 0

      current="$(kubectl --kubeconfig "$kubeconfig_file" config view --raw -o json)"
      if ! printf '%s' "$current" | jq -e --arg old "$prefixed" '
        (.clusters // [] | any(.name == $old))
        or (.users // [] | any(.name == $old))
        or (.contexts // [] | any(.name == $old))
        or ."current-context" == $old
      ' >/dev/null; then
        return 0
      fi

      # Rewrite the names in the JSON form (kubectl reads a JSON kubeconfig
      # fine), then let kubectl re-serialize it as YAML so the file keeps the
      # format kind and every other consumer wrote it in. `lastwins` collapses
      # a duplicate name onto its LAST occurrence: re-running cluster-setup
      # appends kind-<name> entries to a file that already holds the
      # previously renamed <name> ones, and a kubeconfig with two entries of
      # the same name is not usable -- the freshly created entry (appended last)
      # is the one to keep.
      stripped="$(mktemp)"
      rewritten="$(mktemp)"
      printf '%s' "$current" | jq --arg old "$prefixed" --arg new "$CLUSTER_NAME" '
        def lastwins:
          reduce .[] as $x ([];
            if any(.[]; .name == $x.name) then map(if .name == $x.name then $x else . end)
            else . + [$x] end);

        .clusters = ((.clusters // []) | map(if .name == $old then .name = $new else . end) | lastwins)
        | .users = ((.users // []) | map(if .name == $old then .name = $new else . end) | lastwins)
        | .contexts = ((.contexts // []) | map(
            (if .name == $old then .name = $new else . end)
            | (if .context.cluster == $old then .context.cluster = $new else . end)
            | (if .context.user == $old then .context.user = $new else . end)
          ) | lastwins)
        | (if ."current-context" == $old then ."current-context" = $new else . end)
      ' >"$stripped"
      kubectl --kubeconfig "$stripped" config view --raw -o yaml >"$rewritten"
      mv "$rewritten" "$kubeconfig_file"
      rm -f "$stripped"

      echo "==> Renamed kubeconfig entries $prefixed -> $CLUSTER_NAME in $kubeconfig_file."
    }

    # ---- default StorageClass: kind's own has to lose the annotation ----
    # kind creates StorageClass "standard" (rancher.io/local-path) already marked
    # default, and Longhorn -- which every cluster in this repo runs as THE
    # default class (configuration-data/<cluster>/longhorn.yaml sets
    # persistence.defaultClass) -- creates a second default. Two defaults on one
    # cluster mean an unqualified PVC binds to whichever class the controller
    # happened to pick, which is the sort of thing that works until it does not.
    # Longhorn keeps the default (the repo-wide convention, and rclone-bridge's
    # cache volume and other charts leave storageClassName unset because the
    # default has to be RWX-capable), so strip kind's annotation right after
    # creation, while the cluster still holds nothing.
    #
    # Longhorn is wave -10 in master-stack, so the window in which no class is
    # default is short. This only runs for a cluster created by this script:
    # kind refuses to create over an existing cluster, so a cluster that already
    # has the overlap has to be patched by hand (same payload as below), or
    # recreated with cluster-teardown + cluster-setup.
    strip_kind_default_storageclass() {
      local kubeconfig="$1"
      local kctx="$2"

      # A cluster without "standard" is not an error (something already removed
      # it), so a missing class is a no-op rather than a failed creation.
      if ! kubectl --kubeconfig "$kubeconfig" --context "$kctx" get storageclass standard >/dev/null 2>&1; then
        return 0
      fi

      if kubectl --kubeconfig "$kubeconfig" --context "$kctx" patch storageclass standard \
        --type=merge \
        -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":null}}}' >/dev/null; then
        echo "==> Removed the default-class annotation from StorageClass 'standard' in $kctx, leaving Longhorn's class as the only default (see strip_kind_default_storageclass above)."
      else
        # Never fatal, same as the registry mirror: the cluster is up and usable,
        # and the only consequence is an ambiguous default class.
        echo "warning: could not remove the default-class annotation from StorageClass 'standard' in $kctx, so $kctx now has two default StorageClasses and unqualified PVCs may bind to either." >&2
        echo "         patch it by hand, or recreate the cluster (cluster-teardown, then cluster-setup) so this runs with a working kubectl." >&2
      fi
    }

    if [ -z "$REMOTE_TARGET" ]; then
      # ---- local mode (default) --------------------------------------
      cat <<EOF | kind create cluster --name "$CLUSTER_NAME" --config=-
    kind: Cluster
    apiVersion: kind.x-k8s.io/v1alpha4
    # Pin the API server to a fixed loopback port so the sandbox's
    # network.open_port grant in nix/agentic-ai-stack/profiles/work.base.json
    # matches it. Without this stanza kind random-picks the port on every
    # cluster creation, which breaks sandboxed kubectl access.
    networking:
      apiServerAddress: 127.0.0.1
      apiServerPort: 6443
    nodes:
    - role: control-plane
      kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
      extraPortMappings:
      - containerPort: 80
        hostPort: 80
        protocol: TCP
      - containerPort: 443
        hostPort: 443
        protocol: TCP
      # Longhorn storage engines need the host kernel modules (iscsi_tcp and
      # friends) inside the node for iSCSI. kind already bind-mounts the
      # host's /lib/modules into linux node containers by itself; the NixOS
      # kernel module packages are symlink webs into /nix/store, so the store
      # must be mounted for those symlinks to resolve (mounted read-write;
      # kind extraMounts has no read-only flag).
      extraMounts:
      - hostPath: /nix/store
        containerPath: /nix/store
    EOF

      # The cluster exists now, so the plain-HTTP registry mirror can be
      # written into its node -- a hosts.toml file dropped into the node's
      # containerd hosts directory, never a kind config patch (see
      # install_registry_hostsmirror above). Never fatal.
      install_registry_hostsmirror

      # The node is up, so its iSCSI daemon can be enabled and started -- the
      # frontend Longhorn's V1 engines attach through (see
      # enable_node_iscsid above). Never fatal.
      enable_node_iscsid

      # Rewrite the freshly created kubeconfig's "kind-<name>" entries to
      # the bare cluster name before generating the sandbox kubeconfig, so
      # both carry the stripped context. kind wrote them to whatever file
      # its own kubeconfig path resolves to ($KUBECONFIG, else
      # ~/.kube/config); take the first KUBECONFIG component so a
      # colon-separated list still resolves to that single file.
      LOCAL_KUBECONFIG="''${KUBECONFIG:-$HOME/.kube/config}"
      LOCAL_KUBECONFIG="''${LOCAL_KUBECONFIG%%:*}"
      strip_kind_prefix "$LOCAL_KUBECONFIG"

      # Now that the context is reachable under its bare name, drop kind's
      # default-StorageClass annotation (see strip_kind_default_storageclass
      # above). Never fatal.
      strip_kind_default_storageclass "$LOCAL_KUBECONFIG" "$CLUSTER_NAME"

      # After the cluster is up, write an RBAC-scoped kubeconfig to the
      # agentic-ai-stack's default kubeconfig directory, using the target
      # context's own API server address (host-resolvable, with certificate
      # SANs that already cover loopback). This replaces only this
      # cluster's per-cluster file and rebuilds the merged view --
      # gen-kubeconfig.sh owns $PI_SANDBOX__KUBECONFIG_DIR (default
      # ~/.config/pi-sandbox/kubeconfigs) and keeps the other clusters'
      # entries.
      if [ -z "''${PERSONAL_MONOREPO_LOCATION:-}" ]; then
        echo "error: PERSONAL_MONOREPO_LOCATION is not set -- cannot locate nix/agentic-ai-stack to generate the pi-sandbox kubeconfig." >&2
        exit 1
      fi

      nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#gen-kubeconfig" -- "$CLUSTER_NAME" --yes
    else
      # ---- remote mode -----------------------------------------------
      # The cluster runs on <ssh-target> and its API server listens on every
      # interface there (networking.apiServerAddress 0.0.0.0), so the caller
      # -- and the agent sandbox -- reach it directly over the LAN instead of
      # through a tunnel/forwarder process. Nothing beyond kind and a
      # container runtime needs to exist on the remote host: the manifest is
      # piped in over stdin, and the API server's address is resolved on the
      # REMOTE host over SSH (see below), with the caller's own getent/dig
      # only as a fallback.
      REMOTE_HOSTNAME="''${REMOTE_TARGET#*@}"

      # True when a candidate address cannot be an API server URL we may bake
      # into a kubeconfig: empty, loopback (127.0.0.0/8, ::1), link-local
      # (169.254.0.0/16) or unspecified (0.0.0.0, ::). Dialling any of those
      # reaches the caller's own stack, not the remote cluster.
      is_unusable_address() {
        case "$1" in
        "" | 0.0.0.0 | "::" | ::1 | 127.* | 169.254.*) return 0 ;;
        *) return 1 ;;
        esac
      }

      # Where the API server address comes from, in priority order:
      #
      # 1. An explicit `--remote-ip <addr>`. It is THE address: every probe
      #    below is skipped, which is what makes it usable when the remote
      #    host holds several (or oddly named) interfaces.
      # 2. Enumeration ON the remote host, because the caller's resolver is
      #    not authoritative for the homelab's .lan names: macOS's resolver
      #    answers NXDOMAIN for big-boi-desktop.lan, and getaddrinfo then
      #    synthesizes a loopback alias (127.0.0.2) that no kubeconfig can
      #    dial. The probe is portable: prefer `ip -4 -o addr show scope
      #    global` (iproute2) and only fall back to `hostname -I` when that
      #    produced nothing -- `hostname -I` is not universally supported
      #    (big-boi-desktop's hostname rejects the flag).
      # 3. The caller's own getent/dig (see below).
      #
      # Whichever wins, the address is the first IPv4 candidate that is
      # neither loopback nor link-local, and the strategy that produced it is
      # recorded in $RESOLVE_SOURCE for the summary.
      RESOLVED_IP=""
      RESOLVE_SOURCE=""
      if [ -n "$REMOTE_IP" ]; then
        case "$REMOTE_IP" in
        *:*)
          echo "error: --remote-ip $REMOTE_IP is not an IPv4 address; pass the remote host's LAN IPv4 address (e.g. 192.168.86.40)." >&2
          exit 1
          ;;
        esac
        if is_unusable_address "$REMOTE_IP"; then
          echo "error: --remote-ip $REMOTE_IP is not a usable API server address: loopback, link-local and unspecified addresses reach the caller's own stack, not the remote cluster." >&2
          echo "       pass the remote host's routable LAN address, or drop --remote-ip to discover it over SSH." >&2
          exit 1
        fi
        RESOLVED_IP="$REMOTE_IP"
        RESOLVE_SOURCE="--remote-ip override"
      fi

      REMOTE_PROBE=""
      REMOTE_STRATEGY=""
      if [ -z "$RESOLVED_IP" ]; then
        # The probe's first line names the strategy that produced output
        # ("strategy: <name>"); every following line is raw probe output --
        # an `ip -o` line such as `2: eth0    inet 192.168.86.40/24 brd
        # ... scope global eth0`, or `hostname -I`'s space-separated
        # addresses -- that the token loop below reduces to IPv4 candidates.
        # No shell parameter expansion with braces appears in the remote
        # script on purpose: it is a plain POSIX shell snippet run by
        # whatever shell the target's ssh gives it.
        if REMOTE_PROBE="$(ssh "$REMOTE_TARGET" '
          if command -v ip >/dev/null 2>&1; then
            remote_probe_ips="$(ip -4 -o addr show scope global 2>/dev/null || true)"
          else
            remote_probe_ips=""
          fi
          if [ -n "$remote_probe_ips" ]; then
            echo "strategy: ip -o addr"
            printf "%s\n" "$remote_probe_ips"
          else
            echo "strategy: hostname -I"
            hostname -I 2>/dev/null || true
          fi
        ' 2>/dev/null)"; then
          case "$REMOTE_PROBE" in
          "strategy: "*)
            REMOTE_STRATEGY="$(printf '%s\n' "$REMOTE_PROBE" | head -n 1)"
            REMOTE_STRATEGY="''${REMOTE_STRATEGY#strategy: }"
            REMOTE_PROBE="$(printf '%s\n' "$REMOTE_PROBE" | tail -n +2)"
            ;;
          esac
          for remote_ip in $REMOTE_PROBE; do
            remote_ip="''${remote_ip%%/*}" # `ip -o` prints 192.168.86.40/24
            case "$remote_ip" in
            *:*) continue ;; # IPv6, including ::1
            esac
            printf '%s\n' "$remote_ip" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || continue
            is_unusable_address "$remote_ip" && continue
            RESOLVED_IP="$remote_ip"
            RESOLVE_SOURCE="ssh $REMOTE_TARGET $REMOTE_STRATEGY"
            break
          done
        else
          echo "warning: 'ssh $REMOTE_TARGET' address probe failed; trying the caller's resolver instead." >&2
        fi
      fi

      # Caller-side fallback, only when neither --remote-ip nor the SSH-side
      # enumeration yielded anything usable.
      # getent where it exists (NixOS), dig elsewhere (Darwin); either may be
      # absent. Loopback/unspecified answers are IGNORED rather than trusted:
      # getaddrinfo synthesizes 127.0.0.2 for a name it cannot resolve, which
      # is exactly the unreachable address that must not reach a kubeconfig.
      if [ -z "$RESOLVED_IP" ]; then
        if command -v getent >/dev/null 2>&1; then
          RESOLVED_IP="$(getent ahostsv4 "$REMOTE_HOSTNAME" 2>/dev/null | awk 'NR == 1 { print $1 }' || true)"
        fi
        if is_unusable_address "$RESOLVED_IP" && command -v dig >/dev/null 2>&1; then
          RESOLVED_IP="$(dig -4 +short A "$REMOTE_HOSTNAME" 2>/dev/null | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | head -n 1 || true)"
        fi
        if is_unusable_address "$RESOLVED_IP"; then
          RESOLVED_IP=""
        else
          RESOLVE_SOURCE="caller-side getent/dig for $REMOTE_HOSTNAME"
        fi
      fi

      # Hard stop rather than write a kubeconfig nobody can dial: with no
      # usable address, everything this flow writes (the fetched admin
      # kubeconfig, the merged view, and the pi-sandbox kubeconfig
      # gen-kubeconfig mints from $SERVER_URL) would point at a loopback or
      # unspecified URL. A hostname-only fallback is not good enough either --
      # the caller may not be able to resolve it at all.
      if is_unusable_address "$RESOLVED_IP"; then
        echo "error: no reachable address for the API server of $REMOTE_HOSTNAME." >&2
        echo "       tried 'ssh $REMOTE_TARGET ip -4 -o addr show scope global', then 'ssh $REMOTE_TARGET hostname -I' as a legacy fallback (first non-loopback, non-link-local IPv4 candidate), then the caller's getent/dig; none produced a usable address." >&2
        echo "       kubeconfig entries have to be reachable, so refusing to write a loopback/unspecified API server URL." >&2
        echo "       check that the remote host holds a routable LAN address and that 'ssh $REMOTE_TARGET' works, or pass --remote-ip <addr> to pin the address, then re-run." >&2
        exit 1
      fi

      SERVER_HOST="$RESOLVED_IP"
      SERVER_URL="https://''${SERVER_HOST}:6443"
      CERT_SANS=("$REMOTE_HOSTNAME" "$RESOLVED_IP")
      echo "==> API server address $SERVER_HOST (resolved via $RESOLVE_SOURCE); certificate SANs: ''${CERT_SANS[*]}."

      KIND_CONFIG="$(mktemp)"
      FETCHED_KUBECONFIG="$(mktemp)"
      KUBEDIR="$HOME/.kube"
      mkdir -p "$KUBEDIR"
      MERGED_KUBECONFIG="$(mktemp "$KUBEDIR/.config.merged.XXXXXX")"
      PURGED_KUBECONFIG="$(mktemp "$KUBEDIR/.config.purged.XXXXXX")"
      trap 'rm -f "$KIND_CONFIG" "$FETCHED_KUBECONFIG" "$MERGED_KUBECONFIG" "$PURGED_KUBECONFIG"' EXIT

      # Same kubelet node-labels / extraPortMappings stanza as local mode
      # (ingress-ready=true plus host ports 80/443), differing only in where
      # the API server listens and in the extra kubeadm certSANs patch that
      # lets --tls-server-name and the LAN address validate. The registry
      # mirror is NOT part of this manifest: it is a hosts.toml file written
      # into the node after creation, in both modes (see
      # install_registry_hostsmirror above).
      {
        cat <<EOF
    kind: Cluster
    apiVersion: kind.x-k8s.io/v1alpha4
    # Remote mode: listen on every interface so the caller reaches the API
    # server over the LAN (https://<resolved-ip>:6443) instead of the
    # loopback pin local mode uses for the sandbox's network.open_port
    # grant.
    networking:
      apiServerAddress: 0.0.0.0
      apiServerPort: 6443
    EOF
        cat <<EOF
    nodes:
    - role: control-plane
      kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
      - |
        kind: ClusterConfiguration
        apiServer:
          certSANs:
    EOF
        for cert_san in "''${CERT_SANS[@]}"; do
          printf '      - "%s"\n' "$cert_san"
        done
        cat <<EOF
      extraPortMappings:
      - containerPort: 80
        hostPort: 80
        protocol: TCP
      - containerPort: 443
        hostPort: 443
        protocol: TCP
      # Longhorn storage engines need the host kernel modules (iscsi_tcp and
      # friends) inside the node for iSCSI. kind already bind-mounts the
      # host's /lib/modules into linux node containers by itself; the NixOS
      # kernel module packages are symlink webs into /nix/store, so the store
      # must be mounted for those symlinks to resolve (mounted read-write;
      # kind extraMounts has no read-only flag).
      extraMounts:
      - hostPath: /nix/store
        containerPath: /nix/store
    EOF
      } >"$KIND_CONFIG"

      # Client-side expansion of $CLUSTER_NAME is intended: only the
      # manifest travels over stdin.
      ssh "$REMOTE_TARGET" kind create cluster --name "$CLUSTER_NAME" --config=- <"$KIND_CONFIG"

      # The cluster exists on the remote host now, so the plain-HTTP registry
      # mirror can be written into its node -- the same hosts.toml file local
      # mode writes, over the same ssh transport (see
      # install_registry_hostsmirror above). Never fatal.
      install_registry_hostsmirror

      # Same iSCSI daemon enable as local mode, over the same ssh transport:
      # Longhorn's V1 engines cannot bring their frontend up without it (see
      # enable_node_iscsid above). Never fatal.
      enable_node_iscsid

      # ---- LAN routing for the LoadBalancer pool -----------------------
      # metallb's L2 mode announces a pool on the segment its speakers sit
      # on, and kind's "nodes" are containers on a private docker bridge: the
      # speakers can never ARP for a pool address out on the host's LAN NIC,
      # so the pool (configuration-data/<cluster>/metallb-config.yaml's
      # `addresses:`) answers inside the remote host and nowhere else.
      #
      # Making the host route it is privileged work -- ip_forward and
      # proxy_arp on the LAN interface, plus one host route per pool address
      # pointing at the kind node container -- and this script never has the
      # rights for it: it reaches the remote host as an ordinary user over
      # ssh, with no tty, so a sudo password prompt is not even possible.
      # So it stays an INTENT writer: it writes
      # ~/.local/state/kind-<cluster>-lb.yaml on the remote host, naming the
      # cluster and the addresses that belong to it, and the host's own
      # kind-lb-reconciler service (kubernetesAdmin.lbReconciler.enable, below)
      # converges that intent into routes as root, on a 15s loop, re-reading
      # the node container address on every pass. Teardown is the mirror
      # image: delete the intent file, and the reconciler drops the routes on
      # its next pass. Nothing here needs sudo, so the remote host's sudo
      # policy stays untouched.
      #
      # The routes the reconciler installs are per-/32, never a covering
      # prefix: with proxy_arp on, the host answers ARP for every address it
      # routes, so a prefix would take over the LAN's traffic for addresses
      # the pool does not own.
      LB_INTENT_DIR=".local/state"
      LB_INTENT_NAME="kind-$CLUSTER_NAME-lb.yaml"
      LB_INTENT_DISPLAY="~/$LB_INTENT_DIR/$LB_INTENT_NAME"
      LB_SUMMARY="skipped (no LoadBalancer pool for $CLUSTER_NAME)"

      # Read the pool addresses out of the cluster's own ArgoCD values, the
      # same file that feeds the metallb chart -- so the routed range matches
      # the advertised one without anyone repeating it on the command line.
      # That file is a single-key YAML list, so a small awk reader is enough;
      # yq is not a dependency of this module and is not worth pulling in for
      # two lines.
      read_metallb_addresses() {
        [ -f "$1" ] || return 0
        awk '
          /^addresses:[[:space:]]*$/ { in_addresses = 1; next }
          in_addresses && /^[^[:space:]#-]/ { in_addresses = 0 }
          in_addresses && /^[[:space:]]*-/ {
            value = $0
            sub(/^[[:space:]]*-[[:space:]]*/, "", value)
            sub(/[[:space:]]+#.*$/, "", value)
            gsub(/["\047]/, "", value)
            if (value != "") print value
          }
        ' "$1"
      }

      # Turn one pool entry into individual addresses: a bare IPv4 passes
      # through, an "a-b" range expands octet-wise. A range crossing an octet
      # boundary is rejected (exit 1, "not a pool entry") rather than
      # half-expanded -- no real metallb pool uses one.
      expand_lb_address() {
        local spec="$1"
        local first last prefix octet last_octet
        local ipv4_re='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'

        case "$spec" in
        *-*)
          first="''${spec%%-*}"
          last="''${spec#*-}"
          printf '%s\n' "$first" | grep -Eq "$ipv4_re" || return 1
          printf '%s\n' "$last" | grep -Eq "$ipv4_re" || return 1
          [ "''${first%.*}" = "''${last%.*}" ] || return 1
          prefix="''${first%.*}"
          octet="$((10#''${first##*.}))"
          last_octet="$((10#''${last##*.}))"
          while [ "$octet" -le "$last_octet" ]; do
            printf '%s.%s\n' "$prefix" "$octet"
            octet=$((octet + 1))
          done
          ;;
        *)
          printf '%s\n' "$spec" | grep -Eq "$ipv4_re" || return 1
          printf '%s\n' "$spec"
          ;;
        esac
      }

      # Where the pool comes from, in priority order:
      #
      # 1. An explicit `--lb-route <addr-or-range>` (repeatable). It IS the
      #    pool: the config file is not read at all, and every value has to be
      #    usable or the run fails.
      # 2. The cluster's own metallb-config.yaml. A missing file or an empty
      #    addresses list is a skip with a notice, not a failure: not every
      #    cluster advertises a LoadBalancer pool.
      LB_ROUTE_SPECS=""
      LB_ROUTE_SOURCE=""
      if [ -n "$LB_ROUTE_ARGS" ]; then
        LB_ROUTE_SPECS="$LB_ROUTE_ARGS"
        LB_ROUTE_SOURCE="--lb-route"
      else
        METALLB_CONFIG="''${PERSONAL_MONOREPO_LOCATION:-}/kubernetes/argocd/configuration-data/$CLUSTER_NAME/metallb-config.yaml"
        LB_ROUTE_SOURCE="$METALLB_CONFIG"
        if [ -n "''${PERSONAL_MONOREPO_LOCATION:-}" ] && [ -f "$METALLB_CONFIG" ]; then
          LB_ROUTE_SPECS="$(read_metallb_addresses "$METALLB_CONFIG")"
        fi
      fi

      # Drop everything the host cannot own: the same is_unusable_address
      # guard the API server address goes through (loopback, link-local and
      # unspecified all reach the caller's own stack), plus the host's own API
      # server address, which already belongs to an interface there.
      # Duplicates collapse, so a repeat or overlapping flag is harmless.
      LB_POOL=""
      for lb_spec in $LB_ROUTE_SPECS; do
        if ! lb_expanded="$(expand_lb_address "$lb_spec")" || [ -z "$lb_expanded" ]; then
          if [ "$LB_ROUTE_EXPLICIT" -eq 1 ]; then
            echo "error: --lb-route $lb_spec is not a LoadBalancer address: pass a single IPv4 address, or an a-b range inside one /24 (the form metallb-config.yaml uses)." >&2
            exit 1
          fi
          echo "warning: ignoring unusable LoadBalancer pool entry '$lb_spec' in $LB_ROUTE_SOURCE." >&2
          continue
        fi
        for lb_address in $lb_expanded; do
          if is_unusable_address "$lb_address"; then
            if [ "$LB_ROUTE_EXPLICIT" -eq 1 ]; then
              echo "error: --lb-route $lb_address is not a usable LoadBalancer address: loopback, link-local and unspecified addresses cannot be routed to the cluster." >&2
              exit 1
            fi
            echo "warning: skipping LoadBalancer pool address $lb_address: loopback, link-local and unspecified addresses cannot be LAN-routed." >&2
            continue
          fi
          if [ "$lb_address" = "$RESOLVED_IP" ]; then
            echo "warning: skipping LoadBalancer pool address $lb_address: it is $REMOTE_HOSTNAME's own API server address." >&2
            continue
          fi
          case " $LB_POOL " in
          *" $lb_address "*) continue ;;
          esac
          LB_POOL="$LB_POOL $lb_address"
        done
      done
      LB_POOL="''${LB_POOL# }"

      if [ -z "$LB_POOL" ]; then
        if [ "$LB_ROUTE_EXPLICIT" -eq 1 ]; then
          echo "error: --lb-route left no routable address for $CLUSTER_NAME (every value was unusable or was the host's own API server address)." >&2
          exit 1
        fi
        echo "==> no metallb LoadBalancer pool to route for $CLUSTER_NAME (no usable addresses in $LB_ROUTE_SOURCE); skipping LAN routing."
      else
        # The intent file's format is deliberately flat and hand-editable so
        # the remote host's reconciler can parse it with a shell loop: a
        # `cluster:` line naming which node container the addresses point at,
        # and one `ip:` line per routable pool address. Written to a temp
        # name and moved into place, because the reconciler re-reads it every
        # 15s and must never see half a file.
        if {
          echo "# Written by cluster-setup --remote for kind cluster $CLUSTER_NAME."
          echo "# Consumed by the kind-lb-reconciler systemd service on this host,"
          echo "# which routes each address below to that cluster's node container,"
          echo "# and re-reads the node container's address on every pass."
          echo "# Deleting this file (cluster-teardown does) makes the service drop the"
          echo "# routes on its next pass, ~15s later."
          echo "cluster: $CLUSTER_NAME"
          for lb_address in $LB_POOL; do
            echo "ip: $lb_address"
          done
        } | ssh "$REMOTE_TARGET" "mkdir -p \$HOME/$LB_INTENT_DIR && cat > \$HOME/$LB_INTENT_DIR/.$LB_INTENT_NAME && mv \$HOME/$LB_INTENT_DIR/.$LB_INTENT_NAME \$HOME/$LB_INTENT_DIR/$LB_INTENT_NAME"; then
          LB_SUMMARY="$LB_POOL (intent file $LB_INTENT_DISPLAY; kind-lb-reconciler on $REMOTE_HOSTNAME converges it within ~15s)"
          echo "==> LoadBalancer pool $LB_POOL delegated to $REMOTE_TARGET's kind-lb-reconciler service via $LB_INTENT_DISPLAY."
        else
          echo "warning: could not write $LB_INTENT_DISPLAY on $REMOTE_TARGET; the pool stays unreachable from the LAN." >&2
          echo "         that file is what the remote host's kind-lb-reconciler service reads (see nix/mono-flake/README.md, 'Local and remote kind dev clusters')." >&2
          LB_SUMMARY="skipped (could not write $LB_INTENT_DISPLAY on $REMOTE_TARGET)"
        fi
      fi

      # Fetch the remote admin kubeconfig WITHOUT clobbering the caller's
      # existing one: it lands next to it as <name>.yaml (mode 600) and
      # is then merged in. A copy of ~/.kube/config is listed first in
      # KUBECONFIG below and kubectl's merge rules give the first file
      # precedence, so an existing current-context survives the flatten.
      if ! ssh "$REMOTE_TARGET" 'cat $HOME/.kube/config' >"$FETCHED_KUBECONFIG"; then
        echo "error: could not read ~/.kube/config from $REMOTE_TARGET -- is the cluster up and is the remote user's kubeconfig in the default location?" >&2
        exit 1
      fi
      if [ ! -s "$FETCHED_KUBECONFIG" ]; then
        echo "error: $REMOTE_TARGET returned an empty ~/.kube/config." >&2
        exit 1
      fi

      # `kind create cluster` with networking.apiServerAddress 0.0.0.0 bakes
      # https://0.0.0.0:6443 into the remote admin kubeconfig, and away from
      # the remote host 0.0.0.0 is loopback -- so a caller-side kubectl would
      # silently hit its OWN local API server (or fail certificate
      # validation) instead of the remote cluster. Repoint the cluster entry
      # at the LAN address the caller actually reaches before importing it.
      kubectl --kubeconfig "$FETCHED_KUBECONFIG" config set-cluster "kind-$CLUSTER_NAME" --server "$SERVER_URL"

      # Same kind- prefix strip as local mode: the fetched cluster/user/
      # context entries become the bare "$CLUSTER_NAME" before they are
      # written to $KUBEDIR/<name>.yaml and merged into ~/.kube/config.
      strip_kind_prefix "$FETCHED_KUBECONFIG"

      REMOTE_ADMIN_KUBECONFIG="$KUBEDIR/$CLUSTER_NAME.yaml"
      install -m 600 "$FETCHED_KUBECONFIG" "$REMOTE_ADMIN_KUBECONFIG"

      # Same default-StorageClass strip as local mode, against the freshly
      # fetched admin kubeconfig -- the first point in this flow where the
      # cluster is reachable from here under its bare context name (see
      # strip_kind_default_storageclass above). Never fatal.
      strip_kind_default_storageclass "$REMOTE_ADMIN_KUBECONFIG" "$CLUSTER_NAME"

      if [ -f "$KUBEDIR/config" ]; then
        # Replace-on-import: kubectl's merge gives the FIRST file precedence
        # for a name present in both, so a stale "$CLUSTER_NAME" cluster,
        # user or context already in ~/.kube/config would shadow the freshly
        # fetched one -- and that stale entry can be a broken one (e.g. the
        # https://127.0.0.2:6443 URL an earlier run resolved). Delete the
        # entry names the import is about to add from a copy of the existing
        # kubeconfig, then flatten that copy with the fetched file, so the
        # refreshed values are the only ones left. Missing entries are not an
        # error.
        install -m 600 "$KUBEDIR/config" "$PURGED_KUBECONFIG"
        kubectl --kubeconfig "$PURGED_KUBECONFIG" config delete-cluster "$CLUSTER_NAME" >/dev/null 2>&1 || true
        kubectl --kubeconfig "$PURGED_KUBECONFIG" config delete-context "$CLUSTER_NAME" >/dev/null 2>&1 || true
        kubectl --kubeconfig "$PURGED_KUBECONFIG" config delete-user "$CLUSTER_NAME" >/dev/null 2>&1 || true

        KUBECONFIG="$PURGED_KUBECONFIG:$REMOTE_ADMIN_KUBECONFIG" \
          kubectl config view --flatten >"$MERGED_KUBECONFIG"
        if [ ! -s "$MERGED_KUBECONFIG" ]; then
          echo "error: merging the fetched kubeconfig produced an empty result; leaving $KUBEDIR/config untouched." >&2
          exit 1
        fi
        chmod 600 "$MERGED_KUBECONFIG"
        mv "$MERGED_KUBECONFIG" "$KUBEDIR/config"
      else
        install -m 600 "$REMOTE_ADMIN_KUBECONFIG" "$KUBEDIR/config"
      fi

      if [ -z "''${PERSONAL_MONOREPO_LOCATION:-}" ]; then
        echo "error: PERSONAL_MONOREPO_LOCATION is not set -- cannot locate nix/agentic-ai-stack to generate the pi-sandbox kubeconfig." >&2
        exit 1
      fi

      # The sandbox reaches the API server over the LAN, not loopback, so
      # mint its scoped kubeconfig against the resolved LAN address and pin
      # the certificate name to a SAN the cluster's cert actually carries
      # (gen-kubeconfig.sh writes this cluster's per-cluster file under
      # $PI_SANDBOX__KUBECONFIG_DIR, default
      # ~/.config/pi-sandbox/kubeconfigs, then rebuilds the merged view).
      nix run "$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack#gen-kubeconfig" -- \
        "$CLUSTER_NAME" \
        --server "$SERVER_URL" \
        --tls-server-name "$REMOTE_HOSTNAME" \
        --yes

      cat <<EOF

    Remote kind cluster "$CLUSTER_NAME" is up on $REMOTE_TARGET.

      API server:            $SERVER_URL (rewritten from the 0.0.0.0 URL kind wrote)
      Certificate SANs:      ''${CERT_SANS[*]}
      Admin kubeconfig:      $REMOTE_ADMIN_KUBECONFIG (merged into $KUBEDIR/config)
      Context:               $CLUSTER_NAME (stripped of kind's own kind- prefix)
      Registry mirror:       $REGISTRY_SUMMARY
      pi-sandbox kubeconfig: rewritten by gen-kubeconfig above
      LoadBalancer routing:  $LB_SUMMARY

    LoadBalancer routing is delegated to $REMOTE_HOSTNAME's
    kind-lb-reconciler systemd service (kubernetesAdmin.lbReconciler.enable
    in this module), which converges within ~15s of this run: this script
    only wrote the intent file named above and ran no privileged command.
    If that service is NOT enabled on $REMOTE_HOSTNAME the intent file is
    simply never read -- routing does nothing at all, and silently: no
    error is reported here, and the pool stays unreachable from the LAN.
    Check with 'ssh $REMOTE_TARGET systemctl status kind-lb-reconciler'.

    Reminder: the agent sandbox can only reach this API server once
    $SERVER_HOST is on its network allow-list (allow_domain in
    nix/agentic-ai-stack/profiles/work.base.json). The kubeconfig entries
    dial $SERVER_HOST directly and pin --tls-server-name $REMOTE_HOSTNAME,
    so neither the caller nor the sandbox needs to resolve
    $REMOTE_HOSTNAME in order to connect.
    EOF
    fi
  '';

  cluster-teardown = pkgs.writeShellScriptBin "cluster-teardown" ''
    set -euo pipefail

    CLUSTER_NAME="qa-cluster"
    REMOTE_TARGET=""

    usage() {
      cat <<EOF
    usage: cluster-teardown [--cluster-name <name>] [--remote <ssh-target>]

      --cluster-name <name>  kind cluster name (default: qa-cluster)
      --remote <ssh-target>  delete the cluster on <ssh-target> over SSH
      -h, --help             show this help
    EOF
    }

    while [ $# -gt 0 ]; do
      case "$1" in
      --cluster-name)
        shift
        CLUSTER_NAME="''${1:?--cluster-name requires a value}"
        shift
        ;;
      --cluster-name=*)
        CLUSTER_NAME="''${1#--cluster-name=}"
        shift
        ;;
      --remote)
        shift
        REMOTE_TARGET="''${1:?--remote requires an ssh target}"
        shift
        ;;
      --remote=*)
        REMOTE_TARGET="''${1#--remote=}"
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        echo "error: unknown argument: $1" >&2
        usage >&2
        exit 1
        ;;
      esac
    done

    # A non-zero delete most often just means the cluster was already gone.
    # Warn instead of aborting so the local kubeconfig cleanup below still
    # runs.
    if [ -n "$REMOTE_TARGET" ]; then
      if ! ssh "$REMOTE_TARGET" kind delete cluster --name "$CLUSTER_NAME"; then
        echo "warning: 'ssh $REMOTE_TARGET kind delete cluster' exited non-zero (already gone?); cleaning up local kubeconfig entries anyway." >&2
      fi

      # Drop the LoadBalancer routing intent file cluster-setup wrote (see
      # its "LAN routing for the LoadBalancer pool" block). Nothing
      # privileged happens here: the /32 routes -- which point at the kind
      # node container the delete above just removed, and with proxy_arp on
      # would otherwise keep black-holing the pool -- belong to the remote
      # host's kind-lb-reconciler service, which drops them on its next pass
      # once the intent is gone. Not having the file is not an error.
      LB_INTENT_DIR=".local/state"
      LB_INTENT_NAME="kind-$CLUSTER_NAME-lb.yaml"
      ssh "$REMOTE_TARGET" "rm -f \$HOME/$LB_INTENT_DIR/$LB_INTENT_NAME" || true
      echo "removed ~/$LB_INTENT_DIR/$LB_INTENT_NAME on $REMOTE_TARGET (if present); the kind-lb-reconciler service there drops the LoadBalancer routes within ~15s."
    elif ! kind delete cluster --name "$CLUSTER_NAME"; then
      echo "warning: 'kind delete cluster' exited non-zero (already gone?); cleaning up local kubeconfig entries anyway." >&2
    fi

    # Drop the admin kubeconfig remote mode fetched (=~/.kube/<name>.yaml) and
    # the <name> cluster/user/context entries it merged into the caller's
    # default kubeconfig. `kind delete cluster` already removed kind's own
    # kind-<name> entries from the remote host's kubeconfig, but a caller that
    # has not re-run cluster-setup since the prefix-stripping convention
    # landed can still carry them locally, so clear both forms. A missing
    # entry is not an error.
    KUBEDIR="$HOME/.kube"
    rm -f "$KUBEDIR/$CLUSTER_NAME.yaml"
    if [ -f "$KUBEDIR/config" ]; then
      for kubeconfig_name in "$CLUSTER_NAME" "kind-$CLUSTER_NAME"; do
        kubectl --kubeconfig "$KUBEDIR/config" config delete-cluster "$kubeconfig_name" >/dev/null 2>&1 || true
        kubectl --kubeconfig "$KUBEDIR/config" config delete-context "$kubeconfig_name" >/dev/null 2>&1 || true
        kubectl --kubeconfig "$KUBEDIR/config" config delete-user "$kubeconfig_name" >/dev/null 2>&1 || true
      done
    fi

    # The pi-sandbox kubeconfigs ($PI_SANDBOX__KUBECONFIG_DIR, default
    # ~/.config/pi-sandbox/kubeconfigs: one kubeconfig-<context>.yaml per
    # cluster plus the merged agent-kubeconfig.yaml) are deliberately left
    # alone: gen-kubeconfig owns that directory and every cluster-setup run
    # rewrites this cluster's file.
    echo "removed local kubeconfig entries for $CLUSTER_NAME; the pi-sandbox kubeconfig was left untouched (re-run cluster-setup to regenerate it)."
  '';

  # Privileged half of cluster-setup --remote's LoadBalancer routing; the
  # kubernetesAdmin.lbReconciler option below is what schedules it. It exists
  # so that NEITHER cluster-setup NOR cluster-teardown needs sudo on the kind
  # host: both reach it over plain ssh as an ordinary user and only add or
  # delete an intent file, and this loop (root, every 15s) turns whatever the
  # intent files currently ask for into host state:
  #
  #   * net.ipv4.ip_forward and proxy_arp on the default-route interface,
  #     which is the segment the pool has to be answered on;
  #   * one /32 route per pool address, via the kind node container that runs
  #     the cluster's metallb speakers;
  #   * one ACCEPT rule per pool address in docker's DOCKER-USER chain, without
  #     which docker's own FORWARD filtering drops that traffic (see the rule
  #     block in reconcile below).
  #
  # Per-/32 and never a covering prefix: with proxy_arp on, the host answers
  # ARP for every address it routes, so a prefix would take over the LAN's
  # traffic for addresses the pool does not own.
  #
  # All of that state is runtime-only (no sysctl.d, no persisted routes): a
  # reboot clears it, and the next pass reinstalls whatever the intent files
  # still ask for. Every operation is idempotent, so an unconditional loop is
  # simpler -- and more robust -- than watching the files for changes: it also
  # heals a flushed route, or a cluster recreated with a new node container
  # address.
  kind-lb-reconciler = pkgs.writeShellScript "kind-lb-reconciler" ''
    set -u

    # One intent file per remote-managed kind cluster, written and deleted over
    # plain ssh by cluster-setup/cluster-teardown respectively. The pattern is
    # written out where it is globbed (reconcile, below) and never kept in a
    # variable: a pattern stored in one and then used quoted is a filename to
    # bash, not a wildcard.
    INTENT_DIR="${machine-config.userBase}/${machine-config.username}/.local/state"

    # What this loop believes it has installed: one "<ip> <nodeip>" line per
    # route. Under /run because that is exactly as persistent as the routes it
    # describes, and it is what makes the routes withdrawable once nothing
    # asks for them any more.
    STATE_DIR=/run/kind-lb-reconciler
    STATE_FILE="$STATE_DIR/installed.txt"

    # The DOCKER-USER rules are a second set of host state with exactly the same
    # lifetime as the routes, so they get their own record next to it: one
    # "<ip> <lan-if>" line per rule. The interface is part of an iptables rule,
    # so a withdrawal has to name the one the rule was inserted with, not
    # whatever the default route happens to point at by then.
    RULE_STATE_FILE="$STATE_DIR/installed-iptables.txt"

    log() {
      echo "kind-lb-reconciler: $*"
    }

    # The interface carrying the default route: `ip route show default` prints
    # e.g. "default via 192.168.86.1 dev enp5s0 proto dhcp ...", so the LAN
    # segment is whatever follows "dev". Interface naming differs per machine,
    # hence deriving it rather than hardcoding one.
    default_if() {
      ip route show default 2>/dev/null |
        awk '$1 == "default" { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
    }

    # Both sysctls are runtime-only and idempotent; a failure is a warning, not
    # a reason to stop, because the routes below are still worth converging for
    # a sysctl somebody sets by hand later. The interface is passed in by the
    # caller rather than resolved again here, so the sysctl and the DOCKER-USER
    # rules always name the same segment.
    enable_forwarding() {
      local lan_if="$1"

      if ! sysctl -q -w net.ipv4.ip_forward=1; then
        log "warning: could not set net.ipv4.ip_forward=1; routed pool addresses will not reach the cluster"
      fi

      if [ -z "$lan_if" ]; then
        log "warning: no default-route interface found; leaving proxy_arp unset"
      elif ! sysctl -q -w "net.ipv4.conf.$lan_if.proxy_arp=1"; then
        log "warning: could not set net.ipv4.conf.$lan_if.proxy_arp=1; the pool will not answer ARP on the LAN"
      fi
    }

    # Read one intent file into CLUSTER and IPS (space-delimited). The format is
    # flat and hand-editable:
    #
    #   cluster: <kind cluster name>
    #   ip: <pool address>
    #
    # Comment and blank lines are ignored, so the file is free to carry the
    # explanatory header cluster-setup writes. A file that names no cluster is
    # reported and dropped by the caller: there is no node container to route
    # to.
    read_intent() {
      local line value
      CLUSTER=""
      IPS=""
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
        cluster:*) value="''${line#cluster:}" ;;
        ip:*) value="''${line#ip:}" ;;
        *) continue ;;
        esac
        # Strip surrounding whitespace, plus any trailing CR from a file edited
        # on a machine that writes CRLF.
        value="$(printf '%s' "$value" | tr -d '[:space:]')"
        [ -n "$value" ] || continue
        case "$line" in
        cluster:*)
          [ -n "$CLUSTER" ] || CLUSTER="$value"
          ;;
        ip:*)
          IPS="$IPS $value"
          ;;
        esac
      done <"$1"
      IPS="''${IPS# }"
    }

    # Print the first container ID in $1, or nothing at all: `docker ps -q`
    # prints IDs one per line, so any other line is docker's own complaint
    # rather than a container, and the caller keeps the whole capture as its
    # error text.
    container_id() {
      local line
      while IFS= read -r line; do
        case "$line" in
        "" | *[!0-9a-f]*) continue ;;
        esac
        printf '%s' "$line"
        return 0
      done <<<"$1"
    }

    # Find a cluster's node container: its ID is left in NODE_CONTAINER and
    # whatever docker said while looking in NODE_ERROR. Returns non-zero when
    # nothing matched.
    #
    # kind stamps io.x-k8s.kind.cluster/io.x-k8s.kind.role labels on every node
    # container, and those labels are the one thing that does not change with
    # the naming scheme -- which is exactly what has changed between releases:
    # current kind names the control plane <cluster>-control-plane, older ones
    # kind-<cluster>-control-plane. So the labels are asked first, and the two
    # exact names are kept only as fallbacks, for a kind release that ships no
    # labels or a container created by an older one.
    #
    # docker's stderr is captured rather than thrown away: a lookup that fails
    # because docker itself is unhappy (no daemon, a rejected filter, an
    # unexpected socket) looks exactly like "no such container" once the error
    # is discarded, and a journal line naming the real error is what makes the
    # next failure self-diagnosing.
    resolve_node_container() {
      local cluster="$1" ref lookup
      NODE_CONTAINER=""
      NODE_ERROR=""

      lookup="$(docker ps -q \
        --filter "label=io.x-k8s.kind.cluster=$cluster" \
        --filter "label=io.x-k8s.kind.role=control-plane" 2>&1)"
      NODE_CONTAINER="$(container_id "$lookup")"
      NODE_ERROR="$lookup"
      [ -n "$NODE_CONTAINER" ] && return 0

      for ref in "kind-$cluster-control-plane" "$cluster-control-plane"; do
        lookup="$(docker inspect --format '{{.Id}}' "$ref" 2>&1)"
        NODE_CONTAINER="$(container_id "$lookup")"
        NODE_ERROR="$lookup"
        [ -n "$NODE_CONTAINER" ] && return 0
      done
      return 1
    }

    # Leave the resolved container's IPv4 bridge address in NODE_IP -- the next
    # hop every pool address is routed via. The template prints one
    # "network=<name> ip=<addr>" line per attached network, in docker's own
    # (key-sorted, hence stable) order: a container on several networks
    # concatenated into one string by a template, or cut down by `head -n 1`,
    # is not an address at all, which is how a node container resolves to
    # nothing while the container is right there. The first valid non-loopback
    # IPv4 wins, and loopback/unspecified/not-yet-assigned ones are skipped
    # with the same guard the intent addresses get, so nothing docker or the
    # template surprises us with reaches `ip route`. Returns non-zero when no
    # network carries a usable address.
    resolve_node_ip() {
      local lookup line address
      NODE_IP=""
      NODE_ERROR=""

      lookup="$(docker inspect \
        --format '{{range $name, $net := .NetworkSettings.Networks}}network={{$name}} ip={{$net.IPAddress}}{{"\n"}}{{end}}' \
        "$NODE_CONTAINER" 2>&1)"
      NODE_ERROR="$lookup"

      while IFS= read -r line; do
        case "$line" in
        *" ip="*) ;;
        *) continue ;;
        esac
        address="''${line##* ip=}"
        case "$address" in
        "" | 127.* | 0.0.0.0) continue ;;
        esac
        if ! printf '%s' "$address" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
          continue
        fi
        NODE_IP="$address"
        return 0
      done <<<"$lookup"
      return 1
    }

    # One pass: converge forwarding, the desired route set, the DOCKER-USER
    # rules that let LAN traffic reach it, and /run's record of what is
    # installed. Idempotent, so it is safe to run at any time.
    reconcile() {
      local intent cluster ips address node_ip old_node
      local old_state desired_state desired_ips installed removed routed stale
      local old_rules desired_rules rule_if recorded_if lan_if
      local rules_added rules_removed rules_failed
      local has_intent

      old_state=""
      if [ -f "$STATE_FILE" ]; then
        old_state="$(cat "$STATE_FILE" 2>/dev/null || true)"
      fi
      old_rules=""
      if [ -f "$RULE_STATE_FILE" ]; then
        old_rules="$(cat "$RULE_STATE_FILE" 2>/dev/null || true)"
      fi

      # Whether any intent file exists at all, asked of the filesystem with the
      # asterisk left *outside* the quotes: only then does bash expand the
      # pattern. Quoting the whole thing -- or keeping the pattern in a variable
      # and quoting the variable -- hands the pattern itself to the loop as a
      # single filename, which is how a host that does have an intent file ends
      # up logging "No such file or directory" for
      # /home/<user>/.local/state/kind-*-lb.yaml and routing nothing at all.
      has_intent=0
      for intent in "$INTENT_DIR"/kind-*-lb.yaml; do
        if [ -e "$intent" ]; then
          has_intent=1
          break
        fi
      done

      # Nothing asks for routing and nothing is installed: skip the whole pass,
      # sysctls and docker inspect included.
      #
      # The "and nothing is installed" half is not redundant: with the last
      # intent file gone (cluster-teardown deletes it) the pass still has to
      # run to withdraw the routes, which is what makes teardown automatic. The
      # check combines the intent files with the recorded state, so a host that
      # has never been asked to route anything idles silently instead of doing a
      # pass every 15s. The rule record counts as installed state for the same
      # reason: rules it still lists have to be withdrawable after teardown.
      if [ "$has_intent" -eq 0 ] && [ -z "$old_state" ] && [ -z "$old_rules" ]; then
        return 0
      fi

      # Resolved once, so the proxy_arp sysctl and the DOCKER-USER rules below
      # always name the same segment.
      lan_if="$(default_if)"
      enable_forwarding "$lan_if"

      desired_state=""
      desired_ips=" "
      routed=0
      stale=""
      for intent in "$INTENT_DIR"/kind-*-lb.yaml; do
        # No match leaves the pattern itself as the word; skip it. This is the
        # same test as has_intent above, so a host with no intent files never
        # runs the loop body.
        [ -e "$intent" ] || continue

        read_intent "$intent"
        cluster="$CLUSTER"
        ips="$IPS"

        if [ -z "$cluster" ]; then
          log "warning: $intent carries no 'cluster:' line; ignoring it"
          continue
        fi
        if [ -z "$ips" ]; then
          log "warning: $intent asks for no addresses for cluster $cluster"
          continue
        fi

        # The next hop for every pool address is the cluster's control-plane
        # container: the metallb speakers run inside it and answer on its
        # bridge address. Running as root means the docker socket is reachable
        # without sudo, and the address is re-read on every pass, so a cluster
        # recreated with a new bridge address converges instead of
        # black-holing. A missing container (cluster deleted, or not created
        # yet) leaves its addresses out of desired_state below, which is what
        # marks them stale and withdraws them.
        #
        # Both lookups are by way of helpers that keep docker's own error text,
        # so a container that cannot be found says whether it is gone or
        # whether docker could not be asked at all.
        node_ip=""
        if ! resolve_node_container "$cluster"; then
          stale="$stale $cluster"
          log "warning: no node container for cluster $cluster (kind's io.x-k8s.kind.* labels, kind-$cluster-control-plane and $cluster-control-plane all missed); withdrawing its routes; docker said: ''${NODE_ERROR:-nothing}"
          continue
        fi
        if ! resolve_node_ip; then
          stale="$stale $cluster"
          log "warning: no usable IPv4 address on node container ''${NODE_CONTAINER:0:12} for cluster $cluster; withdrawing its routes; docker said: ''${NODE_ERROR:-nothing}"
          continue
        fi
        node_ip="$NODE_IP"

        routed=$((routed + 1))
        for address in $ips; do
          # Same "one IPv4 address or nothing" guard as the node address: an
          # intent file is hand-editable, so a typo is reported rather than
          # passed to `ip route`.
          if ! printf '%s' "$address" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
            log "warning: $intent asks for '$address', which is not an IPv4 address; ignoring it"
            continue
          fi
          case "$desired_ips" in
          *" $address "*) continue ;;
          esac
          desired_ips="$desired_ips$address "
          desired_state="$desired_state$address $node_ip"$'\n'
        done
      done

      # Withdraw routes whose address nothing wants any more: one dropped from
      # an intent file, a whole cluster whose container is gone, or every
      # address because the intent file was deleted. A route that is already
      # gone (a reboot drops them all) is not an error.
      removed=0
      while read -r address old_node; do
        [ -n "$address" ] || continue
        case "$desired_ips" in
        *" $address "*) continue ;;
        esac
        if ip route del "$address/32" 2>/dev/null; then
          removed=$((removed + 1))
        fi
      done <<<"$old_state"

      # Withdraw the DOCKER-USER rule of the same addresses, symmetrically.
      # The interface is taken from the record, because -D only removes a rule
      # that matches exactly and the default route may point somewhere else by
      # the time an address is withdrawn. The -C probe first is what keeps a
      # rule a reboot already cleared, or one somebody else has already taken
      # out, from turning into an error.
      rules_removed=0
      while read -r address rule_if; do
        [ -n "$address" ] || continue
        case "$desired_ips" in
        *" $address "*) continue ;;
        esac
        [ -n "$rule_if" ] || continue
        if iptables -C DOCKER-USER -i "$rule_if" -d "$address/32" -j ACCEPT 2>/dev/null; then
          if iptables -D DOCKER-USER -i "$rule_if" -d "$address/32" -j ACCEPT 2>/dev/null; then
            rules_removed=$((rules_removed + 1))
          else
            log "warning: could not remove the DOCKER-USER rule for $address (iptables -D DOCKER-USER -i $rule_if -d $address/32 -j ACCEPT)"
          fi
        fi
      done <<<"$old_rules"

      # Install or repair the desired routes. `ip route replace` is idempotent,
      # but a route already correct in the state file is only skipped when
      # `ip route show` agrees: a route can vanish from under the state file
      # (someone flushed it, or a reboot) and has to come back.
      installed=0
      while read -r address node_ip; do
        [ -n "$address" ] || continue
        if printf '%s\n' "$old_state" | grep -qxF "$address $node_ip" &&
          ip route show "$address/32" 2>/dev/null | grep -qF "via $node_ip"; then
          continue
        fi
        if ip route replace "$address/32" via "$node_ip"; then
          installed=$((installed + 1))
        else
          log "warning: could not route $address/32 via $node_ip"
        fi
      done <<<"$desired_state"

      # Ensure the DOCKER-USER rule for every address that got a node IP this
      # pass. Modern docker ends its own DOCKER-FORWARD chain with a
      # conntrack-gapped DROP, so a packet that enters a docker bridge without
      # matching a published-port DNAT is discarded even though the FORWARD
      # policy reads ACCEPT -- the host's own traffic reaches the cluster
      # through OUTPUT and never sees that chain, which is why the same request
      # works from this host and times out from another machine on the LAN.
      # DOCKER-USER is docker's sanctioned user hook: it is evaluated ahead of
      # docker's rules and survives a daemon restart, so the single rule
      #
      #   iptables -I DOCKER-USER -i <lan-if> -d <pool-address>/32 -j ACCEPT
      #
      # lives there. Nothing else about docker's chains or the FORWARD policy is
      # touched.
      #
      # Idempotent the same way the routes are: -C asks the chain whether an
      # identical rule is already there, and only a missing one is inserted, so
      # a steady-state pass changes nothing. A rule recorded against an earlier
      # interface is still probed (and kept in the record) when no default route
      # can be derived this pass, but a missing rule is only ever inserted on
      # the current LAN interface: one inserted on a segment the host has left
      # would allow nothing.
      #
      # A failure here is a warning naming the manual command, never a reason to
      # stop: the routes are converged independently, and a rule that cannot be
      # installed (a docker running nftables where the shim is unavailable, or a
      # DOCKER-USER chain docker has not created yet) is retried on the next
      # pass.
      rules_added=0
      desired_rules=""
      rules_failed=0
      if [ -z "$lan_if" ] && [ -n "$desired_state" ]; then
        log "warning: no default-route interface found; leaving the DOCKER-USER rules alone (iptables -I DOCKER-USER -i <lan-if> -d <pool-address>/32 -j ACCEPT); installed routes are unreachable until the DOCKER-USER rule exists"
      fi
      while read -r address node_ip; do
        [ -n "$address" ] || continue
        recorded_if="$(printf '%s\n' "$old_rules" | awk -v want="$address" '$1 == want { print $2; exit }')"
        # A rule recorded against an interface the host no longer routes on (the
        # LAN interface was renamed, or the default route moved) is removed
        # before the current one is ensured: the record says this pass put it
        # there, and -C keeps a rule that is already gone from being an error.
        if [ -n "$lan_if" ] && [ -n "$recorded_if" ] && [ "$recorded_if" != "$lan_if" ]; then
          if iptables -C DOCKER-USER -i "$recorded_if" -d "$address/32" -j ACCEPT 2>/dev/null &&
            iptables -D DOCKER-USER -i "$recorded_if" -d "$address/32" -j ACCEPT 2>/dev/null; then
            rules_removed=$((rules_removed + 1))
          fi
        fi
        rule_if="$lan_if"
        [ -n "$rule_if" ] || rule_if="$recorded_if"
        if [ -n "$rule_if" ] &&
          iptables -C DOCKER-USER -i "$rule_if" -d "$address/32" -j ACCEPT 2>/dev/null; then
          desired_rules="$desired_rules$address $rule_if"$'\n'
          continue
        fi
        [ -n "$lan_if" ] || continue
        if iptables -I DOCKER-USER -i "$lan_if" -d "$address/32" -j ACCEPT 2>/dev/null; then
          rules_added=$((rules_added + 1))
          desired_rules="$desired_rules$address $lan_if"$'\n'
        else
          rules_failed=1
        fi
      done <<<"$desired_state"
      if [ "$rules_failed" -eq 1 ]; then
        log "warning: could not add the DOCKER-USER rule for a routed pool address (iptables -I DOCKER-USER -i $lan_if -d <pool-address>/32 -j ACCEPT); installed routes are unreachable until the DOCKER-USER rule exists"
      fi

      # Rewrite the records atomically (temp file plus rename) so neither the
      # next pass nor a human reading them ever sees half a file.
      mkdir -p "$STATE_DIR"
      printf '%s' "$desired_state" | LC_ALL=C sort -u >"$STATE_FILE.tmp"
      mv -f "$STATE_FILE.tmp" "$STATE_FILE"
      printf '%s' "$desired_rules" | LC_ALL=C sort -u >"$RULE_STATE_FILE.tmp"
      mv -f "$RULE_STATE_FILE.tmp" "$RULE_STATE_FILE"

      # The steady state has to be silent: this loop runs every 15s, so an
      # unconditional line per pass is what buries the journal. Report only a
      # pass that actually moved something -- routes or DOCKER-USER rules
      # installed or withdrawn, which is also what a newly discovered cluster, an
      # edited intent file, a recreated node container or a hand-flushed route
      # look like -- plus a run that found a stale cluster. Warnings above stay
      # unconditional: those mean something needs a human.
      if [ "$installed" -gt 0 ] || [ "$removed" -gt 0 ] ||
        [ "$rules_added" -gt 0 ] || [ "$rules_removed" -gt 0 ] || [ -n "$stale" ]; then
        log "pass: $routed cluster(s) routed, $installed route(s) installed, $removed withdrawn, $rules_added DOCKER-USER rule(s) added, $rules_removed withdrawn''${stale:+, stale:$stale}"
      fi
    }

    while true; do
      reconcile
      sleep 15
    done
  '';

  update-kubeconfig = pkgs.writeShellScriptBin "update-kubeconfig" ''
    #!/bin/bash

    set -e

    # Check if required tools are available
    for cmd in yq jq age nix; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "Error: $cmd is not installed or not in PATH"
            exit 1
        fi
    done

    # Set default kubeconfig path if not set
    if [ -z "$KUBECONFIG" ]; then
        KUBECONFIG="$HOME/.kube/config"
        echo "KUBECONFIG not set, using default: $KUBECONFIG"
    fi

    if [ -z "$PERSONAL_MONOREPO_LOCATION" ]; then
        echo "Error: PERSONAL_MONOREPO_LOCATION environment variable is not set"
        exit 1
    fi

    if [ ! -f "$KUBECONFIG" ]; then
        echo "Error: Kubeconfig file does not exist: $KUBECONFIG"
        exit 1
    fi

    SECRETS_FILE="$PERSONAL_MONOREPO_LOCATION/nix/mono-flake/secrets/secrets.nix"
    if [ ! -f "$SECRETS_FILE" ]; then
        echo "Error: secrets.nix file does not exist: $SECRETS_FILE"
        exit 1
    fi

    echo "Step 1: Extracting kubeconfig and stripping current-context..."

    # Step 1: Cat kubeconfig, strip current-context, store the value
    KUBECONFIG_CONTENT=$(cat "$KUBECONFIG")

    if [ -z "$KUBECONFIG_CONTENT" ]; then
        echo "Error: Failed to process kubeconfig or result is empty"
        exit 1
    fi

    echo "Successfully processed kubeconfig"

    echo "Step 2: Extracting public keys from secrets.nix..."

    # Step 2: Extract public keys for kubeconfig.age from secrets.nix
    TEMP_RECIPIENTS=$(mktemp)

    # Convert secrets.nix to JSON and extract public keys for kubeconfig.age
    nix eval --json -f "$SECRETS_FILE" | jq -r '.["kubeconfig.age"].publicKeys[]' > "$TEMP_RECIPIENTS"

    # Check if we got any keys
    if [ ! -s "$TEMP_RECIPIENTS" ]; then
        echo "Error: No public keys found for 'kubeconfig.age' in secrets.nix"
        echo "Make sure the key exists and has publicKeys defined"
        rm -f "$TEMP_RECIPIENTS"
        exit 1
    fi

    echo "Found $(wc -l < "$TEMP_RECIPIENTS") public key(s)"

    echo "Step 3: Encrypting kubeconfig with age..."

    # Step 3: Encrypt kubeconfig using age with the recipients file
    OUTPUT_FILE="$PERSONAL_MONOREPO_LOCATION/nix/mono-flake/secrets/kubeconfig.age"

    echo "$KUBECONFIG_CONTENT" | age -e -R "$TEMP_RECIPIENTS" > "$OUTPUT_FILE"

    # Clean up temporary file
    rm -f "$TEMP_RECIPIENTS"

    # Verify the output file was created
    if [ -f "$OUTPUT_FILE" ]; then
        echo "Success! Encrypted kubeconfig saved to: $OUTPUT_FILE"
        echo "File size: $(du -h "$OUTPUT_FILE" | cut -f1)"
    else
        echo "Error: Failed to create encrypted kubeconfig file"
        exit 1
    fi

    nix-commit --no-push
    update
  '';

in

{
  # The privileged half of cluster-setup --remote's LoadBalancer routing (see
  # the kind-lb-reconciler script above and "LAN routing for the LoadBalancer
  # pool" in cluster-setup). Opt-in, and only a host that kinds clusters FROM
  # another machine wants it: enabling it makes this host a LAN router for
  # those clusters' pools.
  #
  # Putting the whole privileged half here is the point of the design: the unit
  # runs as root, so cluster-setup and cluster-teardown never need sudo (over
  # ssh, without a tty, a sudo password cannot even be supplied) and the remote
  # host's sudo policy stays exactly as it is. Those two scripts only write or
  # delete ~/.local/state/kind-<cluster>-lb.yaml, and this service converges
  # whatever intent files exist into sysctls and /32 routes every 15s -- which
  # also means teardown, a reboot, or a recreated cluster all converge without
  # anyone running anything privileged by hand.
  options.kubernetesAdmin.lbReconciler.enable = lib.mkEnableOption "the kind-lb-reconciler service, which routes the LoadBalancer pools of kind clusters managed from another machine (cluster-setup --remote) onto this host's LAN; NixOS hosts only, and only a host that serves clusters to another machine wants it";

  config = lib.mkMerge [
    # `systemd` does not exist on nix-darwin, so on a darwin host the unit must
    # not be *defined* at all -- an mkIf-disabled definition still has its
    # attribute name checked against the options tree, which is also why this
    # is lib.optionalAttrs (shape) with the option as an mkIf *value* rather
    # than one combined condition: the shape may not depend on `config` either
    # (that recurses), so isNixOS is the only thing allowed in it.
    (lib.optionalAttrs isNixOS {
      systemd.services.kind-lb-reconciler = lib.mkIf config.kubernetesAdmin.lbReconciler.enable {
        description = "Route the LoadBalancer pools of remote-managed kind clusters onto the LAN";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        # The routes point at kind node containers, so the docker daemon has to
        # be reachable (root reaches /run/docker.sock directly, no sudo and no
        # docker group); network-online so the default route the proxy_arp
        # sysctl is derived from exists by the first pass. Neither is a hard
        # requirement: every pass re-reads the containers, so a daemon restart
        # or a cluster recreate converges without restarting this unit.
        after = [
          "docker.service"
          "network-online.target"
        ];
        path = with pkgs; [
          coreutils
          docker
          gawk
          gnugrep
          iproute2
          iptables
          procps
        ];
        # Deliberately no hardening knobs: this unit's whole job is host-global
        # state (sysctls, routes under /proc and /run, the docker socket), so
        # anything that sandboxes it is a restriction it would have to undo.
        startLimitIntervalSec = 0;
        serviceConfig = {
          Type = "simple";
          ExecStart = "${kind-lb-reconciler}";
          # The pass loop never exits on its own; restart it if it ever does.
          Restart = "always";
          RestartSec = 5;
        };
      };
    })

    {
      environment.systemPackages = with pkgs; [
        k9s
        kind
        kubecm
        kubectl
        kubernetes-helm

        # Dependencies for update-kubeconfig
        age
        jq

        clear-namespace
        cluster-setup
        cluster-teardown
        update-kubeconfig

        # REASON We need to access config, which is not available in the let statement
        # TODO(scripts-lib): migrate to scripts.lib.mkScript (nix/scripts flake) so shared libs/#include can be used
        (pkgs.writeShellScriptBin "sync-kubeconfig" ''
          KUBECONFIG=''${KUBECONFIG:-$HOME/.kube/config}
          if [[ ! -d $(dirname $KUBECONFIG) ]]; then
            mkdir $(dirname $KUBECONFIG)
          fi
          cp ${config.age.secrets.kubeconfig.path} $KUBECONFIG
          chmod 600 $KUBECONFIG
        '')
      ];

      age.secrets.kubeconfig = {
        file = ../../../secrets/kubeconfig.age;
        mode = "400";
        owner = "${machine-config.username}";
      };
    }
  ];
}
