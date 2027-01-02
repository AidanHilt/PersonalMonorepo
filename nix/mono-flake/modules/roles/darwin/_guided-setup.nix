{
  inputs,
  pkgs,
  ...
}:

{
  environment.systemPackages = [
    inputs.scripts.packages.${pkgs.system}.finish-setup
  ];
}
