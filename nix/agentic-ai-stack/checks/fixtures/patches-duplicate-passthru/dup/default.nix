# Fixture for the extension-patch validation check (checks/nix/extension-patch-checks.nix):
# a module re-declaring the passthru export its own module file derives, which
# must be an evaluation error rather than a silent override.
{ lib }: {
  passthru = {
    dupShared = "declared-by-the-module";
  };
}
