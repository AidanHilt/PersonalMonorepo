{
  identity = import ./schemas/identity.nix;
  networking = _: import ./schemas/networking.nix;
}
