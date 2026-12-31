{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  approval-helper-tests = self.packages.${system}.approval-helper;

  voice-launch-helper-tests = self.packages.${system}.voice-launch-helper;
}
