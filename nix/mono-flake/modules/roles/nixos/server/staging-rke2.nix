# The staging cluster as a single-node RKE2 server running directly on this
# NixOS host -- not as the kind cluster that
# modules/roles/universal/kubernetes-admin.nix's cluster-setup creates.
#
# Why it moved off kind: Longhorn's V1 data engine cannot run in kind at all.
# Its frontend attaches volumes over an iSCSI session, and the kernel's iSCSI
# netlink support is not network-namespace aware, so the iscsid inside a kind
# node dies with "sendmsg: bug? ctrl_fd 5" (open-iscsi#214, wontfix upstream).
# A real host running openiscsi (./_longhorn.nix, imported below when this is
# enabled) is the environment the same engine expects.
#
# Lifecycle: this module is only the one-time INSTALL knob. It ships the unit,
# the ArgoCD bootstrap manifests, the root helper below and the one narrow
# sudo rule that reaches it. Bringing the cluster up and down afterwards is
# script-driven over SSH -- nix/scripts' staging-cluster-setup and
# staging-cluster-teardown run `sudo /etc/<helper> start|stop|teardown`,
# because teardown wipes the data directory and the bootstrap manifests have
# to come back on the next start without a reboot.
#
# The cluster NEVER starts at boot. This host is a shared desktop and gaming
# machine, so services.rke2's default boot wiring is forced off below and the
# helper's start/stop subcommands are plain systemctl start/stop: a reboot
# always leaves the cluster down until staging-cluster-setup is run again.
#
# DISABLED BY DEFAULT (see the option below): importing this module into a
# machine's configuration.nix installs nothing until it is turned on.
{
  globals,
  pkgs,
  lib,
  config,
  machine-config,
  ...
}:

