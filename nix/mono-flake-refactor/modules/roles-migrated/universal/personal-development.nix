{
  config,
  lib,
  inputs,
  pkgs,
  ...
}:
let
  role = "personalDevelopment";
  roleConfig = config.roles.${role};
  inherit (roleConfig.identity) username;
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
      interactiveShellInit = inputs.scripts.interactiveShellInit;

      systemPackages =
        with pkgs;
        [
          inputs.scripts.packages.${pkgs.system}.all

          act
          agenix
          bruno-cli
          cocogitto
          coreutils
          dotenvx
          go
          local.helmfmt
          kubebuilder
          kubeconform
          nodejs_24
          nss
          openbao
          python3
          syncthing
          vault
          watchexec
          weechat
          yamlfmt
          yamllint
        ]
        ++ lib.optionals (!pkgs.stdenv.hostPlatform.isDarwin) [ pkgs.ghostty.terminfo ];
    };

    age.secrets = {
      github-token = {
        file = ../../../secrets/github-config.age;
        path = "/run/agenix/github-token";
        owner = "root";
        mode = "0400";
      };

      llama-server-key = {
        file = ../../../secrets/llama-server-key.age;
        path = "/run/agenix/llama-server-key";
        owner = username;
        mode = "0400";
      };
    };

    nix.extraOptions = ''
      !include ${config.age.secrets.github-token.path}
    '';
  };
}
