{
  fetchurl,
  gnutar,
  nodejs,
  typescript,
  vscode-utils,
  pf2monster,
}:

let
  # Compile-time type declarations. The extension has no runtime dependency:
  # the editor host supplies the vscode module, and Node runs the compiled
  # output, so only the d.ts files are fetched.
  typesVscode = fetchurl {
    url = "https://registry.npmjs.org/@types/vscode/-/vscode-1.90.0.tgz";
    hash = "sha256-0zXHNnF1sBb8oDdwEQXup0M5+5IFSSQRVSqyFhcSbUs=";
  };
  # @types/node 26.6.6 and its own dependency, as pinned by
  # ../agentic-ai-stack/extensions/package-lock.json.
  typesNode = fetchurl {
    url = "https://registry.npmjs.org/@types/node/-/node-26.6.6.tgz";
    hash = "sha512-MzQj+8Kx3XI40OmUAE6Qoh58ZMNstNNMwn2nfd3qWsfe7nDNSqJNzes4njhz6AHwrSHOffSLwXU6yb474Q4aog==";
  };
  undiciTypes = fetchurl {
    url = "https://registry.npmjs.org/undici-types/-/undici-types-8.9.0.tgz";
    hash = "sha512-KTDyRTYX8sWmKXAikPHHSyc63CRPETMctyjKFupcC6OBLXT3xsN0e9aF7m+mIXutFWpUXuedtowG7iLOzp0kQg==";
  };
in
vscode-utils.buildVscodeExtension {
  pname = "pf2monster-preview";
  version = "0.1.0";
  src = ./.;
  sourceRoot = ".";

  # A directory source is copied in whole by unpackPhase; the build wants its
  # contents as the working tree instead.
  unpackPhase = ''
    runHook preUnpack
    cp -r ${./.}/. .
    runHook postUnpack
  '';

  vscodeExtPublisher = "pf2monster";
  vscodeExtName = "pf2monster-preview";
  vscodeExtUniqueId = "pf2monster.pf2monster-preview";

  nativeBuildInputs = [
    gnutar
    nodejs
    typescript
  ];

  postPatch = ''
    mkdir -p node_modules/@types/vscode node_modules/@types/node node_modules/undici-types
    tar -xzf ${typesVscode} --strip-components=1 -C node_modules/@types/vscode
    tar -xzf ${typesNode} --strip-components=1 -C node_modules/@types/node
    tar -xzf ${undiciTypes} --strip-components=1 -C node_modules/undici-types
  '';

  buildPhase = ''
    runHook preBuild
    tsc -p tsconfig.json
    runHook postBuild
  '';

  doCheck = true;

  checkPhase = ''
    runHook preCheck
    # TAP goes to stdout, so it is spooled to a file that is printed either
    # way; stderr streams straight to the build log.
    # Node 22 does not accept a directory as a test target, so the compiled
    # test files are named explicitly for the shell to expand.
    testStatus=0
    node --test --test-reporter=tap out/test/*.test.js > tests.tap || testStatus=$?
    cat tests.tap
    if [ "$testStatus" -ne 0 ]; then
      exit "$testStatus"
    fi
    # A compile that produced no tests must not pass as a green check.
    grep -q '^ok [0-9]' tests.tap
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    rm -rf out/test
    mkdir -p "$out/$installPrefix"
    cp -r package.json out README.md "$out/$installPrefix/"
    # The store paths this extension was built against: what it runs when no
    # path is configured.
    printf '{"renderer":"%s","editor":"%s"}\n' \
      "${pf2monster}/bin/pf2monster-render" "${pf2monster}/bin/pf2monster" \
      > "$out/$installPrefix/nix-paths.json"
    runHook postInstall
  '';

  meta = {
    description = "VS Code extension showing pf2monster creature and hazard JSON files as statblock PDFs";
    inherit (pf2monster.meta) platforms;
  };
}
