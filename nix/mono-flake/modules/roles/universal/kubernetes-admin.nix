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

  # `cluster-setup` and `cluster-teardown` are no longer embedded bash here:
  # both are scripts-flake programs now (nix/scripts/scripts/cluster-setup and
  # nix/scripts/scripts/cluster-teardown), installed from `inputs.scripts` in
  # environment.systemPackages below so the user-facing invocation is still
  # plain `cluster-setup` / `cluster-teardown` on PATH for every host importing
  # this module. They stayed in the scripts flake so they can use its shared
  # libs (args-and-help, printing-and-output, env-checks) and be shellchecked as
  # part of that flake's checks, instead of living as a heredoc string nothing
  # could check.
  #
  # That makes `inputs.scripts` a hard requirement: the pin has to be new enough
  # to contain both packages. `host-evaluation` in flake.nix does NOT catch a
  # stale pin (it reads each host's toplevel *name*, which never forces
  # environment.systemPackages), so a pin predating these two scripts evaluates
  # clean there and fails only on a real host build with "attribute
  # 'cluster-setup' missing" -- bump it with `nix flake update scripts` after a
  # change lands in nix/scripts.
  #
  # Only local mode moved: the staging cluster is RKE2 on big-boi-desktop now
  # (modules/roles/nixos/server/staging-rke2.nix, driven by the scripts flake's
  # staging-cluster-setup / staging-cluster-teardown), so `cluster-setup
  # --remote` -- and everything that existed only for it (apiServerAddress
  # 0.0.0.0, the apiServerCertSANs patch, the kubeconfig fetch/merge, the
  # LoadBalancer intent-file write) -- is gone. kind now only serves the LOCAL
  # qa-cluster.
  #
  # kind still writes its own kubeconfig cluster/user/context entries under
  # "kind-<name>"; cluster-setup renames those to the BARE cluster name right
  # after creation, so the context everyone types -- and the one
  # terragrunt/qa-cluster's kubeconfig_context inputs name -- is "qa-cluster",
  # never "kind-qa-cluster".
  #
  # TODO(kind-remote-cleanup): the kind-lb-reconciler service and the
  # kubernetesAdmin.lbReconciler option below have no writer left -- their only
  # caller was `cluster-setup --remote`, which this change removed -- so both
  # are dead and scheduled for removal in the follow-up dispatch that finishes
  # retiring the kind staging path. Left in place here on purpose, so this
  # change stays limited to moving the two scripts.

  # TODO(kind-remote-cleanup): dead code, kept for the follow-up dispatch that
  # deletes it -- the only thing that ever wrote the intent files this loop
  # reads was `cluster-setup --remote`, which went away when cluster-setup and
  # cluster-teardown moved to nix/scripts. Nothing installs or enables this by
  # default (the option defaults to false), so it is inert until then.
  #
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
        update-kubeconfig

        # cluster-setup / cluster-teardown are scripts-flake programs now
        # (nix/scripts/scripts/cluster-setup and .../cluster-teardown) instead
        # of embedded bash strings in this module, so they get that flake's
        # shared libs (args-and-help, printing-and-output, env-checks) and its
        # shfmt/shellcheck checks. Referenced through inputs.scripts' package
        # set -- the pattern modules/roles/darwin/personal.nix and
        # personal-development.nix already use for scripts-flake commands -- so
        # the user-facing invocation stays plain `cluster-setup` /
        # `cluster-teardown` on PATH.
        inputs.scripts.packages.${pkgs.system}.cluster-setup
        inputs.scripts.packages.${pkgs.system}.cluster-teardown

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
