{
  role,
  groups,
  defaultEnable ? false,
}:
{
  lib,
  config,
  options,
  sharedGroups ? null,
  ...
}:
let
  util = import ./util.nix { inherit lib; };
  registry = import ./registry.nix;
  unknown = lib.filter (group: !(registry ? ${group})) groups;

  # Type only: a role path reads back the merged system value.
  types = lib.mapAttrs (_: build: lib.types.submodule (build (util.contextDefaults null))) registry;

  readback =
    group:
    if sharedGroups == null then
      throw "shared-groups: Home Manager role '${role}' reads group '${group}', but the host passes no sharedGroups extraSpecialArg (set home-manager.extraSpecialArgs.sharedGroups = { values = config.machine; })"
    else
      sharedGroups.values.${group};
in
assert lib.assertMsg (unknown == [ ])
  "shared-groups: Home Manager role '${role}' registers unknown group(s): ${lib.concatStringsSep ", " unknown}";
{
  options.roles.${role} = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = defaultEnable;
      description = "Whether the ${role} Home Manager role is enabled.";
    };
  }
  // lib.genAttrs groups (
    group:
    lib.mkOption {
      type = types.${group};
      apply = _: readback group;
      description = "Merged ${group} settings this Home Manager role contributes to and reads.";
    }
  );

  config._sharedGroups = {
    participants = lib.genAttrs groups (group: [
      {
        name = role;
        enabled = config.roles.${role}.enable;
      }
    ]);

    contributions = lib.genAttrs groups (group: [
      (lib.mkIf config.roles.${role}.enable (util.forward (options.roles.${role}.${group} or { })))
    ]);
  };
}
