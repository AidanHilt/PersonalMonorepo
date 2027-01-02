{
  pkgs,
  lib,
  monoLib,
  allConfigs,
  ...
}:
# Proves internal-lib assembles monoLib from the .nix files beside its
# default.nix, and that every host's system and home-manager modules receive
# it without disturbing nixpkgs' lib or home-manager's own lib.hm.
let
  hosts = allConfigs.nixosConfigurations // allConfigs.darwinConfigurations;

  expectedParts = [
    "builders"
    "configs"
    "discovery"
    "packages"
    "values"
  ];

  discoveryProblems =
    lib.optional (builtins.attrNames monoLib != expectedParts)
      "monoLib exposes ${lib.concatStringsSep ", " (builtins.attrNames monoLib)} rather than ${lib.concatStringsSep ", " expectedParts}"
    ++ lib.optional (
      monoLib.discovery ? getAllHosts
    ) "monoLib.discovery still exposes the dead getAllHosts";

  systemProbe =
    args@{ lib, ... }:
    {
      options.libraryNamespaceProbe = lib.mkOption { type = lib.types.raw; };
      config.libraryNamespaceProbe = {
        parts = builtins.attrNames (args.monoLib or { });
        coreLib = lib ? mkIf && lib ? mkOption && lib ? types;
        libHasMono = lib ? mono;
      };
    };

  homeProbe =
    args@{ lib, ... }:
    {
      home.sessionVariables.libraryNamespaceProbe = builtins.toJSON {
        parts = builtins.attrNames (args.monoLib or { });
        coreLib = lib ? mkIf && lib ? mkOption && lib ? types;
        hmLib = lib ? hm;
        libHasMono = lib ? mono;
      };
    };

  hostProblems =
    name: host:
    let
      probed = host.extendModules {
        modules = [
          systemProbe
          { home-manager.sharedModules = [ homeProbe ]; }
        ];
      };
      systemProbeResult = probed.config.libraryNamespaceProbe;
      userProblems =
        user: userConfig:
        let
          userProbe = builtins.fromJSON userConfig.home.sessionVariables.libraryNamespaceProbe;
          prefix = "${name}/home-manager/${user}";
        in
        lib.optional (
          userProbe.parts != expectedParts
        ) "${prefix}: home-manager modules receive no or a different monoLib"
        ++ lib.optional (!userProbe.coreLib) "${prefix}: lib lacks core nixpkgs helpers"
        ++ lib.optional (!userProbe.hmLib) "${prefix}: home-manager's lib.hm is missing"
        ++ lib.optional userProbe.libHasMono "${prefix}: lib grew a mono attribute";
    in
    lib.optional (
      systemProbeResult.parts != expectedParts
    ) "${name}: system modules receive no or a different monoLib"
    ++ lib.optional (!systemProbeResult.coreLib) "${name}: lib lacks core nixpkgs helpers"
    ++ lib.optional systemProbeResult.libHasMono "${name}: lib grew a mono attribute"
    ++ lib.concatLists (lib.mapAttrsToList userProblems probed.config.home-manager.users);

  homeManagerUsers = builtins.foldl' (
    total: host: total + builtins.length (builtins.attrNames host.config.home-manager.users)
  ) 0 (builtins.attrValues hosts);

  problems =
    discoveryProblems
    ++ lib.optional (homeManagerUsers == 0) "no home-manager users were evaluated"
    ++ lib.concatLists (lib.mapAttrsToList hostProblems hosts);
in
if problems != [ ] then
  throw "library-namespace-check failed:\n  ${lib.concatStringsSep "\n  " problems}"
else
  pkgs.runCommand "library-namespace-check" { } ''
    mkdir -p $out
    cat > $out/namespace.json <<'JSON'
    ${builtins.toJSON {
      discovered = builtins.attrNames monoLib;
      hosts = builtins.attrNames hosts;
    }}
    JSON
  ''
