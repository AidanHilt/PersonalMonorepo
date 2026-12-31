# Checks that are a package derivation: each one names a package whose own
# build runs its test suite, so the aggregate cannot silently lose that coverage.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  # approval-helper's build runs `go test ./...`; this named check keeps
  # that tested derivation in the aggregate.
  approval-helper-tests = self.packages.${system}.approval-helper;

  # Same for the voice launch helper's behavioural tests (token auth,
  # socket ownership/symlink handling, option and app pins).
  voice-launch-helper-tests = self.packages.${system}.voice-launch-helper;
}
