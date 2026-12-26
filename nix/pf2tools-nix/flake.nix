{
  description = "Native PF2 Scribe and Monster Builder packages";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      overlay = import ./overlay.nix;
      systems = [
        "aarch64-darwin"
        "x86_64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          overlays = [ overlay ];
        };

      # statix over every Nix source in this flake, not just the files a change
      # happens to touch.
      statixCheck =
        system:
        let
          pkgs = pkgsFor system;
        in
        pkgs.runCommand "statix-check" { nativeBuildInputs = [ pkgs.statix ]; } ''
          cd ${./.}
          statix check .
          touch $out
        '';

      # `checks.<system>.agent-validate` is the attribute name agent-validate's
      # flake contract requires for any path at or below this flake's root; the
      # derivation it points at is deliberately named `aggregate-check` (same
      # convention as nix/mono-flake, nix/scripts and nix/agentic-ai-stack) so
      # it is never confused with the `agent-validate` script package from the
      # scripts flake.
      #
      # An empty-output marker derivation: the real work happens in
      # buildInputs, so `nix build .#checks.<system>.agent-validate` builds every
      # package -- the only automated proof that the packaging, and the patches
      # it applies, still build -- and runs statix. The test variants stay out:
      # they are the opt-in `checks` below. The extension's own node tests run
      # inside its derivation, so building it here runs them.
      aggregateCheck =
        system:
        let
          pkgs = pkgsFor system;
        in
        pkgs.runCommand "aggregate-check"
          {
            buildInputs = [
              pkgs.pf2scribe
              pkgs.pf2monster
              pkgs.pf2monster-vscode-preview
              (statixCheck system)
            ];
          }
          ''
            touch $out
          '';
    in
    {
      overlays.default = overlay;

      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          inherit (pkgs) pf2scribe pf2monster pf2monster-vscode-preview;
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          packageChecks =
            if system == "x86_64-linux" then
              {
                pf2scribe = pkgs.pf2scribe.override { enableTests = true; };
                pf2monster = pkgs.pf2monster.override { enableTests = true; };
              }
            else
              {
                inherit (pkgs) pf2scribe pf2monster;
              };
        in
        {
          agent-validate = aggregateCheck system;
          statix = statixCheck system;
        }
        // packageChecks
      );
    };
}
