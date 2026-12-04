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
  # that address instead of discovering it over SSH. See
  # nix/mono-flake/README.md ("Local and remote kind dev clusters") for both
  # flows.
  cluster-setup = pkgs.writeShellScriptBin "cluster-setup" ''
    set -euo pipefail

    CLUSTER_NAME="qa-cluster"
    REMOTE_TARGET=""
    REMOTE_IP=""

    usage() {
      cat <<EOF
    usage: cluster-setup [--cluster-name <name>] [--remote <ssh-target>]
                         [--remote-ip <addr>]

      --cluster-name <name>  kind cluster name (default: qa-cluster); the
                             kubeconfig context is the bare cluster name
      --remote <ssh-target>  create the cluster over SSH on <ssh-target>
                             (e.g. aidan@big-boi-desktop), with the API
                             server exposed on that host's LAN address
      --remote-ip <addr>     pin the remote host's LAN IPv4 address instead
                             of discovering it over SSH (requires --remote)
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
