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

  authorizedKeys = hostConfig.users.users.${username}.openssh.authorizedKeys.keys;

  hasKey = suffix: lib.any (key: lib.hasInfix suffix key) authorizedKeys;

  isFinishWrapper =
    package:
    (package.pname or null) == "utm-test-finish" || (package.name or null) == "utm-test-finish";

  managedEtc = builtins.attrNames hostConfig.environment.etc;

  caskNames = map (cask: cask.name or cask) hostConfig.homebrew.casks;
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
    ++ check "the test host omits the disabled dupeguru cask" false (lib.elem "dupeguru" caskNames)
    ++ check "the test host keeps the casks declared around it" true (
      lib.all (name: lib.elem name caskNames) [
        "crystalfetch"
        "remanager"
        "utm"
      ]
    )
    ++ check "firefox is configured" true homeManagerUser.programs.firefox.enable
    ++ check "the firefox profiles rewrite runs after the link generation" true (
      lib.elem "linkGeneration" homeManagerUser.home.activation.firefoxProfile.after
    )
    ++ check "vim is configured" true homeManagerUser.programs.vim.enable
    ++ check "vscode is configured" true homeManagerUser.programs.vscode.enable
    ++ check "git trusts the test user's checkout" true (
      builtins.elem "/Users/${username}/PersonalMonorepo" gitSafeDirectories
    )
    ++ check "Hyperion's public key authorizes the test user" true (hasKey "aidan@hyperion")
    ++ check "Big Boy Desktop's public key authorizes the test user" true (
      hasKey "aidan@big-boi-desktop"
    )
    ++ check "nix-darwin leaves the system sshd config alone" false (
      builtins.hasAttr "ssh/sshd_config" hostConfig.environment.etc
    )
    ++ check "nix-darwin supplies sshd drop-ins" true (
      builtins.any (lib.hasPrefix "ssh/sshd_config.d/") managedEtc
    )
    ++ check "the UTM finish wrapper is installed" true (
      lib.any isFinishWrapper hostConfig.environment.systemPackages
    )
    ++ check "the system package list evaluates" true (
      builtins.all (package: package != null) hostConfig.environment.systemPackages
    );

  wrapper =
    lib.findFirst isFinishWrapper
      (throw "utm-test-host: machines/aarch64-darwin/${hostName} installs no utm-test-finish wrapper")
      hostConfig.environment.systemPackages;

  cases = [
    "identity"
    "secrets"
    "linux-builder"
    "home-manager"
    "system-packages"
    "ssh-access"
    "casks"
    "finish-wrapper"
  ];
}
