{
  lib,
  allConfigs,
}:
let
  hostName = "utm-macos-test";
  username = "test";

  hostConfig =
    if builtins.hasAttr hostName allConfigs.darwinConfigurations then
      allConfigs.darwinConfigurations.${hostName}.config
    else
      throw "utm-test-host: machines/aarch64-darwin/${hostName} produced no darwinConfiguration";

  homeManagerUser = hostConfig.home-manager.users.${username};

  check =
    name: expected: actual:
    lib.optional (
      expected != actual
    ) "${name}: want ${builtins.toJSON expected}, got ${builtins.toJSON actual}";

  gitSafeDirectories =
    let
      value = homeManagerUser.programs.git.settings.safe.directory;
    in
    if builtins.isList value then value else [ value ];
in
{
  problems =
    check "hostname" hostName hostConfig.networking.hostName
    ++ check "primary user" username hostConfig.system.primaryUser
    ++ check "the host declares the test user" true (builtins.hasAttr username hostConfig.users.users)
    ++ check "Home Manager configures the test user" true (
      builtins.hasAttr username hostConfig.home-manager.users
    )
    ++
      check "monorepo location" "/Users/${username}/PersonalMonorepo"
        hostConfig.environment.variables.PERSONAL_MONOREPO_LOCATION
    ++ check "no agenix secrets are declared" [ ] (builtins.attrNames hostConfig.age.secrets)
    ++ check "no rclone sync agents" [ ] (
      lib.filter (name: lib.hasPrefix "rclone" name) (builtins.attrNames hostConfig.launchd.agents)
    )
    ++ check "no SMB mount map" false (builtins.hasAttr "auto_master" hostConfig.environment.etc)
    ++ check "no nested Linux builder" false hostConfig.nix.linux-builder.enable
    ++ check "no Linux builder GC daemon" false (
      builtins.hasAttr "linux-builder-gc" hostConfig.launchd.daemons
    )
    ++ check "Home Manager state version" "25.05" homeManagerUser.home.stateVersion
    ++ check "zsh is configured" true homeManagerUser.programs.zsh.enable
    ++ check "firefox is configured" true homeManagerUser.programs.firefox.enable
    ++ check "vim is configured" true homeManagerUser.programs.vim.enable
    ++ check "vscode is configured" true homeManagerUser.programs.vscode.enable
    ++ check "git trusts the test user's checkout" true (
      builtins.elem "/Users/${username}/PersonalMonorepo" gitSafeDirectories
    )
    ++ check "the system package list evaluates" true (
      builtins.all (package: package != null) hostConfig.environment.systemPackages
    );

  cases = [
    "identity"
    "secrets"
    "linux-builder"
    "home-manager"
    "system-packages"
  ];
}