let
  cfg = config.kubernetesAdmin.stagingRke2;

  # RKE2 owns this directory: etcd's data, the admin kubeconfig, and the
  # manifests it applies at startup all live under it. Teardown deletes it
  # wholesale, together with /var/lib/longhorn, since the staging cluster is
  # ephemeral by design -- every PVC on the cluster goes with it.
  dataDir = "/var/lib/rancher/rke2";
  manifestDir = "${dataDir}/server/manifests";

  # Deliberately an /etc path rather than a systemPackages entry: sudo matches
  # the command path it is handed literally (it does not resolve symlinks or
  # read through to the store), so the sudoers rule below and the scripts in
  # nix/scripts have to name the same stable path, not a store path that moves
  # on every rebuild.
  helperPath = "/etc/${cfg.helperName}";

  # Same shape as ./_rke-bootstrap-resources.nix's manifests, which cannot be
  # imported here: it reads machine-config.k8s.clusterName (a prod-cluster
  # value this host does not have) and installs its files with tmpfiles "C"
  # rules, which only run at boot -- wrong for a data directory teardown
  # deletes.
  argocdManifest = pkgs.writeText "argocd-helm.yaml" ''
    apiVersion: helm.cattle.io/v1
    kind: HelmChart
    metadata:
      name: argocd
      namespace: kube-system
    spec:
      repo: https://argoproj.github.io/argo-helm
      chart: argo-cd
      version: "8.2.2"
      targetNamespace: argocd
      createNamespace: true

      # Helm values to customize the installation
      valuesContent: |-
        extraObjects:
          - apiVersion: v1
            kind: Secret
            metadata:
              labels:
                argocd.argoproj.io/secret-type: repository
              name: truecharts
              namespace: argocd
            stringData:
              url: tccr.io/truecharts
              name: truecharts
              type: helm
              enableOCI: "true"

          - apiVersion: v1
            kind: ConfigMap
            metadata:
              name: cmp-plugin
            data:
              plugin.yaml: |
                apiVersion: argoproj.io/v1alpha1
                kind: ConfigManagementPlugin
                metadata:
                  name: argocd-vault-plugin-helm
                spec:
                  allowConcurrency: true
                  init:
                    command:
                      - bash
                      - "-c"
                      - |
                        helm dependency build
                  lockRepo: false
                  generate:
                    command:
                      - bash
                      - "-c"
                      - |
                        helm template $ARGOCD_ENV_APP_NAME -n $ARGOCD_APP_NAMESPACE -f <(echo "$ARGOCD_ENV_HELM_VALUES") . | argocd-vault-plugin generate -s argocd:argocd-vault-plugin-credentials -

        repoServer:
          env:
            - name: ARGOCD_EXEC_TIMEOUT
              value: "600"

          rbac:
            - apiGroups:
                - ""
              resources:
                - secrets
              verbs:
                - get
                - list
                - watch

          extraContainers:
            - name: avp-helm
              command: [/var/run/argocd/argocd-cmp-server]
              image: aidanhilt/atils-avp:latest
              imagePullPolicy: Always
              securityContext:
                runAsNonRoot: true
                runAsUser: 999
              env:
                - name: HELM_CONFIG_HOME
                  value: /home/argocd/helm-working-dir
                - name: HELM_CACHE_HOME
                  value: /home/argocd/helm-working-dir
                - name: HELM_DATA_HOME
                  value: /home/argocd/helm-working-dir
              volumeMounts:
                - mountPath: /var/run/argocd
                  name: var-files
                - mountPath: /home/argocd/cmp-server/plugins
                  name: plugins
                - mountPath: /tmp
                  name: tmp-dir
                - mountPath: /home/argocd/cmp-server/config/plugin.yaml
                  name: cmp-plugin
                  subPath: plugin.yaml

          volumes:
            - configMap:
                name: cmp-plugin
              name: cmp-plugin
            - name: tmp-dir
              emptyDir: {}

        configs:
          params:
            server.disable.auth: "true"
            server.basehref: "/argocd"
            server.rootpath: "/argocd"
            server.insecure: true

        applicationSet:
          enabled: false

        dex:
          enabled: false

        notifications:
          enabled: false

        server:
          initContainers:
            - name: wait-for-repo-server
              image: busybox:1.35
              command:
                - sh
                - -c
                - |
                  until nc -z argocd-repo-server 8081; do
                    echo "Waiting for argocd-repo-server..."
                    sleep 2
                  done
                  echo "argocd-repo-server is ready"
  '';

  applicationManifest = pkgs.writeText "master-stack.yaml" ''
    apiVersion: argoproj.io/v1alpha1
    kind: Application
    metadata:
      name: master-stack
      namespace: argocd
    spec:
      project: default
      sources:
        - repoURL: https://github.com/AidanHilt/PersonalMonorepo
          path: kubernetes/helm-charts/k8s-resources/master-stack
          targetRevision: ${globals.personalMonorepoBranch}
          helm:
            valueFiles:
              - "$values/kubernetes/argocd/configuration-data/${cfg.clusterName}/master-stack.yaml"
        - repoURL: ${globals.personalMonorepoURL}
          targetRevision: ${globals.personalMonorepoBranch}
          ref: values
      destination:
        server: 'https://kubernetes.default.svc'
        namespace: argocd
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
        - Retry=true
        retry:
          limit: -1 # Maximum number of retries
          backoff:
            duration: 30s # Initial retry interval
            factor: 2 # Multiplication factor for the backoff
            maxDuration: 30m # Maximum retry interval
  '';

  # The root half of the cluster's lifecycle, inlined here rather than kept as
  # a sibling .sh so modules/roles/nixos/server/ stays all-Nix;
  # writeShellScript adds the shebang and runs `bash -n` over it at build time.
  helperScript = pkgs.writeShellScript cfg.helperName ''
    # Root half of the staging cluster's lifecycle, installed at /etc/<name> by
    # this module and reachable only through the single passwordless sudo rule
    # that the module writes for this exact path.
    #
    # The callers are nix/scripts' staging-cluster-setup and
    # staging-cluster-teardown, which reach it over SSH as
    # `sudo /etc/staging-rke2-helper <subcommand>`. Keeping every root operation
    # here -- instead of granting sudo rules for systemctl and rm -- is the point:
    # the sudo policy names one reviewed script, and that script validates its own
    # subcommands.
    #
    # No shebang on purpose: pkgs.writeShellScript below prepends one (and runs
    # `bash -n` over it at build time).
    set -euo pipefail

    readonly RKE2_DATA_DIR="/var/lib/rancher/rke2"
    readonly LONGHORN_DATA_DIR="/var/lib/longhorn"
    readonly RKE2_SERVICE="rke2-server.service"
    readonly MANIFESTS_SERVICE="staging-rke2-bootstrap-manifests.service"
    readonly KUBECONFIG_PATH="/etc/rancher/rke2/rke2.yaml"
    # The same module puts pkgs.rke2 into environment.systemPackages, which is what
    # guarantees this path; spelling it out keeps it reachable even when the PATH of
    # an SSH session is not what a login shell would have.
    readonly RKE2_BIN="/run/current-system/sw/bin/rke2"
    # This build of rke2 has no kubectl (or ctr) subcommand of its own: `rke2
    # --help` lists only server, agent, etcd-snapshot, certificate,
    # secrets-encrypt, token, completion and help, and any other name dies with
    # "No help topic for <name>" and exit 3 -- which is what the kubectl
    # subcommand here used to hit. The standalone kubectl the host's system
    # profile ships is a pure API client with no rke2 runtime behind it, so the
    # subcommand dispatches to that instead; the admin kubeconfig stays
    # root-only and only this root helper reads it.
    readonly KUBECTL_BIN="/run/current-system/sw/bin/kubectl"

    usage() {
      cat <<'EOF'
    usage: staging-rke2-helper <subcommand> [args...]

    The single root entry point for the staging cluster on this host. Run it as
    root (sudo); the host has exactly one sudo rule for it, a passwordless one
    naming this script's path.

    subcommands:
      start      Write the RKE2 bootstrap manifests, then start the single-node
                 server and the iSCSI socket Longhorn's V1 engine attaches its
                 volume frontends through. The cluster never starts at boot:
                 this subcommand is the only way to bring it up.
      stop       Stop the server and the iSCSI socket, leaving the data
                 directory intact so `start` resumes the cluster. Nothing is
                 re-armed for boot, so a stopped cluster stays stopped until
                 `start` runs again.
      teardown   Stop the server, then delete /var/lib/rancher/rke2 and
                 /var/lib/longhorn. The staging cluster is ephemeral: this
                 destroys every Longhorn volume and every PVC's data on it.
      kubectl    Run the host's standalone `kubectl` against this node's admin
                 kubeconfig, e.g. `kubectl get nodes`. staging-cluster-setup
                 waits for the node to report Ready through this.
    EOF
    }

    require_root() {
      if [[ "$(id -u)" -ne 0 ]]; then
        echo "error: staging-rke2-helper must run as root, e.g. sudo /etc/staging-rke2-helper $1" >&2
        exit 1
      fi
    }

    ensure_bootstrap_manifests() {
      # The unit is a RemainAfterExit oneshot, so after its first run systemd
      # considers it done and will NOT run it again for a later `start` -- even
      # though teardown deleted the manifests it wrote. Stopping it first clears
      # that state. Stopping a unit that is not running is not an error.
      systemctl stop "$MANIFESTS_SERVICE" 2>/dev/null || true
      systemctl start "$MANIFESTS_SERVICE"
    }

    start_cluster() {
      # iSCSI first: Longhorn's V1 engine brings each volume's frontend up over an
      # iSCSI session, so iscsid has to be answering before the first volume is
      # attached. The socket is what activates the daemon.
      systemctl start iscsid.socket
      ensure_bootstrap_manifests
      # Plain start, never enable: the module forces the unit out of the boot
      # set (see the systemd.services.rke2-server override below), so there is
      # no boot wiring to re-arm and nothing to undo on `stop`.
      systemctl start "$RKE2_SERVICE"
      echo "==> $RKE2_SERVICE is starting; the API server answers on port 6443 once etcd and the control plane are up (usually under a minute)"
    }

    stop_cluster() {
      systemctl stop "$RKE2_SERVICE"
      # Nothing will dial the iSCSI socket once the cluster is down, and leaving
      # the daemon up would only keep stale sessions around.
      systemctl stop iscsid.socket iscsid.service 2>/dev/null || true
      echo "==> $RKE2_SERVICE stopped, iSCSI socket stopped"
    }

    teardown_cluster() {
      # Teardown implies stop, so this subcommand is safe on its own; the caller
      # also runs `stop` first (a no-op by then) so the output shows the order.
      stop_cluster
      # Drop the oneshot's RemainAfterExit state as well, so the next `start`
      # re-creates the manifests rather than believing it already did.
      systemctl stop "$MANIFESTS_SERVICE" 2>/dev/null || true
      echo "==> deleting $RKE2_DATA_DIR (etcd data, the admin kubeconfig and the applied manifests)"
      rm -rf -- "$RKE2_DATA_DIR"
      echo "==> deleting $LONGHORN_DATA_DIR (every Longhorn replica and volume on this host)"
      rm -rf -- "$LONGHORN_DATA_DIR"
      # A failed unit that was never reset stays in the failed state across the
      # wipe, which makes the next start look broken.
      systemctl reset-failed "$RKE2_SERVICE" 2>/dev/null || true
      echo "==> teardown complete; the next 'start' bootstraps a brand-new cluster"
    }

    case "''${1:-}" in
    -h | --help | help)
      usage
      exit 0
      ;;
    esac

    if [[ "$#" -eq 0 ]]; then
      echo "error: no subcommand given" >&2
      usage >&2
      exit 2
    fi

    subcommand="$1"
    shift

    require_root "$subcommand"

    case "$subcommand" in
    start)
      start_cluster
      ;;
    stop)
      stop_cluster
      ;;
    teardown)
      teardown_cluster
      ;;
    kubectl)
      exec "$KUBECTL_BIN" --kubeconfig "$KUBECONFIG_PATH" "$@"
      ;;
    *)
      echo "error: unknown subcommand: $subcommand" >&2
      usage >&2
      exit 2
      ;;
    esac
  '';
