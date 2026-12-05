# This stores common configuration for running kubernetes. Note that this will not have shell configurations, as we like doing those in Home Manager.
# That configuration is located here:

{
  inputs,
  globals,
  pkgs,
  machine-config,
  config,
  ...
}:

let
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
  # that address instead of discovering it over SSH. Remote mode also makes
  # the remote host route the cluster's metallb LoadBalancer pool onto the LAN
  # (see the "LAN routing for the LoadBalancer pool" comment in the script),
  # taking the range from the cluster's own metallb-config.yaml unless
  # `--lb-route <addr-or-range>` overrides it. See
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
    EOF

      # Rewrite the freshly created kubeconfig's "kind-<name>" entries to
      # the bare cluster name before generating the sandbox kubeconfig, so
      # both carry the stripped context. kind wrote them to whatever file
      # its own kubeconfig path resolves to ($KUBECONFIG, else
      # ~/.kube/config); take the first KUBECONFIG component so a
      # colon-separated list still resolves to that single file.
      LOCAL_KUBECONFIG="''${KUBECONFIG:-$HOME/.kube/config}"
      LOCAL_KUBECONFIG="''${LOCAL_KUBECONFIG%%:*}"
      strip_kind_prefix "$LOCAL_KUBECONFIG"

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
      # lets --tls-server-name and the LAN address validate.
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
    EOF
      } >"$KIND_CONFIG"

      # Client-side expansion of $CLUSTER_NAME is intended: only the
      # manifest travels over stdin.
      ssh "$REMOTE_TARGET" kind create cluster --name "$CLUSTER_NAME" --config=- <"$KIND_CONFIG"

      # ---- LAN routing for the LoadBalancer pool -----------------------
      # metallb's L2 mode announces a pool on the segment its speakers sit
      # on, and kind's "nodes" are containers on a private docker bridge: the
      # speakers can never ARP for a pool address out on the host's LAN NIC,
      # so the pool (configuration-data/<cluster>/metallb-config.yaml's
      # `addresses:`) answers inside the remote host and nowhere else. Make
      # the remote host the L2 router for it instead: ip_forward so it may
      # pass the traffic on, proxy_arp on the LAN interface so it answers ARP
      # for addresses it only routes, and one host route per pool address
      # pointing at the kind node container, which is where the speakers
      # actually run.
      #
      # The routes are per-/32, never a covering prefix: with proxy_arp on,
      # the host answers ARP for every address it routes, so a prefix would
      # take over the LAN's traffic for addresses the pool does not own.
      #
      # The next hop (the node container's bridge address) is minted fresh on
      # every cluster create, and teardown runs after the cluster is already
      # gone -- no container left to inspect. So the commands that were
      # applied are recorded on the remote host and replayed (reversed) by
      # cluster-teardown instead of being recomputed there.
      LB_STATE_DIR=".local/state"
      LB_STATE_NAME="kind-$CLUSTER_NAME-lb-routes.txt"
      LB_STATE_DISPLAY="~/$LB_STATE_DIR/$LB_STATE_NAME"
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
        # The kind node container is the next hop for every pool address: the
        # metallb speakers run in it and answer on its bridge address. `sudo`
        # is required because the remote user is not necessarily in the docker
        # group, and the inspect output is filtered below rather than trusted
        # -- a failing ssh or a missing container both come back as unusable
        # text.
        LB_NODE_IP="$(ssh "$REMOTE_TARGET" "sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' kind-$CLUSTER_NAME-control-plane" 2>/dev/null | head -n 1 || true)"
        # A single IPv4 address or nothing: the template above concatenates
        # every attached network's address, so anything that is not exactly
        # one address is treated as "no next hop" rather than guessed at.
        if ! printf '%s\n' "$LB_NODE_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$'; then
          LB_NODE_IP=""
        fi

        if [ -z "$LB_NODE_IP" ]; then
          if [ "$LB_ROUTE_EXPLICIT" -eq 1 ]; then
            echo "error: could not discover $CLUSTER_NAME's node container address on $REMOTE_TARGET, which is the next hop for every LoadBalancer route." >&2
            echo "       'ssh $REMOTE_TARGET sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' kind-$CLUSTER_NAME-control-plane' has to print that address; check that sudo and docker both work for that user (docker group), then re-run." >&2
            exit 1
          fi
          echo "warning: could not discover $CLUSTER_NAME's node container address on $REMOTE_TARGET; skipping LAN routing of $LB_POOL." >&2
          echo "         once the address is known, the manual equivalent is 'sudo ip route replace <pool-address>/32 via <node-container-address>' per address." >&2
          LB_SUMMARY="skipped (no $CLUSTER_NAME node container address on $REMOTE_TARGET)"
        else
          # The LAN interface is the one holding the address the caller dials
          # for the API server: that is the segment the pool has to be
          # answered on. Derived from the remote host's own address list
          # because interface naming differs per machine.
          REMOTE_ADDRS="$(ssh "$REMOTE_TARGET" 'ip -4 -o addr show scope global' 2>/dev/null || true)"
          LAN_IF="$(printf '%s\n' "$REMOTE_ADDRS" | awk -v api="$RESOLVED_IP" '$3 == "inet" { split($4, address, "/"); if (address[1] == api) { print $2; exit } }')"
          if [ -z "$LAN_IF" ]; then
            echo "warning: could not identify the $REMOTE_TARGET interface holding $RESOLVED_IP; only net.ipv4.ip_forward will be enabled." >&2
            echo "         set proxy_arp by hand on that interface ('sudo sysctl -w net.ipv4.conf.<lan-if>.proxy_arp=1') or the pool stays unreachable from the LAN." >&2
          fi

          # Runtime only, deliberately not persisted: forwarding and proxy_arp
          # only matter while the routes below exist, and neither those nor
          # these survive a reboot. A failure here is a warning, not an exit:
          # the routes are still worth installing for a sysctl set later.
          LB_SYSCTL_ARGS="net.ipv4.ip_forward=1"
          if [ -n "$LAN_IF" ]; then
            LB_SYSCTL_ARGS="$LB_SYSCTL_ARGS net.ipv4.conf.$LAN_IF.proxy_arp=1"
          fi
          if ! ssh "$REMOTE_TARGET" sudo sysctl -w $LB_SYSCTL_ARGS; then
            echo "warning: could not apply the sysctls on $REMOTE_TARGET ('sudo sysctl -w $LB_SYSCTL_ARGS'); the routes below will not reach the cluster until they are set by hand." >&2
            LB_SYSCTL_ARGS=""
          fi

          # One /32 per pool address. `ip route replace` on purpose: re-running
          # cluster-setup against an existing cluster (the node address is
          # unchanged then) must not fail on an already-present route.
          LB_ROUTED=""
          for lb_address in $LB_POOL; do
            if ssh "$REMOTE_TARGET" sudo ip route replace "$lb_address/32" via "$LB_NODE_IP" >/dev/null 2>&1; then
              LB_ROUTED="$LB_ROUTED $lb_address"
            else
              echo "warning: could not install the route for $lb_address on $REMOTE_TARGET ('sudo ip route replace $lb_address/32 via $LB_NODE_IP'); that address stays unreachable from the LAN." >&2
            fi
          done
          LB_ROUTED="''${LB_ROUTED# }"

          # Record the exact commands that were applied, one per line, so
          # teardown can reverse the routes without knowing anything about the
          # cluster it has already deleted (the next hop is gone by then, and
          # this file is the only place it was written down).
          LB_STATE_WRITTEN=0
          if [ -n "$LB_SYSCTL_ARGS" ] || [ -n "$LB_ROUTED" ]; then
            if {
              if [ -n "$LB_SYSCTL_ARGS" ]; then
                echo "sysctl -w $LB_SYSCTL_ARGS"
              fi
              for lb_address in $LB_ROUTED; do
                echo "ip route replace $lb_address/32 via $LB_NODE_IP"
              done
            } | ssh "$REMOTE_TARGET" "mkdir -p \$HOME/$LB_STATE_DIR && cat > \$HOME/$LB_STATE_DIR/$LB_STATE_NAME"; then
              LB_STATE_WRITTEN=1
            else
              echo "warning: could not write $LB_STATE_DISPLAY on $REMOTE_TARGET; cluster-teardown cannot reverse these LoadBalancer routes, so remove them by hand with 'sudo ip route del <pool-address>/32'." >&2
            fi
          fi

          if [ -n "$LB_ROUTED" ]; then
            LB_STATE_NOTE="teardown state $LB_STATE_DISPLAY"
            if [ "$LB_STATE_WRITTEN" -ne 1 ]; then
              LB_STATE_NOTE="state file not written, remove the routes by hand after teardown"
            fi
            LB_SUMMARY="$LB_ROUTED (via kind node $LB_NODE_IP; $LB_STATE_NOTE)"
            echo "==> LoadBalancer pool routed by $REMOTE_TARGET: $LB_ROUTED via $LB_NODE_IP."
            echo "    Reverse it with 'cluster-teardown --remote $REMOTE_TARGET' ($LB_STATE_NOTE)."
          else
            LB_SUMMARY="skipped (no route could be installed on $REMOTE_TARGET)"
          fi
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
      pi-sandbox kubeconfig: rewritten by gen-kubeconfig above
      LoadBalancer routes:   $LB_SUMMARY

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

      # Reverse the LoadBalancer LAN routing cluster-setup installed (see its
      # "LAN routing for the LoadBalancer pool" block). Every /32 there points
      # at a kind node container that is gone now, which would black-hole the
      # pool -- and with proxy_arp still on, the host would keep answering ARP
      # for it. The state file records the commands that were actually
      # applied, because the next hop it names cannot be recovered after the
      # delete; replay them as deletions. A route that is already gone (a
      # reboot drops them) is not an error.
      LB_STATE_DIR=".local/state"
      LB_STATE_NAME="kind-$CLUSTER_NAME-lb-routes.txt"
      LB_STATE_CONTENT="$(ssh "$REMOTE_TARGET" "cat \$HOME/$LB_STATE_DIR/$LB_STATE_NAME" 2>/dev/null || true)"
      if [ -z "$LB_STATE_CONTENT" ]; then
        echo "no recorded LoadBalancer routes for $CLUSTER_NAME on $REMOTE_TARGET; nothing to reverse."
      else
        LB_REMOVED=0
        LB_UNDO_ADDRESSES="$(printf '%s\n' "$LB_STATE_CONTENT" | awk '$1 == "ip" && $2 == "route" && $3 == "replace" && $4 ~ /\/32$/ { sub(/\/32$/, "", $4); print $4 }')"
        for lb_address in $LB_UNDO_ADDRESSES; do
          if ssh "$REMOTE_TARGET" sudo ip route del "$lb_address/32" 2>/dev/null; then
            LB_REMOVED=$((LB_REMOVED + 1))
          fi
        done
        if ! ssh "$REMOTE_TARGET" rm -f "\$HOME/$LB_STATE_DIR/$LB_STATE_NAME"; then
          echo "warning: could not delete ~/$LB_STATE_DIR/$LB_STATE_NAME on $REMOTE_TARGET; remove it by hand once the routes above are gone." >&2
        fi
        echo "removed $LB_REMOVED LoadBalancer route(s) from $REMOTE_TARGET and deleted ~/$LB_STATE_DIR/$LB_STATE_NAME; net.ipv4.ip_forward and proxy_arp were left in place (runtime-only, and harmless without the routes)."
      fi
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
