# Derives miura-auth's audience entries from the repository's own funcrepo
# layout: every Function manifest that declares a JWT trigger contributes one
# entry per declared audience, so an audience is declared once -- in
# functions/<dir>/miura.yaml -- and its Authentik application, service account
# and Vault secret follow, instead of being hand-copied into data.yaml.
#
# WHY the source is the `personalMonorepo` flake input and not a path relative
# to this file: nix/terraform's flake root IS nix/terraform (terragrunt builds
# `nix build ../../../nix/terraform/#...`), and that directory is evaluated from
# its git-filtered store copy, so a `../../../../functions` literal here would
# resolve inside the store and never reach the repository. `personalMonorepo` is
# the whole-repository input every helm-linked module in this flake already
# reads through lib/helm-value-loader.nix, and terragrunt points it at the local
# working tree when PERSONAL_MONOREPO_LOCATION is set (terragrunt/root.hcl) --
# otherwise entries follow the pin exactly like helm-linked values do (push,
# then `nix flake update personalMonorepo`).
#
# The layout rules mirrored here are the operator's own
# (kubernetes/operators/operators/miura/internal/funcrepo/), whose docs/funcrepo.md
# is the authoritative spec: scan (skip "."/"_" subtrees, stop descending at a
# function directory), the root-first defaults cascade, and -- the part that
# matters for audiences -- `triggers.http.auth` being ATOMIC across layers.
{
  lib,
  pkgs,
  # <personalMonorepo>/functions: the funcrepo scan root (see the header).
  repoRoot,
}:

let
  manifestFileName = "miura.yaml";
  defaultsFileName = "miura-defaults.yaml";

  # YAML -> JSON through yq-go and back with builtins.fromJSON: the same
  # import-from-derivation step lib/helm-value-loader.nix and infra.nix use
  # (builtins has no fromYAML).
  parseYaml =
    name: path:
    builtins.fromJSON (
      builtins.readFile (
        pkgs.runCommand name { } ''
          ${pkgs.yq-go}/bin/yq -o=json ${path} > $out
        ''
      )
    );

  # Derivation names must be unique per file, and the scan's path convention
  # ("" for the scan root, "/"-joined below it) is not a legal label, so
  # flatten both.
  slug = dir: if dir == "" then "root" else builtins.replaceStrings [ "/" ] [ "-" ] dir;

  dirPath = dir: repoRoot + (if dir == "" then "" else "/${dir}");

  readDirOrEmpty = path: if builtins.pathExists path then builtins.readDir path else { };

  # The function directories of the layout, as scan-root-relative paths ("" is
  # the scan root itself): a directory named with a leading "." or "_" is
  # skipped with its whole subtree, and descending stops at the first directory
  # carrying a miura.yaml, because that directory is the function's module root
  # and never the parent of another function.
  discover =
    dir:
    let
      children = readDirOrEmpty (dirPath dir);
      isFunction =
        (builtins.hasAttr manifestFileName children) && children.${manifestFileName} == "regular";
      subDir = name: if dir == "" then name else "${dir}/${name}";
    in
    if isFunction then
      [ dir ]
    else
      lib.concatMap (
        name:
        if children.${name} == "directory" && !(lib.hasPrefix "." name) && !(lib.hasPrefix "_" name) then
          discover (subDir name)
        else
          [ ]
      ) (builtins.attrNames children);

  # Root-first directories from the scan root down to dir, both inclusive: the
  # directories the defaults cascade walks for one function.
  chainDirs =
    dir:
    if dir == "" then
      [ "" ]
    else
      let
        segments = lib.splitString "/" dir;
      in
      [ "" ]
      ++ lib.genList (i: lib.concatStringsSep "/" (lib.take (i + 1) segments)) (builtins.length segments);

  # Every defaults file on the chain, then the manifest itself: the layer order
  # the operator's Cascade folds over (shallower first, deeper wins).
  layersOf =
    dir:
    let
      defaultsLayers = lib.concatMap (
        chainDir:
        let
          path = dirPath chainDir + "/${defaultsFileName}";
        in
        if builtins.pathExists path then
          [ (parseYaml "miura-defaults-${slug chainDir}.json" path) ]
        else
          [ ]
      ) (chainDirs dir);
    in
    defaultsLayers
    ++ [
      (parseYaml "miura-manifest-${slug dir}.json" (dirPath dir + "/${manifestFileName}"))
    ];

  # The one block this module cares about. `triggers.http.auth` is replaced
  # ATOMICALLY by a deeper layer rather than merged into (cascade.go's
  # mergeCascadeLayer): the Function API forbids mixing one layer's mode with
  # another layer's jwt, so a deeper `mode: None` must not inherit a shallower
  # jwt block. Within the winning block, audiences/requiredGroups/
  # requiredScopes/mintGroups therefore come from that single layer -- they are
  # list-shaped, and list-shaped fields REPLACE wholesale in this cascade.
  authLayerOf =
    doc:
    let
      auth = (doc.triggers.http or { }).auth or { };
      hasJwt = (auth ? jwt) && auth.jwt != null;
    in
    if (auth.mode or "") != "" || hasJwt then auth else null;

  effectiveAuth =
    layers:
    builtins.foldl' (
      acc: doc:
      let
        layer = authLayerOf doc;
      in
      if layer == null then acc else layer
    ) null layers;

  # One entry per DECLARED AUDIENCE, keyed by the audience string itself: the
  # directory name is only where the manifest lives (functions/jwt-hello
  # declares jwt-hello-fixture), and the key is what becomes the Authentik
  # client_id, the application slug, and the Vault path under miura-auth.
  #
  # mintGroups is carried only when the manifest declares it. An absent key is
  # what lets infra.nix fall back to requiredGroups; always emitting the key
  # (even as an empty list) would silently disable that fallback.
  entriesOfFunction =
    dir:
    let
      auth = effectiveAuth (layersOf dir);
      jwt = if auth == null then null else auth.jwt or null;
    in
    if jwt == null then
      [ ]
    else
      map (audience: {
        name = audience;
        value = {
          enabled = true;
          requiredGroups = jwt.requiredGroups or [ ];
          requiredScopes = jwt.requiredScopes or [ ];
        }
        // lib.optionalAttrs ((jwt ? mintGroups) && jwt.mintGroups != null) {
          inherit (jwt) mintGroups;
        };
      }) (jwt.audiences or [ ]);

  pairs = lib.concatMap entriesOfFunction (discover "");

  derived = builtins.listToAttrs pairs;

  audienceNames = map (pair: pair.name) pairs;

  duplicatedAudiences = lib.unique (
    builtins.filter (
      name: builtins.length (builtins.filter (other: other == name) audienceNames) > 1
    ) audienceNames
  );

  # Both guards exist because the failure they prevent is destructive and
  # silent: these entries own live Authentik providers/applications/users and
  # Vault secrets, so an entry set that empties out (a wrong or stale
  # personalMonorepo ref, a renamed manifest key) destroys them on the next
  # apply. Failing evaluation is the safe direction.
