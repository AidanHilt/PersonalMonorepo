# Fixture for the extension-patch discovery check (checks/nix/extension-patch-checks.nix):
# a second extension directory, whose module adds a passthru export of its own.
{ lib }: {
  passthru = {
    betaDeclared = "declared-by-the-module";
  };
}
