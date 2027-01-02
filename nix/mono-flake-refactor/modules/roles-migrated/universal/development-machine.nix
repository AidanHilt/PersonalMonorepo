{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  role = "developmentMachine";
  roleConfig = config.roles.${role};
  inherit (roleConfig) identity;

  platformPackages = if pkgs.stdenv.hostPlatform.isDarwin then [ ] else [ pkgs.inetutils ];

  monorepoConstants = import ./_personal-monorepo-constants.nix {
    inherit (identity) userBase username;
  };
in
{
  imports = [
    (import ../../shared-groups/participant.nix {
      inherit role;
      groups = [ "identity" ];
    })
  ];

  config = lib.mkIf roleConfig.enable {
    environment = {
      inherit (monorepoConstants) variables;

      systemPackages =
        with pkgs;
        [
          cargo
          check-jsonschema
          detect-secrets
          eza
          gettext
          jq
          p7zip
          postgresql
          pre-commit
          rustc
          opentofu
          terragrunt
          yarn
          yq-go

          inputs.scripts.packages.${pkgs.system}.docker-reset
        ]
        ++ platformPackages;
    };
  };
}
