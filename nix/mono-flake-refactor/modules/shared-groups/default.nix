{
  groups = import ./registry.nix;

  system = import ./system.nix;

  homeManager = import ./home-manager.nix;

  systemParticipant = import ./participant.nix;
  homeManagerParticipant = import ./hm-participant.nix;
}
