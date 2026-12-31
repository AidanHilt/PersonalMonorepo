# picrophone's build-time source patches.
#
# Nothing here names a fragment or a module: ../default.nix discovers the five
# NN-*.sh install fragments (10-mac-open.sh first, because it defines the
# $macDir/$macTs the rest run against in the same shell, then
# 50-index-follow-up.sh last) and the eight <words>.mjs modules those fragments
# write beside mac.ts, which are also the text the flake checks run. See
# ../../README.md ("Build-time patches") for the conventions.
{ lib }: { }