in

{
  options.kubernetesAdmin.stagingRke2 = {
    enable = lib.mkEnableOption "the single-node RKE2 server that carries the staging cluster on this NixOS host (the replacement for the kind cluster cluster-setup creates); this is an install-and-update knob only, so it installs the unit without putting it in the boot set and the cluster is started and stopped with nix/scripts' staging-cluster-setup and staging-cluster-teardown";

    clusterName = lib.mkOption {
      type = lib.types.str;
      default = "staging-cluster";
      description = ''
        Name of the staging cluster. Selects the ArgoCD values directory the
        bootstrap Application points at
        (kubernetes/argocd/configuration-data/<name>/) and the agenix secret
        that supplies RKE2's config.yaml (secrets/rke-config-<name>.age).
      '';
    };

    helperName = lib.mkOption {
      type = lib.types.str;
      default = "staging-rke2-helper";
      description = ''
        Name of the root helper installed at /etc/<name>, and of the only
        command the sudo rule for this module permits.
      '';
    };

    tlsSan = lib.mkOption {
      type = lib.types.str;
      default = "big-boi-desktop.lan";
      description = ''
        Host name added to the API server's certificate SANs, on top of the
        host's own LAN address (machine-config.networking.address, which the
        --advertise-address and a second --tls-san flag always carry). Clients
        that reach the cluster by this name need it here; a kubeconfig pointing
        at a name that is not covered fails certificate validation.
      '';
    };
  };

  # The openiscsi/Longhorn host bits ./_longhorn.nix installs are repeated
  # verbatim below instead of that module being imported. `imports` is resolved
  # before `config` exists, so an import cannot be gated on this module's
  # option -- and importing it unconditionally would switch openiscsi on for
  # every host that merely imports this file, option or no option. Keep the two
  # in step if either changes.
  config = lib.mkIf cfg.enable {
    services.openiscsi = {
      enable = true;
      name = machine-config.hostname;
    };

    # RKE2's own configuration (token, and the node's cluster-level options)
    # comes from agenix as a plain config.yaml, exactly as ./rke.nix does for
    # the prod clusters. `path` with symlink = false writes the decrypted file
    # straight to /etc/rancher/rke2/config.yaml, root-only.
    age.secrets.rke-config-staging = {
      file = ../../../../secrets/rke-config-${cfg.clusterName}.age;
      path = "etc/rancher/rke2/config.yaml";
      symlink = false;
      mode = "400";
    };

    # openiscsi is the host half of Longhorn's V1 engine (see the comment on
    # config above); rke2 is the CLI to go with the daemon -- a human on the
    # host wants the same binary for `rke2 --help` and its etcd-snapshot and
    # token subcommands, which the helper does not wrap.
    environment.systemPackages = [
      pkgs.openiscsi
      pkgs.rke2
    ];

    networking.firewall = {
      # See https://docs.rke2.io/install/requirements#inbound-network-rules
      allowedTCPPorts = [
        6443
        6444
        9345
        10250
        2379
        2380
        2381
        9099
        5473
      ];
      allowedTCPPortRanges = [
        {
          from = 30000;
          to = 32767;
        }
      ];
    };

    services.rke2 = {
      enable = true;
      role = "server";
      cni = "calico";

      # Same flags as the prod-cluster wiring in ./rke.nix, except for the TLS
      # SANs: this host's API server is reached over the LAN both by name and
      # by address, so both have to be on the certificate. Ingress is disabled
      # for the same reason it is there -- the charts in
      # configuration-data/<cluster>/ install their own ingress controller.
      extraFlags = [
        "--write-kubeconfig-mode=0640"
        "--advertise-address=${machine-config.networking.address}"
        "--tls-san=${cfg.tlsSan}"
        "--tls-san=${machine-config.networking.address}"
        "--ingress-controller=none"
      ];
    };

    # Big-boi-desktop is a shared desktop and gaming machine, so the cluster
    # must never come up on its own. services.rke2 wires rke2-server into
    # multi-user.target by default, which would start it on every boot; forcing
    # wantedBy empty keeps the unit installed and updatable (enable = true
    # above still builds it, and the helper and this module still own its
    # config) while leaving it out of the boot set entirely. The lifecycle is
    # script-only: staging-cluster-setup starts it, staging-cluster-teardown
    # stops it, and because nothing is ever enabled, a plain `stop` -- or a
    # reboot -- is enough to keep it down without a matching disable step.
    systemd.services.rke2-server.wantedBy = lib.mkForce [ ];

    # RKE2's Helm controller applies every manifest in the server's manifests
    # directory at startup, which is how ArgoCD self-provisions on the prod
    # clusters (see ./_rke-bootstrap-resources.nix). The prod module installs
    # those files with tmpfiles "C" rules, which is only correct for a data
    # directory that survives; teardown deletes this one, so the files are
    # written by a oneshot the server is ordered after instead, and re-created
    # on every start.
    systemd.services.staging-rke2-bootstrap-manifests = {
      description = "Write the RKE2 bootstrap manifests that install ArgoCD for the ${cfg.clusterName} staging cluster";
      before = [ "rke2-server.service" ];
      requiredBy = [ "rke2-server.service" ];
      path = [ pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 0700 "${manifestDir}"
        install -m 0600 "${argocdManifest}" "${manifestDir}/argocd-helm.yaml"
        install -m 0600 "${applicationManifest}" "${manifestDir}/master-stack.yaml"
      '';
    };

    # One reviewed entry point for every root operation the cluster's lifecycle
    # needs: start/stop the server, wipe the data directories, run kubectl.
    # The alternative -- sudo rules for systemctl and rm -- would have to be
    # wildcards over both, and nix/scripts' scripts reach this host as an
    # ordinary user over SSH, where a sudo password cannot even be typed.
    environment.etc."${cfg.helperName}" = {
      source = helperScript;
      mode = "0750";
    };

    security.sudo.extraRules = [
      {
        users = [ machine-config.username ];
        runAs = "root";
        commands = [
          {
            command = helperPath;
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];
  };
}
