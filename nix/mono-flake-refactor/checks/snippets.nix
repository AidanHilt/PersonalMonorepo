{
  root,
  lib,
}:
let
  stagingRke2 = builtins.readFile (root + "/modules/roles/nixos/server/staging-rke2.nix");
in
{
  # The Application health customization body the staging cluster's ArgoCD
  # gets, sliced out of the bootstrap-manifest string in
  # modules/roles/nixos/server/staging-rke2.nix between the
  # `application-health: begin`/`end` comments it carries there, so the
  # staging-application-health fixture runs the exact Lua the cluster
  # receives. The manifest's own indentation is left in place: Lua ignores
  # it.
  stagingApplicationHealthLua = lib.head (
    lib.splitString "-- application-health: end" (
      lib.last (lib.splitString "-- application-health: begin" stagingRke2)
    )
  );

  # The read-only classification the staging cluster's helper exposes as
  # `status`, sliced out of the same file between the `rke2-status:
  # begin`/`end` markers it carries there, so the
  # staging-rke2-helper-status fixture runs the exact shell
  # staging-cluster-teardown drives before it asks for a kubeconfig or
  # starts its backup gate. The helper's own indentation is left in place:
  # bash ignores it.
  stagingRke2HelperStatus = lib.head (
    lib.splitString "# rke2-status: end" (lib.last (lib.splitString "# rke2-status: begin" stagingRke2))
  );
}
