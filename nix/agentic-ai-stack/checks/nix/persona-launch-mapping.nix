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
in
{
  persona-launch-mapping =
    pkgs.runCommand "persona-launch-mapping-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.git
          pkgs.jq
        ];
        launcher = launcherText;
      }
      ''
        set -eu

        fail() {
          echo "persona-launch-mapping-check FAIL: $*" >&2
          exit 1
        }

        launcher=${launcherText}
        stack=${../..}
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp" "$work/bin" "$work/repo" "$work/mono"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        cp -R "$stack" "$work/stack-copy"
        stackcopy="$work/stack-copy"
        chmod -R u+w "$stackcopy"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        export PI_STACK_INSTANCE="$stackcopy"
        personas="$stackcopy/personas"

        rm -f "$personas/work/launch.json" "$personas/dm/launch.json"

        for tool in nono pi jq approval-helper voice-launch-helper keepass-retrieve-secret; do
          printf '#!/bin/sh\nexit 1\n' > "$work/bin/$tool"
          chmod +x "$work/bin/$tool"
        done
        export PI_STACK_NONO_BIN="$work/bin/nono"
        export PI_STACK_PI_BIN="$work/bin/pi"
        export PI_STACK_JQ_BIN="$work/bin/jq"
        export PI_STACK_APPROVAL_HELPER_BIN="$work/bin/approval-helper"
        export PI_STACK_VOICE_LAUNCH_HELPER_BIN="$work/bin/voice-launch-helper"
        export PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN="$work/bin/keepass-retrieve-secret"
        printf 'ca\n' > "$work/ca-bundle.pem"
        export PI_STACK_CA_BUNDLE="$work/ca-bundle.pem"

        git -C "$work/repo" init -q
        git -C "$work/repo" config user.name "Persona Mapping Check"
        git -C "$work/repo" config user.email "check@example.invalid"
        cd "$work/repo"

        dry_run() {
          label="$1"
          shift
          bash "$launcher" --dry-run "$@" 2>&1 ||
            fail "$label: the launcher's --dry-run failed (see above)"
        }

        mkdir -p "$personas/alpha/agent"
        cp "$personas/work/profile.base.json" "$personas/alpha/profile.base.json"
        printf '# alpha\n' > "$personas/alpha/agent/AGENTS.md"

        work_out="$(dry_run "work" --profile work)"
        for needle in \
          "base profile:        $personas/work/profile.base.json" \
          "agent config tree:   $personas/work/agent" \
          "agent dir (PI_CODING_AGENT_DIR): /var/lib/pi/.pi/agent-work" \
          "extends the shared base $personas/shared/common.base.json" \
          "pi-sandbox-common.json beside the launch profile" \
          "personas discovered: alpha dm work"
        do
          printf '%s\n' "$work_out" | grep -Fq -- "$needle" ||
            fail "work --dry-run does not report '$needle': $work_out"
        done
        printf '%s\n' "$work_out" | grep -Fq -- \
          "runtime settings:    $personas/work/runtime.json (present): gitIdentity=required go=true mediatedNix=true auth=local" ||
          fail "work --dry-run does not report work's runtime settings: $work_out"

        dm_out="$(dry_run "dm" --profile dm)"
        for needle in \
          "base profile:        $personas/dm/profile.base.json" \
          "agent config tree:   $personas/dm/agent" \
          "agent dir (PI_CODING_AGENT_DIR): /var/lib/pi/.pi/agent-dm" \
          "extends the shared base $personas/shared/common.base.json"
        do
          printf '%s\n' "$dm_out" | grep -Fq -- "$needle" ||
            fail "dm --dry-run does not report '$needle': $dm_out"
        done
        printf '%s\n' "$dm_out" | grep -Fq -- \
          "runtime settings:    $personas/dm/runtime.json (present): gitIdentity=optional go=false mediatedNix=false auth=shared" ||
          fail "dm --dry-run does not report dm's runtime settings: $dm_out"

        alpha_out="$(dry_run "alpha" --profile alpha)"
        for needle in \
          "base profile:        $personas/alpha/profile.base.json" \
          "agent dir (PI_CODING_AGENT_DIR): /var/lib/pi/.pi/agent-alpha" \
          "runtime settings:    $personas/alpha/runtime.json (absent -- minimal defaults): gitIdentity=optional go=false mediatedNix=false auth=shared"
        do
          printf '%s\n' "$alpha_out" | grep -Fq -- "$needle" ||
            fail "alpha --dry-run does not report '$needle': $alpha_out"
        done

        printf '{\n  "go": true,\n  "auth": "local"\n}\n' > "$personas/alpha/runtime.json"
        alpha_go_out="$(dry_run "alpha with settings" --profile alpha)"
        printf '%s\n' "$alpha_go_out" | grep -Fq -- \
          "gitIdentity=optional go=true mediatedNix=false auth=local" ||
          fail "alpha --dry-run did not follow its runtime settings: $alpha_go_out"
        rm -f "$personas/alpha/runtime.json"

        for bad in '{"go":"yes"}' '{"auth":"kerberos"}' '{"nope":true}' 'not-json'; do
          printf '%s\n' "$bad" > "$personas/alpha/runtime.json"
          set +e
          bad_out="$(bash "$launcher" --dry-run --profile alpha 2>&1)"
          status=$?
          set -e
          [ "$status" -ne 0 ] || fail "the launcher accepted unusable runtime settings: $bad"
          case "$bad_out" in
          *alpha*runtime.json*) ;;
          *) fail "the runtime-settings refusal does not name the persona and its file: $bad_out" ;;
          esac
        done
        rm -f "$personas/alpha/runtime.json"

        set +e
        unknown_out="$(bash "$launcher" --dry-run --profile nosuch 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "the launcher accepted an unknown persona name"
        case "$unknown_out" in
        *"Discovered personas:"*) ;;
        *) fail "the unknown-persona refusal does not list what was discovered: $unknown_out" ;;
        esac

        mkdir -p "$personas/9bad/agent"
        printf '{}\n' > "$personas/9bad/profile.base.json"
        set +e
        broken_out="$(bash "$launcher" --dry-run --profile work 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "a malformed persona directory did not fail a work launch"
        case "$broken_out" in
        *"9bad"*) ;;
        *) fail "the malformed-persona error does not name it: $broken_out" ;;
        esac
        rm -rf "$personas/9bad"

        for persona in work dm; do
          grep -Fq '"pi-sandbox-common"' "$personas/$persona/profile.base.json" ||
            fail "$persona/profile.base.json no longer extends the shared base by name"
        done
        grep -Fq '"extends"' "$personas/shared/common.base.json" ||
          fail "the shared base no longer extends nono's built-in profile"

        touch $out
      '';
}
