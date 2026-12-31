# The persona hierarchy: discovery, validation, and the launch mapping.
#
# work-profile/dm-profile pin what each persona's RESOLVED nono profile is;
# profile-inheritance pins the shared-base split. Neither says anything about
# how a persona is FOUND. These two checks do: the first drives the personas
# library against a fixture hierarchy (discovery, name/path validation, the two
# existing persona mappings, a synthetic third persona that is recognised but
# refused), the second drives the real launcher's --dry-run against a COPY of the
# stack tree, so `--profile` resolution is exercised end to end without adding a
# persona to the checkout.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  # The launcher's BUILD-TIME assembled text: the checkout copy carries
  # `#include` directives, so it is not runnable on its own (see flake.nix's
  # mkStackApp), and the launch-mapping check below needs the assembled
  # `--dry-run` path.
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
  libCommon = ../../scripts/lib-common.sh;
  libs = ../../scripts/libs;
in
{
  # Discovery and validation, against a fixture hierarchy whose root is
  # $PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack/personas. Every case that
  # must be REFUSED is a case that could otherwise silently change which persona
  # a launch resolves to.
  persona-discovery =
    pkgs.runCommand "persona-discovery-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
        ];
        launcher = launcherText;
        inherit libCommon libs;
      }
      ''
        set -eu

        fail() {
          echo "persona-discovery-check FAIL: $*" >&2
          exit 1
        }

        expect() { # expect LABEL WANT ACTUAL
          [ "$3" = "$2" ] || fail "$1: got '$3', expected '$2'"
        }

        work="$PWD/work"
        stack="$work/mono/nix/agentic-ai-stack"
        personas="$stack/personas"
        mkdir -p "$personas/shared" "$personas/work/agent" "$personas/dm/agent" "$stack/scripts"
        # The library is sourced from a laid-out scripts tree: lib-common.sh
        # resolves its includes relative to its OWN directory, so the store copy
        # of it (a bare file) cannot find libs/.
        cp "$libCommon" "$stack/scripts/lib-common.sh"
        cp -R "$libs" "$stack/scripts/libs"
        printf '{}\n' > "$personas/shared/common.base.json"
        printf '{}\n' > "$personas/shared/web-search.json"
        for persona in work dm; do
          printf '{}\n' > "$personas/$persona/profile.base.json"
        done
        # A top-level FILE is not a persona (this directory's own README.md).
        printf '# personas\n' > "$personas/README.md"

        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        . "$stack/scripts/lib-common.sh"

        # 1. Discovery is a directory listing. The reserved shared directory and
        #    a ".*" scratch directory are not personas, and a plain file is not
        #    either.
        mkdir -p "$personas/.scratch/agent"
        expect "discovered personas" "$(printf 'dm\nwork')" "$(persona_discover)"
        if persona_discover | grep -q -x -e "$PERSONA_SHARED_NAME" -e .scratch; then
          fail "persona_discover enumerated the reserved shared directory or a .* scratch directory"
        fi
        rmdir "$personas/.scratch/agent" "$personas/.scratch"

        # 2. Paths are DERIVED from the persona name, not listed: a persona
        #    directory's own two entries, and the reserved directory's shared
        #    ones. COMMON_PROFILE comes from ONE place, so the launch-time copy
        #    and the `extends` name both personas carry cannot drift apart.
        expect "work profile" "$personas/work/profile.base.json" "$(persona_profile_for work)"
        expect "dm profile" "$personas/dm/profile.base.json" "$(persona_profile_for dm)"
        expect "work config tree" "$personas/work/agent" "$(persona_config_dir_for work)"
        expect "dm config tree" "$personas/dm/agent" "$(persona_config_dir_for dm)"
        expect "shared nono base" "$personas/shared/common.base.json" "$COMMON_PROFILE"
        expect "shared web-search config" "$personas/shared/web-search.json" "$CONFIG_WEB_SEARCH"
        expect "shared base name" "pi-sandbox-common" "$COMMON_PROFILE_NAME"

        # 3. The two existing personas keep their EXISTING agent dirs, so no
        #    deployed auth.json, session history or recorded profile-flag changes
        #    meaning: work stays at agent/, dm at agent-dm.
        expect "work agent dir" "/var/lib/pi/.pi/agent" "$(agent_dir_for work)"
        expect "dm agent dir" "/var/lib/pi/.pi/agent-dm" "$(agent_dir_for dm)"

        # 4. A third persona is DISCOVERED, and gets the agent-<persona> dir, but
        #    is refused as a launch target: its runtime behaviour is undefined and
        #    it is never inferred to be work or dm.
        mkdir -p "$personas/alpha/agent"
        printf '{}\n' > "$personas/alpha/profile.base.json"
        expect "discovered personas incl. alpha" "$(printf 'alpha\ndm\nwork')" "$(persona_discover)"
        expect "alpha agent dir" "/var/lib/pi/.pi/agent-alpha" "$(agent_dir_for alpha)"
        if persona_supported alpha; then
          fail "persona_supported accepts a persona with no defined runtime behaviour"
        fi
        set +e
        refusal="$(persona_require_supported alpha 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "persona_require_supported accepted the discovered persona alpha"
        case "$refusal" in
        *"alpha"*"was discovered"*) ;;
        *) fail "the refusal of a discovered-but-unsupported persona does not say it was discovered: $refusal" ;;
        esac
        case "$refusal" in
        *"$SUPPORTED_PERSONAS"*) ;;
        *) fail "the refusal does not name the personas that CAN launch ('$SUPPORTED_PERSONAS'): $refusal" ;;
        esac
        # The two defined personas stay launchable with a third one present.
        persona_require_supported work || fail "work stopped being launchable with a third persona present"
        persona_require_supported dm || fail "dm stopped being launchable with a third persona present"

        # 5. Unknown, reserved and malformed names are refused before any path is
        #    derived from them -- the pattern is what keeps a derived path inside
        #    $PERSONAS_DIR.
        for bad in nosuch "$PERSONA_SHARED_NAME" ../escape .. . -rf 'with space' Alpha alpha2 UPPER; do
          if persona_dir_for "$bad" >/dev/null 2>&1; then
            fail "persona_dir_for accepted '$bad' as a persona name"
          fi
        done
        set +e
        unknown="$(persona_require_supported nosuch 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "persona_require_supported accepted an unknown persona name"
        case "$unknown" in
        *"Discovered personas:"*alpha*) ;;
        *) fail "the unknown-persona error does not list what WAS discovered: $unknown" ;;
        esac

        # 6. A persona directory that cannot be used is a HARD error, never a
        #    silently skipped entry: profile file, agent directory and the
        #    persona directory itself all have to be real, and the name has to be
        #    a persona name.
        broken() { # broken LABEL NEEDLE
          set +e
          output="$(persona_discover 2>&1)"
          status=$?
          set -e
          [ "$status" -ne 0 ] || fail "$1: persona_discover enumerated a broken persona instead of failing"
          case "$output" in
          *"$2"*) ;;
          *) fail "$1: the error does not name '$2': $output" ;;
          esac
        }

        mkdir -p "$personas/nofile/agent"
        broken "persona without a profile file" "nofile"
        rm -rf "$personas/nofile"

        mkdir -p "$personas/linkedprofile/agent"
        ln -s /etc/passwd "$personas/linkedprofile/profile.base.json"
        broken "persona whose profile is a symlink" "linkedprofile"
        rm -rf "$personas/linkedprofile"

        mkdir -p "$personas/linkedagent"
        printf '{}\n' > "$personas/linkedagent/profile.base.json"
        ln -s /etc "$personas/linkedagent/agent"
        broken "persona whose agent tree is a symlink" "linkedagent"
        rm -rf "$personas/linkedagent"

        mkdir -p "$personas/Bad_Name/agent"
        printf '{}\n' > "$personas/Bad_Name/profile.base.json"
        broken "persona directory whose name is not a persona name" "Bad_Name"
        rm -rf "$personas/Bad_Name"

        mkdir -p "$work/elsewhere/agent"
        printf '{}\n' > "$work/elsewhere/profile.base.json"
        ln -s "$work/elsewhere" "$personas/linkedpersona"
        broken "persona directory that is a symlink" "linkedpersona"
        rm -f "$personas/linkedpersona"

        # 7. The launcher has no per-persona case list left: the profile and the
        #    config tree come from the personas library, and no persona path is
        #    hardcoded anywhere in it.
        launcher=${launcherText}
        grep -Fq 'persona_require_supported "$PROFILE_FLAG"' "$launcher" ||
          fail "the launcher no longer gates --profile through persona_require_supported"
        grep -Fq 'BASE_PROFILE="$(persona_profile_for "$PROFILE_FLAG")"' "$launcher" ||
          fail "the launcher no longer derives the persona's nono profile from its name"
        grep -Fq 'CONFIG_AGENT_DIR="$(persona_config_dir_for "$PROFILE_FLAG")"' "$launcher" ||
          fail "the launcher no longer derives the persona's agent config tree from its name"
        if grep -Eq 'config/agent-dm|profiles/(work|dm|common)\.base\.json' "$launcher"; then
          fail "the launcher still hardcodes a persona path (profiles/*.base.json or config/agent*)"
        fi

        touch $out
      '';

  # `--profile` resolution end to end: the real launcher's --dry-run against a
  # COPY of the stack tree, so a synthetic third persona can be discovered without
  # adding one to the checkout. Both existing personas must resolve to exactly the
  # profile file, config tree and agent dir they always did.
  persona-launch-mapping =
    pkgs.runCommand "persona-launch-mapping-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.git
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
        mkdir -p "$work/home" "$work/tmp" "$work/bin" "$work/repo" "$work/mono/nix"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        # A stand-in monorepo carrying a COPY of the stack tree, so a synthetic
        # persona can be added: the launcher reads gen-profile.sh, personas/ and
        # the personas library from $PERSONAL_MONOREPO_LOCATION.
        cp -R "$stack" "$work/mono/nix/agentic-ai-stack"
        stackcopy="$work/mono/nix/agentic-ai-stack"
        chmod -R u+w "$stackcopy"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        personas="$stackcopy/personas"

        # Stub tool paths: resolve_stack_bin only needs absolute, resolvable
        # paths, and --dry-run invokes none of them.
        for tool in nono pi jq approval-helper voice-launch-helper; do
          printf '#!/bin/sh\nexit 1\n' > "$work/bin/$tool"
          chmod +x "$work/bin/$tool"
        done
        export PI_STACK_NONO_BIN="$work/bin/nono"
        export PI_STACK_PI_BIN="$work/bin/pi"
        export PI_STACK_JQ_BIN="$work/bin/jq"
        export PI_STACK_APPROVAL_HELPER_BIN="$work/bin/approval-helper"
        export PI_STACK_VOICE_LAUNCH_HELPER_BIN="$work/bin/voice-launch-helper"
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

        # A discovered persona whose runtime behaviour is NOT defined: recognised
        # for the whole run below, and refused as a launch target.
        mkdir -p "$personas/alpha/agent"
        cp "$personas/work/profile.base.json" "$personas/alpha/profile.base.json"
        printf '# alpha\n' > "$personas/alpha/agent/AGENTS.md"

        # 1. work keeps every path it had before the hierarchy existed: the same
        #    profile file (now under its persona directory), the same agent
        #    config tree and the same agent dir, and the shared base still
        #    installed under the same name beside the launch profile.
        work_out="$(dry_run "work" --profile work)"
        for needle in \
          "base profile:        $personas/work/profile.base.json" \
          "agent config tree:   $personas/work/agent" \
          "agent dir (PI_CODING_AGENT_DIR): /var/lib/pi/.pi/agent" \
          "extends the shared base $personas/shared/common.base.json" \
          "pi-sandbox-common.json beside the launch profile" \
          "personas discovered: alpha dm work"
        do
          printf '%s\n' "$work_out" | grep -Fq -- "$needle" ||
            fail "work --dry-run does not report '$needle': $work_out"
        done

        # 2. dm likewise: its own profile file, config tree and agent dir.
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

        # 3. A discovered-but-unsupported persona is refused clearly, before any
        #    grant: never launched as work or dm.
        set +e
        alpha_out="$(bash "$launcher" --dry-run --profile alpha 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "the launcher accepted a persona with no defined runtime behaviour (alpha)"
        case "$alpha_out" in
        *"alpha"*"was discovered"*) ;;
        *) fail "the alpha refusal does not say it was discovered: $alpha_out" ;;
        esac

        # 4. An unknown name is refused and names what WAS discovered.
        set +e
        unknown_out="$(bash "$launcher" --dry-run --profile nosuch 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "the launcher accepted an unknown persona name"
        case "$unknown_out" in
        *"Discovered personas:"*) ;;
        *) fail "the unknown-persona refusal does not list what was discovered: $unknown_out" ;;
        esac

        # 5. A malformed persona directory fails even a work launch, rather than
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

        # 6. The shared base and both persona profiles are still wired to each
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
