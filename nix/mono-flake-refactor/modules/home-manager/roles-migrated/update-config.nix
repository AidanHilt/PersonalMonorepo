{
  pkgs,
  lib,
  config,
  ...
}:
let
  identity = config.roles.updateConfig.identity;

  env = pkgs.writeText "update-config.env" ''
    UPDATE__FLAKE_LOCATION="${identity.userBase}/${identity.username}/PersonalMonorepo/nix/mono-flake"
    UPDATE__MACHINE_NAME="${identity.hostname}"
  '';

  updateConfig = {
    home.activation.updateConfigEnv = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      target="$HOME/.atils/update-config.env"
      if [[ ! -e "$target" ]]; then
        run install -Dm0644 ${lib.escapeShellArg "${env}"} "$target"
      fi
    '';
  };
in
import ./_role.nix {
  inherit lib config;
  role = "updateConfig";
  groups = [ "identity" ];
  settings = updateConfig;
}
