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
        for tool in nono pi jq approval-helper voice-launch-helper bash; do
          printf '#!/bin/sh\nexit 1\n' >"$work/bin/$tool"
          chmod +x "$work/bin/$tool"
        done
        export PI_STACK_NONO_BIN="$work/bin/nono"
        export PI_STACK_PI_BIN="$work/bin/pi"
        export PI_STACK_JQ_BIN="$work/bin/jq"
        export PI_STACK_APPROVAL_HELPER_BIN="$work/bin/approval-helper"
        export PI_STACK_VOICE_LAUNCH_HELPER_BIN="$work/bin/voice-launch-helper"
        export PI_STACK_BASH_BIN="$work/bin/bash"
        printf 'ca\n' >"$work/ca-bundle.pem"
        export PI_STACK_CA_BUNDLE="$work/ca-bundle.pem"

        # add_persona STACK NAME: give STACK a persona NAME that no other copy
        # has, so reading the wrong copy is visible in a launch's own report.
        add_persona() {
          mkdir -p "$1/personas/$2/agent"
          cp "$stack/personas/work/profile.base.json" "$1/personas/$2/profile.base.json"
          printf '# %s\n' "$2" >"$1/personas/$2/agent/AGENTS.md"
        }

        # Two copies in the one place a directory-name guess or a flake.nix search
        # would look: the name this stack used to hard-code, and a second name.
        # Both are byte-identical to the instance apart from their own persona.
        for decoy in agentic-ai-stack:legacy-decoy second-stack:neighbour-decoy; do
          cp -R "$stack" "$work/mono/nix/''${decoy%%:*}"
          chmod -R u+w "$work/mono/nix/''${decoy%%:*}"
          add_persona "$work/mono/nix/''${decoy%%:*}" "''${decoy#*:}"
        done

        # The selected instance: this flake's own source tree, READ-ONLY -- what a
        # flake reference hands the apps.
        instance="$work/instance"
        cp -R "$stack" "$instance"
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
        #    different name.
        for needle in \
          'GEN_PROFILE_SH="$STACK_DIR/scripts/gen-profile.sh"' \
          'nix build "$STACK_DIR#pi-extra-extensions"' \
          'nix build "$STACK_DIR#pi-extra-skills"'
        do
          grep -Fq -- "$needle" "$launcher" ||
            fail "the launcher no longer resolves '$needle' from the stack's source tree"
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
}
