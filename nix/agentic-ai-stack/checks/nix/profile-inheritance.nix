# The wiring and the persona differential of the shared-base split.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  # The wiring and the persona differential of the shared-base split.
  # work-profile and dm-profile pin each persona's RESOLVED profile; this
  # check pins what they cannot: that the shared base is a persona-neutral
  # file, that both launch paths install it where nono resolves it, that
  # both platforms' `when` predicates live in it, that the one inheritance
  # rule no resolved JSON exposes (environment.allow_vars) is still what
  # nono documents, and that the DM persona's effective profile stays a
  # subset of work's on every security-relevant axis -- the "never widen
  # DM" property.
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

        # 1. One name, three files: both personas extend the shared base
        #    BY NAME (nono resolves such an entry relative to the extending
        #    profile's own directory, as <name>.json; profile names allow
        #    alphanumerics and hyphens only), and both scripts that write a
        #    launch profile take that name and the shared base's path from
        #    ONE place -- the personas library -- rather than keeping copies.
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
          # The hierarchy's shape is asserted inside ONE copy of personas/: a
          # file copied into the store on its own keeps only its own basename,
          # so personas/<name>/profile.base.json is only visible from the
          # directory.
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

        # 2. The shared base is persona-NEUTRAL: no persona-only reach, no
        #    token-bearing block, and no socket connect grant (a grant here
        #    widens BOTH personas).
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

        # 3. Both platforms' predicates live in the base. A build host can
        #    only resolve its own, so the other variant is pinned here.
        jq -e '.groups.include | index({"name":"user_caches_macos","when":"macos"}) != null' "$commonProfile" >/dev/null ||
          fail "the shared base no longer includes user_caches_macos gated to macOS"
        jq -e '.groups.include | index({"name":"user_caches_linux","when":"linux"}) != null' "$commonProfile" >/dev/null ||
          fail "the shared base no longer includes user_caches_linux gated to Linux"
        jq -e '.groups.include | index({"name":"linux_sysfs_read","when":"linux"}) != null' "$commonProfile" >/dev/null ||
          fail "the shared base no longer includes linux_sysfs_read gated to Linux"
        jq -e '.filesystem.unix_socket_dir_bind == [{"path":"/tmp/picrophone","when":"macos"}]' "$commonProfile" >/dev/null ||
          fail "the shared base's picrophone bind grant is not the single macOS-gated direct-child directory"

        # 4. Both launch paths install the base beside the launch profile:
        #    the foreground path streams it in as `pi` (write_as_pi, the
        #    invoking user owns the read), the --detached supervisor is
        #    already `pi` and copies it, and shell.sh has the fallback for a
        #    run whose directory holds none.
        [ "$(grep -c -F 'write_as_pi "$COMMON_PROFILE_DST" "$COMMON_PROFILE"' "$launcher")" = 1 ] ||
          fail "start-agent.sh's foreground path no longer installs the shared base beside the launch profile"
        grep -Fq 'cp "$COMMON_PROFILE" "$COMMON_PROFILE_DST"' "$launcher" ||
          fail "start-agent.sh's --detached supervisor no longer installs the shared base beside the launch profile"
        grep -Fq 'sudo -u pi test -f "$COMMON_PROFILE_DST"' "$shell" ||
          fail "shell.sh no longer checks for the shared base before starting a shell session"

        # 5. The one inheritance rule no resolved JSON can show:
        #    personas/shared/common.base.json carries the shared
        #    environment.allow_vars list, which only works because nono
        #    APPENDS a child's allow_vars to its bases' (and merges set_vars
        #    as a map). `nono profile show` omits environment entirely, so
        #    this fails loudly when a nono bump changes that rule: re-verify
        #    the merge semantics before relaxing it.
        guide="$(nono profile guide)"
        case "$guide" in
        *'appended to base values and deduplicated'*) ;;
        *) fail "nono no longer documents that child allow_vars are appended to base values and deduplicated -- the shared base's environment.allow_vars split relies on it" ;;
        esac
        case "$guide" in
        *'`set_vars` merges as a map'*) ;;
        *) fail "nono no longer documents that set_vars merges as a map -- the shared HELM_* block relies on it" ;;
        esac

        # 6. Resolve both personas exactly the way a launch does
        #    (gen-profile.sh onto the persona file, the shared base beside
        #    it) and pin the differential.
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

        # 6a. Everything the DM persona inherits is also work's: its only
        #     own egress is the three PF2 hosts, and nothing else may differ
        #     in its favour.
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

        # 6b. No command, socket or port reach beyond work's: the six
        #     deny-only system commands are inherited identically and the
        #     mediated `nix` command is work's alone.
        jq -e --slurpfile w "$work_resolved" \
          '.command_policies.commands == ($w[0].command_policies.commands | with_entries(select(.key != "nix")))' \
          "$dm_resolved" >/dev/null ||
          fail "the DM profile's command policies are not exactly the work profile's minus the mediated nix command"
        jq -e --slurpfile w "$work_resolved" \
          '(((.filesystem.unix_socket - $w[0].filesystem.unix_socket) | length) == 0) and (((.network.open_port - $w[0].network.open_port) | length) == 0) and (((.filesystem.unix_socket_dir_bind - $w[0].filesystem.unix_socket_dir_bind) | length) == 0)' \
          "$dm_resolved" >/dev/null ||
          fail "the DM profile carries a socket or port grant the work profile does not"

        # 6c. The group set is work's minus git_config, and the shared
        #     shape (security, workdir, rollback) is identical in both.
        jq -e --slurpfile w "$work_resolved" '(.groups.include - $w[0].groups.include) | length == 0' "$dm_resolved" >/dev/null ||
          fail "the DM profile has a security group the work profile does not"
        jq -e '.groups.include | index("git_config") == null' "$dm_resolved" >/dev/null ||
          fail "the DM profile now includes git_config (a campaign folder is not a repository)"
        jq -e --slurpfile w "$work_resolved" '.security == $w[0].security and .workdir == $w[0].workdir and .rollback == $w[0].rollback' "$dm_resolved" >/dev/null ||
          fail "the DM profile's shared sandbox shape (security/workdir/rollback) differs from the work profile's"

        touch $out
      '';
}
