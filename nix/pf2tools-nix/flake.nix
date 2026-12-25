{
  description = "Native PF2 Scribe and Monster Builder packages";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { nixpkgs, ... }:
    let
      overlay = import ./overlay.nix;
      systems = [ "aarch64-darwin" "x86_64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      overlays.default = overlay;

      packages = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; overlays = [ overlay ]; };
        in
        {
          inherit (pkgs) pf2scribe pf2monster;
        }
      );

      checks = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; overlays = [ overlay ]; };
        in
        if system == "x86_64-linux" then {
          pf2scribe = pkgs.pf2scribe.override { enableTests = true; };
          pf2monster = pkgs.pf2monster.override { enableTests = true; };
        } else {
          inherit (pkgs) pf2scribe pf2monster;
        }
      );
    };
}
