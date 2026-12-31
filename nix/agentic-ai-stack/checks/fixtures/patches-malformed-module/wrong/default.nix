# Fixture for the extension-patch validation check (checks/nix/extension-patch-checks.nix):
# a patch module that is a bare attrset instead of the `{ lib }: { ... }`
# function the interface requires, which must be an evaluation error.
{
  install = [ "echo nope" ];
}
