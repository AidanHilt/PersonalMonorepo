{
  lib,
  pkgs,
  pkgs-unstable,
  username,
}:
{
  users = {
    groups.pi = {
      gid = 10001;
      members = [
        username
        "pi"
      ];
    };

    users.pi = {
      uid = 10001;
      home = "/var/lib/pi";
      description = "Sandboxed agent user (nono isolation; see nix/agentic-ai-stack-nono)";
      shell = pkgs.bash;
    };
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
    # luacheck lives in lua52Packages; nixpkgs has no top-level attribute.
    pkgs.stylua
    pkgs.lua52Packages.luacheck
    pkgs.istioctl
  ]
  ++ lib.optionals (!pkgs.stdenv.hostPlatform.isDarwin) [ pkgs.acl ];
}
