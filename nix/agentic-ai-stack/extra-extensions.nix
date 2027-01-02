{
  pkgs,
  autoPatchExtensions ? [ "@ff-labs/pi-fff" ],
}:

let
  inherit (pkgs) lib;

  isLinux = pkgs.stdenv.hostPlatform.isLinux;

  npmDepsHash = "sha256-mZhbFcgeYWBWHKgyB2turchSQc5PG7Tmx+EjPHBxkG8="; # pragma: allowlist secret

  nativeRuntimeLibs = [
    pkgs.stdenv.cc.cc.lib
  ];

  ignoreMissingNativeDeps = [
    "libc.musl-aarch64.so.1"
    "libc.musl-x86_64.so.1"
  ];

  patchSet = import ./extensions/patches { inherit lib; };

  patchInstallPhase = lib.concatStringsSep "\n" patchSet.install;

  patchExports = patchSet.passthru;

  npmExtensions = pkgs.buildNpmPackage {
    pname = "pi-extra-extensions-node-modules";
    version = "0.0.0";
    src = ./extensions;
    inherit npmDepsHash;
    nodejs = pkgs.nodejs_24;

    dontNpmBuild = true;

    npmDepsFetcherVersion = 2;

    npmFlags = [
      "--omit=peer"
      "--omit=dev"
      "--libc=glibc"
    ];

    makeCacheWritable = true;

    installPhase = ''
      runHook preInstall
      mkdir -p "$out"
      cp -r node_modules "$out/node_modules"

      ${patchInstallPhase}

      runHook postInstall
    '';

    postFixup = ''
      grep -rIlZ "${pkgs.nodejs_24}" "$out" \
        | xargs -0 -r sed -i "s|${pkgs.nodejs_24}|${pkgs.nodejs-slim_24}|g"
    '';

    disallowedReferences = [ pkgs.nodejs_24 ];

  };

  npmPackageJson = builtins.fromJSON (builtins.readFile ./extensions/package.json);

  npmExtensionNames = builtins.attrNames (npmPackageJson.dependencies or { });

  npmExtensionDirName = name: lib.last (lib.splitString "/" name);

  # Declared dependencies that are runtime libraries rather than pi extensions:
  # the extension importing one resolves it from the shared node_modules, and
  # nothing surfaces it flat or lists it as a package for pi to load.
  runtimeLibraryDeps = [ "yaml" ];

  unknownLibraryDeps = lib.filter (n: !(builtins.elem n npmExtensionNames)) runtimeLibraryDeps;

  extensionNames = lib.subtractLists runtimeLibraryDeps npmExtensionNames;

  linuxOmittedExtensions = [ "picrophone" ];

  unknownOmittedExtensions = lib.filter (
    n: !(builtins.elem n npmExtensionNames)
  ) linuxOmittedExtensions;

  flatExtensionNames =
    assert lib.assertMsg (unknownLibraryDeps == [ ])
      "extra-extensions.nix: runtimeLibraryDeps names unknown dependency(s): ${lib.concatStringsSep ", " unknownLibraryDeps}";
    assert lib.assertMsg (unknownOmittedExtensions == [ ])
      "extra-extensions.nix: linuxOmittedExtensions names unknown extension(s): ${lib.concatStringsSep ", " unknownOmittedExtensions}";
    if isLinux then lib.subtractLists linuxOmittedExtensions extensionNames else extensionNames;

  trimImmuneDirs = [ "picrophone-darwin" ];

  pruneTrimImmune = lib.concatMapStringsSep " " (
    n: ''-path "$out/node_modules/${n}" -prune -o''
  ) trimImmuneDirs;

  npmExtensionSpecs = lib.mapAttrsToList (name: version: "${name}@${version}") (
    lib.filterAttrs (name: _: !(builtins.elem name runtimeLibraryDeps)) (
      npmPackageJson.dependencies or { }
    )
  );

  gitExtensions = import ./extensions/git-extensions.nix;

  parseGitSpec =
    spec:
    let
      rest = lib.removePrefix "git:github.com/" spec;
      parts = lib.splitString "/" rest;
      owner = builtins.elemAt parts 0;
      repoRev = lib.splitString "@" (builtins.elemAt parts 1);
    in
    {
      inherit owner;
      repo = builtins.elemAt repoRev 0;
      rev = builtins.elemAt repoRev 1;
    };

  fetchGitExt =
    spec: hash:
    let
      parsed = parseGitSpec spec;
    in
    pkgs.fetchFromGitHub {
      inherit (parsed) owner repo rev;
      inherit hash;
    };

  gitExtFetched = builtins.mapAttrs fetchGitExt gitExtensions;

  gitExtensionDirName = spec: (parseGitSpec spec).repo;

  knownExtensionNames =
    npmExtensionNames ++ map gitExtensionDirName (builtins.attrNames gitExtensions);
  unknownPatchTargets = lib.filter (n: !(builtins.elem n knownExtensionNames)) autoPatchExtensions;
  patchTargets =
    assert lib.assertMsg (unknownPatchTargets == [ ])
      "extra-extensions.nix: autoPatchExtensions names unknown extension(s): ${lib.concatStringsSep ", " unknownPatchTargets}";
    autoPatchExtensions;

  patchTargetDirs = map npmExtensionDirName patchTargets;

  pruneDeclaredExtensions = lib.concatMapStringsSep " " (
    n: ''-path "$out/node_modules/${n}" -prune -o''
  ) npmExtensionNames;

  extraExtensions =
    pkgs.runCommand "pi-extra-extensions"
      {
        nativeBuildInputs = [
          pkgs.jq
        ]
        ++ lib.optionals isLinux [ pkgs.autoPatchelfHook ];

        buildInputs = lib.optionals isLinux nativeRuntimeLibs;

        autoPatchelfIgnoreMissingDeps = ignoreMissingNativeDeps;

        disallowedReferences = [ pkgs.nodejs_24 ];
      }
      ''
        mkdir -p "$out"

        cp -RL "${npmExtensions}/node_modules" "$out/node_modules"

        chmod -R u+w "$out/node_modules"
        shopt -s nullglob
        for d in "$out"/node_modules/@*/*-musl; do
          rm -rf -- "$d"
        done
        shopt -u nullglob

        find "$out/node_modules" \
          ${pruneDeclaredExtensions} \
          ${pruneTrimImmune} \
          -type f \( -name '*.map' -o -name '*.d.ts' -o -name '*.d.mts' \
                     -o -name '*.d.cts' -o -name '*.tsbuildinfo' \) \
          -exec rm -f {} +

        ${lib.concatStringsSep "\n" (
          map (
            name:
            let
              dir = npmExtensionDirName name;
            in
            ''
              mkdir -p "$out/${dir}"
              cp -RL "${npmExtensions}/node_modules/${name}/." "$out/${dir}/"
            ''
          ) flatExtensionNames
        )}

        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            spec: drv:
            let
              name = gitExtensionDirName spec;
            in
            ''
              mkdir -p "$out/${name}"
              cp -RL "${drv}/." "$out/${name}/"
            ''
          ) gitExtFetched
        )}

        ${lib.optionalString isLinux ''
          patchDirs=()
          seenPkgs=" "
          walkDeps() {
            local pkg="$1" pj dep
            case "$seenPkgs" in *" $pkg "*) return 0;; esac
            seenPkgs="$seenPkgs$pkg "
            pj="$out/node_modules/$pkg/package.json"
            [ -f "$pj" ] || return 0
            patchDirs+=("$out/node_modules/$pkg")
            for dep in $(jq -r '((.dependencies // {}) + (.optionalDependencies // {})) | keys[]' "$pj"); do
              walkDeps "$dep"
            done
          }
          ${lib.concatStringsSep "\n" (
            lib.zipListsWith (name: dir: ''
              patchDirs+=("$out/${dir}")
              walkDeps "${name}"
            '') patchTargets patchTargetDirs
          )}

          if [ "''${#patchDirs[@]}" -gt 0 ]; then
            chmod -R u+w "''${patchDirs[@]}"

            elfmagic="$(printf '\177ELF')"
            while IFS= read -r -d "" f; do
              if [ "$(head -c4 "$f" 2>/dev/null)" = "$elfmagic" ]; then
                strip --strip-unneeded "$f" 2>/dev/null || true
              fi
            done < <(find "''${patchDirs[@]}" -type f \
                       \( -name '*.node' -o -name '*.so' -o -name '*.so.*' -o -perm -u+x \) \
                       -print0)

            autoPatchelf "''${patchDirs[@]}"
          fi
        ''}
      '';

  packagesListFragment =
    map (spec: "npm:${spec}") npmExtensionSpecs ++ builtins.attrNames gitExtensions;

in
extraExtensions
// {
  inherit
    packagesListFragment
    linuxOmittedExtensions
    runtimeLibraryDeps
    trimImmuneDirs
    ;
}
// patchExports
