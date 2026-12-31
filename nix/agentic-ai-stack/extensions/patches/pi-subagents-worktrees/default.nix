# @gotgenes/pi-subagents-worktrees' build-time source patch. extra-extensions.nix
# appends `install` to npmExtensions' installPhase, once node_modules has been
# copied into $out.
{
  install = [ (builtins.readFile ./worktree-force-add.sh) ];
}
