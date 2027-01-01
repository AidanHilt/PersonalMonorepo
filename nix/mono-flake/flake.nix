{
  description = "A very basic flake";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";

    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
    };

    nur.url = "github:nix-community/nur";

    personalMonorepo = {
      url = "github:aidanhilt/PersonalMonorepo/project-rockhard/backup-audit";
      flake = false;
    };

    scripts = {
      url = "github:aidanhilt/PersonalMonorepo/project-rockhard/backup-audit?dir=nix/scripts";
    };

    pf2tools-nix = {
      url = "github:aidanhilt/PersonalMonorepo/project-rockhard/backup-audit?dir=nix/pf2tools-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    comin = {
      url = "github:nlewo/comin";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    systems.url = "github:nix-systems/default";

    # Home Manager items
    nix-vscode-extensions = {
      url = "github:nix-community/nix-vscode-extensions";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    # Linux-specific items
    disko = {
      url = "github:nix-community/disko/latest";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-lima = {
      url = "github:nixos-lima/nixos-lima/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/01ef07c1c8bc8d9db9c0c9c59a8fea701b7f5a34";

    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    # Darwin-specific items
    nixpkgs-darwin.url = "github:nixos/nixpkgs/nixpkgs-26.05-darwin";

    darwin = {
      url = "github:lnl7/nix-darwin/nix-darwin-26.05";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      darwin,
      ...
    }@inputs:
    let
      inherit (nixpkgs) lib;

      monoLib = import ./internal-lib/default.nix { inherit nixpkgs darwin inputs; };

      globals = {
        nixConfig = inputs.personalMonorepo + "/nix";
        personalMonorepoBranch = "project-rockhard/backup-audit";
        personalMonorepoURL = "https://github.com/AidanHilt/PersonalMonorepo";
      };

      allSystems = import inputs.systems;
      systems = nixpkgs.lib.filter (sys: builtins.pathExists (./machines + "/${sys}")) allSystems;

      # Lets us build extra pkg objects from inputs, to easily manage multiple pins
      extraPkgsInputs = {
        unstable = inputs.nixpkgs-unstable;
      };

      localPackageFiles = lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".nix" name) (
        builtins.readDir ./modules/packages
      );

      localOverlay = final: _super: {
        local = lib.mapAttrs' (
          name: _:
          lib.nameValuePair (lib.removeSuffix ".nix" name) (
            final.callPackage (./modules/packages + "/${name}") { }
          )
        ) localPackageFiles;
      };

      baseOverlays = [
        inputs.nur.overlays.default
        inputs.agenix.overlays.default
        inputs.nix-vscode-extensions.overlays.default
        inputs.nix-cachyos-kernel.overlays.default
        inputs.pf2tools-nix.overlays.default
        localOverlay
      ];

      platformOverlays = {
        "aarch64-darwin" = [
          (self: super: { nodejs = super.nodejs_22; })
        ];
      };

      pkgsFor = monoLib.packages.genPkgsFor inputs.systems baseOverlays platformOverlays;
      extraPkgsFor = monoLib.packages.genExtraPkgsFor inputs.systems extraPkgsInputs;

      allConfigs = monoLib.configs.buildAllConfigs {
        inherit
          systems
          pkgsFor
          extraPkgsFor
          inputs
          globals
          ;
        machinesDir = ./machines;
        overlays = baseOverlays;
        inherit platformOverlays;
      };

      hostReport = builtins.toJSON (
        lib.mapAttrs (_hostname: hostConfig: hostConfig.config.system.build.toplevel.name) (
          allConfigs.nixosConfigurations // allConfigs.darwinConfigurations
        )
      );

      # The Application health customization body the staging cluster's ArgoCD
      # gets, sliced out of the bootstrap-manifest string in
      # modules/roles/nixos/server/staging-rke2.nix between the
      # `application-health: begin`/`end` comments it carries there, so the
      # staging-application-health fixture below runs the exact Lua the cluster
      # receives. The manifest's own indentation is left in place: Lua ignores
      # it.
      stagingApplicationHealthLua = lib.head (
        lib.splitString "-- application-health: end" (
          lib.last (
            lib.splitString "-- application-health: begin" (
              builtins.readFile ./modules/roles/nixos/server/staging-rke2.nix
            )
          )
        )
      );

      # The read-only classification the staging cluster's helper exposes as
      # `status`, sliced out of the same file between the `rke2-status:
      # begin`/`end` markers it carries there, so the
      # staging-rke2-helper-status fixture below runs the exact shell
      # staging-cluster-teardown drives before it asks for a kubeconfig or
      # starts its backup gate. The helper's own indentation is left in place:
      # bash ignores it.
      stagingRke2HelperStatus = lib.head (
        lib.splitString "# rke2-status: end" (
          lib.last (
            lib.splitString "# rke2-status: begin" (
              builtins.readFile ./modules/roles/nixos/server/staging-rke2.nix
            )
          )
        )
      );

      mkChecksForSystem =
        system:
        let
          pkgs = pkgsFor.${system};

          fixtureChecks = {
            host-evaluation = pkgs.runCommand "host-evaluation" { } ''
              mkdir -p $out
              echo ${lib.escapeShellArg hostReport} > $out/hosts.json
            '';

            # Proves internal-lib assembles monoLib from the .nix files beside
            # its default.nix, and that every host's system and home-manager
            # modules receive it without disturbing nixpkgs' lib or
            # home-manager's own lib.hm.
            library-namespace =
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
                '';

            # statix over the whole mono-flake Nix source tree, not just the
            # files a given change happens to touch.
            statix =
              pkgs.runCommand "statix-check"
                {
                  nativeBuildInputs = [ pkgs.statix ];
                }
                ''
                  cd ${./.}
                  statix check .
                  touch $out
                '';

            darwin-install-sh =
              pkgs.runCommand "darwin-install-sh-check"
                {
                  nativeBuildInputs = [
                    pkgs.bash
                    pkgs.shellcheck
                  ];
                }
                ''
                  bash -n ${./darwin-install.sh}
                  shellcheck --shell=bash --severity=error ${./darwin-install.sh}
                  touch $out
                '';

            lua-config =
              pkgs.runCommand "lua-config-check"
                {
                  nativeBuildInputs = [
                    pkgs.lua52Packages.luacheck
                    pkgs.stylua
                  ];
                }
                ''
                  cd ${./.}
                  stylua --check modules/home-manager/config-files/*.lua
                  luacheck --no-color modules/home-manager/config-files
                  touch $out
                '';

            # The staging cluster's ArgoCD Application health customization is
            # Lua embedded in the bootstrap-manifest string in
            # modules/roles/nixos/server/staging-rke2.nix, where nothing else in
            # this flake (or nix/scripts) would run it. This exercises the exact
            # body the cluster receives -- sliced out by
            # `stagingApplicationHealthLua` above -- against stub Applications:
            # an annotated child's reported health reaches the parent, an
            # unannotated one reports Healthy and keeps its own status.
            staging-application-health =
              pkgs.runCommand "staging-application-health-check" { nativeBuildInputs = [ pkgs.lua5_2 ]; }
                ''
                  cat > application-health.lua <<'LUA'
                  ${stagingApplicationHealthLua}
                  LUA
                  cat > cases.lua <<'LUA'
                  local chunk = assert(loadfile((...)))

                  local function health(application)
                    obj = application
                    return chunk()
                  end

                  local function annotation(value)
                    return { ["miura.io/wait-for-health"] = value }
                  end

                  local function annotated(status, message)
                    return {
                      metadata = { annotations = annotation("true") },
                      status = { health = { status = status, message = message } },
                    }
                  end

                  local off = "child health is not propagated to the parent Application"

                  -- name, argument, expected status, expected message
                  local cases = {
                    { "annotated child reports Progressing", annotated("Progressing", "waiting"), "Progressing", "waiting" },
                    { "annotated child reports Degraded", annotated("Degraded", "boom"), "Degraded", "boom" },
                    { "annotated child reports Healthy", annotated("Healthy", ""), "Healthy", "" },
                    {
                      "annotated child without a status",
                      { metadata = { annotations = annotation("true") } },
                      "Progressing",
                      "",
                    },
                    {
                      "annotated child without a health status",
                      { metadata = { annotations = annotation("true") }, status = { sync = { status = "Synced" } } },
                      "Progressing",
                      "",
                    },
                    {
                      "unannotated child reports Healthy to the parent",
                      { status = { health = { status = "Degraded", message = "boom" } } },
                      "Healthy",
                      off,
                    },
                    { "child without metadata", {}, "Healthy", off },
                    { "child without annotations", { metadata = {} }, "Healthy", off },
                    { "child opting out explicitly", { metadata = { annotations = annotation("false") } }, "Healthy", off },
                  }

                  local failures = 0
                  for _, case in ipairs(cases) do
                    local hs = health(case[2])
                    if hs.status ~= case[3] or hs.message ~= case[4] then
                      failures = failures + 1
                      print(
                        string.format(
                          "not ok - %s: want %s/%s, got %s/%s",
                          case[1],
                          case[3],
                          case[4],
                          tostring(hs.status),
                          tostring(hs.message)
                        )
                      )
                    else
                      print("ok - " .. case[1])
                    end
                  end

                  local child = { status = { health = { status = "Degraded" } } }
                  health(child)
                  if child.status.health.status ~= "Degraded" then
                    failures = failures + 1
                    print("not ok - unannotated child keeps its own reported health")
                  else
                    print("ok - unannotated child keeps its own reported health")
                  end

                  if failures > 0 then
                    print(string.format("%d case(s) failed", failures))
                    os.exit(1)
                  end
                  print("all cases passed")
                  LUA
                  lua cases.lua application-health.lua
                  touch $out
                '';

            # staging-cluster-teardown asks the host's helper for its read-only
            # `status` report before it needs a kubeconfig or starts its backup
            # gate: a host the cluster is already gone from is a successful
            # no-op, and every doubtful answer refuses with nothing stopped.
            # This runs the exact classification body the host installs -- sliced
            # out by `stagingRke2HelperStatus` above -- against stub
            # systemctl/pgrep binaries and fixture directories.
            staging-rke2-helper-status =
              pkgs.runCommand "staging-rke2-helper-status-check"
                {
                  nativeBuildInputs = [
                    pkgs.bash
                    pkgs.coreutils
                  ];
                }
                ''
                  cat > helper-status.sh <<'SH'
                  ${stagingRke2HelperStatus}
                  SH

                  # The two binaries the classification reads, answering from the
                  # environment: an unset STUB_SERVICE_STATE models a systemctl that
                  # says nothing at all, and STUB_PGREP_RC 1 is "nothing matched".
                  mkdir -p stubs
                  cat > stubs/systemctl <<'SH'
                  #!/usr/bin/env bash
                  [[ "$1" == "is-active" ]] || { echo "unexpected systemctl call: $*" >&2; exit 64; }
                  if [[ -n "$STUB_SERVICE_STATE" ]]; then
                    printf '%s\n' "$STUB_SERVICE_STATE"
                  fi
                  if [[ -n "$STUB_SERVICE_RC" ]]; then
                    exit "$STUB_SERVICE_RC"
                  fi
                  exit 0
                  SH
                  cat > stubs/pgrep <<'SH'
                  #!/usr/bin/env bash
                  if [[ -n "$STUB_PROCESSES" ]]; then
                    printf '%s\n' "$STUB_PROCESSES"
                  fi
                  if [[ -n "$STUB_PGREP_RC" ]]; then
                    exit "$STUB_PGREP_RC"
                  fi
                  exit 1
                  SH
                  chmod 0755 stubs/systemctl stubs/pgrep
                  export PATH="$PWD/stubs:$PATH"

                  # shellcheck disable=SC1091 # generated above, next to this script
                  source ./helper-status.sh
                  if ! declare -F cluster_status >/dev/null; then
                    echo "helper-status.sh does not define cluster_status: the rke2-status markers are gone from staging-rke2.nix" >&2
                    exit 1
                  fi

                  checks=0
                  failures=0
                  pass() {
                    checks=$((checks + 1))
                    printf 'ok   %s\n' "$1"
                  }
                  fail_case() {
                    checks=$((checks + 1))
                    failures=$((failures + 1))
                    printf 'FAIL %s\n' "$1"
                  }

                  # report SERVICE PROCESSES RKE2 LONGHORN STATE - the five lines the
                  # classification is expected to print, in order.
                  report() {
                    printf 'service=%s\nprocesses=%s\ndata-dir-rke2=%s\ndata-dir-longhorn=%s\nstate=%s\n' \
                      "$1" "$2" "$3" "$4" "$5"
                  }

                  # run_status DATA_DIR LONGHORN_DIR [VAR=VALUE...] - classify those two
                  # paths with the stub knobs given.
                  run_status() {
                    local data_dir="$1" longhorn_dir="$2"
                    shift 2
                    env "$@" bash -c 'source ./helper-status.sh; cluster_status rke2-server.service "$1" "$2" "$3"' \
                      _ "$data_dir" "$longhorn_dir" "$PWD/stubs/pgrep"
                  }

                  # expect_report NAME EXPECTED ACTUAL - the classification printed what
                  # was expected.
                  expect_report() {
                    if [[ "$3" == "$2" ]]; then
                      pass "$1"
                    else
                      fail_case "$1"
                      printf '  want | %s |\n  got  | %s |\n' \
                        "$(printf '%s' "$2" | tr '\n' ' ')" "$(printf '%s' "$3" | tr '\n' ' ')"
                    fi
                  }

                  # Nothing of the cluster on the host: the only answer the teardown
                  # may skip everything on.
                  mkdir -p empty
                  expect_report "a stopped server with no leftovers and neither directory is absent" \
                    "$(report inactive 0 absent absent absent)" \
                    "$(run_status "$PWD/empty/rke2" "$PWD/empty/longhorn" STUB_SERVICE_STATE=inactive STUB_PGREP_RC=1)"

                  # A server that is up, or on its way up or down, is present whatever
                  # the directories hold.
                  mkdir -p populated/rke2 populated/longhorn
                  for word in active reloading activating deactivating; do
                    expect_report "a $word server is present" \
                      "$(report "$word" 0 present present present)" \
                      "$(run_status "$PWD/populated/rke2" "$PWD/populated/longhorn" "STUB_SERVICE_STATE=$word" STUB_PGREP_RC=1)"
                  done

                  # Stopped with either directory still there is a half-finished
                  # teardown, never absent.
                  for word in inactive failed; do
                    expect_report "a $word server with the RKE2 directory still there is incomplete" \
                      "$(report "$word" 0 present absent incomplete)" \
                      "$(run_status "$PWD/populated/rke2" "$PWD/empty/longhorn" "STUB_SERVICE_STATE=$word" STUB_PGREP_RC=1)"
                  done
                  expect_report "a stopped server with the Longhorn directory still there is incomplete" \
                    "$(report inactive 0 absent present incomplete)" \
                    "$(run_status "$PWD/empty/rke2" "$PWD/populated/longhorn" STUB_SERVICE_STATE=inactive STUB_PGREP_RC=1)"

                  # Leftovers: a process outlives the service, so it is never absent
                  # even with both directories gone.
                  expect_report "a leftover rke2 process is incomplete with both directories gone" \
                    "$(report inactive 2 absent absent incomplete)" \
                    "$(run_status "$PWD/empty/rke2" "$PWD/empty/longhorn" STUB_SERVICE_STATE=inactive STUB_PGREP_RC=0 $'STUB_PROCESSES=4242\n4343')"

                  # Answers the classification cannot use: a systemctl that says
                  # nothing, one that reports a state it does not know, and a pgrep
                  # that fails outright.
                  expect_report "a systemctl that answers nothing is unknown, never absent" \
                    "$(report unknown 0 absent absent incomplete)" \
                    "$(run_status "$PWD/empty/rke2" "$PWD/empty/longhorn" STUB_PGREP_RC=1)"
                  for word in unknown maintenance; do
                    expect_report "the unit reporting '$word' is incomplete" \
                      "$(report "$word" 0 absent absent incomplete)" \
                      "$(run_status "$PWD/empty/rke2" "$PWD/empty/longhorn" "STUB_SERVICE_STATE=$word" STUB_PGREP_RC=1)"
                  done
                  expect_report "a pgrep that cannot answer is never zero leftovers" \
                    "$(report inactive unreadable absent absent incomplete)" \
                    "$(run_status "$PWD/empty/rke2" "$PWD/empty/longhorn" STUB_SERVICE_STATE=inactive STUB_PGREP_RC=3)"

                  # A path behind a directory this user may not search is unreadable,
                  # never absent. Only reachable here: the helper itself runs as root,
                  # so the case is skipped where the lock does not hold.
                  mkdir -p locked/rke2
                  chmod 000 locked
                  if [[ -e locked/rke2 ]]; then
                    printf 'skip %s\n' "an unsearchable directory cannot be modelled for this user"
                  else
                    expect_report "a directory that cannot be read is incomplete, never absent" \
                      "$(report inactive 0 unreadable absent incomplete)" \
                      "$(run_status "$PWD/locked/rke2" "$PWD/empty/longhorn" STUB_SERVICE_STATE=inactive STUB_PGREP_RC=1)"
                  fi
                  chmod 0755 locked

                  printf '\n%d checks, %d failed\n' "$checks" "$failures"
                  if [[ "$failures" -ne 0 ]]; then
                    exit 1
                  fi
                  touch $out
                '';

            helmfmt = pkgs.local.helmfmt;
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
    {
      inherit (allConfigs) darwinConfigurations nixosConfigurations;

      checks = lib.genAttrs systems mkChecksForSystem;
    };
}
