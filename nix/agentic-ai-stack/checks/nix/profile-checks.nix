{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  gen-profile-self-test =
    pkgs.runCommand "gen-profile-self-test"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.jq
        ];
      }
      ''
        set -eu
        mkdir -p work/home work/tmp
        export HOME="$PWD/work/home"
        export TMPDIR="$PWD/work/tmp"
        bash ${../../scripts/gen-profile.sh} --self-test
        touch $out
      '';

  work-profile =
    pkgs.runCommand "work-profile-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.jq
          pkgsUnstable.nono
        ];
      }
      ''
        set -eu
        mkdir -p work/home work/tmp work/stage
        export HOME="$PWD/work/home"
        export TMPDIR="$PWD/work/tmp"
        export NONO_NO_UPDATE_CHECK=1
        export NONO_NO_PACK_UPDATE_HINTS=1
        unset XDG_CONFIG_HOME || true

        fail() {
          echo "work-profile-check FAIL: $*" >&2
          exit 1
        }

        url="http://127.0.0.1:65535/work-profile-check-token"
        stage="$PWD/work/stage"
        profile="$stage/profile.json"
        exec_dir="$PWD/work/libexec/git-core"
        mkdir -p "$exec_dir"
        bash ${../../scripts/gen-profile.sh} \
          --base ${../../personas/work/profile.base.json} \
          --out "$profile" \
          --webhook-url "$url" \
          --workdir "$PWD/work/workdir" \
          --exec-dir "$exec_dir" \
          --os darwin

        cp ${../../personas/shared/common.base.json} "$stage/pi-sandbox-common.json"
        companion="$stage/pi-sandbox-common.json"

        jq empty "$profile" || fail "generated profile is not valid JSON"

        nono --silent profile validate "$profile" ||
          fail "nono rejected the launcher-generated work profile"
        jq -e --arg d "$exec_dir" '.command_policies.executable_dirs == [$d]' "$profile" >/dev/null ||
          fail "the launcher's --exec-dir entry did not reach command_policies.executable_dirs"

        resolved="$PWD/work/resolved.json"
        nono --silent profile show --json "$profile" >"$resolved" ||
          fail "nono could not resolve the generated work profile (is pi-sandbox-common.json beside it?)"
        default_resolved="$PWD/work/resolved-default.json"
        nono --silent profile show --json default >"$default_resolved" ||
          fail "nono could not resolve its own built-in 'default' profile"

        case "$(uname -s)" in
        Darwin)
          want_groups='["git_config","node_runtime","unlink_protection","user_caches_macos"]'
          want_bind='["/tmp/picrophone"]'
          ;;
        Linux)
          want_groups='["git_config","linux_sysfs_read","node_runtime","unlink_protection","user_caches_linux"]'
          want_bind='[]'
          ;;
        *)
          fail "unsupported build platform: $(uname -s)"
          ;;
        esac

        jq -e '.extends == ["pi-sandbox-common"]' "$profile" >/dev/null ||
          fail "personas/work/profile.base.json no longer extends the shared pi-sandbox-common base by name"
        jq -e '.extends == "default"' "$companion" >/dev/null ||
          fail "personas/shared/common.base.json no longer extends nono's built-in 'default' profile"
        jq -e --slurpfile d "$default_resolved" \
          '($d[0].groups.include - .groups.include) | length == 0' "$resolved" >/dev/null ||
          fail "the resolved work profile has lost a group nono's built-in 'default' profile provides"
        got_groups="$(jq -c --slurpfile d "$default_resolved" '.groups.include - $d[0].groups.include | sort' "$resolved")"
        [ "$got_groups" = "$want_groups" ] ||
          fail "the resolved work profile's own group additions are $got_groups, expected $want_groups"

        sb='.command_policies.commands.nix.from.session.sandbox'
        cmds='.command_policies.commands'

        jq -e '.security.signal_mode == "isolated" and .security.capability_elevation == false' "$resolved" >/dev/null ||
          fail "the resolved work profile no longer isolates signals or still allows capability elevation"
        jq -e '.workdir.access == "readwrite"' "$resolved" >/dev/null ||
          fail "the resolved work profile's workdir is not read-write"
        jq -e '(.filesystem.deny | length) == 0' "$resolved" >/dev/null ||
          fail "the resolved work profile now carries filesystem.deny entries (both profiles stay allow-list shaped)"
        jq -e --arg wd "$PWD/work/workdir" '(.filesystem.allow | sort) == (["/tmp", $wd] | sort)' "$resolved" >/dev/null ||
          fail "the resolved work profile's read-write grants are not exactly /tmp plus this launch's workdir"
        jq -e '(.filesystem.read | length) == 0' "$resolved" >/dev/null ||
          fail "the resolved work profile grants read paths this launch never asked for"

        jq -e --argjson want "$want_bind" '.filesystem.unix_socket_dir_bind == $want' "$resolved" >/dev/null ||
          fail "the resolved work profile's unix_socket_dir_bind is not the single macOS-gated /tmp/picrophone direct-child directory ($want_bind)"
        jq -e '((.filesystem.unix_socket_dir + .filesystem.unix_socket_subtree + .filesystem.unix_socket_subtree_bind) | length) == 0' "$resolved" >/dev/null ||
          fail "the resolved work profile grants a Unix socket directory/subtree range wider than direct children of /tmp/picrophone"
        jq -e '.filesystem.unix_socket == ["/nix/var/nix/daemon-socket/socket"]' "$resolved" >/dev/null ||
          fail "the resolved work profile's connect-only unix_socket grants are no longer exactly the Nix daemon socket"

        want_domains='["192.168.86.40","api.exa.ai","api.github.com","auth.openai.com","big-boi-desktop.lan","bjw-s-labs.github.io","chatgpt.com","codeload.github.com","github.com","nix-community.cachix.org","ollama.com","pi.dev","proxy.golang.org","raw.githubusercontent.com","registry-1.docker.io","valkey.io"]'
        got_domains="$(jq -c '.network.allow_domain | sort' "$resolved")"
        [ "$got_domains" = "$want_domains" ] ||
          fail "the resolved work profile's allow_domain is $got_domains, expected $want_domains"
        jq -e '.network.open_port == [6443]' "$resolved" >/dev/null ||
          fail "the resolved work profile no longer opens exactly the Kubernetes API port 6443"
        jq -e '(.rollback.exclude_patterns | sort) == [".next",".pi","__pycache__","node_modules","target"]' "$resolved" >/dev/null ||
          fail "the resolved work profile's rollback exclude_patterns changed"
        jq -e '.rollback.exclude_globs == ["*.tmp.[0-9]*.[0-9]*"]' "$resolved" >/dev/null ||
          fail "the resolved work profile's rollback exclude_globs changed"
        jq -e '(.open_urls.allow_origins | sort) == ["https://auth.openai.com","https://github.com"] and .open_urls.allow_localhost == true' "$resolved" >/dev/null ||
          fail "the resolved work profile's open_urls changed"

        jq -e --argjson want '["darwin-rebuild","home-manager","nix","nix-channel","nix-env","nixos-rebuild","update"]' \
          "$cmds | keys | sort == \$want" "$resolved" >/dev/null ||
          fail "the resolved work profile's command policies are not the six deny-only system commands plus the mediated nix command"
        for cmd in update nixos-rebuild darwin-rebuild home-manager nix-env nix-channel; do
          got="$(jq -r --arg c "$cmd" "$cmds | .[\$c].from.session // \"<missing>\"" "$resolved")"
          [ "$got" = "deny" ] ||
            fail "command policy '$cmd' session mode is '$got', expected 'deny'"
        done
        jq -e --arg d "$exec_dir" '.command_policies.executable_dirs == [$d]' "$resolved" >/dev/null ||
          fail "the resolved work profile lost the launcher's exec dir (expected [$exec_dir])"

        got_home="$(jq -r "$sb.environment.set_vars.HOME" "$resolved")"
        [ "$got_home" = "/tmp/pi-nix-home" ] ||
          fail "nix sandbox HOME is '$got_home', expected '/tmp/pi-nix-home'"

        jq -e "$sb.fs_read | index(\"@git:toplevel\") != null" "$resolved" >/dev/null ||
          fail "@git:toplevel is missing from the nix sandbox fs_read"
        jq -e "$sb.fs_write | index(\"@git:toplevel\") != null" "$resolved" >/dev/null ||
          fail "@git:toplevel is missing from the nix sandbox fs_write"
        jq -e "$sb.fs_read | index(\"@git:common-dir\") != null" "$resolved" >/dev/null ||
          fail "@git:common-dir is missing from the nix sandbox fs_read"
        jq -e "$sb.fs_read + $sb.fs_write | map(select(. == \"/var/lib/pi\" or startswith(\"/var/lib/pi/\"))) | length == 0" "$resolved" >/dev/null ||
          fail "nix sandbox fs_read/fs_write grants /var/lib/pi or a descendant"

        jq -e "$cmds.nix.from.session.invocation_policy.allow | map(select(.argv.prefix == [\"--version\"])) | length == 1" "$resolved" >/dev/null ||
          fail "the nix invocation allow list is missing the exact prefix [\"--version\"]"

        jq -e '[.. | strings | select(contains("__APPROVAL_WEBHOOK_URL__"))] | length == 0' "$profile" >/dev/null ||
          fail "the __APPROVAL_WEBHOOK_URL__ placeholder was not substituted"
        got_url="$(jq -r '.network.approval_backends.dialog.url' "$profile")"
        [ "$got_url" = "$url" ] ||
          fail "approval webhook url is '$got_url', expected '$url'"
        jq -e '.network.approval_defaults.backend == "dialog"' "$profile" >/dev/null ||
          fail "the launch profile no longer routes approvals to the dialog backend"
        jq -e '(.network.approval_backends == null) and (.environment.set_vars.HOME == null) and (.filesystem.unix_socket == null) and (.network.open_port == null) and ((.command_policies.commands | keys) == ["darwin-rebuild","home-manager","nix-channel","nix-env","nixos-rebuild","update"])' "$companion" >/dev/null ||
          fail "personas/shared/common.base.json carries a token-bearing block or persona-only reach -- it is the base BOTH personas resolve"

        got_common_vars="$(jq -c '.environment.allow_vars | sort' "$companion")"
        [ "$got_common_vars" = '["GIT_CONFIG_COUNT","GIT_CONFIG_KEY_*","GIT_CONFIG_VALUE_*","HOME","LANG","LC_*","NIX_SSL_CERT_FILE","NODE_EXTRA_CA_CERTS","PATH","PI_*","SSL_CERT_FILE","TERM","TZ","USER"]' ] ||
          fail "personas/shared/common.base.json's environment.allow_vars changed: $got_common_vars"
        got_work_vars="$(jq -c '.environment.allow_vars | sort' "$profile")"
        [ "$got_work_vars" = '["GOCACHE","GOPATH","PI_SANDBOX__SECRET__*"]' ] ||
          fail "personas/work/profile.base.json's own environment.allow_vars additions changed: $got_work_vars"

        export PERSONAL_MONOREPO_LOCATION="$PWD/monorepo"
        . ${../../scripts}/lib-common.sh
        for helm_var in HELM_CONFIG_HOME HELM_CACHE_HOME HELM_DATA_HOME HELM_REPOSITORY_CONFIG; do
          want="''${!helm_var}"
          [ -n "$want" ] || fail "lib-common.sh does not define $helm_var"
          got="$(jq -r --arg v "$helm_var" '.environment.set_vars[$v] // "<missing>"' "$companion")"
          [ "$got" = "$want" ] ||
            fail "environment.set_vars.$helm_var is '$got', expected '$want' (lib-common.sh's constant)"
        done

        touch $out
      '';

  dm-profile =
    pkgs.runCommand "dm-profile-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.jq
          pkgsUnstable.nono
        ];
      }
      ''
        set -eu
        mkdir -p work/home work/tmp work/stage
        export HOME="$PWD/work/home"
        export TMPDIR="$PWD/work/tmp"
        export NONO_NO_UPDATE_CHECK=1
        export NONO_NO_PACK_UPDATE_HINTS=1
        unset XDG_CONFIG_HOME || true

        fail() {
          echo "dm-profile-check FAIL: $*" >&2
          exit 1
        }

        webhook_url="http://127.0.0.1:65535/dm-profile-check-token"
        stage="$PWD/work/stage"
        profile="$stage/profile.json"
        exec_dir="$PWD/work/libexec/git-core"
        mkdir -p "$exec_dir"
        bash ${../../scripts/gen-profile.sh} \
          --base ${../../personas/dm/profile.base.json} \
          --out "$profile" \
          --webhook-url "$webhook_url" \
          --workdir "$PWD/work/workdir" \
          --exec-dir "$exec_dir" \
          --os darwin

        cp ${../../personas/shared/common.base.json} "$stage/pi-sandbox-common.json"
        companion="$stage/pi-sandbox-common.json"

        jq empty "$profile" || fail "generated profile is not valid JSON"

        nono --silent profile validate "$profile" ||
          fail "nono rejected the launcher-generated DM profile"
        jq -e --arg d "$exec_dir" '.command_policies.executable_dirs == [$d]' "$profile" >/dev/null ||
          fail "the launcher's --exec-dir entry did not reach the DM launch profile's command_policies.executable_dirs"
        jq -e '(.command_policies | keys | sort) == ["commands", "executable_dirs"]' "$profile" >/dev/null ||
          fail "the DM launch profile's command_policies carries a field beyond its deny-only commands and the launcher's executable_dirs"
        jq -e --slurpfile c "$companion" '.command_policies.commands == $c[0].command_policies.commands' "$profile" >/dev/null ||
          fail "personas/dm/profile.base.json's own command_policies.commands is not exactly the shared base's six deny-only entries (that repetition exists only to license executable_dirs)"

        shell_profile="$stage/shell-profile.json"
        jq --arg url "http://127.0.0.1:65535/dm-profile-check-shell-token" \
          '.network.approval_backends.dialog.url = $url' "$profile" >"$shell_profile"
        nono --silent profile validate "$shell_profile" ||
          fail "nono rejected the shell profile shell.sh derives from this run's profile.json"
        jq -e --arg d "$exec_dir" '.command_policies.executable_dirs == [$d]' "$shell_profile" >/dev/null ||
          fail "the shell profile shell.sh derives from this run lost the launcher's exec dir"

        resolved="$PWD/work/resolved.json"
        nono --silent profile show --json "$profile" >"$resolved" ||
          fail "nono could not resolve the generated DM profile (is pi-sandbox-common.json beside it?)"
        default_resolved="$PWD/work/resolved-default.json"
        nono --silent profile show --json default >"$default_resolved" ||
          fail "nono could not resolve its own built-in 'default' profile"

        case "$(uname -s)" in
        Darwin)
          want_groups='["node_runtime","unlink_protection","user_caches_macos"]'
          want_bind='["/tmp/picrophone"]'
          ;;
        Linux)
          want_groups='["linux_sysfs_read","node_runtime","unlink_protection","user_caches_linux"]'
          want_bind='[]'
          ;;
        *)
          fail "unsupported build platform: $(uname -s)"
          ;;
        esac

        jq -e '.extends == ["pi-sandbox-common"]' "$profile" >/dev/null ||
          fail "personas/dm/profile.base.json no longer extends the shared pi-sandbox-common base by name"
        jq -e --slurpfile d "$default_resolved" \
          '($d[0].groups.include - .groups.include) | length == 0' "$resolved" >/dev/null ||
          fail "the resolved DM profile has lost a group nono's built-in 'default' profile provides"
        got_groups="$(jq -c --slurpfile d "$default_resolved" '.groups.include - $d[0].groups.include | sort' "$resolved")"
        [ "$got_groups" = "$want_groups" ] ||
          fail "the resolved DM profile's own group additions are $got_groups, expected $want_groups (no git_config for this persona)"

        cmds='.command_policies.commands'

        jq -e '(.filesystem.unix_socket | length) == 0' "$resolved" >/dev/null ||
          fail "the resolved DM profile still grants filesystem.unix_socket (connect) access"
        jq -e --argjson want "$want_bind" '.filesystem.unix_socket_dir_bind == $want' "$resolved" >/dev/null ||
          fail "the resolved DM profile's Unix socket grant is not the single macOS-gated /tmp/picrophone direct-child directory ($want_bind)"
        jq -e '((.filesystem.unix_socket_dir + .filesystem.unix_socket_subtree + .filesystem.unix_socket_subtree_bind) | length) == 0' "$resolved" >/dev/null ||
          fail "the resolved DM profile grants a Unix socket directory/subtree range wider than direct children of /tmp/picrophone"

        jq -e --argjson want '["darwin-rebuild","home-manager","nix-channel","nix-env","nixos-rebuild","update"]' \
          "$cmds | keys | sort == \$want" "$resolved" >/dev/null ||
          fail "the resolved DM profile's command policies are not exactly the six deny-only system commands"
        jq -e "$cmds | has(\"nix\") | not" "$resolved" >/dev/null ||
          fail "the resolved DM profile carries a mediated 'nix' command policy"
        for cmd in update nixos-rebuild darwin-rebuild home-manager nix-env nix-channel; do
          got="$(jq -r --arg c "$cmd" "$cmds | .[\$c].from.session // \"<missing>\"" "$resolved")"
          [ "$got" = "deny" ] ||
            fail "command policy '$cmd' session mode is '$got', expected 'deny'"
        done
        jq -e --arg d "$exec_dir" '.command_policies.executable_dirs == [$d]' "$resolved" >/dev/null ||
          fail "the resolved DM profile lost the launcher's exec dir (expected [$exec_dir])"
        jq -e '(.command_policies.entrypoint == null) and (.command_policies.allow_writable_executables == false)' "$resolved" >/dev/null ||
          fail "the resolved DM profile's command policies gained an entrypoint or a writable-executable allowance"

        want_domains='["192.168.86.40","2e.aonprd.com","aonprd.com","api.exa.ai","auth.openai.com","big-boi-desktop.lan","bjw-s-labs.github.io","chatgpt.com","ollama.com","paizo.com","pi.dev","registry-1.docker.io","valkey.io"]'
        got_domains="$(jq -c '.network.allow_domain | sort' "$resolved")"
        [ "$got_domains" = "$want_domains" ] ||
          fail "the resolved DM profile's allow_domain is $got_domains, expected $want_domains"
        for host in github.com proxy.golang.org nix-community.cachix.org; do
          jq -e --arg h "$host" '(.network.allow_domain // []) | index($h) == null' "$resolved" >/dev/null ||
            fail "the resolved DM profile's allow_domain still lists $host"
        done

        jq -e '(.network.open_port | length) == 0' "$resolved" >/dev/null ||
          fail "the resolved DM profile grants an open_port (the work persona's 6443 must not leak in)"

        jq -e '.security.signal_mode == "isolated" and .security.capability_elevation == false' "$resolved" >/dev/null ||
          fail "the resolved DM profile no longer isolates signals or still allows capability elevation"
        jq -e '.workdir.access == "readwrite"' "$resolved" >/dev/null ||
          fail "the resolved DM profile's workdir is not read-write"
        jq -e '(.filesystem.deny | length) == 0' "$resolved" >/dev/null ||
          fail "the resolved DM profile now carries filesystem.deny entries (both profiles stay allow-list shaped)"
        jq -e --arg wd "$PWD/work/workdir" '(.filesystem.allow | sort) == (["/tmp", $wd] | sort)' "$resolved" >/dev/null ||
          fail "the resolved DM profile's read-write grants are not exactly /tmp plus this launch's workdir"
        jq -e '(.rollback.exclude_patterns | sort) == [".next",".pi","__pycache__","node_modules","target"]' "$resolved" >/dev/null ||
          fail "the resolved DM profile's rollback exclusions changed"
        jq -e '.open_urls.allow_origins == ["https://auth.openai.com"] and .open_urls.allow_localhost == true' "$resolved" >/dev/null ||
          fail "the resolved DM profile's open_urls changed (auth.openai.com plus localhost only)"

        jq -e '(.environment == null) or (.environment.allow_vars == null)' "$profile" >/dev/null ||
          fail "personas/dm/profile.base.json now declares its own environment.allow_vars instead of inheriting the shared base's"
        jq -e '[.environment.allow_vars[] | select(startswith("GO"))] | length == 0' "$companion" >/dev/null ||
          fail "the shared base's environment.allow_vars carries a GO* entry (no persona gets one from the base)"

        jq -e '[.. | strings | select(contains("__APPROVAL_WEBHOOK_URL__"))] | length == 0' "$profile" >/dev/null ||
          fail "the __APPROVAL_WEBHOOK_URL__ placeholder was not substituted"
        got_url="$(jq -r '.network.approval_backends.dialog.url' "$profile")"
        [ "$got_url" = "$webhook_url" ] ||
          fail "approval webhook url is '$got_url', expected '$webhook_url'"
        jq -e '(.network.approval_backends == null) and (.environment.set_vars.HOME == null) and (.network.open_port == null) and (.filesystem.unix_socket == null) and ((.command_policies.commands | keys) == ["darwin-rebuild","home-manager","nix-channel","nix-env","nixos-rebuild","update"])' "$companion" >/dev/null ||
          fail "personas/shared/common.base.json carries a token-bearing block or persona-only reach -- it is the base BOTH personas resolve"

        for helm_var in HELM_CONFIG_HOME HELM_CACHE_HOME HELM_DATA_HOME HELM_REPOSITORY_CONFIG; do
          got="$(jq -r --arg v "$helm_var" '.environment.set_vars[$v] // "<missing>"' "$companion")"
          case "$got" in
          /tmp/*) ;;
          *) fail "environment.set_vars.$helm_var is '$got', expected a HELM_* path under /tmp" ;;
          esac
        done

        touch $out
      '';
}
