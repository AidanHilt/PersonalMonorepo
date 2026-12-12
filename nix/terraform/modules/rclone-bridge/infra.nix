{ libFunctions, lib, ... }:

let
  standalone = false;

  vaultProvider = import ../../lib/vault-provider.nix {
    inherit lib;
    inherit standalone;
  };
  kubernetesProvider = import ../../lib/kubernetes-provider.nix { inherit lib; };

  # The `rclone-bridge` vault-config entry is both the switch and the wiring for
  # this stack, and the vault-config chart renders that entry plus its three
  # consumer entries (`longhorn-backup`, `postgres-backup`, `seaweedfs-remote`,
  # each `groupName: rclone-bridge`) into VaultStaticSecrets. This module owns
  # their Vault side -- mount, KV secret, policy, Kubernetes auth role -- because
  # the consumer secrets have to carry the SAME generated secrets as the bridge's
  # own auth keys, and only one module can own those `random_password`s. All four
  # entries are `terraformManaged: false` in that chart, so the generic per-entry
  # generator in `modules/vault` skips them and nothing is provisioned twice.
  vaultConfigValues = libFunctions.loadMergedValues "vault-config";
  environments = lib.filterAttrs (envName: _: envName != "original") vaultConfigValues;

  # The remote name comes from the bridge's own chart values, so the `[<remote>]`
  # stanza in rclone.conf cannot drift from the `<remote>:` its Deployment serves.
  bridgeValues = libFunctions.loadMergedValues "rclone-bridge";
  remoteFor = envName: bridgeValues.${envName}.rcloneBridge.remote or "gdrive";

  # One entry per consumer: the access id the client signs with, the bridge data
  # key whose generated secret it shares, the plane it dials, and the key names it
  # reads out of its own Secret. Longhorn and SeaweedFS use the AWS-standard names;
  # CNPG's barman object store reads `ACCESS_KEY_ID`/`ACCESS_SECRET_KEY` instead
  # (its cluster spec's `s3Credentials` names them).
  consumers = {
    longhorn-backup = {
      accessId = "longhorn";
      dataKey = "authKeyLonghorn";
      endpoint = "http://rclone-bridge-backup.backup.svc.cluster.local:8080";
      accessKeyIdKey = "AWS_ACCESS_KEY_ID";
      secretAccessKeyKey = "AWS_SECRET_ACCESS_KEY";
    };
    postgres-backup = {
      accessId = "cnpg";
      dataKey = "authKeyCnpg";
      endpoint = "http://rclone-bridge-backup.backup.svc.cluster.local:8080";
      accessKeyIdKey = "ACCESS_KEY_ID";
      secretAccessKeyKey = "ACCESS_SECRET_KEY";
    };
    seaweedfs-remote = {
      accessId = "seaweedfs";
      dataKey = "authKeySeaweedfs";
      endpoint = "http://rclone-bridge-data.backup.svc.cluster.local:8080";
      accessKeyIdKey = "AWS_ACCESS_KEY_ID";
      secretAccessKeyKey = "AWS_SECRET_ACCESS_KEY";
    };
  };

  # `mkVaultSecret` names the `random_password` it generates
  # `<key>-<dataKey>-<environment>`, so the consumer secrets can reference the very
  # same resource: one access id's secret is identical wherever it is written.
  authKeyRef = envName: dataKey: "\${random_password.rclone-bridge-${dataKey}-${envName}[0].result}";

  # rclone's `--auth-key`/RCLONE_AUTH_KEY is a comma-separated
  # `access_id:secret_access_key` list, so each plane only accepts the keys of the
  # consumers that dial it.
  authKeyCsv =
    envName: names:
    lib.concatStringsSep "," (
      map (name: "${consumers.${name}.accessId}:${authKeyRef envName consumers.${name}.dataKey}") names
    );

  rcloneConf = envName: ''
    [${remoteFor envName}]
    type = drive
    client_id = \${var.drive_client_id}
    client_secret = \${var.drive_client_secret}
    token = \${var.drive_token}
  '';

  # The entry supplies the Helm-side wiring (mount/path/namespaces/serviceAccounts
  # are read from it so the Terraform side and the VSO side cannot drift); only the
  # secret data is added here.
  entryFor = envName: key: vaultConfigValues.${envName}.${key} or { };

  # The bridge's own secret: rclone.conf, the three per-consumer auth keys (the
  # source of truth for the generated secrets) and the two CSVs each plane actually
  # accepts.
  #
  # `postgresPassword = true` is `mkVaultSecret`'s existing "no special characters"
  # switch (named for its first use, a Postgres password). Here it keeps the
  # generated secrets free of `:` and `,`, which are the separators of the
  # auth-key list above.
  mkBridgeSecret =
    envName:
    let
      data = {
        "rclone.conf" = {
          value = rcloneConf envName;
        };
        authKeyLonghorn = {
          postgresPassword = true;
        };
        authKeyCnpg = {
          postgresPassword = true;
        };
        authKeySeaweedfs = {
          postgresPassword = true;
        };
        authKeyDataPlane = {
          value = authKeyCsv envName [ "seaweedfs-remote" ];
        };
        authKeyBackupPlane = {
          value = authKeyCsv envName [
            "longhorn-backup"
            "postgres-backup"
          ];
        };
      };
    in
    lib.mkMerge [
      (libFunctions.mkVaultSecret "rclone-bridge" (entryFor envName "rclone-bridge" // { inherit data; })
        envName
        {
          inherit standalone;
        }
      )
      # Declared alongside the resources rather than in a static block, so a cluster
      # that has not enabled the bridge is never asked for the OAuth material.
      {
        variable = {
          drive_client_id = {
            type = "string";
            description = "OAuth client id of the Google Drive remote the rclone-bridge serves";
          };
          drive_client_secret = {
            type = "string";
            description = "OAuth client secret of the Google Drive remote the rclone-bridge serves";
            sensitive = true;
          };
          drive_token = {
            type = "string";
            description = "OAuth token JSON of the Google Drive remote the rclone-bridge serves, as printed by `rclone config show <remote>` on a workstation";
            sensitive = true;
          };
        };
      }
    ];

  mkConsumerSecret =
    envName: name:
    let
      consumer = consumers.${name};
      data = {
        ${consumer.accessKeyIdKey} = consumer.accessId;
        ${consumer.secretAccessKeyKey} = authKeyRef envName consumer.dataKey;
        AWS_ENDPOINTS = consumer.endpoint;
      };
    in
    libFunctions.mkVaultSecret name (entryFor envName name // { inherit data; }) envName {
      inherit standalone;
    };

  mkSecretsForEnv =
    envName: envValues:
    if (envValues."rclone-bridge".enabled or false) then
      [ (mkBridgeSecret envName) ] ++ map (mkConsumerSecret envName) (builtins.attrNames consumers)
    else
      [ ];

  secrets = lib.flatten (builtins.attrValues (builtins.mapAttrs mkSecretsForEnv environments));
in

lib.mkMerge (
  [
    vaultProvider
    kubernetesProvider
  ]
  ++ secrets
)
