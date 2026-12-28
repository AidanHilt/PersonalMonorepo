final: prev: {
  pf2scribe = final.callPackage ./package.nix { app = "pf2scribe"; };
  pf2monster = final.callPackage ./package.nix { app = "pf2monster"; };
  pf2monster-vscode-preview = final.callPackage ./vscode-extension { };
}
