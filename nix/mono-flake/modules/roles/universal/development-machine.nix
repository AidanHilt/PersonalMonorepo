{
  inputs,
  globals,
  pkgs,
  machine-config,
  lib,
  ...
}:

let
  # Platform-specific logic or setup
  platform-apps =
    if pkgs.system == "aarch64-darwin" then with pkgs; [ ] else with pkgs; [ inetutils ];

  rebuild-app = if pkgs.system == "aarch64-darwin" then "darwin-rebuild" else "nixos-rebuild";

  personalMonorepoLocation = "${machine-config.userBase}/${machine-config.username}/PersonalMonorepo";

in

{
  imports = [
    ./kubernetes-admin.nix
  ];

  environment.variables =
    (import ./_personal-monorepo-constants.nix { inherit machine-config; }).variables;

  environment.systemPackages =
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
    ++ platform-apps;

}
