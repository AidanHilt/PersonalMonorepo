# @gotgenes/pi-subagents-worktrees' build-time source patch.
#
# Its one fragment (10-worktree-force-add.sh) is discovered by ../default.nix
# and appended to npmExtensions' installPhase, once node_modules has been
# copied into $out. See ../../README.md ("Build-time patches").
{ lib }: { }
