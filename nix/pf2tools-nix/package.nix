{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  ninja,
  pkg-config,
  qt6,
  fontconfig,
  ghostscript,
  poppler-utils,
  app,
  enableTests ? false,
  withGhostscript ? true,
}:

let
  sources = {
    pf2scribe = {
      rev = "b298c31129a9140f90ecce049cb6d401aa88f331";
      version = "0.1.0-unstable-2026-12-20";
      hash = "sha256-r8C1D92JPMck53rV5Mdhz0NSWKU90UE4nUv37A4DlwY=";
      cmakePrefix = "SCRIBE";
      description = "Desktop editor for Pathfinder 2e homebrew documents";
    };
    pf2monster = {
      rev = "090a50555f5c269f922b102077d9cafbbc8ae277";
      version = "0.1.0-unstable-2026-12-21";
      hash = "sha256-jzOUL4yAFtsZQ95mk228gBO/1bdUfLlHdzRC6V5DwgE=";
      cmakePrefix = "PF2MONSTER";
      description = "Desktop creature and hazard builder for Pathfinder 2e";
    };
  };

  spec = sources.${app};
  isDarwin = stdenv.hostPlatform.isDarwin;
  isLinux = stdenv.hostPlatform.isLinux;
  hasGhostscript = app == "pf2scribe" && withGhostscript;
in
assert lib.assertMsg (
  !enableTests || isLinux
) "Darwin test isolation requires further validation; build without enableTests on Darwin.";

stdenv.mkDerivation {
  pname = app;
  inherit (spec) version;

  src = fetchFromGitHub {
    owner = "Vorthas";
    repo = app;
    inherit (spec) rev hash;
  };

  patches = [
    (./patches + "/${app}-install.patch")
  ]
  ++ lib.optionals (app == "pf2monster") [
    ./patches/pf2monster-stable-sort.patch
    ./patches/pf2monster-render.patch
  ];

  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
    qt6.wrapQtAppsHook
  ];

  buildInputs = [
    qt6.qtbase
    qt6.qtsvg
  ]
  ++ lib.optionals isLinux [
    fontconfig
    qt6.qtwayland
  ];

  cmakeFlags = [
    "-D${spec.cmakePrefix}_EMBED_ALL_FONTS=OFF"
    (lib.cmakeBool "${spec.cmakePrefix}_BUILD_TESTS" enableTests)
  ]
  ++ lib.optional isDarwin "-DCMAKE_DISABLE_FIND_PACKAGE_Fontconfig=ON";

  dontWrapQtApps = true;

  postInstall = ''
    install -d "$out/share/licenses/${app}"
    install -m644 "$src/LICENSE" "$out/share/licenses/${app}/"
    install -m644 "$src"/fonts/free/OFL-*.txt "$out/share/licenses/${app}/"
  ''
  + lib.optionalString (app == "pf2monster") ''
    install -m644 "$src/LICENSE-ORC" "$out/share/licenses/${app}/"
  ''
  + lib.optionalString isLinux ''
    install -Dm644 "$src/packaging/${app}.desktop" \
      "$out/share/applications/${app}.desktop"
    install -Dm644 "$src/packaging/${app}.svg" \
      "$out/share/icons/hicolor/scalable/apps/${app}.svg"
  '';

  postFixup = ''
    wrapQtApp "$out/${
      if isDarwin then "Applications/${app}.app/Contents/MacOS/${app}" else "bin/${app}"
    }" ${lib.optionalString hasGhostscript "--prefix PATH : ${lib.makeBinPath [ ghostscript ]}"}
  ''
  + lib.optionalString (app == "pf2monster") ''
    wrapQtApp "$out/bin/pf2monster-render"
  ''
  + lib.optionalString isDarwin ''
    mkdir -p "$out/bin"
    ln -s "../Applications/${app}.app/Contents/MacOS/${app}" "$out/bin/${app}"
  '';

  doCheck = enableTests;
  nativeCheckInputs = [ poppler-utils ];

  preCheck = ''
    export HOME="$TMPDIR/pf2-check-home"
    mkdir -p "$HOME"
    export QT_QPA_PLATFORM=offscreen
    export QT_PLUGIN_PATH="${qt6.qtbase}/$qtPluginPrefix:${qt6.qtsvg}/$qtPluginPrefix"
  '';

  checkPhase = ''
    runHook preCheck
    ctest --output-on-failure --parallel 1
    runHook postCheck
  '';

  meta = {
    inherit (spec) description;
    homepage = "https://github.com/Vorthas/${app}";
    license = lib.licenses.gpl3Plus;
    mainProgram = app;
    platforms = [
      "aarch64-darwin"
      "x86_64-linux"
    ];
  };
}
