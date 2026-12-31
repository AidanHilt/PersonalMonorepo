{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  assemble =
    name: script:
    self.inputs.scripts.lib.assembleScript {
      inherit name;
      text = builtins.readFile script;
      customLibraryDir = ../../scripts/libs;
    };
  launcherText = pkgs.writeText "start-agent-assembled.sh" (
    assemble "start-agent" ../../scripts/start-agent.sh
  );
  launcherPrepareLib = ../../scripts/libs/launcher-prepare/lib.sh;
  personasLib = ../../scripts/libs/personas/lib.sh;
  personasTree = ../../personas;
in
{
  persona-shared-layer =
    pkgs.runCommand "persona-shared-layer-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.findutils
          pkgs.gawk
          pkgs.gnugrep
        ];
        launcher = launcherText;
        inherit launcherPrepareLib personasLib;
      }
      ''
        set -eu

        fail() {
          echo "persona-shared-layer-check FAIL: $*" >&2
          exit 1
        }

        launcher=${launcherText}
        work="$PWD/work"
        mkdir -p "$work/pi/.pi"
        export FIXED_PI_HOME="$work/pi/.pi"

        # shellcheck source=/dev/null
        . ${launcherPrepareLib}

        sudo() {
          while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
          "$@"
        }

        # The shared tree exists only when a shared file is really there.
        grep -Fq 'SHARED_AGENT_DIR="$SHARED_PERSONA_DIR/$PERSONA_AGENT_SUBDIR"' ${personasLib} ||
          fail "the personas library no longer derives SHARED_AGENT_DIR from the persona subdir constant"
        if grep -Fq 'personas/shared/agent' "$launcher"; then
          fail "the launcher hardcodes the shared agent config tree path instead of deriving it"
        fi
        awk '/^layer_agent_config_trees\(\)/,/^}/' ${launcherPrepareLib} > "$work/layer_fn.sh"
        [ -s "$work/layer_fn.sh" ] || fail "the launcher-prepare library no longer defines layer_agent_config_trees"
        grep -Fq 'if [ -d "$shared" ]' "$work/layer_fn.sh" ||
          fail "layer_agent_config_trees copies the shared tree without checking that it exists"
        grep -Fq 'chmod -R u+w "$dest"' "$work/layer_fn.sh" ||
          fail "layer_agent_config_trees does not restore owner write, so a read-only store source leaves the agent dir unwritable"
        [ "$(grep -c -F 'chmod -R u+w "$dest"' "$work/layer_fn.sh")" = 2 ] ||
          fail "layer_agent_config_trees must restore owner write after the shared layer and after the persona layer"

        shared="$work/shared/agent"
        mkdir -p "$shared/skills/shared-skill"
        printf '{"shared":true}\n' > "$shared/models.json"
        printf '{"defaultModel":"shared/default"}\n' > "$shared/settings.json"
        printf 'shared agents\n' > "$shared/AGENTS.md"
        printf 'shared skill\n' > "$shared/skills/shared-skill/SKILL.md"

        for persona in work dm alpha; do
          mkdir -p "$work/personas/$persona/agent"
          printf '# %s\n' "$persona" > "$work/personas/$persona/agent/AGENTS.md"
        done
        printf '{"defaultModel":"work/own"}\n' > "$work/personas/work/agent/settings.json"

        snapshot() { # snapshot DIR
          (
            cd "$1"
            find . -type f | sort | while IFS= read -r file; do
              printf '%s %s\n' "$file" "$(cksum < "$file")"
            done
          )
        }

        for persona in work dm alpha; do
          dest="$work/pi/.pi/agent-$persona"
          mkdir -p "$dest/agents" "$dest/sessions"
          printf 'session history\n' > "$dest/agents/IMPLEMENT.md"
          printf '{"history":1}\n' > "$dest/sessions/state.json"
          printf '{"own":"login"}\n' > "$dest/auth.json"
          chmod 600 "$dest/auth.json"

          layer_agent_config_trees "$shared" "$work/personas/$persona/agent" "$dest" ||
            fail "$persona: layering the shared tree ahead of the persona's own failed"

          [ "$(cat "$dest/models.json")" = '{"shared":true}' ] ||
            fail "$persona: a shared-only file did not reach the agent dir"
          [ "$(cat "$dest/skills/shared-skill/SKILL.md")" = 'shared skill' ] ||
            fail "$persona: a shared skill did not reach the agent dir"
          [ "$(cat "$dest/AGENTS.md")" = "# $persona" ] ||
            fail "$persona: the persona's file did not replace the shared one at the same path"
          [ "$(cat "$dest/agents/IMPLEMENT.md")" = 'session history' ] ||
            fail "$persona: layering overwrote existing state the shared and persona trees do not carry"
          [ "$(cat "$dest/sessions/state.json")" = '{"history":1}' ] ||
            fail "$persona: layering overwrote existing session state"
          [ "$(cat "$dest/auth.json")" = '{"own":"login"}' ] ||
            fail "$persona: layering overwrote an existing auth.json"
          [ "$(stat -c %a "$dest/auth.json")" = "600" ] ||
            fail "$persona: layering changed an existing auth.json's mode"
        done

        [ "$(cat "$work/pi/.pi/agent-work/settings.json")" = '{"defaultModel":"work/own"}' ] ||
          fail "the persona's own settings.json did not win over the shared one"
        for persona in dm alpha; do
          [ "$(cat "$work/pi/.pi/agent-$persona/settings.json")" = '{"defaultModel":"shared/default"}' ] ||
            fail "$persona: a persona without its own settings.json lost the shared one"
        done

        dest="$work/pi/.pi/agent-work"
        before="$(snapshot "$dest")"
        shared_before="$(snapshot "$shared")"
        source_before="$(snapshot "$work/personas/work/agent")"
        layer_agent_config_trees "$shared" "$work/personas/work/agent" "$dest" ||
          fail "a second launch over an existing agent dir failed"
        [ "$before" = "$(snapshot "$dest")" ] ||
          fail "a second launch changed the agent dir's contents, so relaunching is not idempotent"
        [ "$shared_before" = "$(snapshot "$shared")" ] ||
          fail "layering modified the shared source tree"
        [ "$source_before" = "$(snapshot "$work/personas/work/agent")" ] ||
          fail "layering modified the persona source tree"

        fresh="$work/pi/.pi/agent-fresh"
        layer_out="$(layer_agent_config_trees "$work/no-such-shared" "$work/personas/alpha/agent" "$fresh" 2>&1)" ||
          fail "a missing shared tree made layering fail: $layer_out"
        [ -z "$layer_out" ] ||
          fail "a missing shared tree produced diagnostics: $layer_out"
        [ "$(cat "$fresh/AGENTS.md")" = "# alpha" ] ||
          fail "a missing shared tree dropped the persona's own files"
        if [ -e "$fresh/models.json" ]; then
          fail "a missing shared tree still wrote a shared file into the agent dir"
        fi

        printf 'not a tree\n' > "$work/not-a-tree"
        file_dest="$work/pi/.pi/agent-not-a-tree"
        layer_agent_config_trees "$work/not-a-tree" "$work/personas/alpha/agent" "$file_dest" ||
          fail "a shared agent config path that is a file made layering fail"
        [ "$(cat "$file_dest/AGENTS.md")" = "# alpha" ] ||
          fail "a non-directory shared agent config path dropped the persona's own files"

        # A stack source tree in the Nix store is read-only, so every layer must
        # leave the agent dir writable for the next one.
        store_like="$work/store-like"
        mkdir -p "$store_like/shared/skills/store-skill" "$store_like/alpha"
        printf '{"shared":true}\n' > "$store_like/shared/models.json"
        printf 'store skill\n' > "$store_like/shared/skills/store-skill/SKILL.md"
        printf '# store alpha\n' > "$store_like/alpha/AGENTS.md"
        chmod -R a-w "$store_like"
        store_dest="$work/pi/.pi/agent-store-like"
        layer_agent_config_trees "$store_like/shared" "$store_like/alpha" "$store_dest" ||
          fail "a read-only (store-like) source tree made the persona layer fail"
        [ "$(cat "$store_dest/models.json")" = '{"shared":true}' ] ||
          fail "a read-only shared layer did not reach the agent dir"
        [ "$(cat "$store_dest/skills/store-skill/SKILL.md")" = 'store skill' ] ||
          fail "a read-only shared subdirectory did not reach the agent dir"
        [ "$(cat "$store_dest/AGENTS.md")" = '# store alpha' ] ||
          fail "the persona layer did not land over a read-only shared layer"
        [ -w "$store_dest" ] ||
          fail "layering left the agent dir unwritable, so pi and the next launch cannot write there"
        chmod -R u+w "$store_like"

        layer_line="$(grep -n -F 'layer_agent_config_trees "$SHARED_AGENT_DIR" "$CONFIG_AGENT_DIR" "$AGENT_DIR"' "$launcher" | cut -d: -f1)"
        skills_line="$(grep -n -F 'seed_bundle_as_pi "$EXTRA_SKILLS_PATH"' "$launcher" | cut -d: -f1)"
        auth_line="$(grep -n -F 'seed_shared_auth_link "$AGENT_DIR"' "$launcher" | cut -d: -f1)"
        [ -n "$layer_line" ] && [ -n "$skills_line" ] && [ -n "$auth_line" ] ||
          fail "the launcher no longer layers the shared tree, seeds the bundles or links the shared auth store"
        [ "$layer_line" -gt "$skills_line" ] && [ "$layer_line" -lt "$auth_line" ] ||
          fail "the agent config trees are no longer layered after the bundle seeding and before the shared-auth link"
        calls="$(grep -c -F 'layer_agent_config_trees "' "$launcher" || true)"
        [ "$calls" = 1 ] ||
          fail "the launcher layers agent config trees from $calls place(s), expected one call site"

        touch $out
      '';

  persona-shared-models =
    pkgs.runCommand "persona-shared-models-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.diffutils
          pkgs.findutils
          pkgs.gnugrep
          pkgs.jq
        ];
        inherit launcherPrepareLib;
        personas = personasTree;
      }
      ''
        set -eu

        fail() {
          echo "persona-shared-models-check FAIL: $*" >&2
          exit 1
        }

        shared="$personas/shared/agent/models.json"
        work="$PWD/work"
        mkdir -p "$work"

        [ -f "$shared" ] ||
          fail "personas/shared/agent/models.json is missing, so no persona receives a model catalogue"

        jq -e '
          .providers["bbd-local"] as $p
          | $p.name == "Big Boi Desktop (llama.cpp)"
            and $p.baseUrl == "http://big-boi-desktop.lan:8010/v1"
            and $p.api == "openai-completions"
            and $p.apiKey == "$LLAMA_API_KEY"
            and ($p.models | map(.id)) == ["qwen3.5-35b-a3b"]
        ' "$shared" >/dev/null ||
          fail "personas/shared/agent/models.json no longer declares the bbd-local provider the personas shipped"

        found="$(find "$personas" -name models.json | sort)"
        expected="$shared"
        [ "$found" = "$expected" ] ||
          fail "personas/ ships model catalogues at:
        $found
        --- expected only: ---
        $expected"

        # shellcheck source=/dev/null
        . ${launcherPrepareLib}
        sudo() {
          while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
          "$@"
        }

        for persona in work dm; do
          dest="$work/agent-$persona"
          mkdir -p "$dest"
          layer_agent_config_trees "$personas/shared/agent" "$personas/$persona/agent" "$dest" ||
            fail "$persona: layering the shared agent config tree ahead of the persona's own failed"
          cmp -s "$dest/models.json" "$shared" ||
            fail "$persona: the model catalogue in the agent dir is not personas/shared/agent/models.json
        $(diff -u "$shared" "$dest/models.json" || true)"
        done

        touch $out
      '';
}
