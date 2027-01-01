{
  role,
  groups,
  defaultEnable ? false,
}:
{
  lib,
  config,
  machineDir ? null,
  ...
}:
let
  util = import ./util.nix { inherit lib; };
  registry = import ./registry.nix;
  unknown = lib.filter (group: !(registry ? ${group})) groups;

  types = lib.mapAttrs (
    _: build: lib.types.submodule (build (util.contextDefaults machineDir))
  ) registry;
in
assert lib.assertMsg (
  unknown == [ ]
) "shared-groups: role '${role}' registers unknown group(s): ${lib.concatStringsSep ", " unknown}";
{
  options.roles.${role} = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = defaultEnable;
      description = "Whether the ${role} role is enabled.";
    };
  }
  // lib.genAttrs groups (
    group:
    lib.mkOption {
      type = types.${group};
      apply = _: config._sharedGroups.values.${group};
      description = "Merged ${group} settings this role contributes to and reads.";
    }
  );

  config._sharedGroups.participants = lib.genAttrs groups (group: [
    {
      name = role;
      enabled = config.roles.${role}.enable;
    }
  ]);
}
