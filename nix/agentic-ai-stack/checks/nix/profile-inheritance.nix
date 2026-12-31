{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  profile-inheritance =
    pkgs.runCommand "profile-inheritance-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.jq
          pkgsUnstable.nono
        ];
        launcher = pkgs.writeText "start-agent-assembled.sh" (
          self.inputs.scripts.lib.assembleScript {
            name = "start-agent";
            text = builtins.readFile ../../scripts/start-agent.sh;
            customLibraryDir = ../../scripts/libs;
          }
        );
        shell = pkgs.writeText "shell-assembled.sh" (
          self.inputs.scripts.lib.assembleScript {
            name = "shell";
            text = builtins.readFile ../../scripts/shell.sh;
            customLibraryDir = ../../scripts/libs;
          }
        );
        personasDir = ../../personas;
        commonProfile = ../../personas/shared/common.base.json;
        workProfile = ../../personas/work/profile.base.json;
        dmProfile = ../../personas/dm/profile.base.json;
      }
      ''
        set -eu
        mkdir -p work/home work/tmp work/work work/dm
        export HOME="$PWD/work/home"
        export TMPDIR="$PWD/work/tmp"
        export NONO_NO_UPDATE_CHECK=1
        export NONO_NO_PACK_UPDATE_HINTS=1
        unset XDG_CONFIG_HOME || true

        fail() {
          echo "profile-inheritance-check FAIL: $*" >&2
          exit 1
        }

        want_name='pi-sandbox-common'
        for script in "$launcher" "$shell"; do
          [ "$(grep -c -F "COMMON_PROFILE_NAME=\"$want_name\"" "$script")" = 1 ] ||
            fail "$(basename "$script") does not define COMMON_PROFILE_NAME=$want_name exactly once (the name both persona profiles extend)"
          [ "$(grep -c -F 'COMMON_PROFILE="$SHARED_PERSONA_DIR/common.base.json"' "$script")" = 1 ] ||
            fail "$(basename "$script") does not read the shared base from the reserved shared persona directory, exactly once"
          grep -Fq 'PERSONAS_DIR="$STACK_DIR/personas"' "$script" ||
            fail "$(basename "$script") does not derive the persona hierarchy from personas/ under the stack directory"
        done
        for persona in work dm; do
          [ -f "$personasDir/$persona/profile.base.json" ] ||
            fail "personas/$persona/profile.base.json is missing (nono resolution and the launcher's discovery have to agree on that path)"
          [ "$(jq -c '.extends' "$personasDir/$persona/profile.base.json")" = "[\"$want_name\"]" ] ||
            fail "personas/$persona/profile.base.json does not extend exactly [\"$want_name\"]"
        done
        for file in "$commonProfile" "$personasDir/shared/web-search.json"; do
          [ -f "$file" ] || fail "the reserved shared persona directory is missing $(basename "$file")"
        done
        [ "$(jq -r '.extends' "$commonProfile")" = "default" ] ||
          fail "personas/shared/common.base.json no longer extends nono's built-in 'default' profile"

        jq -e '(.filesystem.unix_socket == null) and (.network.open_port == null) and (.network.approval_backends == null) and (.environment.set_vars.HOME == null)' "$commonProfile" >/dev/null ||
          fail "personas/shared/common.base.json carries persona-only reach or a token-bearing block (it is the base BOTH personas resolve)"
        for host in github.com proxy.golang.org nix-community.cachix.org aonprd.com paizo.com; do
          jq -e --arg h "$host" '(.network.allow_domain // []) | index($h) == null' "$commonProfile" >/dev/null ||
            fail "personas/shared/common.base.json allow-lists the persona-only host $host"
        done
        for file in "$workProfile" "$dmProfile"; do
          jq -e '.filesystem.unix_socket_dir_bind == null' "$file" >/dev/null ||
            fail "$(basename "$file") re-declares filesystem.unix_socket_dir_bind instead of inheriting the base's single macOS-gated grant"
        done

        jq -e '.groups.include | index({"name":"user_caches_macos","when":"macos"}) != null' "$commonProfile" >/dev/null ||
          fail "the shared base no longer includes user_caches_macos gated to macOS"
        jq -e '.groups.include | index({"name":"user_caches_linux","when":"linux"}) != null' "$commonProfile" >/dev/null ||
          fail "the shared base no longer includes user_caches_linux gated to Linux"
        jq -e '.groups.include | index({"name":"linux_sysfs_read","when":"linux"}) != null' "$commonProfile" >/dev/null ||
          fail "the shared base no longer includes linux_sysfs_read gated to Linux"
        jq -e '.filesystem.unix_socket_dir_bind == [{"path":"/tmp/picrophone","when":"macos"}]' "$commonProfile" >/dev/null ||
          fail "the shared base's picrophone bind grant is not the single macOS-gated direct-child directory"

        [ "$(grep -c -F 'write_as_pi "$COMMON_PROFILE_DST" "$COMMON_PROFILE"' "$launcher")" = 1 ] ||
          fail "start-agent.sh's foreground path no longer installs the shared base beside the launch profile"
        grep -Fq 'cp "$COMMON_PROFILE" "$COMMON_PROFILE_DST"' "$launcher" ||
          fail "start-agent.sh's --detached supervisor no longer installs the shared base beside the launch profile"
        grep -Fq 'sudo -u pi test -f "$COMMON_PROFILE_DST"' "$shell" ||
          fail "shell.sh no longer checks for the shared base before starting a shell session"

        guide="$(nono profile guide)"
        case "$guide" in
        *'appended to base values and deduplicated'*) ;;
        *) fail "nono no longer documents that child allow_vars are appended to base values and deduplicated -- the shared base's environment.allow_vars split relies on it" ;;
        esac
        case "$guide" in
        *'`set_vars` merges as a map'*) ;;
        *) fail "nono no longer documents that set_vars merges as a map -- the shared HELM_* block relies on it" ;;
        esac

        for pair in "work:$workProfile:$PWD/work/work" "dm:$dmProfile:$PWD/work/dm"; do
          persona="''${pair%%:*}"
          rest="''${pair#*:}"
          file="''${rest%%:*}"
          dir="''${rest#*:}"
          bash ${../../scripts/gen-profile.sh} \
            --base "$file" \
            --out "$dir/profile.json" \
            --webhook-url "http://127.0.0.1:65535/profile-inheritance-$persona-token" \
            --workdir "$dir/workdir" \
            --os darwin >/dev/null
          cp "$commonProfile" "$dir/$want_name.json"
          nono --silent profile show --json "$dir/profile.json" >"$dir/resolved.json" ||
            fail "nono could not resolve the generated $persona profile"
        done
        work_resolved="$PWD/work/work/resolved.json"
        dm_resolved="$PWD/work/dm/resolved.json"

        jq -e --slurpfile w "$work_resolved" \
          '((.network.allow_domain - ["aonprd.com","2e.aonprd.com","paizo.com"] - $w[0].network.allow_domain) | length) == 0' \
          "$dm_resolved" >/dev/null ||
          fail "the DM profile allow-lists a host that is neither a PF2 site nor on the work profile's list (it inherited reach work did not have)"
        jq -e --slurpfile w "$work_resolved" \
          '(.network.allow_domain - $w[0].network.allow_domain | sort) == ["2e.aonprd.com","aonprd.com","paizo.com"]' \
          "$dm_resolved" >/dev/null ||
          fail "the DM profile's own allow_domain additions are not exactly the PF2 reference sites"
        jq -e --slurpfile w "$work_resolved" \
          '(.open_urls.allow_origins - $w[0].open_urls.allow_origins) | length == 0' \
          "$dm_resolved" >/dev/null ||
          fail "the DM profile allows an open_urls origin the work profile does not"

        jq -e --slurpfile w "$work_resolved" \
          '.command_policies.commands == ($w[0].command_policies.commands | with_entries(select(.key != "nix")))' \
          "$dm_resolved" >/dev/null ||
          fail "the DM profile's command policies are not exactly the work profile's minus the mediated nix command"
        jq -e --slurpfile w "$work_resolved" \
          '(((.filesystem.unix_socket - $w[0].filesystem.unix_socket) | length) == 0) and (((.network.open_port - $w[0].network.open_port) | length) == 0) and (((.filesystem.unix_socket_dir_bind - $w[0].filesystem.unix_socket_dir_bind) | length) == 0)' \
          "$dm_resolved" >/dev/null ||
          fail "the DM profile carries a socket or port grant the work profile does not"

        jq -e --slurpfile w "$work_resolved" '(.groups.include - $w[0].groups.include) | length == 0' "$dm_resolved" >/dev/null ||
          fail "the DM profile has a security group the work profile does not"
        jq -e '.groups.include | index("git_config") == null' "$dm_resolved" >/dev/null ||
          fail "the DM profile now includes git_config (a campaign folder is not a repository)"
        jq -e --slurpfile w "$work_resolved" '.security == $w[0].security and .workdir == $w[0].workdir and .rollback == $w[0].rollback' "$dm_resolved" >/dev/null ||
          fail "the DM profile's shared sandbox shape (security/workdir/rollback) differs from the work profile's"

        touch $out
      '';
}
