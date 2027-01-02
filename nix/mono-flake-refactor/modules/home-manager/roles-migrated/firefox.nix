{
  pkgs,
  lib,
  config,
  ...
}:
let
  addons = pkgs.nur.repos.rycee.firefox-addons;

  isDarwin = pkgs.system == "aarch64-darwin";

  firefox = {
    home.activation.firefoxProfile = lib.mkIf isDarwin (
      lib.hm.dag.entryAfter [ "writeBoundary" "linkGeneration" ] ''
        run mv $HOME/Library/Application\ Support/Firefox/profiles.ini $HOME/Library/Application\ Support/Firefox/profiles.hm
        run cp $HOME/Library/Application\ Support/Firefox/profiles.hm $HOME/Library/Application\ Support/Firefox/profiles.ini
        run rm -f $HOME/Library/Application\ Support/Firefox/profiles.ini.bak
        run chmod u+w $HOME/Library/Application\ Support/Firefox/profiles.ini
      ''
    );

    programs.firefox = {
      enable = true;
      package = lib.mkIf isDarwin null;

      profiles.aidan = {
        isDefault = true;

        extensions.packages = [
          addons.clearurls
          addons.docsafterdark
          addons.don-t-fuck-with-paste
          addons.privacy-badger
          addons.refined-github
          addons.ublock-origin
          addons.view-image
        ]
        ++ (
          if config.roles.firefox.identity.workMachine then
            [ addons.keeper-password-manager ]
          else
            [
              addons.facebook-container
              addons.keepassxc-browser
              addons.sponsorblock
            ]
        );

        extraConfig = ''
          user_pref("extensions.autoDisableScopes", 0);
          user_pref("extensions.enabledScopes", 15);
          user_pref("browser.startup.page", 3);
          user_pref("browser.aboutConfig.showWarning", false)
          user_pref("browser.fixup.domainwhitelist.lan", true)
        '';
      };
    };
  };
in
import ./_role.nix {
  inherit lib config;
  role = "firefox";
  groups = [ "identity" ];
  settings = firefox;
}
