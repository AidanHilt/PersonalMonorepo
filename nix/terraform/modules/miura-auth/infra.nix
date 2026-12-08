{
  libFunctions,
  lib,
  inputs,
  pkgs,
  ...
}:

let
  standalone = false;

  # The environment bools terragrunt sets: one bool variable per cluster
  # directory, hardcoded until a generator for these entries exists.
  environments = [
    "qa-cluster"
    "staging-cluster"
    "prod-cluster"
  ];

  # Entries come from a plain committed YAML file inside this module, not from
  # Helm values: this module deliberately does not go through the pinned
  # personalMonorepo input, so editing data.yaml takes effect on the next
  # terragrunt invocation with no push required. It is a hand-maintained
  # stopgap for a generator that will derive entries from the repo structure.
  #
  # The parse mirrors lib/helm-value-loader.nix: one import-from-derivation step
  # converts the YAML to JSON with yq-go, which is read back with
  # builtins.fromJSON (builtins has no fromYAML).
  #
  # Key = audience = Authentik client_id = application name/slug = provider
  # name, one string everywhere. `enabled` is evaluated here, so a disabled
  # entry emits no Terraform at all; deleting an entry destroys its resources
  # on the next apply (normal Terraform semantics, called out because these
  # entries are test fixtures).
  entries = lib.filterAttrs (_: entry: (entry.enabled or false) == true) (
    builtins.fromJSON (
      builtins.readFile (
        pkgs.runCommand "miura-auth-data.json" { } ''
          ${pkgs.yq-go}/bin/yq -o=json ${./data.yaml} > $out
        ''
      )
    )
  );

  # Scope names (e.g. fixture:read) arrive in the token's `scope` claim, but
  # they are not valid in a Terraform resource label, so flatten them.
  safeName = name: builtins.replaceStrings [ ":" "/" "." ] [ "-" "-" "-" ] name;

  static = {
    variable = {
      authentik_access_url = {
        type = "string";
        description = "The URL to connect to Authentik, which may be different from the URL users connect with";
      };

      authentik_token = {
        type = "string";
        description = "The token to authenticate to Authentik";
      };

      authentik_insecure = {
        type = "bool";
        description = "Whether or not to force an https connection";
        default = true;
      };
      authentik_subdomain = {
        type = "string";
        description = "The subdomain authentik is served from for the user";
        default = "iam";
      };
      secure = {
        type = "bool";
        description = "Use https:// for user-accessible URL if true, http:// otherwise";
        default = true;
      };
    };

    # Pinned to the 2026.5.x provider series deliberately, not to whatever is
    # newest: 2026.5 is the first series with the writable `grant_types`
    # argument on authentik_provider_oauth2 (see the provider resource below),
    # and its schema matches the deployed authentik server 2026.5.0. The
    # sibling `authentik` module keeps its own 2026.2.0 pin — the pin is
    # per-module here, and its proxy providers need nothing from 2026.5.
    terraform.required_providers.authentik = {
      source = "goauthentik/authentik";
      version = "2026.5.2";
    };

    provider = {
      authentik = {
        url = "\${var.authentik_access_url}";
        token = "\${var.authentik_token}";
        insecure = "\${var.authentik_insecure}";
      };
    };

    data = {
      authentik_flow = {
        default-authorization-flow = {
          slug = "default-provider-authorization-implicit-consent";
        };
        default-invalidation-flow = {
          slug = "default-invalidation-flow";
        };
      };
      # The default openid and profile scope mappings: openid is the base OIDC
      # scope, profile is what puts the service account's groups into the
      # groups claim of machine (client_credentials) tokens. The data source
      # filters on the mapping's exact `name` (its `scope_name` is what ends up
      # in the token), and Authentik names its bootstrap mappings after the
      # scope they provide.
      authentik_property_mapping_provider_scope = {
        openid = {
          name = "authentik default OAuth Mapping: OpenID 'openid'";
        };
        profile = {
          name = "authentik default OAuth Mapping: OpenID 'profile'";
        };
      };
      # The bootstrap RSA certificate authentik ships: pinning it as the
      # providers signing key makes mints RS256 and therefore verifiable
      # by the JWT /jwks/ surface the miura operator RA fetches. 2026-12-08:
      # a null signing_key on an API-created provider falls back to HS256
      # with the client secret (upstream goauthentik/authentik issue 9250),
      # which the served JWKS cannot verify.
      authentik_certificate_key_pair = {
        default_self_signed = {
          name = "authentik Self-signed Certificate";
        };
      };
    };
  };

  vaultProvider = import ../../lib/vault-provider.nix {
    inherit lib;
    inherit standalone;
  };

  mkEntryResources =
    key: entry: environment:
    let
      requiredGroups = entry.requiredGroups or [ ];
      requiredScopes = entry.requiredScopes or [ ];

      providerResource = "${key}-${environment}";

      # One scope mapping per required scope. The expression deliberately
      # injects nothing: enforcement is miura checking the scope name that
      # arrives in the token's `scope` claim, not anything Authentik computes.
      scopeMappings = builtins.listToAttrs (
        map (scope: {
          name = "${key}-${safeName scope}-${environment}";
          value = {
            count = "\${var.${environment} ? 1 : 0}";
            name = "miura-${key}-scope-${safeName scope}";
            scope_name = scope;
            expression = "return {}";
            description = "Scope ${scope} consumed by miura Function audiences ${key}";
          };
        }) requiredScopes
      );

      scopeMappingIds = map (
        scope: "\${authentik_property_mapping_provider_scope.${key}-${safeName scope}-${environment}[0].id}"
      ) requiredScopes;

      # Membership is managed from the user side (authentik_user.groups), never
      # from the group side: authentik_group.users is generated/read-only, and
      # managing it would clobber human members added by hand.
      groupResources = builtins.listToAttrs (
        map (group: {
          name = "${key}-${group}-${environment}";
          value = {
            count = "\${var.${environment} ? 1 : 0}";
            name = group;
          };
        }) requiredGroups
      );

      groupIds = map (group: "\${authentik_group.${key}-${group}-${environment}[0].id}") requiredGroups;
    in
    {
      variable."${environment}" = {
        type = "bool";
        description = "Create resources based on configuration of environment ${environment}";
        default = false;
      };

      resource = {
        authentik_property_mapping_provider_scope = scopeMappings;

        authentik_group = groupResources;

        # The audience is an Authentik application whose client_credentials
        # grant mints tokens with aud = client_id (and client_id is set to the
        # entry key below), so a Function declaring audiences [<key>] is
        # validated for real.
        #
        # The username mirrors the service account Authentik auto-creates for
        # an M2M provider, ak-<provider name>-client_credentials, so issuance
        # reuses this Terraform-managed account and its group membership.
        # UNVERIFIED at authentik 2026.2.0: if the first mint instead creates a
        # second, auto-named account, the fallback is minting through an
        # authentik_token resource (documented, not implemented this round).
        authentik_user."${key}-${environment}" = {
          count = "\${var.${environment} ? 1 : 0}";
          username = "ak-${key}-client_credentials";
          name = "${key} miura service account";
          type = "service_account";
          groups = groupIds;
        };

        authentik_provider_oauth2."${providerResource}" = {
          count = "\${var.${environment} ? 1 : 0}";
          name = key;
          # client_id IS the audience. The provider would generate one, so set
          # it explicitly to make aud deterministic and equal to the entry key
          # (and to the Vault secret's client_id). client_secret stays
          # generated/read-only and is read back into Vault below.
          client_id = key;
          # 2026-12-08: an explicit RSA signing key. With signing_key left
          # unset, authentik signs mints with HS256 keyed on the client
          # secret (upstream goauthentik/authentik issue 9250 — tokens carry
          # {"alg":"HS256"} while the JWKS holds RSA keys), which the edge
          # envoy rejects: Jwt verification fails. The default self-signed
          # certificate makes tokens RS256 and JWKS-verifiable.
          signing_key = "\${data.authentik_certificate_key_pair.default_self_signed.id}";
          client_type = "confidential";
          authorization_flow = "\${data.authentik_flow.default-authorization-flow.id}";
          invalidation_flow = "\${data.authentik_flow.default-invalidation-flow.id}";
          # Required since authentik 2026.5.0 (diagnosed 2026-12-08, upstream
          # goauthentik/authentik issue 28230, commit 8f1bdc0 "providers/oauth2:
          # Configure allowed grant types"): the server now keeps a per-provider
          # grant-type allowlist as an ArrayField defaulting to an EMPTY list, so
          # a provider created via the API without this field denies EVERY grant
          # and each mint answers HTTP 400 invalid_grant (server log:
          # {"event":"Invalid grant_type for provider"). Providers that predate
          # 2026.5 were migrated to all-grants-selected; these M2M providers are
          # API-created, so state the one grant they exist for. Without this the
          # whole audience check silently dies at token issuance.
          grant_types = [ "client_credentials" ];
          # openid + profile (the groups claim) + this entry's own scopes.
          property_mappings = [
            "\${data.authentik_property_mapping_provider_scope.openid.id}"
            "\${data.authentik_property_mapping_provider_scope.profile.id}"
          ]
          ++ scopeMappingIds;
        };

        authentik_application."${providerResource}" = {
          count = "\${var.${environment} ? 1 : 0}";
          name = key;
          slug = key;
          protocol_provider = "\${authentik_provider_oauth2.${providerResource}[0].id}";
        };
      };
    };

  entryResults = builtins.concatMap (
    environment:
    builtins.attrValues (builtins.mapAttrs (key: entry: mkEntryResources key entry environment) entries)
  ) environments;

  # One Vault KV-v2 secret per entry at mount miura-auth, path <entry>, holding
  # exactly the keys the token script reads: client_id, client_secret (the
  # provider's generated secret, passed through as a Terraform interpolation)
  # and default_scopes, the baseline a default mint (a mint that requests no
  # scopes) asks for: "openid profile", deliberately WITHOUT this entry's
  # requiredScopes.
  #
  # That makes a default mint the "valid token, missing the required scope"
  # case, which is the contract three documents already state: bruno-matrix's
  # authTokenNoScope mints with no --scopes on purpose and expects the
  # operator's requiredScopes DENY to answer 403 (authentik-test-token's README
  # and the operator's test/api README spell out the same matrix). Appending
  # requiredScopes here reversed it: the default mint carried the scope it was
  # supposed to be denied for and answered 200 (diagnosed live on staging
  # 2026-12-08, with the operator's DENY policy verified correct -- the token
  # was the only explanation). Explicit mints still carry requiredScopes: the
  # per-required-scope property mappings stay attached to the provider.
  #
  # Folded into one attrset so the per-entry vault_mount/variable definitions
  # collapse instead of being declared twice.
  vaultSecrets = builtins.foldl' lib.recursiveUpdate { } (
    builtins.concatMap (
      environment:
      builtins.attrValues (
        builtins.mapAttrs (
          key: entry:
          libFunctions.mkVaultSecret key {
            mount = "miura-auth";
            path = key;
            data = {
              client_id = key;
              client_secret = "\${authentik_provider_oauth2.${key}-${environment}[0].client_secret}";
              default_scopes = lib.concatStringsSep " " [
                "openid"
                "profile"
              ];
            };
          } environment { inherit standalone; }
        ) entries
      )
    ) environments
  );
in

lib.mkMerge (
  [
    vaultProvider
    static
    vaultSecrets
  ]
  ++ entryResults
)
