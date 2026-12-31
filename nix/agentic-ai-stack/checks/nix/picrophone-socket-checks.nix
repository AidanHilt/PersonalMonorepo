{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  launcherText = pkgs.writeText "start-agent-assembled.sh" (
    self.inputs.scripts.lib.assembleScript {
      name = "start-agent";
      text = builtins.readFile ../../scripts/start-agent.sh;
      customLibraryDir = ../../scripts/libs;
    }
  );
in
{
  picrophone-socket-dir =
    pkgs.runCommand "picrophone-socket-dir-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.jq
        ];
        launcher = launcherText;
        commonProfile = ../../personas/shared/common.base.json;
        workProfile = ../../personas/work/profile.base.json;
        dmProfile = ../../personas/dm/profile.base.json;
      }
      ''
        set -eu

        fail() {
          echo "picrophone-socket-dir-check FAIL: $*" >&2
          exit 1
        }

        sock_dir="$(awk -F'"' '/^PICROPHONE_SOCKET_DIR=/ { print $2; exit }' "$launcher")"
        case "$sock_dir" in
          /*) ;;
          *) fail "could not read PICROPHONE_SOCKET_DIR from start-agent.sh (got '$sock_dir')" ;;
        esac
        [ "$(jq -r '.filesystem.unix_socket_dir_bind[0].path // "<missing>"' "$commonProfile")" = "$sock_dir" ] ||
          fail "the shared base does not grant unix_socket_dir_bind on '$sock_dir' (the launcher's PICROPHONE_SOCKET_DIR)"
        [ "$(jq -r '.filesystem.unix_socket_dir_bind[0].when // "<missing>"' "$commonProfile")" = "macos" ] ||
          fail "the shared base's '$sock_dir' socket grant is not gated to macOS"
        for pair in "work:$workProfile" "dm:$dmProfile"; do
          name="''${pair%%:*}"
          profile="''${pair#*:}"
          jq -e '.filesystem.unix_socket_dir_bind == null' "$profile" >/dev/null ||
            fail "the $name profile re-declares filesystem.unix_socket_dir_bind instead of inheriting the shared base's single macOS-gated grant"
        done

        grep -B3 -F 'prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR"' "$launcher" > gate.txt ||
          fail "start-agent.sh no longer calls prepare_picrophone_socket_dir for \$PICROPHONE_SOCKET_DIR"
        grep -Fq 'Darwin' gate.txt ||
          fail "prepare_picrophone_socket_dir is no longer gated to macOS"

        awk '/^prepare_picrophone_socket_dir\(\)/ { infn = 1 } infn { print } infn && /^}/ { exit }' "$launcher" > fn.sh
        grep -Fq 'sudo -u pi test -O' fn.sh ||
          fail "the preparation no longer verifies that 'pi' owns the socket directory (a foreign-owned /tmp dir would let its owner reach the socket)"
        grep -Fq 'chmod 700' fn.sh ||
          fail "the preparation no longer restricts the socket directory to mode 0700"
        sudo() {
          while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
          "$@"
        }
        . ./fn.sh

        prepare_picrophone_socket_dir "$PWD/work/tmp/picrophone" ||
          fail "preparing a missing socket directory failed"
        [ -d "$PWD/work/tmp/picrophone" ] || fail "the socket directory was not created"
        [ "$(stat -c '%a' "$PWD/work/tmp/picrophone")" = 700 ] ||
          fail "socket directory mode is $(stat -c '%a' "$PWD/work/tmp/picrophone"), expected 700"

        printf 'socket\n' > "$PWD/work/tmp/picrophone/stt-1-2.sock"
        chmod 0755 "$PWD/work/tmp/picrophone"
        prepare_picrophone_socket_dir "$PWD/work/tmp/picrophone" ||
          fail "re-preparing an existing socket directory failed"
        [ "$(stat -c '%a' "$PWD/work/tmp/picrophone")" = 700 ] ||
          fail "an existing 0755 socket directory was not tightened to 700"
        [ -f "$PWD/work/tmp/picrophone/stt-1-2.sock" ] ||
          fail "preparing the socket directory removed its contents"

        touch $out
      '';

  picrophone-socket-acl =
    pkgs.runCommand "picrophone-socket-acl-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
        ];
        launcher = launcherText;
        common = ../../scripts/lib-common.sh;
        stop = ../../scripts/stop.sh;
        shell = ../../scripts/shell.sh;
      }
      ''
        set -eu

        fail() {
          echo "picrophone-socket-acl-check FAIL: $*" >&2
          exit 1
        }

        work="$PWD/work"
        mkdir -p "$work/sock" "$work/acl"
        acl_file="$work/acl/entries"
        acl_ops="$work/acl/ops"
        invoker="$(id -un)"
        : > "$acl_file"
        : > "$acl_ops"

        for fn in \
          picrophone_socket_dir_acl \
          picrophone_socket_dir_acl_list \
          picrophone_socket_dir_acl_normalize \
          picrophone_socket_dir_acl_specs \
          picrophone_socket_dir_acl_desired \
          picrophone_socket_dir_acl_current \
          picrophone_socket_dir_acl_strip \
          picrophone_socket_dir_acl_apply \
          picrophone_socket_dir_acl_conflict \
          prepare_picrophone_socket_dir
        do
          awk -v name="$fn" 'index($0, name "()") == 1 { infn = 1 } infn { print } infn && /^}/ { exit }' \
            "$launcher" > "$work/acl/$fn.sh"
          [ -s "$work/acl/$fn.sh" ] || fail "start-agent.sh no longer defines $fn"
          . "$work/acl/$fn.sh"
        done
        grep -Fq '/bin/ls -lde' "$work/acl/picrophone_socket_dir_acl_list.sh" ||
          fail "ACL inspection no longer uses /bin/ls -lde (GNU ls has no ACL view in that format)"
        grep -Fq '/bin/chmod' "$work/acl/picrophone_socket_dir_acl.sh" ||
          fail "ACL mutation no longer uses /bin/chmod (GNU chmod has no -a/+a)"
        grep -Fq 'sudo -u pi' "$work/acl/picrophone_socket_dir_acl.sh" ||
          fail "ACL mutation no longer runs as 'pi' -- the directory's owner is the only identity that can rewrite its ACL without root"

        picrophone_socket_dir_acl_list() {
          awk '{ printf " %d: %s\n", NR - 1, $0 }' "$acl_file"
        }
        picrophone_socket_dir_acl() {
          printf '%s %s\n' "$1" "$2" >> "$acl_ops"
          case "$1" in
          "+a")
            printf '%s\n' "$2" >> "$acl_file"
            ;;
          "-a#")
            awk -v drop="$2" 'NR - 1 != drop' "$acl_file" > "$acl_file.new"
            mv "$acl_file.new" "$acl_file"
            ;;
          *)
            fail "unexpected ACL operation: $1 $2"
            ;;
          esac
        }
        sudo() {
          while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
          if [ "$1" = "test" ] && [ "$2" = "-O" ] && [ "''${foreign:-0}" = "1" ]; then
            return 1
          fi
          "$@"
        }
        reset_acl() {
          printf '%s\n' "$@" > "$acl_file"
          : > "$acl_ops"
        }
        invoker_entries() {
          grep -Fc "user:$invoker " "$acl_file" || true
        }

        reset_acl "user:pi allow read" "group:staff deny delete"
        prepare_picrophone_socket_dir "$work/sock" 1 ||
          fail "preparing the socket directory for a voice launch failed"
        [ "$(invoker_entries)" = 2 ] ||
          fail "the voice launch left $(invoker_entries) entry/entries for $invoker, expected exactly 2"
        grep -Fxq "user:$invoker allow search" "$acl_file" ||
          fail "the invoking user's 'allow search' entry on the socket directory is missing"
        grep -Fxq "user:$invoker allow write,file_inherit,only_inherit" "$acl_file" ||
          fail "the invoking user's 'allow write,file_inherit,only_inherit' entry is missing"
        grep -Fxq "user:pi allow read" "$acl_file" || fail "an unrelated entry for pi was dropped"
        grep -Fxq "group:staff deny delete" "$acl_file" || fail "an unrelated deny entry was dropped"
        [ "$(stat -c '%a' "$work/sock")" = 700 ] || fail "the socket directory is no longer mode 0700"

        : > "$acl_ops"
        prepare_picrophone_socket_dir "$work/sock" 1 ||
          fail "a second voice launch over an already-granted directory failed"
        if [ -s "$acl_ops" ]; then
          fail "a repeat voice launch re-applied ACL changes: $(cat "$acl_ops")"
        fi
        [ "$(invoker_entries)" = 2 ] ||
          fail "a repeat voice launch duplicated the invoking user's entries ($(invoker_entries))"

        reset_acl "user:pi allow read" "user:$invoker allow read,write,file_inherit"
        prepare_picrophone_socket_dir "$work/sock" 1 ||
          fail "replacing a stale entry for the invoking user failed"
        [ "$(invoker_entries)" = 2 ] ||
          fail "a stale entry for $invoker survived alongside the approved ones ($(invoker_entries) entries)"
        grep -Fxq "user:$invoker allow search" "$acl_file" ||
          fail "the stale entry's replacement is missing 'allow search'"
        grep -Fxq "user:$invoker allow write,file_inherit,only_inherit" "$acl_file" ||
          fail "the stale entry's replacement is missing the inheriting write"
        if grep -Fq 'allow read,write,file_inherit' "$acl_file"; then
          fail "the stale wider entry for $invoker is still present"
        fi

        : > "$acl_ops"
        prepare_picrophone_socket_dir "$work/sock" 0 ||
          fail "a launch without --voice failed on a granted directory"
        if [ -s "$acl_ops" ]; then
          fail "a non-voice launch touched the socket directory's ACLs: $(cat "$acl_ops")"
        fi
        [ "$(invoker_entries)" = 2 ] ||
          fail "a non-voice launch changed the invoking user's entries ($(invoker_entries))"
        rm -rf "$work/plain"
        mkdir -p "$work/plain"
        : > "$acl_file"
        : > "$acl_ops"
        prepare_picrophone_socket_dir "$work/plain" 0 ||
          fail "a launch without --voice failed on a fresh directory"
        if [ -s "$acl_ops" ] || [ -s "$acl_file" ]; then
          fail "a non-voice launch invented ACL entries: $(cat "$acl_ops")"
        fi

        for unsafe in \
          "user:everyone allow read,search" \
          "user:everyone allow write,file_inherit,only_inherit" \
          "group:staff allow add_file,add_subdirectory"
        do
          reset_acl "user:pi allow read" "$unsafe"
          before="$(cat "$acl_file")"
          if prepare_picrophone_socket_dir "$work/sock" 1 2>"$work/acl/err"; then
            fail "a voice launch accepted an unsafe entry ('$unsafe')"
          fi
          grep -Fq -- "$unsafe" "$work/acl/err" ||
            fail "the refusal does not quote the offending entry ('$unsafe'): $(cat "$work/acl/err")"
          [ "$(cat "$acl_file")" = "$before" ] ||
            fail "an unsafe entry ('$unsafe') was modified instead of refused"
          if [ -s "$acl_ops" ]; then
            fail "an unsafe entry ('$unsafe') was chmod'd instead of refused: $(cat "$acl_ops")"
          fi
          reset_acl "user:pi allow read" "$unsafe"
          prepare_picrophone_socket_dir "$work/sock" 0 2>/dev/null ||
            fail "a launch without --voice stopped on an unsafe entry ('$unsafe')"
          if [ -s "$acl_ops" ]; then
            fail "a non-voice launch chmod'd an unsafe entry ('$unsafe')"
          fi
        done

        reset_acl "user:everyone deny delete"
        prepare_picrophone_socket_dir "$work/sock" 1 ||
          fail "a deny entry for everyone was treated as an unsafe grant"
        grep -Fxq "user:everyone deny delete" "$acl_file" ||
          fail "the deny entry for everyone was dropped"
        [ "$(invoker_entries)" = 2 ] ||
          fail "the voice launch did not grant the two entries alongside a deny entry"

        before="$(cat "$acl_file")"
        if foreign=1 prepare_picrophone_socket_dir "$work/sock" 1 2>"$work/acl/err"; then
          fail "a voice launch accepted a socket directory that is not owned by 'pi'"
        fi
        grep -Fq "not owned by 'pi'" "$work/acl/err" ||
          fail "the refusal no longer explains that the directory is not owned by 'pi'"
        foreign=1 prepare_picrophone_socket_dir "$work/sock" 0 2>/dev/null ||
          fail "a launch without --voice stopped on a foreign-owned directory"
        [ "$(cat "$acl_file")" = "$before" ] ||
          fail "a foreign-owned socket directory had its ACLs changed"

        ln -s "$work/sock" "$work/sock-link"
        if prepare_picrophone_socket_dir "$work/sock-link" 1 2>"$work/acl/err"; then
          fail "a voice launch followed a symlinked socket directory"
        fi
        grep -Fq 'symlink' "$work/acl/err" ||
          fail "the symlink refusal does not say the path is a symlink"
        [ "$(cat "$acl_file")" = "$before" ] ||
          fail "a symlinked socket directory had its ACLs changed"

        [ "$(grep -Fc 'picrophone_socket_dir_acl_apply "' "$launcher")" = 1 ] ||
          fail "the ACL grant is applied from somewhere other than prepare_picrophone_socket_dir"
        for other in "$common" "$stop" "$shell"; do
          if grep -Fq 'PICROPHONE_SOCKET_DIR' "$other"; then
            fail "$(basename "$other") references PICROPHONE_SOCKET_DIR, so a shutdown path can reach the socket directory's ACLs"
          fi
        done
        grep -Fq 'prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR" "$VOICE_FLAG"' "$launcher" ||
          fail "the socket directory is no longer prepared with this launch's --voice state, so a non-voice launch could grant (or remove) the entries"
        grep -A2 -F 'prepare_picrophone_socket_dir "$PICROPHONE_SOCKET_DIR" "$VOICE_FLAG"' "$launcher" |
          grep -Fq 'exit 1' ||
          fail "the launcher no longer stops when a voice launch cannot prepare the socket directory safely"

        touch $out
      '';
}
