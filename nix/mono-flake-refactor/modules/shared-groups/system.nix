{
  lib,
  config,
  options,
  machineDir ? null,
  ...
}:
let
  util = import ./util.nix { inherit lib; };
  registry = import ./registry.nix;

  context = util.contextDefaults machineDir;
  schemas = lib.mapAttrs (_: build: build context) registry;
  schemaTypes = lib.mapAttrs (_: lib.types.submodule) schemas;
  groups = builtins.attrNames registry;

  homeManagerUsers = config.home-manager.users or { };
  homeManagerEntries =
    group: key:
    lib.concatMap (user: user._sharedGroups.${key}.${group} or [ ]) (lib.attrValues homeManagerUsers);

  active =
    group:
    lib.any (participant: participant.enabled) (
      (config._sharedGroups.participants.${group} or [ ]) ++ homeManagerEntries group "participants"
    );

  configured = group: options.machine.${group}.isDefined or false;

  value =
    group:
    lib.mkMerge (
      [
        (lib.mkIf (active group) { })
        (lib.mkIf (!(active group)) (
          throw "shared group 'machine.${group}' has no enabled participant: enable one of its participating roles, or stop configuring it"
        ))
        (util.forward (options.machine.${group} or { }))
      ]
      ++ map (
        participant:
        lib.mkIf participant.enabled (util.forward (options.roles.${participant.name}.${group} or { }))
      ) (config._sharedGroups.participants.${group} or [ ])
      ++ homeManagerEntries group "contributions"
    );
in
{
  options._sharedGroups = {
    values = lib.genAttrs groups (
      group:
      lib.mkOption {
        type = schemaTypes.${group};
        description = "Merged definitions of the ${group} group, from its enabled participants and the shared path.";
      }
    );

    participants = lib.genAttrs groups (
      _:
      lib.mkOption {
        type = lib.types.listOf util.participantType;
        default = [ ];
        description = "Roles declaring participation in the group.";
      }
    );
  };

  options.machine = lib.genAttrs groups (
    group:
    lib.mkOption {
      type = schemaTypes.${group};
      apply = _: config._sharedGroups.values.${group};
      description = "Shared ${group} settings, readable here and through every participating role path.";
    }
  );

  config = {
    _sharedGroups.values = lib.genAttrs groups value;

    assertions = map (group: {
      assertion = (active group) || !(configured group);
      message = "shared group 'machine.${group}' is configured but none of its participating roles is enabled: enable one of them, or stop configuring the group";
    }) groups;
  };
}
