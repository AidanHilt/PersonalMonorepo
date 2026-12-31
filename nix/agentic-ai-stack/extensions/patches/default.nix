# Build-time source-patch discovery for the npm/git extensions bundle.
#
# One directory per upstream extension under this directory owns that
# extension's patches, and nothing lists either level:
#
#   extensions/patches/<extension>/
#     default.nix      the module: { lib }: { install ? [ ]; passthru ? { }; }
#     NN-<words>.sh    one install fragment; names sort into execution order
#     <words>.mjs      a module a fragment writes, also exported for the checks
#
# A .mjs file's name is its identity: <words>.mjs in <extension>/ becomes the
# shell variable <EXTENSION>_<WORDS> ('-' folded to '_') and the passthru export
# <extension><Words>. That is what keeps a fragment free to read its module from
# a variable, so the store path stays a real build input. See ../README.md
# ("Build-time patches") for the conventions, the ordering rule and the module
# contract; ../extra-extensions.nix only appends the assembled phase to
# npmExtensions' installPhase.
{
  lib,
  # The patches root. Overridden only by the discovery checks, which run this
  # module against fixture trees.
  dir ? ./.,
}:
let
  inherit (builtins)
    attrNames
    concatMap
    elem
    filter
    head
    isAttrs
    isFunction
    isList
    isString
    match
    readDir
    sort
    stringLength
    substring
    tail
    typeOf
    ;

  capitalize = word: lib.toUpper (substring 0 1 word) + substring 1 (stringLength word) word;

  # A name in the two shapes the phase and the checks need it.
  asVariableName = name: lib.toUpper (lib.replaceStrings [ "-" "." ] [ "_" "_" ] name);

  asCamelName =
    name:
    let
      words = lib.splitString "-" name;
    in
    head words + lib.concatMapStrings capitalize (tail words);

  isFragment = file: lib.hasSuffix ".sh" file;
  isModule = file: lib.hasSuffix ".mjs" file;

  # Execution order: patch directories by name...
  extensionNames = sort builtins.lessThan (
    attrNames (lib.filterAttrs (name: type: type == "directory") (readDir dir))
  );

  loadExtension =
    name:
    let
      extensionDir = dir + "/${name}";
      dirEntries = readDir extensionDir;

      files = sort builtins.lessThan (
        attrNames (lib.filterAttrs (file: type: type == "regular") dirEntries)
      );

      unexpected = filter (file: !(isFragment file) && !(isModule file) && file != "default.nix") files;

      # ...then each directory's own fragments by name. The two-digit prefix is
      # the fragment's position, and zero-padded numbers sort numerically as
      # strings, so the string sort IS execution order. A name outside that
      # shape would sort somewhere arbitrary, so it fails instead.
      fragmentName =
        file:
        if match "[0-9][0-9]-[a-z0-9]+(-[a-z0-9]+)*[.]sh" file == null then
          throw "extensions/patches/${name}/${file}: a fragment name must be NN-<words>.sh (two digits, then lowercase words joined by '-')"
        else
          file;

      fragments =
        if unexpected != [ ] then
          throw "extensions/patches/${name}: unexpected file(s) ${lib.concatStringsSep ", " unexpected}; a patch directory holds only default.nix, NN-<words>.sh fragments and <words>.mjs modules"
        else
          map fragmentName (filter isFragment files);

      moduleStem =
        file:
        let
          captured = match "([a-z0-9]+(-[a-z0-9]+)*)[.]mjs" file;
        in
        if captured == null then
          throw "extensions/patches/${name}/${file}: a module name must be <words>.mjs (lowercase words joined by '-')"
        else
          head captured;

      moduleFiles = map (file: {
        inherit file;
        stem = moduleStem file;
        text = builtins.readFile (extensionDir + "/${file}");
      }) (filter isModule files);

      # Assigned before any fragment runs, so a fragment reads its module from
      # the variable rather than from a store path written into its text.
      moduleAssignments = map (
        moduleFile:
        "${asVariableName name}_${asVariableName moduleFile.stem}=\"${
          extensionDir + "/${moduleFile.file}"
        }\""
      ) moduleFiles;

      declared =
        if !(dirEntries ? "default.nix") then
          throw "extensions/patches/${name}: a patch directory needs a default.nix module ({ lib }: { install ? [ ]; passthru ? { }; })"
        else
          let
            imported = import (extensionDir + "/default.nix");
            value =
              if isFunction imported then
                imported { inherit lib; }
              else
                throw "extensions/patches/${name}/default.nix: must be a function ({ lib }: { install ? [ ]; passthru ? { }; }), got a ${typeOf imported}";
          in
          if isAttrs value then
            value
          else
            throw "extensions/patches/${name}/default.nix: must return an attrset, got a ${typeOf value}";

      unknownKeys = filter (
        key:
        !(elem key [
          "install"
          "passthru"
        ])
      ) (attrNames declared);
      rawInstall = declared.install or [ ];
      rawPassthru = declared.passthru or { };

      module =
        if unknownKeys != [ ] then
          throw "extensions/patches/${name}/default.nix: unknown attribute(s) ${lib.concatStringsSep ", " unknownKeys}; a patch module may set only 'install' and 'passthru'"
        else if !(isList rawInstall) then
          throw "extensions/patches/${name}/default.nix: 'install' must be a list of shell fragments"
        else if !(lib.all isString rawInstall) then
          throw "extensions/patches/${name}/default.nix: every 'install' entry must be a string"
        else if !(isAttrs rawPassthru) then
          throw "extensions/patches/${name}/default.nix: 'passthru' must be an attrset of strings"
        else if !(lib.all isString (lib.attrValues rawPassthru)) then
          throw "extensions/patches/${name}/default.nix: every 'passthru' value must be a string"
        else
          {
            install = rawInstall;
            passthru = rawPassthru;
          };
    in
    {
      inherit name;

      # The module variables, then the directory's fragments in order, then
      # whatever the module itself appends.
      install =
        moduleAssignments
        ++ map (file: builtins.readFile (extensionDir + "/${file}")) fragments
        ++ module.install;

      passthru =
        map (moduleFile: {
          source = "${name}/${moduleFile.file}";
          key = asCamelName name + capitalize (asCamelName moduleFile.stem);
          value = moduleFile.text;
        }) moduleFiles
        ++ lib.mapAttrsToList (key: value: {
          source = "${name}/default.nix";
          inherit key value;
        }) module.passthru;
    };

  patches = map loadExtension extensionNames;

  # One flat list, so a duplicate export is fatal wherever it comes from: two
  # module files can only collide through the extension they live in, but a
  # module's own `passthru` can always re-declare a derived name.
  passthru = lib.foldl' (
    acc: entry:
    if acc ? ${entry.key} then
      throw "extensions/patches: duplicate passthru export '${entry.key}' (${entry.source} redefines one an earlier patch file already provides)"
    else
      acc // { ${entry.key} = entry.value; }
  ) { } (concatMap (patch: patch.passthru) patches);
in
{
  # The discovered patch directories, in execution order.
  extensions = extensionNames;

  # Every extension's phase lines, in execution order.
  install = concatMap (patch: patch.install) patches;

  inherit passthru;
}
