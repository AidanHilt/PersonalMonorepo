# Fixture for the extension-patch discovery check (checks/nix/extension-patch-checks.nix):
# a patch module whose own install lines run after the directory's discovered
# fragments.
{ lib }: {
  install = [ "echo alpha-extra" ];
}
