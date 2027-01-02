{ username }:
{
  users = {
    users.pi = {
      gid = 10001;
      isHidden = true;
    };

    knownUsers = [ "pi" ];
    knownGroups = [ "pi" ];
  };

  security.sudo.extraConfig = ''
    ${username} ALL=(pi) NOPASSWD:SETENV: ALL
  '';

  system.activationScripts.postActivation.text = ''
    mkdir -p /var/lib/pi
    chown pi:pi /var/lib/pi
    chmod 0750 /var/lib/pi
  '';
}
