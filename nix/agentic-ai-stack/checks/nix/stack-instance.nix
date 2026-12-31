# The selected stack instance: the ONE source tree a launch reads from.
#
# Every other check drives a single stack tree and takes the instance for
# granted. This module owns the resolution itself: a monorepo that ALSO holds two
# other copies of this stack -- one under the name this stack used to hard-code,
# one under a second name, each carrying a persona of its own -- plus a read-only
# copy of the selected tree standing in for the store copy a flake reference
# builds the apps from. A launch must read the instance and nothing else, from
# any working directory, and the source-side aggregator must agree.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  # The BUILD-TIME assembled text of the scripts under test: the checkout copies
  # carry `#include` directives, so they are not runnable on their own (see
  # flake.nix's mkStackApp), and --dry-run below needs the assembled text.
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
  shellText = pkgs.writeText "shell-assembled.sh" (assemble "shell" ../../scripts/shell.sh);
  launcherDetachedLib = ../../scripts/libs/launcher-detached/lib.sh;
  libsDir = ../../scripts/libs;
  commonLib = ../../scripts/lib-common.sh;
in
{
  # A launch resolves its personas, its profile composition and its bundle
  # references from the instance its app wrapper exported, never from the
  # repository it happens to be checked out in. The foreground launcher and the
  # shell wrapper are driven for real through --dry-run, from a working directory
  # outside every stack copy.
  stack-instance-launch =
    pkgs.runCommand "stack-instance-launch-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.findutils
          pkgs.git
          pkgs.gnugrep
          pkgs.jq
        ];
      }
      ''
        set -eu

        fail() {
          echo "stack-instance-launch-check FAIL: $*" >&2
          exit 1
        }

        launcher=${launcherText}
        shell=${shellText}
        stack=${../..}
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp" "$work/bin" "$work/mono/nix" "$work/elsewhere"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        export PI_STACK_SESSIONS_ROOT="$work/sessions"
        mkdir -p "$PI_STACK_SESSIONS_ROOT"

        # Stub tool paths: resolve_stack_bin only needs absolute, resolvable
        # paths, and --dry-run invokes none of them.
        for tool in nono pi jq approval-helper voice-launch-helper bash keepass-retrieve-secret; do
          printf '#!/bin/sh\nexit 1\n' >"$work/bin/$tool"
          chmod +x "$work/bin/$tool"
        done
        export PI_STACK_NONO_BIN="$work/bin/nono"
        export PI_STACK_PI_BIN="$work/bin/pi"
        export PI_STACK_JQ_BIN="$work/bin/jq"
        export PI_STACK_APPROVAL_HELPER_BIN="$work/bin/approval-helper"
        export PI_STACK_VOICE_LAUNCH_HELPER_BIN="$work/bin/voice-launch-helper"
        export PI_STACK_BASH_BIN="$work/bin/bash"
        export PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN="$work/bin/keepass-retrieve-secret"
        printf 'ca\n' >"$work/ca-bundle.pem"
        export PI_STACK_CA_BUNDLE="$work/ca-bundle.pem"

        # add_persona STACK NAME: give STACK a persona NAME that no other copy
        # has, so reading the wrong copy is visible in a launch's own report.
        add_persona() {
          mkdir -p "$1/personas/$2/agent"
          cp "$stack/personas/work/profile.base.json" "$1/personas/$2/profile.base.json"
          printf '# %s\n' "$2" >"$1/personas/$2/agent/AGENTS.md"
        }

        # strip_launch_settings STACK: drop the shipped work/dm launch settings
        # from a copy, so every copy here stays interchangeable. They name host
        # state a build sandbox does not have, and persona-launch-apply owns
        # what the launcher does with a settings file.
        strip_launch_settings() {
          rm -f "$1/personas/work/launch.json" "$1/personas/dm/launch.json"
        }

        # Two copies in the one place a directory-name guess or a flake.nix search
        # would look: the name this stack used to hard-code, and a second name.
        # Both are byte-identical to the instance apart from their own persona.
        for decoy in agentic-ai-stack:legacy-decoy second-stack:neighbour-decoy; do
          cp -R "$stack" "$work/mono/nix/''${decoy%%:*}"
          chmod -R u+w "$work/mono/nix/''${decoy%%:*}"
          strip_launch_settings "$work/mono/nix/''${decoy%%:*}"
          add_persona "$work/mono/nix/''${decoy%%:*}" "''${decoy#*:}"
        done

        # The selected instance: this flake's own source tree, READ-ONLY -- what a
        # flake reference hands the apps.
        instance="$work/instance"
        cp -R "$stack" "$instance"
        chmod -R u+w "$instance"
        strip_launch_settings "$instance"
        chmod -R a-w "$instance"
        export PI_STACK_INSTANCE="$instance"

        # --dry-run still resolves the workdir's git author identity (the work
        # persona hard-fails without one), so the working directory -- outside
        # every copy -- is a repository that carries it.
        git -C "$work/elsewhere" init -q
        git -C "$work/elsewhere" config user.name "Stack Instance Check"
        git -C "$work/elsewhere" config user.email "check@example.invalid"
        cd "$work/elsewhere"

        # launch_dry_run ARGS...: the launcher's --dry-run output, which has to
        # succeed. dry_out, not out: $out is this runCommand's own output path.
        launch_dry_run() {
          local dry_out status
          set +e
          dry_out="$(bash "$launcher" --dry-run "$@" 2>&1)"
          status=$?
          set -e
          [ "$status" -eq 0 ] || fail "the launcher's --dry-run failed (exit $status): $dry_out"
          printf '%s\n' "$dry_out"
        }

        # Nothing may write into a copy a launch did not select.
        touch "$work/stamp"

        # 1. The read-only instance is the source tree: personas, profile file and
        #    agent config tree all come from it, and from no other copy.
        dry_out="$(launch_dry_run --profile work)"
        grep -Fq -- "  stack source:        $instance (" <<<"$dry_out" ||
          fail "the launch did not resolve its source from the selected instance: $dry_out"
        for needle in \
          "base profile:        $instance/personas/work/profile.base.json" \
          "agent config tree:   $instance/personas/work/agent" \
          "personas discovered: dm work " \
          "extends the shared base $instance/personas/shared/common.base.json"
        do
          grep -Fq -- "$needle" <<<"$dry_out" ||
            fail "the work --dry-run does not report '$needle': $dry_out"
        done
        for decoy_persona in legacy-decoy neighbour-decoy; do
          if grep -Fq -- "$decoy_persona" <<<"$dry_out"; then
            fail "the launch discovered '$decoy_persona', a persona of a stack it did not select: $dry_out"
          fi
        done

        # 2. The shell wrapper resolves the same tree: its shared nono base has to
        #    be the instance's, or a shell would run a profile that extends a
        #    different stack's base.
        mkdir -p "$PI_STACK_SESSIONS_ROOT/instance-run"
        set +e
        dry_out="$(bash "$shell" --dry-run instance-run 2>&1)"
        status=$?
        set -e
        [ "$status" -eq 0 ] || fail "shell.sh --dry-run failed (exit $status): $dry_out"
        grep -Fq -- "shared base:   $instance/personas/shared/common.base.json" <<<"$dry_out" ||
          fail "shell.sh did not resolve its runtime resources from the selected instance: $dry_out"

        # 3. No script names a stack directory, and every runtime resource is
        #    STACK_DIR-relative -- which is the only way any of this works under a
        #    different name. The bundle builds go through build_stack_bundle (see
        #    the stack-bundle-reference check for the reference they carry).
        for needle in \
          'GEN_PROFILE_SH="$STACK_DIR/scripts/gen-profile.sh"' \
          'EXTRA_EXT_PATH="$(build_stack_bundle pi-extra-extensions)"' \
          'EXTRA_SKILLS_PATH="$(build_stack_bundle pi-extra-skills)"'
        do
          grep -Fq -- "$needle" "$launcher" ||
            fail "the launcher no longer takes '$needle' from the stack's source tree"
        done
        for script in "$launcher" "$shell"; do
          if grep -Fq -- 'nix/agentic-ai-stack' "$script"; then
            fail "$(basename "$script") still names a stack directory inside the repository"
          fi
        done

        # 4. None of it touched a stack it did not select.
        for decoy in "$work/mono/nix/agentic-ai-stack" "$work/mono/nix/second-stack"; do
          new_files="$(find "$decoy" -newer "$work/stamp" -print)"
          [ -z "$new_files" ] ||
            fail "the launch wrote into the stack it did not select: $new_files"
        done

        touch $out
      '';

  # --detached: the launcher generates a supervisor (run as `pi`) and a wrapper
  # (run as the invoking user) into the per-session state dir, and the wrapper
  # sources lib-common.sh in ITS OWN process. Both halves have to stay on the
  # selected instance.
  stack-instance-detached =
    pkgs.runCommand "stack-instance-detached-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
        ];
        inherit launcherDetachedLib;
      }
      ''
        set -eu

        fail() {
          echo "stack-instance-detached-check FAIL: $*" >&2
          exit 1
        }

        stack=${../..}
        work="$PWD/work"
        mkdir -p "$work/mono/nix" "$work/bin"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        export PI_STACK_NONO_BIN="$work/bin/nono"
        printf '#!/bin/sh\nexit 1\n' >"$work/bin/nono"
        chmod +x "$work/bin/nono"

        # The selected instance, READ-ONLY, under a name the repository does not
        # use -- and a copy in the monorepo under the name this stack used to
        # hard-code, so a hard-coded path would be found and would be wrong.
        stackcopy="$work/stack-instance-under-another-name"
        cp -R "$stack" "$stackcopy"
        cp -R "$stack" "$work/mono/nix/agentic-ai-stack"
        chmod -R a-w "$stackcopy"
        export PI_STACK_INSTANCE="$stackcopy"

        # The state the two generators read, as start-agent.sh has it by then.
        . ${launcherDetachedLib}
        STACK_DIR="$stackcopy"
        GEN_PROFILE_SH="$STACK_DIR/scripts/gen-profile.sh"
        BASE_PROFILE="$STACK_DIR/personas/work/profile.base.json"
        COMMON_PROFILE="$STACK_DIR/personas/shared/common.base.json"
        WORKDIR="$work/repo"
        STATE_DIR="$work/run/state"
        RUN_DIR="$work/run"
        COMMON_PROFILE_DST="$RUN_DIR/pi-sandbox-common.json"
        GEN_ARGS_QUOTED="--common-profile $COMMON_PROFILE"
        EXTRA_PATH=""
        PI_USER_HOME="/var/lib/pi"
        AGENT_DIR="/var/lib/pi/.pi/agent-work"
        NONO_STATE_DIR="$work/nono-state"
        CA_BUNDLE="$work/ca-bundle.pem"
        GO_ENV_EXPORTS=""
        NONO_BIN="$work/bin/nono"
        PI_BIN="$work/bin/pi"
        JQ_BIN="$work/bin/jq"
        APPROVAL_HELPER_BIN="$work/bin/approval-helper"
        SESSION_NAME="instance-1"
        HELPER_INFO_FILE="$work/helper-info.json"
        HELPER_LOG="$work/helper.log"
        WRAPPER_FAIL_MARKER="$work/wrapper.failed"
        PRESERVE_LIST="XDG_STATE_HOME"
        SUPERVISOR_SCRIPT="$work/supervisor.sh"
        HELPER_STATE_DIR="$work/helper-state"
        NONO_RUN_EXTRA_FLAGS=""
        PI_RESUME_SUFFIX=""
        write_supervisor_script "$work/supervisor.sh"
        write_wrapper_script "$work/wrapper.sh"

        # 1. The wrapper carries the instance and sources the aggregator from it --
        #    not from a name it would have to guess.
        grep -Fq -- "export PI_STACK_INSTANCE=\"$stackcopy\"" "$work/wrapper.sh" ||
          fail "the --detached wrapper does not carry the selected stack instance"
        grep -Fq -- "source \"$stackcopy/scripts/lib-common.sh\"" "$work/wrapper.sh" ||
          fail "the --detached wrapper does not source lib-common.sh from the selected instance"

        # 2. The supervisor generates the profile with the selected instance's
        #    gen-profile.sh, so the detached half cannot drift from the foreground
        #    half.
        grep -Fq -- "\"$stackcopy/scripts/gen-profile.sh\"" "$work/supervisor.sh" ||
          fail "the --detached supervisor does not use the selected instance's gen-profile.sh"

        # 3. Neither generated half names a stack directory in the repository.
        for script in "$work/wrapper.sh" "$work/supervisor.sh"; do
          if grep -Fq -- 'nix/agentic-ai-stack' "$script"; then
            fail "$(basename "$script") names a stack directory inside the repository"
          fi
        done

        # 4. Re-sourcing the aggregator from the wrapper's OWN exports lands on the
        #    same persona hierarchy this launcher uses.
        set +e
        wrapper_personas="$(
          eval "$(grep -E '^export (PI_STACK_INSTANCE|PERSONAL_MONOREPO_LOCATION)=' "$work/wrapper.sh")"
          . "$stackcopy/scripts/lib-common.sh"
          printf '%s\n' "$PERSONAS_DIR"
        )"
        status=$?
        set -e
        [ "$status" -eq 0 ] || fail "the aggregator re-sourced from the wrapper's exports failed (exit $status)"
        [ "$wrapper_personas" = "$stackcopy/personas" ] ||
          fail "the detached wrapper's process resolves personas from '$wrapper_personas', expected '$stackcopy/personas'"

        touch $out
      '';

  # The source-side half: a standalone harness lays the aggregator and its
  # libraries out in a tree of its own naming (as tests/share-cleanup.test.sh
  # does) and must land on THAT tree, never on a stack directory of the
  # repository -- with or without one sitting in the monorepo.
  stack-instance-source =
    pkgs.runCommand "stack-instance-source-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
        ];
      }
      ''
        set -eu

        fail() {
          echo "stack-instance-source-check FAIL: $*" >&2
          exit 1
        }

        stack=${../..}
        libs=${libsDir}
        common=${commonLib}
        work="$PWD/work"
        mkdir -p "$work/mono/nix"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        unset PI_STACK_INSTANCE

        # A stack tree under a name of this harness's choosing, carrying the
        # aggregator, the libraries and a persona hierarchy.
        tree="$work/laid-out-tree"
        mkdir -p "$tree/scripts" "$tree/personas/shared" "$tree/personas/work/agent"
        cp "$common" "$tree/scripts/lib-common.sh"
        cp -R "$libs/." "$tree/scripts/libs/"
        cp "$stack/personas/shared/common.base.json" "$tree/personas/shared/"
        cp "$stack/personas/work/profile.base.json" "$tree/personas/work/"
        printf '# laid out\n' >"$tree/personas/work/agent/AGENTS.md"

        # A copy in the one place a repository search would look, with a persona
        # of its own: reading it instead of the harness's own tree is observable.
        decoy="$work/mono/nix/agentic-ai-stack"
        cp -R "$tree" "$decoy"
        mkdir -p "$decoy/personas/decoy-only/agent"
        cp "$stack/personas/work/profile.base.json" "$decoy/personas/decoy-only/profile.base.json"
        printf '# decoy\n' >"$decoy/personas/decoy-only/agent/AGENTS.md"

        # resolved_tree: what a plain `. lib-common.sh` (no PI_STACK_INSTANCE in the
        # environment) derives, as "<stack dir>|<personas dir>|<discovered>".
        resolved_tree="$(
          . "$tree/scripts/lib-common.sh"
          printf '%s|%s|%s\n' "$STACK_DIR" "$PERSONAS_DIR" "$(persona_dirs_present | tr '\n' ' ')"
        )" || fail "sourcing the aggregator from the laid-out tree failed"

        [ "$resolved_tree" = "$tree|$tree/personas|work " ] ||
          fail "a standalone harness resolved '$resolved_tree', expected '$tree|$tree/personas|work '"

        touch $out
      '';

  # The bundle references themselves. A store copy of this repository is a Git
  # work tree with the stack instance inside it, and a schemeless
  # `<instance>#<attribute>` reference there is resolved THROUGH the repository:
  # it answers with the instance's source tree (no node_modules, no SKILL.md)
  # instead of the flake's package output. The launcher's OWN resolution and build
  # -- extracted from its ASSEMBLED text -- run against a `nix` stub that answers
  # both reference forms as the host reproduced them, and the source-tree answer
  # has to be REFUSED rather than seeded.
  stack-bundle-reference =
    pkgs.runCommand "stack-bundle-reference-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gawk
          pkgs.git
          pkgs.gnugrep
        ];
      }
      ''
        set -eu

        fail() {
          echo "stack-bundle-reference-check FAIL: $*" >&2
          exit 1
        }

        launcher=${launcherText}
        stack=${../..}
        work="$PWD/work"
        mkdir -p "$work/store" "$work/bundles" "$work/tmp" "$work/home"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        # A store copy of the monorepo: its root is a Git work tree, and the
        # selected instance sits inside it under a name of its own and READ-ONLY,
        # exactly what a flake reference hands the apps.
        store="$work/store/0000000000000000000000000000000000000000-source"
        mkdir -p "$store/nix"
        git -C "$store" init -q
        cp -R "$stack" "$store/nix/stack-under-another-name"
        instance="$store/nix/stack-under-another-name"
        chmod -R a-w "$instance"
        # What the assembled launcher's stack-paths library derives from
        # PI_STACK_INSTANCE; both extracted functions read it.
        STACK_DIR="$instance"
        [ -e "$store/node_modules" ] &&
          fail "the fixture source tree carries a node_modules, so its answer could not be told from the bundle's"

        # The two package outputs, one per bundle: what a `path:` reference answers
        # with and the schemeless one does not.
        ext="$work/bundles/pi-extra-extensions"
        mkdir -p "$ext/node_modules/picrophone-darwin/bin/Picrophone.app/Contents/MacOS"
        printf '{"name":"picrophone-darwin"}\n' >"$ext/node_modules/picrophone-darwin/package.json"
        printf 'app\n' >"$ext/node_modules/picrophone-darwin/bin/Picrophone.app/Contents/MacOS/Picrophone"
        skills="$work/bundles/pi-extra-skills"
        mkdir -p "$skills/golang-code-style"
        printf '# golang code style\n' >"$skills/golang-code-style/SKILL.md"

        # nix stub: `nix build <ref> ...` answers as the host does for the two
        # reference forms, and every reference it is asked for is recorded.
        refs="$work/nix-refs.log"
        : >"$refs"
        nix() {
          local arg ref=""
          for arg in "$@"; do
            case "$arg" in
            *'#'*) ref="$arg" ;;
            esac
          done
          printf '%s\n' "$ref" >>"$refs"
          case "$ref" in
          path:*'#pi-extra-extensions') printf '%s\n' "$ext" ;;
          path:*'#pi-extra-skills') printf '%s\n' "$skills" ;;
          *) printf '%s\n' "$store" ;;
          esac
        }

        # The real functions, out of the assembled launcher: a copy here could
        # drift, and asserting the text alone could not show what a launch
        # actually builds.
        for fn in stack_flake_ref build_stack_bundle; do
          awk -v fn="$fn" '
            index($0, fn "()") == 1 { infn = 1 }
            infn { print }
            infn && /^}/ { exit }
          ' "$launcher" >"$work/$fn.sh"
          [ -s "$work/$fn.sh" ] || fail "start-agent.sh no longer defines $fn"
          . "$work/$fn.sh"
        done

        # 1. Each bundle resolves to its PACKAGE OUTPUT, never to the source tree.
        [ "$(stack_flake_ref)" = "path:$instance" ] ||
          fail "stack_flake_ref is '$(stack_flake_ref)', expected 'path:$instance'"
        ext_out="$(build_stack_bundle pi-extra-extensions)" ||
          fail "build_stack_bundle pi-extra-extensions failed"
        [ "$ext_out" = "$ext" ] ||
          fail "the extensions build answered '$ext_out', expected the package output '$ext' (the source tree is '$store')"
        skills_out="$(build_stack_bundle pi-extra-skills)" ||
          fail "build_stack_bundle pi-extra-skills failed"
        [ "$skills_out" = "$skills" ] ||
          fail "the skills build answered '$skills_out', expected the package output '$skills' (the source tree is '$store')"

        # 2. Every reference a launch builds carries the explicit path: scheme and
        #    names the SELECTED instance: the scheme is what keeps the answer the
        #    package output instead of the whole source tree.
        [ -s "$refs" ] || fail "the launcher built no bundle at all"
        while IFS= read -r ref; do
          case "$ref" in
          "path:$instance#"*) ;;
          *) fail "the launcher built '$ref', expected 'path:$instance#<bundle>'" ;;
          esac
        done <"$refs"

        # 3. Those outputs are what reaches the agent dir: a source-tree answer
        #    would leave it with neither the extension tree nor a single skill.
        sudo() {
          while [ "$#" -gt 0 ] && [ "$1" = "-u" ]; do shift 2; done
          "$@"
        }
        awk '
          index($0, "seed_bundle_as_pi()") == 1 { infn = 1 }
          infn { print }
          infn && /^}/ { exit }
        ' "$launcher" >"$work/seed_bundle_as_pi.sh"
        [ -s "$work/seed_bundle_as_pi.sh" ] || fail "start-agent.sh no longer defines seed_bundle_as_pi"
        . "$work/seed_bundle_as_pi.sh"
        seed_bundle_as_pi "$(build_stack_bundle pi-extra-extensions)" "$work/agent/extensions" ||
          fail "seeding the extensions bundle failed"
        seed_bundle_as_pi "$(build_stack_bundle pi-extra-skills)" "$work/agent/skills" ||
          fail "seeding the skills bundle failed"
        app="$work/agent/extensions/node_modules/picrophone-darwin/bin/Picrophone.app/Contents/MacOS/Picrophone"
        [ -f "$app" ] || fail "the seeded agent dir carries no Picrophone.app binary ($app)"
        [ -f "$work/agent/skills/golang-code-style/SKILL.md" ] ||
          fail "the seeded agent dir carries no golang-code-style skill"

        # 4. The source-tree answer is REFUSED, naming what the output was missing,
        #    rather than seeded: a bare reference resolves through the repository
        #    and there is no fallback for what comes back.
        stack_flake_ref() { printf '%s\n' "$instance"; }
        set +e
        refused="$(build_stack_bundle pi-extra-extensions 2>&1)"
        status=$?
        set -e
        [ "$status" -ne 0 ] || fail "the launcher accepted the source tree as the extensions bundle"
        case "$refused" in
        *"$store"*) ;;
        *) fail "the refusal does not name the output it was given: $refused" ;;
        esac
        case "$refused" in
        *node_modules*) ;;
        *) fail "the refusal does not say what the bundle was missing: $refused" ;;
        esac

        touch $out
      '';
}
