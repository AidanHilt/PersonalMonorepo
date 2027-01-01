{
  nixpkgs,
  darwin,
  inputs,
  monoLib,
}:

let
  inherit (nixpkgs) lib;

  # Create a system configuration
  mkSystem =
    {
      name,
      system,
      pkgsFor,
      extraPkgsFor ? { },
      machinesDir,
      inputs,
      globals ? { },
    }:
    let
      systemFunction =
        if system == "aarch64-darwin" then darwin.lib.darwinSystem else nixpkgs.lib.nixosSystem;
      moduleType = if system == "aarch64-darwin" then "darwinModules" else "nixosModules";

      # Platform-specific modules
      platformModules =
        if moduleType == "nixosModules" then
          [
            inputs.disko.nixosModules.disko
            inputs.nixos-lima.nixosModules.lima
          ]
        else
          [ ];

      machine-config = monoLib.values.getMachineConfig name system;

      # Any extra package sets declared in flake.nix's extraPkgsInputs (e.g.
      # `unstable`), built for this system, renamed `pkgs-<name>` so they can
      # be threaded into both the host's specialArgs and home-manager's
      # extraSpecialArgs below.
      extraPkgs = extraPkgsFor.${system} or { };
      extraSpecialArgs = lib.mapAttrs' (
        pkgsName: pkgs: lib.nameValuePair "pkgs-${pkgsName}" pkgs
      ) extraPkgs;
    in
    {
      "${name}" = systemFunction {
        inherit system;
        specialArgs = {
          inherit
            machine-config
            inputs
            globals
            monoLib
            ;
          # This is only used in _home-manager.nix, to allow it to correctly import the right home.nix. This means our home-manager imports are defined in one place,
          # and it's infinitely flexible. Not 100% on it being worth it, but as long as its just me using it, we should be good
          machineDir = "${system}/${name}";
        }
        // extraSpecialArgs;
        modules = [
          (machinesDir + "/${system}/${name}/configuration.nix")
          inputs.home-manager.${moduleType}.home-manager
          inputs.agenix.${moduleType}.default
          { nixpkgs.pkgs = pkgsFor.${system}; }
          inputs.comin.${moduleType}.comin
          {
            home-manager.extraSpecialArgs = extraSpecialArgs // {
              inherit monoLib;
            };
          }
        ]
        ++ platformModules;
      };
    };

  # Build all systems for a given architecture
  mkSystemsForArch =
    {
      system,
      hosts,
      pkgsFor,
      extraPkgsFor ? { },
      machinesDir,
      inputs,
      globals ? { },
    }:
    builtins.foldl' (
      acc: name:
      acc
      // (mkSystem {
        inherit
          name
          system
          pkgsFor
          extraPkgsFor
          machinesDir
          inputs
          globals
          ;
      })
    ) { } hosts;
in

{
  inherit mkSystem mkSystemsForArch;
}
