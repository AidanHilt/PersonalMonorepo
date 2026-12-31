# The personas' launch settings schema (personas/<name>/launch.json, applied by
# the launcher's persona-launch library; see personas/README.md). This check
# validates the SHIPPED personas' launch settings through the personas library's
# persona_launch_problem -- the ONE copy of that schema, which the launcher also
# runs before it retrieves or creates anything -- and drives its refusal rules
# against fixture data. What the launcher DOES with a valid file is
# persona-launch-apply's business; this file owns the schema, so a schema change
# has to go through here.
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
        # The REAL persona tree, read at build time: the shipped launch settings
        # are pinned through these files, so a change to either persona's
        # launch behaviour has to go through this check.
        personasTree = ../../personas;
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

        # 1. The launch settings file is derived from the persona name, in one
        #    place, like every other persona path.
        expect "work launch config" "$personas/work/launch.json" "$(persona_launch_file_for work)"
        expect "dm launch config" "$personas/dm/launch.json" "$(persona_launch_file_for dm)"
        expect "launch settings basename" "launch.json" "$PERSONA_LAUNCH_BASENAME"

        # 2. A persona with NO launch settings file is valid: an absent file
        #    means no default flags, no default workdir and no configured
        #    secrets.
        expect "absent launch config is valid" "" "$(persona_launch_problem no-such-persona)"

        # 3. The shipped personas' launch settings validate, and carry exactly
        #    the launch contract each persona is documented to have. The read
        #    redirection (not cp) keeps the copy writable: store contents are
        #    mode 0444 and the refusal battery below rewrites these files.
        for persona in work dm; do
          cat "$personasTree/$persona/launch.json" > "$personas/$persona/launch.json"
          expect "$persona launch config is valid" "" "$(persona_launch_problem "$persona")"
        done

        #    work: the monorepo and kubeconfig directory adds, the KUBECONFIG
        #    path delivery (a path, never the kubeconfig contents), and the
        #    three retrieved secrets. Values are configurations, not secrets:
        #    a keepass path or entry name is not a credential.
        expect "work adds the monorepo and kubeconfig dir" "yes" "$(
          jq -r '
            .flags[0:4]
            | if . == ["--add", "''${PERSONAL_MONOREPO_LOCATION}", "--add", "''${HOME}/.config/pi-sandbox/kubeconfigs"]
              then "yes" else "no" end
          ' "$personas/work/launch.json"
        )"
        expect "work passes the kubeconfig path" "yes" "$(
          jq -r '
            .flags[4:6]
            | if . == ["--secret", "KUBECONFIG=''${HOME}/.config/pi-sandbox/kubeconfigs/agent-kubeconfig.yaml"]
              then "yes" else "no" end
          ' "$personas/work/launch.json"
        )"
        expect "work secret names and sources" "GITHUB_TOKEN:keepass,EXA_API_KEY:keepass,LLAMA_API_KEY:cat" "$(
          jq -r '[.secrets[] | .name + ":" + .source] | join(",")' "$personas/work/launch.json"
        )"
        expect "work github keepass entry" "Internet/Github PI_GITHUB_TOKEN" "$(
          jq -r '[.secrets[] | select(.name == "GITHUB_TOKEN")][0] | (.args | join(" "))' "$personas/work/launch.json" \
            | awk '{ if ($0 == "--secret-path Internet/Github --key-name PI_GITHUB_TOKEN") print "Internet/Github PI_GITHUB_TOKEN"; else print $0 }'
        )"

        #    dm: the campaign folder default with automatic creation, no
        #    default flags at all, and only the exa and llama secrets (no
        #    kubeconfig delivery -- that persona has no Kubernetes access).
        expect "dm campaign default" "yes" "$(
          jq -r '
            if .workdir == {"path": "''${HOME}/Documents/Campaigns", "create": true} and (has("flags") | not)
            then "yes" else "no" end
          ' "$personas/dm/launch.json"
        )"
        expect "dm has no kubeconfig delivery" "yes" "$(
          jq -r 'if (([.secrets[].name] + [(.flags // [])[]]) | join(" ") | test("KUBECONFIG")) then "no" else "yes" end' "$personas/dm/launch.json"
        )"

        # 4. The refusal rules: every malformed launch contract the launcher
        #    refuses before it retrieves anything, driven through the same
        #    validator. Each refusal names the rule it breaks.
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
        # `secrets` and `workdir` are validated INDEPENDENTLY: valid secrets
        # must not hide a broken workdir, nor the other way round.
        refuse "valid secrets with a broken workdir" '{"secrets": [{"name": "X", "source": "keepass", "args": []}], "workdir": {"create": true}}' 'workdir needs a string "path"'
        refuse "broken secrets with a valid workdir" '{"secrets": [{"name": "X", "source": "wget", "args": []}], "workdir": {"path": "/tmp/x"}}' 'secret source must be "keepass" or "cat"'
        printf 'not json\n' > "$personas/dm/launch.json"
        if [ -z "$(persona_launch_problem dm)" ]; then
          fail "invalid JSON launch settings accepted"
        fi
        #    A symlinked launch settings file is never followed.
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

        # 5. A valid full launch configuration passes, end to end -- the same
        #    two sections that are refused independently above, both correct.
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
