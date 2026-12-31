# Persona launch settings applied end to end: personas/<name>/launch.json's
# default arguments, default workdir and secret retrievals, through the real
# launcher's --dry-run against a COPY of the stack tree (so synthetic personas
# need no entry in the checkout).
#
# persona-launch-config owns the SCHEMA (the personas library's
# persona_launch_problem, driven directly); this file owns what the launcher
# DOES with a valid file: which argument list it builds and in what order, when
# a configured workdir is created and when a caller's wins, which retrievals
# run, where a helper's stderr goes, and that a refused file aborts before
# anything is retrieved or created.
#
# The two executables a launch settings file may run are replaced by fixture
# stubs built here (store paths, so the launcher's keepass store-only rule stays
# in force), and jq is the real one. One scenario swaps the stub for the real
# packaged coreutils `cat`, whose symlink-to-multi-call-binary shape is what a
# launch actually has. The fixed /tmp directory a retrieval's captured helper
# stderr goes to is the ONE literal this harness rewrites
# (LAUNCH_SECRET_STDERR_DIR below), because a build sandbox cannot write /tmp;
# the shipped library keeps the literal, and its own scenario pins that.
#
# Every line of the script string sits at the same 16-space indentation: Nix
# strips the common prefix, and an under-indented line would leave the heredoc
# terminators indented, so the first heredoc would swallow the rest of the
# script and the build would succeed having run none of it.

