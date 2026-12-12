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
  # directory. Hardcoded rather than derived from kubernetes/argocd/
  # configuration-data: the ENTRY set is derived now (generator.nix below), the
  # environment list is not.
  environments = [
    "qa-cluster"
    "staging-cluster"
    "prod-cluster"
  ];

  # Entries come from two sources:
  #
  # - The repository's own funcrepo layout, through generator.nix: every
  #   Function manifest declaring triggers.http.auth.jwt contributes one entry
  #   per declared audience, so a repository-declared audience (e.g.
  #   functions/jwt-hello's jwt-hello-fixture) gets its Authentik application
  #   and Vault secret with no hand edit here. That generator reads the
  #   `personalMonorepo` flake INPUT, exactly like every helm-linked module in
  #   this flake reads its values -- so a layout change follows the pin (push,
  #   then `nix flake update personalMonorepo`), and a local `terragrunt` run
  #   reads the working tree through PERSONAL_MONOREPO_LOCATION
  #   (terragrunt/root.hcl).
  # - data.yaml, which is now only the home of audiences with no layout
  #   manifest: the test matrix's http-jwt-fixture and http-jwt-wrong, minted
  #   through directly by bruno-matrix. Editing it still takes effect on the
  #   next terragrunt invocation, no push required.
  #
  # Both are parsed the way lib/helm-value-loader.nix parses: one
  # import-from-derivation step converts the YAML to JSON with yq-go, read back
  # with builtins.fromJSON (builtins has no fromYAML).
  #
  # Key = audience = Authentik client_id = application name/slug = provider
  # name, one string everywhere. For hand entries `enabled` is evaluated here,
  # so a disabled entry emits no Terraform at all; a derived entry is always
  # enabled (the manifest's declaration IS the switch). Deleting an entry --
  # or dropping the audience from its manifest -- destroys its resources on the
  # next apply (normal Terraform semantics, called out because these entries
  # are test fixtures).
  generatedEntries = import ./generator.nix {
    inherit lib pkgs;
    repoRoot = inputs.personalMonorepo + "/functions";
  };

  handEntries = lib.filterAttrs (_: entry: (entry.enabled or false) == true) (
    builtins.fromJSON (
      builtins.readFile (
        pkgs.runCommand "miura-auth-data.json" { } ''
          ${pkgs.yq-go}/bin/yq -o=json ${./data.yaml} > $out
        ''
      )
    )
  );

  # One audience key has exactly one owner: it is one Authentik client_id, one
  # application and one Vault path. A key listed in both places would silently
  # pick a winner instead of surfacing, which is how two sources of truth for
  # one audience start to drift.
  duplicatedKeys = builtins.filter (key: builtins.hasAttr key handEntries) (
    builtins.attrNames generatedEntries
  );

  entries =
    if duplicatedKeys != [ ] then
      throw ''
        miura-auth: audience(s) ${lib.concatStringsSep ", " duplicatedKeys} are declared both in modules/miura-auth/data.yaml and in a funcrepo manifest. data.yaml is only for audiences with no layout manifest (the hand-listed test fixtures); remove the duplicate entry there.
      ''
    else
      handEntries // generatedEntries;

  # Scope names (e.g. fixture:read) arrive in the token's `scope` claim, but
  # they are not valid in a Terraform resource label, so flatten them.
  safeName = name: builtins.replaceStrings [ ":" "/" "." ] [ "-" "-" "-" ] name;

  # The effective MINT set of one entry: `mintGroups` when the source declares it
  # (even as an empty list -- declaring it empty is how an author says "nobody",
  # which matters once the module is fail-closed), else `requiredGroups`, else
  # nothing. It is deliberately NOT what the provider's scope mappings or the
  # Vault secret's default_scopes use: required scopes and required groups are
  # what miura checks in a token, mint groups are who may obtain one.
  mintGroupsOf =
    entry:
    if (entry ? mintGroups) && entry.mintGroups != null then
      entry.mintGroups
    else
      entry.requiredGroups or [ ];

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

      # The one switch in the mint gate, and module-wide rather than per
      # environment because it is a policy decision about the audiences, not a
      # property of a cluster. It only decides the case an entry declares NO
      # effective mint groups (see mintGroupsOf below): fail-open emits no
      # policy binding at all, so authentik keeps treating that application as
      # open and every mint that works today keeps working -- which the
      # http-jwt-wrong fixture depends on (bruno-matrix's
      # authTokenWrongAudience mints from an entry that declares no groups and
      # must keep minting). Fail-closed emits a deny-all binding instead, so
      # nobody may mint for that audience. An entry that DOES declare mint
      # groups is gated either way: the switch is not a global on/off.
      mint_gate_fail_closed = {
        type = "bool";
        description = "Audiences whose effective mint group set is empty get a deny-all policy binding when true (fail-closed); false (the default) binds nothing for them and leaves their minting unchanged (fail-open)";
        default = false;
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

  # Groups are FIRST-CLASS per (environment, group): one authentik_group resource
  # per DISTINCT group name across ALL entries -- requiredGroups AND the
  # effective mint groups (see mintGroupsOf) -- not one per entry that happens to
  # list it. WHY: an Authentik group is keyed by its NAME, and it
  # does not reliably accept a second group with the same name -- so the moment
  # two entries listed the same requiredGroups name (e.g. two fixtures both
  # listing fixture-admins), the old per-entry generation emitted two resources
  # (authentik_group.<entry>-<group>-<env>) that both tried to create the ONE
  # group named `fixture-admins`, and the API answered a misleading
  # HTTP 405 on POST /api/v3/core/groups/. That 405 is not the real error: on
  # the deployed authentik server (2026.5.0, pre-patch) the DRF error handlers
  # subclass TemplateView, so ANY failed write to an error-handling path
  # answers 405 instead of the intended 400/404/500 (upstream
  # goauthentik/authentik issue 24902, fixed by PR 24902 and cherry-picked into
  # the 2026.2/2026.5/2026.8 patch series). Emitting the union once makes
  # duplicate-name creation structurally impossible: every entry's groupIds
  # below references this same resource id, and so does every mint-gate
  # expression's group name (which is why mint groups join the union: the gate
  # can only allow a group that exists).
  groupsByEnvironment = lib.genAttrs environments (
    environment:
    lib.unique (
      lib.concatMap (entry: (entry.requiredGroups or [ ]) ++ mintGroupsOf entry) (lib.attrValues entries)
    )
  );

  # The environment-wide group resources. Kept separate from mkEntryResources
  # because they are shared BY DEFINITION, so they must be emitted exactly once
  # per environment -- defining them inside the per-entry generator would
  # redefine the same resource address once per entry. The resource name keeps
  # the safeName flattening (: / . are invalid in a Terraform resource label)
  # and is keyed on the group name alone, with no entry in it, because the
  # group is not owned by any single entry.
  mkGroupResources = environment: {
    resource.authentik_group = builtins.listToAttrs (
      map (group: {
        name = "${safeName group}-${environment}";
        value = {
          count = "\${var.${environment} ? 1 : 0}";
          name = group;
        };
      }) groupsByEnvironment.${environment}
    );
  };

  mkEntryResources =
    key: entry: environment:
    let
      requiredGroups = entry.requiredGroups or [ ];
      requiredScopes = entry.requiredScopes or [ ];

      # The groups allowed to MINT a token for this audience (see mintGroupsOf),
      # and the resource address shared by its policy and its binding.
      mintGroups = mintGroupsOf entry;

      gateResource = "${safeName key}-mint-gate-${environment}";

      # WHAT this gate is: a policy binding on THIS entry's application, which
      # authentik evaluates on the client_credentials token request itself
      # (check_policy_access -> PolicyEngine), answering invalid_grant on
      # rejection. The user under evaluation is the provider's pinned service
      # account -- the ak-<key>-client_credentials user created below, so the
      # group check is really "is the pinned service account a member of one of
      # these groups". Without a binding, authentik treats the application as
      # open, which is exactly the pre-gate behaviour.
      #
      # Non-empty effective set: any-of those group names, i.e. only members of
      # the declared mint groups may obtain a token for this audience.
      # Empty effective set: fail-open binds nothing (see
      # var.mint_gate_fail_closed), fail-closed returns False for everyone.
      gateExpression =
        if mintGroups != [ ] then
          ''
            # miura-auth: mint gate for audience ${key}. Any-of the entry's
            # effective mint groups, matched against the groups of the user the
            # client_credentials request is evaluated as.
            groups = [group.name for group in request.user.ak_groups.all()]
            return any(group in groups for group in ${builtins.toJSON mintGroups})
          ''
        else
          ''
            # miura-auth: audience ${key} declares no mint groups and the module
            # is fail-closed, so nobody may mint for it.
            return False
          '';

      # A gated audience is bound unconditionally (the switch is not a global
      # on/off); an ungated one is bound only when fail-closed is switched on,
      # so the default output contains no binding for it at all.
      gateCount =
        if mintGroups != [ ] then
          "\${var.${environment} ? 1 : 0}"
        else
          "\${var.${environment} && var.mint_gate_fail_closed ? 1 : 0}";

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
      #
      # These ids point at the environment-wide group resources emitted by
      # mkGroupResources (see groupsByEnvironment above), NOT at per-entry ones:
      # two entries listing the same group name share one Authentik group, so
      # they must also share one Terraform resource.
      #
      # The service account's membership comes from requiredGroups ONLY, not from
      # the effective mint groups: mint groups answer "who may ask for a token",
      # while this list is what makes the token's own `groups` claim, so folding
      # them in would silently widen every token of this audience. The
      # consequence worth knowing: a source declaring mintGroups that don't
      # include requiredGroups leaves the pinned service account outside them,
      # so its own mints are denied until that membership is managed elsewhere.
      # The requiredGroups fallback (mint set = requiredGroups) is what keeps
      # today's entries minting.
      groupIds = map (group: "\${authentik_group.${safeName group}-${environment}[0].id}") requiredGroups;
    in
    {
      variable."${environment}" = {
        type = "bool";
        description = "Create resources based on configuration of environment ${environment}";
        default = false;
      };

      resource = {
        authentik_property_mapping_provider_scope = scopeMappings;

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

        # The mint gate (see gateExpression/gateCount above): an expression
        # policy plus ONE binding on this entry's own application. It is the
        # application binding -- not a flow or a group binding -- that has to
        # carry this, because application policy bindings are what authentik
        # evaluates on the client_credentials token request; a binding anywhere
        # else would never run for a mint and would gate nothing.
        authentik_policy_expression."${gateResource}" = {
          count = gateCount;
          name = "miura-${key}-mint-gate";
          expression = gateExpression;
        };

        authentik_policy_binding."${gateResource}" = {
          count = gateCount;
          target = "\${authentik_application.${providerResource}[0].uuid}";
          policy = "\${authentik_policy_expression.${gateResource}[0].id}";
          # This is the application's only binding, so ordering is moot; state
          # it rather than leave the provider default to decide.
          order = 0;
          negate = false;
        };
      };
    };

  # Per environment: the shared group module once, then one module per entry.
  entryResults = builtins.concatMap (
    environment:
    [ (mkGroupResources environment) ]
    ++ builtins.attrValues (
      builtins.mapAttrs (key: entry: mkEntryResources key entry environment) entries
    )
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
