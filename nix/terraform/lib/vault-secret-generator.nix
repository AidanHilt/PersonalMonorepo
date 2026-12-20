{ lib, ... }:

let
  mkVaultSecret =
    key: value: environment:
    {
      standalone ? true,
      appendSuffix ? true,
      existingMount ? false,
    }:
    let
      path = value.auth.path or key;
      suffix = if !appendSuffix then "" else (if path != "" then "/*" else "*");
      fullPath = "${path}${suffix}";

      # Calculated variables

      # The name we'll use, defaults to the name of the secret item, but can be specified
      mountName = value.mount or key;

      # Setting the service accounts we'll allow. Defaults to the name of the secret item, but can be specified
      # as either a string, or as a list of strings
      serviceAccounts =
        if (value.serviceAccounts or "") != "" then
          (
            if builtins.isString value.serviceAccounts then [ value.serviceAccounts ] else value.serviceAccounts
          )
        else
          [ key ];

      # Setting the namespaces we'll allow. Defaults to the name we calculated for the mount above, but
      # can be specified as either a string, or as a list of strings
      namespaceNames =
        if (value.namespaces or "") != "" then
          (if builtins.isString value.namespaces then [ value.namespaces ] else value.namespaces)
        else
          [ mountName ];

      resolveValue =
        dataKey: config:
        let
          randomPasswordKey =
            if (config.key_name or "") != "" then
              "${config.key_name}-${environment}"
            else
              "${key}-${dataKey}-${environment}";
        in
        if (builtins.isString config && config != "") then
          config
        else
          config.value or (
            if config ? tfVar then
              "\${var.${config.tfVar.name}}"
            else if config ? template then
              resolveTemplate config.template
            else
              "\${random_password.${randomPasswordKey}[0].result}"
          );

      # A `template` data key is composed from the entry's other data keys: every literal
      # `{{<dataKey>}}` occurrence (no spaces inside the braces) becomes that data key's resolved
      # value -- a literal, a `tfVar` reference, or a generated `random_password` reference. It
      # exists for compound credentials, where one string has to carry several values: rclone's
      # `--auth-key` (`RCLONE_AUTH_KEY`) is a stringArray option whose env encoding is RFC 4180
      # CSV -- one field per credential, each field exactly `<access>,<secret>` (a single comma
      # and no colon), CSV-quoted as soon as it has to carry more than one field -- so a generated
      # credential can reach it without that credential being spelled out here (and without
      # hardcoding an environment into a resource name). A credential rendered into such a
      # template must avoid `,` and `"` (the CSV encoding), `=` (it travels inside SigV4's
      # `Credential=<access>/...` field) and `:` (the separator of the auth-list form this is not);
      # narrow `override_special` on those entries. Templates may reference other templates; a
      # template that references itself is an evaluation-time infinite recursion.
      resolveTemplate =
        template:
        let
          dataConfigs = value.data or { };
        in
        builtins.foldl' (
          acc: dataKey:
          builtins.replaceStrings [ "{{${dataKey}}}" ] [ (resolveValue dataKey dataConfigs.${dataKey}) ] acc
        ) template (builtins.attrNames dataConfigs);

      generatedKeys = lib.filterAttrs (
        dataKey: config:
        !(config ? value)
        && !(config ? tfVar)
        && !(config ? template)
        && !(builtins.isString config && config != "")
      ) (value.data or { });

      generatedVariables = lib.filterAttrs (dataKey: config: (config ? tfVar)) (value.data or { });
    in
    {
      resource = {
        vault_policy."${key}-${environment}" = {
          count = "\${var.${environment} ? 1 : 0}";
          name = value.auth.role_name or key;
          policy = ''
            path "${mountName}/data/${fullPath}" {
              capabilities = ["read", "list"]
            }
            path "${mountName}/${fullPath}" {
              capabilities = ["read", "list"]
            }
          '';
        };

        vault_kubernetes_auth_backend_role."${key}-${environment}" = {
          count = "\${var.${environment} ? 1 : 0}";
          backend = "kubernetes";
          role_name = value.auth.role_name or key;
          bound_service_account_names =
            serviceAccounts ++ lib.optional (value.postgresSecret or false) "postgres-cluster";
          bound_service_account_namespaces =
            namespaceNames ++ lib.optional (value.postgresSecret or false) "postgres";
          token_ttl = 3600;
          token_policies = [ "\${vault_policy.${key}-${environment}[0].name}" ];
          depends_on = lib.mkIf standalone [
            "vault_auth_backend.kubernetes"
            "vault_kubernetes_auth_backend_config.backend_config"
          ];
        };

        vault_kv_secret_v2."${key}-${environment}" = {
          count = "\${var.${environment} ? 1 : 0}";
          # With `existingMount`, the mount is owned by another generator (the entry mirroring it
          # in a different module), so it can only be referenced by its literal name -- there is
          # no `vault_mount` resource in this stack to read the path from.
          mount = if existingMount then mountName else "\${vault_mount.${mountName}-${environment}[0].path}";
          name = value.path or "${key}/config";
          data_json = "\${jsonencode(${builtins.toJSON (lib.mapAttrs resolveValue (value.data or { }))})}";
        };

        random_password = lib.mapAttrs' (
          dataKey: config:
          let
            passwordKey =
              if (config.key_name or "") != "" then
                "${config.key_name}-${environment}"
              else
                "${key}-${dataKey}-${environment}";
            postgresPassword = (dataKey == "postgresPassword") || (config.postgresPassword or false);
          in
          lib.nameValuePair passwordKey {
            count = "\${var.${environment} ? 1 : 0}";
            length = config.length or 32;
            special = !postgresPassword;
            # This makes the special characters safe to put in bash scripts, which is needed for some liveness checks
            override_special = if postgresPassword then null else config.overrideSpecial or "!@#$%&*-_=+<>:?";
          }
        ) generatedKeys;
      }
      # The mount itself is only created when this generator owns it. With
      # `existingMount` the mount belongs to another module's mirror of the same
      # entry (e.g. `vault` provisioning a mount that `seaweedfs`'s stacks write
      # their per-stack credentials into), and creating it a second time is a
      # "path already in use" collision at apply time.
      // lib.optionalAttrs (!existingMount) {
        vault_mount."${mountName}-${environment}" = {
          count = "\${var.${environment} ? 1 : 0}";
          path = mountName;
          type = "kv-v2";
          description = "KV v2 secrets mount for ${mountName}";

          options = {
            version = "2";
          };
        };
      };

      variable =
        builtins.foldl' (acc: x: acc // x) { } (
          lib.mapAttrsToList (dataKey: config: {
            # Only `null` is dropped. That keeps the two cases a `tfVar` can be in
            # distinguishable, which is what lets some variables be required and others
            # be optional-but-empty:
            #
            #   no `default` key at all -> attribute is null -> dropped -> Terraform sees
            #     a plain variable with no default, i.e. required (fails at plan time when
            #     unset, which is the behaviour every entry has had until now)
            #   `default: ""`           -> attribute is ""   -> emitted as `default = ""`
            #     (optional, empty unless supplied)
            #
            # A `!= ""` clause here would collapse those two into "required", as it did
            # before: it made an explicit `default: ""` inert, which is exactly the
            # ambiguity the rclone-bridge backup-stack variables needed resolved.
            "${config.tfVar.name}" = lib.filterAttrs (_: v: v != null) {
              description = config.tfVar.description or null;
              default = config.tfVar.default or null;
              sensitive = config.tfVar.sensitive or null;
              type = config.tfVar.type or null;
            };
          }) generatedVariables
        )
        // {
          "${environment}" = {
            type = "bool";
            description = "Create resources based on configuration of environment ${environment}";
            default = false;
          };
        };
    };

  mkVaultSecrets =
    secretDefintions:
    let
      filteredEnvironments = lib.filterAttrs (key: _: key != "original") secretDefintions;
      results = lib.flatten (
        builtins.attrValues (
          builtins.mapAttrs (
            envName: envSecrets:
            let
              # Which entries this environment provisions. An entry counts as enabled
              # when its own `enabled` flag is true, or when the entry it names in
              # `groupName` is enabled in the same environment -- the exact rule the
              # vault-config chart applies when it decides whether to render an entry's
              # VaultAuth/VaultStaticSecret pair (`k8s-resources-common`'s
              # `common.isItemEnabled`). `groupName` is how a cluster opts a whole family
              # of entries in through one switch: master-stack mirrors an app's own
              # `enabled` into that chart's values (`common.generateEnabledValues`), and
              # the entries that are not apps themselves name it here. Keeping both sides
              # on one rule is what lets these entries stay `enabled: false` in the shared
              # base values and still be provisioned in the environments that turn the
              # group on.
              enabled = lib.attrNames (lib.filterAttrs (_: v: (v.enabled or false) == true) envSecrets);
              isEnabled = v: (v.enabled or false) == true || builtins.elem (v.groupName or null) enabled;
              enabledSecrets = lib.filterAttrs (_: isEnabled) envSecrets;
            in
            builtins.attrValues (
              builtins.mapAttrs (
                secretKey: secretValue: mkVaultSecret secretKey secretValue envName { }
              ) enabledSecrets
            )
          ) filteredEnvironments
        )
      );
      merged = builtins.foldl' (
        acc: x:
        builtins.foldl' (acc2: k: lib.recursiveUpdate acc2 { ${k} = x.${k}; }) acc (builtins.attrNames x)
      ) { } results;
    in
    merged;
in
{
  inherit mkVaultSecret mkVaultSecrets;
}
