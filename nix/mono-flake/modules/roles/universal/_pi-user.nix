{
  pkgs,
  machine-config,
  pkgs-unstable,
  ...
}:

let
  platformPackages = if !pkgs.stdenv.hostPlatform.isDarwin then [ pkgs.acl ] else [ ];
in

{
  users.groups.pi = {
    gid = 10001;
    members = [
      machine-config.username
      "pi"
    ];
  };

  users.users.pi = {
    uid = 10001;
    home = "/var/lib/pi";
    description = "Sandboxed agent user (nono isolation; see nix/agentic-ai-stack-nono)";
    shell = pkgs.bash;
  };

  environment.systemPackages = [
    pkgs-unstable.nono
    pkgs-unstable.pi-coding-agent

    pkgs.fd
    pkgs.ripgrep
    pkgs.tmux
    pkgs.shfmt
    pkgs.shellcheck
    pkgs.nixfmt
    pkgs.statix
    # Lua: stylua is the FORMAT tool, luacheck the LINT one (the lua profile in
    # nix/scripts' agent-format/agent-plan-classify, and the mono-flake's
    # lua-config fixture). luacheck lives in lua52Packages; nixpkgs has no
    # top-level `luacheck` attribute.
    pkgs.stylua
    pkgs.lua52Packages.luacheck
    pkgs.istioctl
  ]
  ++ platformPackages;
}
