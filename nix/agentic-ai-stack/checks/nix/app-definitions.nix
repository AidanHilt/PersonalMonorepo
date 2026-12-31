# The public `apps.<system>` surface.
#
# `nix flake check` accepts exactly `type` and `program` on an app definition and
# rejects any other attribute ("app 'x' has unsupported attribute 'drv'"), which
# is what a derivation riding along in `apps` looks like. The derivations live in
# flake.nix's private `stackApps` -- the aggregate builds every one of them through
# `builtins.attrValues stackApps` -- and `apps` is derived from that set, so the
# public surface and the aggregate's build coverage cannot drift apart. Nothing
# here reaches into the aggregate: a check that did would depend on the derivation
# that builds it.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  apps = self.apps.${system};

  # Every app the stack ships, by public app name -> the command it runs. Pinned
  # so an app cannot silently disappear from `apps` (taking its build coverage
  # with it) or start running a different command.
  expected = {
    attach = "pi-sandbox-attach";
    gen-kubeconfig = "gen-kubeconfig";
    ps = "pi-sandbox-ps";
    shell = "pi-sandbox-shell";
    start-agent = "start-agent";
    stop = "pi-sandbox-stop";
    update-pi-extensions = "update-pi-extensions";
  };

  names = builtins.attrNames apps;

  problemOf =
    name:
    let
      app = apps.${name};
      attrs = builtins.attrNames app;
    in
    if !(expected ? ${name}) then
      "app '${name}' is not one of the apps this stack ships ([${pkgs.lib.concatStringsSep " " (builtins.attrNames expected)}])"
    else if
      attrs != [
        "program"
        "type"
      ]
    then
      "app '${name}' carries [${pkgs.lib.concatStringsSep " " attrs}]; nix flake check accepts type and program only"
    else if app.type != "app" then
      "app '${name}' has type '${app.type}', not 'app'"
    else if builtins.baseNameOf app.program != expected.${name} then
      "app '${name}' runs '${builtins.baseNameOf app.program}', expected '${expected.${name}}'"
    else
      null;

  problems = builtins.filter (problem: problem != null) (map problemOf names);

  # Interpolating every program path makes each app derivation a build input of
  # this check, so each of them has to build for it to pass.
  programs = pkgs.lib.concatStringsSep "\n" (map (name: "${name} ${apps.${name}.program}") names);
in
{
  app-definitions =
    if problems != [ ] then
      throw ("apps.<system> would fail nix flake check:\n  " + builtins.concatStringsSep "\n  " problems)
    else if names != builtins.attrNames expected then
      throw "apps.<system> is [${pkgs.lib.concatStringsSep " " names}]; the stack ships [${pkgs.lib.concatStringsSep " " (builtins.attrNames expected)}]"
    else
      pkgs.runCommand "app-definitions-check" { } ''
        set -eu
        while read -r name program; do
          [ -n "$name" ] || continue
          [ -x "$program" ] ||
            {
              echo "app-definitions-check FAIL: app '$name' has no executable command at $program" >&2
              exit 1
            }
        done <<'APPS'
        ${programs}
        APPS
        touch $out
      '';
}
