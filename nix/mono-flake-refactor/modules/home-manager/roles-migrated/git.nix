{
  machine-config ? { },
  lib,
  config,
  ...
}:
let
  git = {
    programs.git = {
      enable = true;

      settings = {
        user = {
          email = machine-config.git.email or "aidanhilt2@gmail.com";
          name = machine-config.git.username or "ahilt";
        };

        safe = {
          directory = [ "/home/aidan/PersonalMonorepo" ];
        };

        push = {
          autoSetupRemote = true;
        };
      };
    };
  };
in
import ./_role.nix {
  inherit lib config;
  role = "git";
  settings = git;
}
