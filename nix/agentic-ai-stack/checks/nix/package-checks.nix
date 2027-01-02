{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  approval-helper-tests = self.packages.${system}.approval-helper;

  sound-alert-helper-tests = self.packages.${system}.sound-alert-helper;

  voice-launch-helper-tests = self.packages.${system}.voice-launch-helper;
}
