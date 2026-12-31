# `--profile` resolution end to end: the real launcher's --dry-run against a
# COPY of the stack tree, so a synthetic third persona can be discovered
# without adding one to the checkout. Every persona resolves its own profile
# file, config tree, agent dir and runtime settings from its name alone; there
# is no allow-list, so a new persona launches on the minimal defaults.
#
# persona-discovery owns what a persona IS and what its settings mean;
# launcher-checks owns the launcher's own wiring. This file owns the mapping
# from a name to everything a launch prepares.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  # The launcher's BUILD-TIME assembled text: the checkout copy carries
  # `#include` directives, so it is not runnable on its own (see flake.nix's
  # mkStackApp), and --dry-run below needs the assembled text.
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

        # A COPY of the stack tree under a name of this check's own choosing, so a
        # synthetic persona can be added: the launcher reads gen-profile.sh,
        # personas/ and the personas library from the stack instance its wrapper
        # exported.
        cp -R "$stack" "$work/stack-copy"
        stackcopy="$work/stack-copy"
        chmod -R u+w "$stackcopy"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        export PI_STACK_INSTANCE="$stackcopy"
        personas="$stackcopy/personas"

        # The shipped work/dm launch settings name host state a build sandbox
        # does not have, and persona-launch-apply owns what the launcher does
        # with a settings file; this check owns the name-to-path mapping.
        rm -f "$personas/work/launch.json" "$personas/dm/launch.json"

        # Stub tool paths: resolve_stack_bin only needs absolute, resolvable
        # paths, and --dry-run invokes none of them.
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

        # --dry-run still resolves the workdir's git author identity (the work
        # persona hard-fails without one), so the workdir is a repository that
        # carries it.
        git -C "$work/repo" init -q
        git -C "$work/repo" config user.name "Persona Mapping Check"
        git -C "$work/repo" config user.email "check@example.invalid"
        cd "$work/repo"

        # dry_run LABEL ARGS...: the launcher's whole --dry-run output.
        dry_run() {
          label="$1"
          shift
          bash "$launcher" --dry-run "$@" 2>&1 ||
            fail "$label: the launcher's --dry-run failed (see above)"
        }

        # A third persona with no runtime settings of its own: discovered, and
        # launched on the minimal defaults.
        mkdir -p "$personas/alpha/agent"
        cp "$personas/work/profile.base.json" "$personas/alpha/profile.base.json"
        printf '# alpha\n' > "$personas/alpha/agent/AGENTS.md"

        # 1. work resolves to its own profile file, config tree, agent dir (the
        #    standard agent-<persona> location) and runtime settings, with the
        #    shared base still installed under the same name beside the launch
        #    profile.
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
        # work's shipped settings, read from the copy of the tree this check was
        # built from: the settings a launch resolves are part of the launcher's
        # contract, so they are pinned rather than noted.
        printf '%s\n' "$work_out" | grep -Fq -- \
          "runtime settings:    $personas/work/runtime.json (present): gitIdentity=required go=true mediatedNix=true auth=local" ||
          fail "work --dry-run does not report work's runtime settings: $work_out"

        # 2. dm likewise, on its own settings.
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

        # 3. A discovered persona with NO settings file launches on the minimal
        #    defaults, with its own agent-<persona> dir: nothing infers it to be
        #    work or dm.
        alpha_out="$(dry_run "alpha" --profile alpha)"
        for needle in \
          "base profile:        $personas/alpha/profile.base.json" \
          "agent dir (PI_CODING_AGENT_DIR): /var/lib/pi/.pi/agent-alpha" \
          "runtime settings:    $personas/alpha/runtime.json (absent -- minimal defaults): gitIdentity=optional go=false mediatedNix=false auth=shared"
        do
          printf '%s\n' "$alpha_out" | grep -Fq -- "$needle" ||
            fail "alpha --dry-run does not report '$needle': $alpha_out"
        done

        # 4. Its own settings file changes exactly what it names (and nothing
        #    else): the reported resolution follows the file.
        printf '{\n  "go": true,\n  "auth": "local"\n}\n' > "$personas/alpha/runtime.json"
        alpha_go_out="$(dry_run "alpha with settings" --profile alpha)"
        printf '%s\n' "$alpha_go_out" | grep -Fq -- \
          "gitIdentity=optional go=true mediatedNix=false auth=local" ||
          fail "alpha --dry-run did not follow its runtime settings: $alpha_go_out"
        rm -f "$personas/alpha/runtime.json"

        # 5. Unusable runtime settings are refused before any grant or state
        #    change, naming the persona and its settings file.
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

        # 6. An unknown name is refused and names what WAS discovered.
        set +e
        unknown_out="$(bash "$launcher" --dry-run --profile nosuch 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "the launcher accepted an unknown persona name"
        case "$unknown_out" in
        *"Discovered personas:"*) ;;
        *) fail "the unknown-persona refusal does not list what was discovered: $unknown_out" ;;
        esac

        # 7. A malformed persona directory fails even a work launch, rather than
        #    being skipped into a silently narrower hierarchy.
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

        # 8. The shared base and both persona profiles are still wired to each
        #    other exactly as the checks above assume: the per-persona file
        #    extends the shared base BY NAME, and the shared base is what the
        #    launcher installs beside the launch profile.
        for persona in work dm; do
          grep -Fq '"pi-sandbox-common"' "$personas/$persona/profile.base.json" ||
            fail "$persona/profile.base.json no longer extends the shared base by name"
        done
        grep -Fq '"extends"' "$personas/shared/common.base.json" ||
          fail "the shared base no longer extends nono's built-in profile"

        touch $out
      '';
}
