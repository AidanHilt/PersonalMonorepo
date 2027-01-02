{ pkgs }:
{
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "update" ''
      #!/bin/bash
      update_config() {
        local key="$1"
        local value="$2"
        local config_file="$HOME/.atils/update-config.env"

        mkdir -p "$(dirname "$config_file")"

        if [ ! -f "$config_file" ]; then
          echo "$key=$value" > "$config_file"
          echo "Created new config file with $key=$value"
          return 0
        fi

        if grep -q "^$key=" "$config_file"; then
          sed -i.bak "s|^$key=.*|$key=$value|" "$config_file" && rm -f "''${config_file}.bak"
        else
          echo "$key=$value" >> "$config_file"
          echo "Added $key=$value to config file"
        fi
      }

      if [ -f ~/.atils/update-config.env ]; then
      source ~/.atils/update-config.env
      else
      echo "~/.atils/update-config.env not found. The file will be created and used to save your choices on this run"
      echo "If you want to be prompted for choices every time, abort and run 'echo UPDATE__NO_SAVE="true" > ~/.atils/update-config.env'"
      fi

      if [[ "$(uname)" == "Darwin" ]]; then
      rebuildExecutable="darwin-rebuild"
      else
      rebuildExecutable="nixos-rebuild"
      fi

      if [ -z "$UPDATE__FLAKE_LOCATION" ] && [ -z "$UPDATE__REMOTE_URL" ]; then
      echo -n "Do you want to update from a remote or local source? (remote/local): "
      read source_type
      source_type="''${source_type:-remote}"

      if [[ "$source_type" == "remote" ]]; then
        echo -n "Remote repository (default: github:AidanHilt/PersonalMonorepo?dir=nix/mono-flake): "
        read remote_repo
        UPDATE__REMOTE_URL="''${remote_repo:-github:AidanHilt/PersonalMonorepo?dir=nix/mono-flake}"

        echo -n "Branch to use (default: main): "
        read branch_name
        UPDATE__REMOTE_BRANCH="''${branch_name:-main}"

      elif [[ "$source_type" == "local" ]]; then
        local_default=""
        if [ -n "$PERSONAL_MONOREPO_LOCATION" ] && [ -d "$PERSONAL_MONOREPO_LOCATION" ]; then
          local_default="$PERSONAL_MONOREPO_LOCATION/nix/mono-flake"
          echo -n "Local flake location (default: $local_default): "
        else
          echo -n "Local flake location: "
        fi

        read local_path
        if [ -n "$local_default" ] && [ -z "$local_path" ]; then
          UPDATE__FLAKE_LOCATION="$local_default"
        else
          UPDATE__FLAKE_LOCATION="$local_path"
        fi

      else
        echo "Invalid option. Defaulting to remote source."
        UPDATE__FLAKE_LOCATION="github:AidanHilt/PersonalMonorepo/project-rockhard/backup-audit?dir=nix/mono-flake"
      fi
      fi

      if [ ! -z "$UPDATE__REMOTE_URL" ]; then

      if [ -z "$UPDATE__REMOTE_BRANCH" ]; then
      UPDATE__REMOTE_BRANCH="main"
      fi

      question_mark_pos=$(expr index "$UPDATE__REMOTE_URL" "?")

      if [ $question_mark_pos -gt 0 ]; then
        before_question=''${UPDATE__REMOTE_URL:0:$question_mark_pos-1}
        after_question=''${UPDATE__REMOTE_URL:$question_mark_pos-1}

        UPDATE__FLAKE_LOCATION="''${before_question}/''${UPDATE__REMOTE_BRANCH}''${after_question}"
      else
        UPDATE__FLAKE_LOCATION="''${UPDATE__REMOTE_URL}/''${UPDATE__REMOTE_BRANCH}"
      fi
      fi

      if [ -z "$UPDATE__MACHINE_NAME" ]; then
      hostname=$(hostname)
      echo -n "The name of the machine you want to use to update ($hostname): "

      read user_input

      if [ -z "$user_input" ]; then
        UPDATE__MACHINE_NAME="$hostname"
      else
        UPDATE__MACHINE_NAME="$user_input"
      fi
      fi

      echo "Rebuilding system with flake: $UPDATE__FLAKE_LOCATION#$UPDATE__MACHINE_NAME"
      sudo "$rebuildExecutable" switch --flake "$UPDATE__FLAKE_LOCATION#$UPDATE__MACHINE_NAME"

      if [ -z "$UPDATE__NO_SAVE" ]; then
      variables=("UPDATE__REMOTE_URL" "UPDATE__REMOTE_BRANCH" "UPDATE__FLAKE_LOCATION" "UPDATE__MACHINE_NAME")

      for var in "''${variables[@]}"; do
        if [ -n "''${!var}" ]; then
          update_config "$var" "''${!var}"
        fi
      done
      fi
    '')
  ];
}
