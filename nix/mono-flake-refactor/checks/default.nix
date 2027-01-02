{
  root,
  lib,
  inputs,
  darwin,
  pkgsFor,
  systems,
  monoLib,
  allConfigs,
  hostReport,
}:
let
  snippets = import ./snippets.nix { inherit root lib; };

  mkChecksForSystem =
    system:
    let
      pkgs = pkgsFor.${system};

      context = {
        inherit
          pkgs
          lib
          inputs
          root
          hostReport
          monoLib
          allConfigs
          ;
        inherit (snippets) stagingApplicationHealthLua stagingRke2HelperStatus;
        sharedGroups = import (root + "/modules/shared-groups");
        homeManager = inputs.home-manager;
        darwinInput = darwin;
      };

      sharedGroupCheck =
        name: report:
        if report.problems != [ ] then
          throw "${name} failed:\n  ${lib.concatStringsSep "\n  " report.problems}"
        else
          pkgs.runCommand name { } ''
            mkdir -p $out
            cat > $out/cases.json <<'JSON'
            ${builtins.toJSON report.cases}
            JSON
          '';

      fixtureChecks = {
        host-evaluation = import ./host-evaluation.nix context;

        library-namespace = import ./library-namespace.nix context;

        statix = import ./statix.nix context;

        darwin-install-sh = import ./darwin-install-sh.nix context;

        utm-test-host = import ./utm-test-host.nix context;

        lua-config = import ./lua-config.nix context;

        migrated-home = import ./migrated-home.nix context;

        staging-application-health = import ./staging-application-health.nix context;

        staging-rke2-helper-status = import ./staging-rke2-helper-status.nix context;

        helmfmt = pkgs.local.helmfmt;

        # The shared-group foundation is evaluated, never built: every case
        # is an in-evaluation module-system assertion, so a failure names
        # itself here instead of surfacing as a bare derivation failure.
        shared-groups-system = sharedGroupCheck "shared-groups-system-check" (
          import ./shared-groups-system.nix context
        );

        shared-groups-integration = sharedGroupCheck "shared-groups-integration-check" (
          import ./shared-groups-integration.nix context
        );

        migrated-foundation = sharedGroupCheck "migrated-foundation-check" (
          import ./migrated-foundation.nix context
        );
      };

      # An empty-output marker derivation: the real work happens in
      # buildInputs, so `nix build .#checks.<system>.agent-validate` builds
      # (and therefore validates) every fixture above. The graph stays lazy
      # and acyclic -- fixtureChecks never reference `checks` or this
      # aggregate.
      aggregateCheck =
        pkgs.runCommand "aggregate-check"
          {
            buildInputs = builtins.attrValues fixtureChecks;
          }
          ''
            touch $out
          '';
    in
    fixtureChecks // { agent-validate = aggregateCheck; };
in
lib.genAttrs systems mkChecksForSystem
