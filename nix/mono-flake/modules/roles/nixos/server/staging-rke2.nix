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

  # The root half of the cluster's lifecycle. Kept as a real shell file next to
  # this module (rather than an inline Nix string) so it stays readable and
  # shell-formatted; writeShellScript adds the shebang and runs `bash -n` over
  # it at build time.
  helperScript = pkgs.writeShellScript cfg.helperName (builtins.readFile ./staging-rke2-helper.sh);
in

{
  options.kubernetesAdmin.stagingRke2 = {
    enable = lib.mkEnableOption "the single-node RKE2 server that carries the staging cluster on this NixOS host (the replacement for the kind cluster cluster-setup creates); this is a one-time install knob, so it ships the unit disabled and the cluster is started and stopped with nix/scripts' staging-cluster-setup and staging-cluster-teardown";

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
    # config above); rke2 is the CLI to go with the daemon -- the helper's
    # kubectl subcommand runs `/run/current-system/sw/bin/rke2 kubectl`, and a
    # human on the host wants the same binary for `rke2 --help`.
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