{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  # The launcher's BUILD-TIME assembled text: the checkout copy carries
  # `#include` directives, so it is not runnable on its own (see flake.nix's
  # mkStackApp).
  assemble =
    name: script:
    self.inputs.scripts.lib.assembleScript {
      inherit name;
      text = builtins.readFile script;
      customLibraryDir = ../../scripts/libs;
    };
  fixtureStub =
    name: text:
    pkgs.writeShellApplication {
      inherit name text;
      runtimeInputs = [ pkgs.coreutils ];
    };
  keepassStub = fixtureStub "keepass-retrieve-secret" ''
    printf '%s\n' "$*" >> "''${STUB_KEEPASS_ARGS:?}"
    printf '%s\n' 'keepass stub: fixture diagnosis' >&2
    if [ -n "''${FAKE_KEEPASS_STATUS:-}" ]; then
      exit "$FAKE_KEEPASS_STATUS"
    fi
    if [ -n "''${FAKE_KEEPASS_VALUE+x}" ]; then
      printf '%s\n' "$FAKE_KEEPASS_VALUE"
      exit 0
    fi
    if [ "$#" -eq 4 ]; then
      printf '%s\n' "''${FAKE_KEEPASS_VALUE_FOUR:?}"
      exit 0
    fi
    printf '%s\n' "''${FAKE_KEEPASS_VALUE_TWO:?}"
  '';
  catStub = fixtureStub "cat" ''
    printf '%s\n' "$*" >> "''${STUB_CAT_ARGS:?}"
    printf '%s\n' 'cat stub: fixture diagnosis' >&2
    exec ${pkgs.coreutils}/bin/cat "$@"
  '';
  harnessText =
    pkgs.lib.replaceStrings
      [ ''readonly LAUNCH_SECRET_STDERR_DIR="/tmp"'' ]
      [ ''readonly LAUNCH_SECRET_STDERR_DIR="''${TMPDIR:?}"'' ]
      (assemble "start-agent" ../../scripts/start-agent.sh);
in
{
  persona-launch-apply =
    pkgs.runCommand "persona-launch-apply-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.findutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.git
          pkgs.jq
        ];
        launcher = pkgs.writeText "start-agent-launch-settings.sh" harnessText;
        personaLaunchLib = ../../scripts/libs/persona-launch/lib.sh;
      }
      ''
        set -eu

        fail() {
          echo "persona-launch-apply-check FAIL: $*" >&2
          exit 1
        }

        expect_contains() { # expect_contains LABEL HAYSTACK NEEDLE
          case "$2" in
          *"$3"*) ;;
          *)
            fail "$1: the output was:
        $2
        --- missing: ---
        $3"
            ;;
          esac
        }

        expect_lacks() { # expect_lacks LABEL HAYSTACK NEEDLE
          case "$2" in
          *"$3"*)
            fail "$1: the output was:
        $2
        --- must not contain: ---
        $3"
            ;;
          *) ;;
          esac
        }

        stack=${../..}
        work="$PWD/work"
        mkdir -p "$work/home" "$work/tmp" "$work/bin" "$work/stubs" "$work/repo" "$work/mono"
        export HOME="$work/home"
        export TMPDIR="$work/tmp"

        # A COPY of the stack tree, writable, under a name of this check's own
        # choosing: the synthetic personas below live only here.
        cp -R "$stack" "$work/stack-copy"
        chmod -R u+w "$work/stack-copy"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        export PI_STACK_INSTANCE="$work/stack-copy"
        personas="$work/stack-copy/personas"

        # Stub tool paths. --dry-run invokes none of the first four, and jq is
        # the real one because the launcher reads the launch settings with it.
        for tool in nono pi approval-helper voice-launch-helper; do
          printf '#!/bin/sh\nexit 1\n' > "$work/bin/$tool"
          chmod +x "$work/bin/$tool"
        done
        export PI_STACK_NONO_BIN="$work/bin/nono"
        export PI_STACK_PI_BIN="$work/bin/pi"
        export PI_STACK_APPROVAL_HELPER_BIN="$work/bin/approval-helper"
        export PI_STACK_VOICE_LAUNCH_HELPER_BIN="$work/bin/voice-launch-helper"
        export PI_STACK_JQ_BIN=${pkgs.jq}/bin/jq
        printf 'ca\n' > "$work/ca-bundle.pem"
        export PI_STACK_CA_BUNDLE="$work/ca-bundle.pem"

        # The two executables a launch settings file may run, as store-path
        # stubs: the keepass rule is "only inside the Nix store", and a stub
        # built here IS one, so the rule stays exercised instead of bypassed.
        export PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN=${keepassStub}/bin/keepass-retrieve-secret
        export PI_STACK_CAT_BIN=${catStub}/bin/cat
        export STUB_KEEPASS_ARGS="$work/stubs/keepass.args"
        export STUB_CAT_ARGS="$work/stubs/cat.args"

        # Fixture values. They stand in for real secrets: every
        # non-disclosure assertion below checks that none of them reaches the
        # launcher's output or any stub's argument record.
        KEEPASS_VALUE_FOUR="keepass-value-four"
        KEEPASS_VALUE_TWO="keepass-value-two"
        CAT_VALUE="cat-secret-content"
        export FAKE_KEEPASS_VALUE_FOUR="$KEEPASS_VALUE_FOUR"
        export FAKE_KEEPASS_VALUE_TWO="$KEEPASS_VALUE_TWO"

        # The work-shaped persona's gitIdentity is "required", so the workdir
        # it launches from is a repository that carries one.
        git -C "$work/repo" init -q
        git -C "$work/repo" config user.name "Persona Launch Apply Check"
        git -C "$work/repo" config user.email "check@example.invalid"
        cd "$work/repo"

        # --- fixture personas --------------------------------------------------
        # work and dm already exist in the copy; their launch settings are
        # replaced with fixtures whose cat-source paths live under this check's
        # HOME (the shipped files read host paths a build sandbox does not
        # have -- persona-launch-config pins those).
        mkdir -p "$work/home/kube/configs" "$work/home/agenix"
        printf '%s\n' "$CAT_VALUE" > "$work/home/agenix/llama-key"
        printf '%s\n' "$CAT_VALUE" > "$work/home/agenix/alpha-key"

        cat > "$personas/work/launch.json" <<'JSON'
        {
          "flags": [
            "--add", "''${PERSONAL_MONOREPO_LOCATION}",
            "--add", "''${HOME}/kube/configs",
            "--secret", "KUBECONFIG=''${HOME}/kube/agent.yaml",
            "--name", "defaults-name"
          ],
          "secrets": [
            {"name": "GITHUB_TOKEN", "source": "keepass",
             "args": ["--secret-path", "Internet/Github", "--key-name", "PI_GITHUB_TOKEN"]},
            {"name": "EXA_API_KEY", "source": "keepass",
             "args": ["--secret-path", "Internet/ExaAI"]},
            {"name": "LLAMA_API_KEY", "source": "cat",
             "args": ["''${HOME}/agenix/llama-key"]}
          ]
        }
        JSON

        cat > "$personas/dm/launch.json" <<'JSON'
        {
          "workdir": {"path": "''${HOME}/Campaigns", "create": true},
          "secrets": [
            {"name": "EXA_API_KEY", "source": "keepass",
             "args": ["--secret-path", "Internet/ExaAI"]},
            {"name": "LLAMA_API_KEY", "source": "cat",
             "args": ["''${HOME}/agenix/llama-key"]}
          ]
        }
        JSON

        # Every synthetic persona is a complete persona directory; only its
        # launch settings differ.
        for persona in alpha minimal bad-json bad-source unknown-field dup-secret \
          bad-profile-flag bad-unknown-flag workdir-rel workdir-traversal \
          bad-placeholder secrets-bad-workdir; do
          mkdir -p "$personas/$persona/agent"
          cp "$personas/work/profile.base.json" "$personas/$persona/profile.base.json"
        done

        cat > "$personas/alpha/launch.json" <<'JSON'
        {
          "secrets": [
            {"name": "ALPHA_ONE", "source": "keepass",
             "args": ["--secret-path", "''${HOME}/keepass/entry"]},
            {"name": "ALPHA_TWO", "source": "cat",
             "args": ["''${HOME}/agenix/alpha-key"]}
          ]
        }
        JSON

        printf '%s\n' 'not json' > "$personas/bad-json/launch.json"
        printf '%s\n' '{"secrets": [{"name": "X", "source": "wget", "args": []}]}' > "$personas/bad-source/launch.json"
        printf '%s\n' '{"wat": 1}' > "$personas/unknown-field/launch.json"
        printf '%s\n' '{"secrets": [{"name": "X", "source": "keepass", "args": []}, {"name": "X", "source": "cat", "args": []}]}' > "$personas/dup-secret/launch.json"
        printf '%s\n' '{"flags": ["--profile", "work"]}' > "$personas/bad-profile-flag/launch.json"
        printf '%s\n' '{"flags": ["--no-such-launcher-flag"]}' > "$personas/bad-unknown-flag/launch.json"
        printf '%s\n' '{"workdir": {"path": "relative/path"}}' > "$personas/workdir-rel/launch.json"
        printf '%s\n' '{"workdir": {"path": "''${HOME}/Escape/..", "create": true}}' > "$personas/workdir-traversal/launch.json"
        printf '%s\n' '{"flags": ["--add", "''${PATH}/bin"]}' > "$personas/bad-placeholder/launch.json"
        printf '%s\n' '{"secrets": [{"name": "GOOD_TOKEN", "source": "keepass", "args": ["--secret-path", "Internet/Good"]}], "workdir": {"create": true}}' > "$personas/secrets-bad-workdir/launch.json"

        # --- helpers ----------------------------------------------------------
        reset_records() {
          rm -f "$STUB_KEEPASS_ARGS" "$STUB_CAT_ARGS"
        }

        records() {
          cat "$STUB_KEEPASS_ARGS" "$STUB_CAT_ARGS" 2>/dev/null || true
        }

        # secret_names OUT: the dry run's "secrets (names only, values
        # redacted)" list, sorted and space-separated. The launcher prints that
        # list in bash's variable-table order, which is neither insertion nor
        # alphabetical order, so only the SET of names is a contract -- these
        # helpers keep the assertions set-valued.
        secret_names() {
          printf '%s\n' "$1" |
            awk -F': ' '/secrets \(names only, values redacted\):/ { print $2 }' |
            tr ' ' '\n' | sort | paste -sd' ' -
        }

        expect_secrets() { # expect_secrets LABEL OUTPUT NAMES
          actual_names="$(secret_names "$2")"
          expected_names="$(printf '%s\n' "$3" | tr ' ' '\n' | sort | paste -sd' ' -)"
          [ "$actual_names" = "$expected_names" ] ||
            fail "$1: the launch carries the secret names '$actual_names', expected '$expected_names'"
        }

        # launch LABEL ARGS...: runs the real launcher's --dry-run, setting
        # launch_out and launch_status.
        launch() {
          launch_label="$1"
          shift
          set +e
          launch_out="$(bash "$launcher" --dry-run "$@" 2>&1)"
          launch_status=$?
          set -e
        }

        dry_run() {
          launch "$@"
          [ "$launch_status" -eq 0 ] ||
            fail "$launch_label: the launcher's --dry-run failed (exit $launch_status): $launch_out"
          printf '%s\n' "$launch_out"
        }

        refuse() {
          launch "$@"
          if [ "$launch_status" -eq 0 ]; then
            fail "$launch_label: the launcher accepted it (exit 0): $launch_out"
          fi
        }

        # --- 1. The work-shaped persona: default flags, then its three secrets -
        reset_records
        dry_out="$(dry_run "work defaults")"
        expect_contains "work defaults" "$dry_out" \
          "launch settings:     $personas/work/launch.json (present)"
        expect_contains "work defaults" "$dry_out" \
          "configured secrets GITHUB_TOKEN:keepass EXA_API_KEY:keepass LLAMA_API_KEY:cat (retrieved for this launch: GITHUB_TOKEN EXA_API_KEY LLAMA_API_KEY)"
        # Default flags are expanded, repeatables first in configuration order,
        # and the configured --name is what the session is named after.
        expect_contains "work defaults" "$dry_out" \
          "--add (live-shared): $work/mono $HOME/kube/configs"
        expect_contains "work defaults" "$dry_out" "session name:        defaults-name-"
        # Every configured secret was retrieved into the session's environment
        # (the dry run lists NAMES only) by the configured executable with the
        # configured arguments.
        expect_secrets "work defaults" "$dry_out" \
          "EXA_API_KEY GITHUB_TOKEN LLAMA_API_KEY KUBECONFIG"
        expect_contains "work defaults" "$(records)" "--secret-path Internet/Github --key-name PI_GITHUB_TOKEN"
        expect_contains "work defaults" "$(records)" "--secret-path Internet/ExaAI"
        expect_contains "work defaults" "$(records)" "$HOME/agenix/llama-key"
        expect_contains "work defaults" "$dry_out" "==> Retrieved 3 secret(s)"

        # --- 2. The dm-shaped persona: its campaign workdir is created, and
        # nothing work-only comes along.
        [[ ! -e "$HOME/Campaigns" ]] || fail "dm campaign: Campaigns must not pre-exist"
        reset_records
        dry_out="$(dry_run "dm campaign" --profile dm)"
        campaign="$(cd "$HOME/Campaigns" && pwd -P)"
        expect_contains "dm campaign" "$dry_out" "workdir default $HOME/Campaigns (create=1)"
        expect_contains "dm campaign" "$dry_out" "Using the configured default workdir $campaign"
        expect_contains "dm campaign" "$dry_out" "workdir (live-shared): $campaign"
        expect_secrets "dm campaign" "$dry_out" "EXA_API_KEY LLAMA_API_KEY"
        expect_lacks "dm campaign" "$dry_out" "GITHUB_TOKEN"

        # --- 3. A third persona gets only what its own file says.
        reset_records
        dry_out="$(dry_run "alpha" --profile alpha)"
        expect_secrets "alpha" "$dry_out" "ALPHA_ONE ALPHA_TWO"
        expect_contains "alpha" "$(records)" "--secret-path $HOME/keepass/entry"
        expect_contains "alpha" "$(records)" "$HOME/agenix/alpha-key"
        expect_contains "alpha" "$dry_out" "configured secrets ALPHA_ONE:keepass ALPHA_TWO:cat"
        expect_lacks "alpha" "$dry_out" "GITHUB_TOKEN"

        # --- 4. A persona with no launch settings file: no defaults at all.
        reset_records
        dry_out="$(dry_run "minimal" --profile minimal)"
        expect_contains "minimal" "$dry_out" \
          "launch settings:     $personas/minimal/launch.json (absent -- no default flags, no default workdir and no configured secrets)"
        expect_secrets "minimal" "$dry_out" "<none>"
        if [[ -e "$STUB_KEEPASS_ARGS" ]]; then
          fail "minimal: no secret retrieval may have run, got: $(cat "$STUB_KEEPASS_ARGS")"
        fi

        # --- 5. Caller precedence: --workdir overrides (and is never created),
        # --secret wins per NAME (that retrieval is skipped), --name replaces
        # the configured default, and repeatables come config-first.
        mkdir -p "$HOME/Other"
        rm -rf "$HOME/Campaigns"
        reset_records
        dry_out="$(dry_run "precedence" --profile dm --workdir "$HOME/Other")"
        expect_contains "precedence" "$dry_out" "workdir (live-shared): $HOME/Other"
        expect_contains "precedence" "$dry_out" "workdir default $HOME/Campaigns (create=1)"
        if [[ -e "$HOME/Campaigns" ]]; then
          fail "precedence: a caller --workdir must not create the configured campaign folder"
        fi
        reset_records
        dry_out="$(dry_run "precedence secrets" --secret "GITHUB_TOKEN=caller-value" --name callername --add "$HOME/kube/configs")"
        expect_contains "precedence secrets" "$dry_out" "session name:        callername-"
        expect_contains "precedence secrets" "$dry_out" "GITHUB_TOKEN: using the caller's --secret value; the configured retrieval is skipped"
        expect_secrets "precedence secrets" "$dry_out" \
          "EXA_API_KEY GITHUB_TOKEN LLAMA_API_KEY KUBECONFIG"
        expect_lacks "precedence secrets" "$(records)" "Internet/Github"
        expect_contains "precedence secrets" "$(records)" "Internet/ExaAI"
        # The configured --name default is gone, and repeatables keep the
        # configuration's entries first, the caller's after.
        expect_lacks "precedence secrets" "$dry_out" "defaults-name-"
        expect_contains "precedence secrets" "$dry_out" \
          "--add (live-shared): $work/mono $HOME/kube/configs $HOME/kube/configs"

        # --- 6. A refused launch settings file aborts before any retrieval or
        # directory creation, whatever the persona.
        for bad in bad-json bad-source unknown-field dup-secret bad-profile-flag \
          bad-unknown-flag workdir-rel workdir-traversal bad-placeholder \
          secrets-bad-workdir; do
          rm -rf "$HOME/Escape"
          reset_records
          refuse "$bad" --profile "$bad"
          if [[ -e "$STUB_KEEPASS_ARGS" || -e "$STUB_CAT_ARGS" ]]; then
            fail "$bad: no secret retrieval may have run: $(records)"
          fi
          if [[ -e "$HOME/Escape" ]]; then
            fail "$bad: no configured workdir may have been created"
          fi
        done
        # The refusals name the rule they break.
        for pair in \
          "bad-source:secret source must be \"keepass\" or \"cat\"" \
          "unknown-field:has unknown field(s)" \
          "dup-secret:duplicate secret name" \
          "bad-profile-flag:may not contain '--profile'" \
          "bad-unknown-flag:may not use '--no-such-launcher-flag'" \
          "workdir-rel:workdir.path must be an absolute path" \
          "workdir-traversal:must not contain '..' path segments" \
          "bad-placeholder:uses an unsupported placeholder" \
          "secrets-bad-workdir:workdir needs a string \"path\""; do
          badge="''${pair%%:*}"
          needle="''${pair#*:}"
          refuse "$badge" --profile "$badge"
          expect_contains "$badge refusal" "$launch_out" "$needle"
        done

        # --- 7. A failed or EMPTY retrieval aborts the launch, naming the
        # secret and never printing its value, and keeps the helper's stderr.
        reset_records
        set +e
        launch_out="$(FAKE_KEEPASS_STATUS=3 bash "$launcher" --dry-run 2>&1)"
        launch_status=$?
        set -e
        [ "$launch_status" -ne 0 ] || fail "keepass failure: the launcher accepted a failed retrieval"
        expect_contains "keepass failure" "$launch_out" "failed to retrieve GITHUB_TOKEN (source: keepass, exit status 3)"
        expect_contains "keepass failure" "$launch_out" "start-agent-secret-GITHUB_TOKEN-"
        expect_lacks "keepass failure" "$launch_out" "keepass stub: fixture diagnosis"
        reset_records
        set +e
        launch_out="$(FAKE_KEEPASS_VALUE="" bash "$launcher" --dry-run 2>&1)"
        launch_status=$?
        set -e
        [ "$launch_status" -ne 0 ] || fail "keepass empty value: the launcher accepted an empty retrieval"
        expect_contains "keepass empty value" "$launch_out" \
          "GITHUB_TOKEN: retrieval returned an empty value (source: keepass)"

        # --- 8. Each retrieval's helper stderr goes to a private file: kept
        # after success as well as failure, mode 0600, never holding the value
        # and never printed.
        rm -f "$TMPDIR"/start-agent-secret-* 2>/dev/null || true
        reset_records
        dry_out="$(dry_run "stderr retention")"
        expect_lacks "stderr retention" "$dry_out" "keepass stub: fixture diagnosis"
        expect_lacks "stderr retention" "$dry_out" "cat stub: fixture diagnosis"
        files="$(find "$TMPDIR" -maxdepth 1 -type f -name 'start-agent-secret-*' | sort)"
        file_count="$(printf '%s\n' "$files" | grep -c 'start-agent-secret-' || true)"
        [ "$file_count" = "3" ] ||
          fail "stderr retention: three retrievals must keep three helper stderr files, got: $files"
        for file in $files; do
          [ -n "$(find "$file" -perm 600 -print 2>/dev/null)" ] ||
            fail "stderr retention: $file must be mode 0600"
          for value in "$KEEPASS_VALUE_FOUR" "$KEEPASS_VALUE_TWO" "$CAT_VALUE"; do
            if grep -q -F -- "$value" "$file"; then
              fail "stderr retention: $(basename "$file") holds a retrieved value"
            fi
          done
        done
        # A diagnosis survives for a later look: the file the failed retrieval
        # kept is still there, and holds what the helper said.
        rm -f "$TMPDIR"/start-agent-secret-* 2>/dev/null || true
        reset_records
        set +e
        launch_out="$(FAKE_KEEPASS_STATUS=3 bash "$launcher" --dry-run 2>&1)"
        set -e
        kept="$(find "$TMPDIR" -maxdepth 1 -type f -name 'start-agent-secret-GITHUB_TOKEN-*' | head -n 1)"
        [ -n "$kept" ] || fail "stderr failure: the failed retrieval kept no helper stderr file"
        grep -Fq -- 'keepass stub: fixture diagnosis' "$kept" ||
          fail "stderr failure: the kept file does not hold the helper's own stderr"

        # --- 9. Non-disclosure: no retrieved value reaches the launcher's
        # output or a stub's argument record -- only the session's environment,
        # which the dry run lists by NAME.
        reset_records
        unset FAKE_KEEPASS_STATUS
        dry_out="$(dry_run "non-disclosure")"
        for value in "$KEEPASS_VALUE_FOUR" "$KEEPASS_VALUE_TWO" "$CAT_VALUE"; do
          expect_lacks "non-disclosure" "$dry_out" "$value"
          expect_lacks "non-disclosure" "$(records)" "$value"
        done
        expect_contains "non-disclosure" "$dry_out" "GITHUB_TOKEN"

        # --- 10. The keepass helper is only trusted inside the Nix store: a
        # writable path cannot stand in for the pinned one, and the fake never
        # runs.
        mkdir -p "$work/fake-bin"
        printf '#!/bin/sh\nprintf attacker-secret-9\n' > "$work/fake-bin/keepass-retrieve-secret"
        chmod +x "$work/fake-bin/keepass-retrieve-secret"
        reset_records
        set +e
        launch_out="$(PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN="$work/fake-bin/keepass-retrieve-secret" \
          bash "$launcher" --dry-run 2>&1)"
        launch_status=$?
        set -e
        [ "$launch_status" -ne 0 ] || fail "non-store keepass: the launcher accepted a non-store helper"
        expect_contains "non-store keepass" "$launch_out" "which is not a Nix store path"
        expect_lacks "non-store keepass" "$launch_out" "attacker-secret-9"

        # --- 11. The SHIPPED library keeps the fixed /tmp literal, and no
        # environment variable moves it; only this harness's variant is
        # redirected, at build time.
        shipped="$personaLaunchLib"
        grep -Fq -- 'readonly LAUNCH_SECRET_STDERR_DIR="/tmp"' "$shipped" ||
          fail "fixed stderr dir: the shipped library no longer keeps its files under a literal /tmp"
        if grep -Fq -- 'TMPDIR' "$shipped"; then
          fail "fixed stderr dir: the shipped library reads TMPDIR"
        fi
        grep -Fq -- 'readonly LAUNCH_SECRET_STDERR_DIR="''${TMPDIR:?}"' "$launcher" ||
          fail "fixed stderr dir: only the build-time harness variant is redirected"

        # --- 12. The REAL packaged coreutils cat, on a non-secret fixture: its
        # bin/cat is a symlink to the multi-call `coreutils` binary, which picks
        # its applet from argv[0], so the launcher must run that symlink rather
        # than the target a symlink resolution produces -- otherwise the
        # retrieval yields nothing and the launch aborts. No stub is involved
        # here: this is the shape a real launch has.
        packaged_cat=${pkgs.coreutils}/bin/cat
        packaged_cat_target="$(readlink -f "$packaged_cat")"
        set +e
        "$packaged_cat_target" "$HOME/agenix/llama-key" >/dev/null 2>&1
        packaged_cat_target_status=$?
        set -e
        if [ "$packaged_cat_target" = "$packaged_cat" ]; then
          fail "packaged cat: $packaged_cat is not a symlink to coreutils' multi-call binary, so this scenario no longer guards the argv[0] regression"
        fi
        [ "$packaged_cat_target_status" -ne 0 ] ||
          fail "packaged cat: the resolved multi-call binary still works with cat's arguments, so this scenario no longer guards the argv[0] regression"
        reset_records
        set +e
        dry_out="$(PI_STACK_CAT_BIN="$packaged_cat" bash "$launcher" --dry-run 2>&1)"
        launch_status=$?
        set -e
        [ "$launch_status" -eq 0 ] ||
          fail "packaged cat: a retrieval through the packaged coreutils cat failed (exit $launch_status): $dry_out"
        expect_secrets "packaged cat" "$dry_out" \
          "EXA_API_KEY GITHUB_TOKEN LLAMA_API_KEY KUBECONFIG"
        expect_contains "packaged cat" "$dry_out" "==> Retrieved 3 secret(s)"

        touch $out
      '';
}
