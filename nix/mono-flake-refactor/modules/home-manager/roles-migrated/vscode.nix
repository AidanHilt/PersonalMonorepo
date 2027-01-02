{
  pkgs,
  lib,
  config,
  ...
}:
let
  vscode = {
    programs.vscode = {
      enable = true;
      mutableExtensionsDir = false;

      profiles.default = {
        userSettings = builtins.fromJSON (builtins.readFile ../config-files/vscode-settings.json);

        extensions = with pkgs.vscode-marketplace; [
          # These guys need to have the full title because of string stuff
          pkgs.vscode-marketplace."4ops".terraform

          bbenoist.nix
          brunnerh.file-properties-viewer
          charliermarsh.ruff
          github.vscode-github-actions
          github.vscode-pull-request-github
          golang.go
          gruntfuggly.todo-tree
          hashicorp.hcl
          mads-hartmann.bash-ide-vscode
          mechatroner.rainbow-csv
          ms-azuretools.vscode-docker
          ms-kubernetes-tools.vscode-kubernetes-tools
          ms-mssql.mssql
          ms-python.isort
          ms-vscode-remote.remote-ssh
          ms-vscode-remote.remote-ssh-edit
          ms-vscode.powershell
          ms-vscode.remote-explorer
          ms-vsliveshare.vsliveshare
          redhat.vscode-yaml
          shd101wyy.markdown-preview-enhanced
          slevesque.vscode-zipexplorer
          tamasfe.even-better-toml
          tim-koehler.helm-intellisense
          timonwong.shellcheck
          wholroyd.jinja
        ];
      };
    };
  };
in
import ./_role.nix {
  inherit lib config;
  role = "vscode";
  settings = vscode;
}