in
if !builtins.pathExists repoRoot then
  throw ''
    miura-auth: the funcrepo layout root (${toString repoRoot}) does not exist.
    Audience entries are derived from <personalMonorepo>/functions, so the personalMonorepo flake input must point at a checkout of this repository that carries the functions/ layout: run `nix flake update personalMonorepo`, or point PERSONAL_MONOREPO_LOCATION at a local checkout (terragrunt/root.hcl does the rest). Refusing to evaluate an empty entry set: applying it would destroy every derived audience's Authentik application and Vault secret.
  ''
else if duplicatedAudiences != [ ] then
  throw ''
    miura-auth: the funcrepo layout declares audience(s) ${lib.concatStringsSep ", " duplicatedAudiences} in more than one Function manifest. An audience maps to exactly one Authentik application and one Vault secret, so it must be declared once: two Functions sharing an audience have to be given distinct audiences in their miura.yaml triggers.http.auth.jwt.audiences.
  ''
else if derived == { } then
  throw ''
    miura-auth: the funcrepo layout under ${toString repoRoot} derives no JWT audiences, so every derived audience entry would disappear. At least one declaration must exist: either a Function manifest (functions/<dir>/miura.yaml) or a miura-defaults.yaml layer it inherits must carry triggers.http.auth.jwt.audiences. The hand-listed entries in modules/miura-auth/data.yaml are a separate source and do not satisfy this guard -- deriving nothing from the layout is still an error there. Refusing an empty derived set is deliberate: applying it could remove the Authentik application, service account and Vault secret of every audience the layout previously derived. Restore the intended declaration, or correct the personalMonorepo input the layout is read from.
  ''
else
  derived
