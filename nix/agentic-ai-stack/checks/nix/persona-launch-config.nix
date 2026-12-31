{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

{
  persona-launch-config =
    pkgs.runCommand "persona-launch-config-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.jq
        ];
        libCommon = ../../scripts/lib-common.sh;
        libs = ../../scripts/libs;
        personasTree = ../../personas;
        genKubeconfig = ../../scripts/gen-kubeconfig.sh;
      }
      ''
        set -eu

        fail() {
          echo "persona-launch-config-check FAIL: $*" >&2
          exit 1
        }

        expect() { # expect LABEL WANT ACTUAL
          [ "$3" = "$2" ] || fail "$1: got '$3', expected '$2'"
        }

        work="$PWD/work"
        stack="$work/stack-copy"
        personas="$stack/personas"
        mkdir -p "$personas/shared" "$personas/work/agent" "$personas/dm/agent" "$stack/scripts"
        cp "$libCommon" "$stack/scripts/lib-common.sh"
        cp -R "$libs" "$stack/scripts/libs"
        printf '{}\n' > "$personas/shared/common.base.json"
        printf '{}\n' > "$personas/shared/web-search.json"
        for persona in work dm; do
          printf '{}\n' > "$personas/$persona/profile.base.json"
        done
        printf '# personas\n' > "$personas/README.md"

        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        . "$stack/scripts/lib-common.sh"

        expect "work launch config" "$personas/work/launch.json" "$(persona_launch_file_for work)"
        expect "dm launch config" "$personas/dm/launch.json" "$(persona_launch_file_for dm)"
        expect "launch settings basename" "launch.json" "$PERSONA_LAUNCH_BASENAME"

        expect "absent launch config is valid" "" "$(persona_launch_problem no-such-persona)"

        for persona in work dm; do
          cat "$personasTree/$persona/launch.json" > "$personas/$persona/launch.json"
          expect "$persona launch config is valid" "" "$(persona_launch_problem "$persona")"
        done

        expect "work adds the monorepo and kubeconfig dir" "yes" "$(
          jq -r '
            .flags[0:4]
            | if . == ["--add", "''${PERSONAL_MONOREPO_LOCATION}", "--add", "''${PI_SANDBOX__KUBECONFIG_DIR}"]
              then "yes" else "no" end
          ' "$personas/work/launch.json"
        )"
        expect "work passes the kubeconfig path" "yes" "$(
          jq -r '
            .flags[4:6]
            | if . == ["--secret", "KUBECONFIG=''${PI_SANDBOX__KUBECONFIG_DIR}/agent-kubeconfig.yaml"]
              then "yes" else "no" end
          ' "$personas/work/launch.json"
        )"
        expect "work shares one kubeconfig dir for both entries" "yes" "$(
          jq -r '
            .flags as $f
            | if ($f[5] | startswith("KUBECONFIG=" + $f[3] + "/")) then "yes" else "no" end
          ' "$personas/work/launch.json"
        )"
        expect "work secret names and sources" "GITHUB_TOKEN:keepass,EXA_API_KEY:keepass,LLAMA_API_KEY:cat" "$(
          jq -r '[.secrets[] | .name + ":" + .source] | join(",")' "$personas/work/launch.json"
        )"
        expect "work github keepass entry" "Internet/Github PI_GITHUB_TOKEN" "$(
          jq -r '[.secrets[] | select(.name == "GITHUB_TOKEN")][0] | (.args | join(" "))' "$personas/work/launch.json" \
            | awk '{ if ($0 == "--secret-path Internet/Github --key-name PI_GITHUB_TOKEN") print "Internet/Github PI_GITHUB_TOKEN"; else print $0 }'
        )"

        expect "dm campaign default" "yes" "$(
          jq -r '
            if .workdir == {"path": "''${HOME}/Documents/Campaigns", "create": true} and (has("flags") | not)
            then "yes" else "no" end
          ' "$personas/dm/launch.json"
        )"
        expect "dm has no kubeconfig delivery" "yes" "$(
          jq -r 'if (([.secrets[].name] + [(.flags // [])[]]) | join(" ") | test("KUBECONFIG")) then "no" else "yes" end' "$personas/dm/launch.json"
        )"
        expect "dm has no kubeconfig dir placeholder" "yes" "$(
          jq -r 'if (tostring | test("PI_SANDBOX__KUBECONFIG_DIR")) then "no" else "yes" end' "$personas/dm/launch.json"
        )"

        export HOME="$work/home"
        mkdir -p "$HOME"

        expect "gen-kubeconfig keeps its kubeconfig dir override" "yes" "$(
          if grep -Fq -- 'OUT_DIR="''${PI_SANDBOX__KUBECONFIG_DIR:-$HOME/.config/pi-sandbox/kubeconfigs}"' "$genKubeconfig"; then
            echo yes
          else
            echo no
          fi
        )"
        kubeconfig_dir_default="$HOME/.config/pi-sandbox/kubeconfigs"
        expect "expand the kubeconfig dir placeholder, unset" "KUBECONFIG=$kubeconfig_dir_default/agent-kubeconfig.yaml" "$(
          unset PI_SANDBOX__KUBECONFIG_DIR
          launch_config_expand 'KUBECONFIG=''${PI_SANDBOX__KUBECONFIG_DIR}/agent-kubeconfig.yaml' "test"
        )"
        expect "expand the kubeconfig dir placeholder, empty" "KUBECONFIG=$kubeconfig_dir_default/agent-kubeconfig.yaml" "$(
          PI_SANDBOX__KUBECONFIG_DIR="" launch_config_expand 'KUBECONFIG=''${PI_SANDBOX__KUBECONFIG_DIR}/agent-kubeconfig.yaml' "test"
        )"
        expect "expand the kubeconfig dir placeholder, custom" "KUBECONFIG=/srv/kc/agent-kubeconfig.yaml" "$(
          PI_SANDBOX__KUBECONFIG_DIR="/srv/kc" launch_config_expand 'KUBECONFIG=''${PI_SANDBOX__KUBECONFIG_DIR}/agent-kubeconfig.yaml' "test"
        )"
        expect "expand the kubeconfig dir placeholder, path with spaces" "KUBECONFIG=$work/kube configs" "$(
          PI_SANDBOX__KUBECONFIG_DIR="$work/kube configs" launch_config_expand 'KUBECONFIG=''${PI_SANDBOX__KUBECONFIG_DIR}' "test"
        )"
        expect "expand alongside the other placeholders" "A=$HOME/mono:$kubeconfig_dir_default" "$(
          unset PI_SANDBOX__KUBECONFIG_DIR
          launch_config_expand 'A=''${HOME}/mono:''${PI_SANDBOX__KUBECONFIG_DIR}' "test"
        )"
        set +e
        expand_err="$(PI_SANDBOX__KUBECONFIG_DIR="/srv/kc" launch_config_expand 'KUBECONFIG=''${KUBECONFIG_DIR}/x' "test" 2>&1)"
        expand_status=$?
        set -e
        [ "$expand_status" -ne 0 ] ||
          fail "an unsupported placeholder alongside a supported one was expanded: $expand_err"
        case "$expand_err" in
        *"uses an unsupported placeholder"*) ;;
        *) fail "the unsupported placeholder refusal does not say so: $expand_err" ;;
        esac

        refuse() { # refuse LABEL CONTENT NEEDLE
          printf '%s\n' "$2" > "$personas/dm/launch.json"
          problem="$(persona_launch_problem dm)"
          if [ -z "$problem" ]; then
            fail "$1: launch settings accepted that must be refused: $2"
          fi
          case "$problem" in
          *"$3"*) ;;
          *) fail "$1: the refusal of '$2' does not say '$3': $problem" ;;
          esac
        }
        refuse "unknown field" '{"wat": 1}' 'unknown field'
        refuse "flags not an array" '{"flags": "--add x"}' 'flags must be an array'
        refuse "non-string flag" '{"flags": [1]}' 'flags must be an array of strings'
        refuse "flag with a newline" '{"flags": ["--add\nx"]}' 'flags must not contain newlines'
        refuse "secrets not an array" '{"secrets": {}}' 'secrets must be an array'
        refuse "secret entry not an object" '{"secrets": [[]]}' 'secrets must be an array of objects'
        refuse "secret without a name" '{"secrets": [{"source": "keepass", "args": []}]}' 'name'
        refuse "bad secret name" '{"secrets": [{"name": "1BAD", "source": "keepass", "args": []}]}' 'secret name must be a valid environment variable name'
        refuse "secret without a source" '{"secrets": [{"name": "X", "args": []}]}' 'source'
        refuse "unknown source" '{"secrets": [{"name": "X", "source": "wget", "args": []}]}' 'secret source must be "keepass" or "cat"'
        refuse "secret without args" '{"secrets": [{"name": "X", "source": "keepass"}]}' 'args'
        refuse "non-string arg" '{"secrets": [{"name": "X", "source": "keepass", "args": [null]}]}' 'secret args must be an array of strings'
        refuse "unknown secret field" '{"secrets": [{"name": "X", "source": "keepass", "args": [], "exec": "/bin/sh"}]}' 'unknown field'
        refuse "duplicate secret names" '{"secrets": [{"name": "X", "source": "keepass", "args": []}, {"name": "X", "source": "cat", "args": []}]}' 'duplicate secret name'
        refuse "workdir not an object" '{"workdir": "a/string"}' 'workdir must be an object'
        refuse "workdir unknown field" '{"workdir": {"path": "/tmp/x", "create": true, "mode": "0755"}}' 'workdir has unknown field'
        refuse "workdir without a path" '{"workdir": {"create": true}}' 'workdir needs a string "path"'
        refuse "workdir non-boolean create" '{"workdir": {"path": "/tmp/x", "create": "yes"}}' 'workdir.create must be true or false'
        refuse "workdir path with a newline" '{"workdir": {"path": "/tmp/a\nb"}}' 'workdir.path must not contain newlines'
        refuse "valid secrets with a broken workdir" '{"secrets": [{"name": "X", "source": "keepass", "args": []}], "workdir": {"create": true}}' 'workdir needs a string "path"'
        refuse "broken secrets with a valid workdir" '{"secrets": [{"name": "X", "source": "wget", "args": []}], "workdir": {"path": "/tmp/x"}}' 'secret source must be "keepass" or "cat"'
        printf 'not json\n' > "$personas/dm/launch.json"
        if [ -z "$(persona_launch_problem dm)" ]; then
          fail "invalid JSON launch settings accepted"
        fi
        rm -f "$personas/dm/launch.json"
        printf '{}\n' > "$work/real-launch.json"
        ln -s "$work/real-launch.json" "$personas/dm/launch.json"
        case "$(persona_launch_problem dm)" in
        *symlink*) ;;
        *) fail "a symlinked launch settings file was followed or its refusal does not say so: $(persona_launch_problem dm)" ;;
        esac
        rm -f "$personas/dm/launch.json"
        mkdir -p "$personas/dm/launch.json"
        if [ -z "$(persona_launch_problem dm)" ]; then
          fail "a launch settings directory was accepted"
        fi
        rmdir "$personas/dm/launch.json"

        printf '%s\n' '{
          "flags": ["--add", "''${PERSONAL_MONOREPO_LOCATION}"],
          "secrets": [
            {"name": "A_TOKEN", "source": "keepass", "args": ["--secret-path", "Internet/X"]},
            {"name": "A_FILE", "source": "cat", "args": ["/run/agenix/x"]}
          ],
          "workdir": {"path": "''${HOME}/Sessions", "create": false}
        }' > "$personas/dm/launch.json"
        expect "a complete launch config is valid" "" "$(persona_launch_problem dm)"

        rm -f "$personas/dm/launch.json"
        touch "$out"
      '';
}
