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

        cp -R "$stack" "$work/stack-copy"
        chmod -R u+w "$work/stack-copy"
        export PERSONAL_MONOREPO_LOCATION="$work/mono"
        export PI_STACK_INSTANCE="$work/stack-copy"
        personas="$work/stack-copy/personas"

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

        export PI_STACK_KEEPASS_RETRIEVE_SECRET_BIN=${keepassStub}/bin/keepass-retrieve-secret
        export PI_STACK_CAT_BIN=${catStub}/bin/cat
        export STUB_KEEPASS_ARGS="$work/stubs/keepass.args"
        export STUB_CAT_ARGS="$work/stubs/cat.args"

        KEEPASS_VALUE_FOUR="keepass-value-four"
        KEEPASS_VALUE_TWO="keepass-value-two"
        CAT_VALUE="cat-secret-content"
        export FAKE_KEEPASS_VALUE_FOUR="$KEEPASS_VALUE_FOUR"
        export FAKE_KEEPASS_VALUE_TWO="$KEEPASS_VALUE_TWO"

        git -C "$work/repo" init -q
        git -C "$work/repo" config user.name "Persona Launch Apply Check"
        git -C "$work/repo" config user.email "check@example.invalid"
        cd "$work/repo"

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

        for persona in alpha minimal kubeconfig-dir bad-json bad-source unknown-field dup-secret \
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
        cat > "$personas/kubeconfig-dir/launch.json" <<'JSON'
        {
          "flags": [
            "--add", "''${PI_SANDBOX__KUBECONFIG_DIR}",
            "--secret", "KUBECONFIG=''${PI_SANDBOX__KUBECONFIG_DIR}/agent-kubeconfig.yaml"
          ]
        }
        JSON
        printf '%s\n' '{"secrets": [{"name": "GOOD_TOKEN", "source": "keepass", "args": ["--secret-path", "Internet/Good"]}], "workdir": {"create": true}}' > "$personas/secrets-bad-workdir/launch.json"

        reset_records() {
          rm -f "$STUB_KEEPASS_ARGS" "$STUB_CAT_ARGS"
        }

        records() {
          cat "$STUB_KEEPASS_ARGS" "$STUB_CAT_ARGS" 2>/dev/null || true
        }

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

        reset_records
        dry_out="$(dry_run "work defaults")"
        expect_contains "work defaults" "$dry_out" \
          "launch settings:     $personas/work/launch.json (present)"
        expect_contains "work defaults" "$dry_out" \
          "shared agent tree:   $personas/shared/agent (present -- layered in first"
        expect_contains "work defaults" "$dry_out" \
          "agent config tree:   $personas/work/agent"
        expect_contains "work defaults" "$dry_out" \
          "configured secrets GITHUB_TOKEN:keepass EXA_API_KEY:keepass LLAMA_API_KEY:cat (retrieved for this launch: GITHUB_TOKEN EXA_API_KEY LLAMA_API_KEY)"
        expect_contains "work defaults" "$dry_out" \
          "--add (live-shared): $work/mono $HOME/kube/configs"
        expect_contains "work defaults" "$dry_out" "session name:        defaults-name-"
        expect_secrets "work defaults" "$dry_out" \
          "EXA_API_KEY GITHUB_TOKEN LLAMA_API_KEY KUBECONFIG"
        expect_contains "work defaults" "$(records)" "--secret-path Internet/Github --key-name PI_GITHUB_TOKEN"
        expect_contains "work defaults" "$(records)" "--secret-path Internet/ExaAI"
        expect_contains "work defaults" "$(records)" "$HOME/agenix/llama-key"
        expect_contains "work defaults" "$dry_out" "==> Retrieved 3 secret(s)"

        [[ ! -e "$HOME/Campaigns" ]] || fail "dm campaign: Campaigns must not pre-exist"
        reset_records
        dry_out="$(dry_run "dm campaign" --profile dm)"
        campaign="$(cd "$HOME/Campaigns" && pwd -P)"
        expect_contains "dm campaign" "$dry_out" "workdir default $HOME/Campaigns (create=1)"
        expect_contains "dm campaign" "$dry_out" "Using the configured default workdir $campaign"
        expect_contains "dm campaign" "$dry_out" "workdir (live-shared): $campaign"
        expect_secrets "dm campaign" "$dry_out" "EXA_API_KEY LLAMA_API_KEY"
        expect_lacks "dm campaign" "$dry_out" "GITHUB_TOKEN"

        reset_records
        dry_out="$(dry_run "alpha" --profile alpha)"
        expect_secrets "alpha" "$dry_out" "ALPHA_ONE ALPHA_TWO"
        expect_contains "alpha" "$dry_out" \
          "shared agent tree:   $personas/shared/agent (present -- layered in first"
        expect_contains "alpha" "$(records)" "--secret-path $HOME/keepass/entry"
        expect_contains "alpha" "$(records)" "$HOME/agenix/alpha-key"
        expect_contains "alpha" "$dry_out" "configured secrets ALPHA_ONE:keepass ALPHA_TWO:cat"
        expect_lacks "alpha" "$dry_out" "GITHUB_TOKEN"

        reset_records
        dry_out="$(dry_run "minimal" --profile minimal)"
        expect_contains "minimal" "$dry_out" \
          "launch settings:     $personas/minimal/launch.json (absent -- no default flags, no default workdir and no configured secrets)"
        expect_secrets "minimal" "$dry_out" "<none>"
        if [[ -e "$STUB_KEEPASS_ARGS" ]]; then
          fail "minimal: no secret retrieval may have run, got: $(cat "$STUB_KEEPASS_ARGS")"
        fi

        mkdir -p "$HOME/.config/pi-sandbox/kubeconfigs" "$work/kube configs"

        unset PI_SANDBOX__KUBECONFIG_DIR
        reset_records
        dry_out="$(dry_run "kubeconfig dir unset" --profile kubeconfig-dir)"
        expect_contains "kubeconfig dir unset" "$dry_out" \
          "--add (live-shared): $HOME/.config/pi-sandbox/kubeconfigs"
        expect_secrets "kubeconfig dir unset" "$dry_out" "KUBECONFIG"

        set +e
        dry_out="$(PI_SANDBOX__KUBECONFIG_DIR="" bash "$launcher" --dry-run --profile kubeconfig-dir 2>&1)"
        kubeconfig_status=$?
        set -e
        [ "$kubeconfig_status" -eq 0 ] ||
          fail "kubeconfig dir empty: the launcher's --dry-run failed (exit $kubeconfig_status): $dry_out"
        expect_contains "kubeconfig dir empty" "$dry_out" \
          "--add (live-shared): $HOME/.config/pi-sandbox/kubeconfigs"

        set +e
        dry_out="$(PI_SANDBOX__KUBECONFIG_DIR="$work/kube configs" bash "$launcher" --dry-run --profile kubeconfig-dir 2>&1)"
        kubeconfig_status=$?
        set -e
        [ "$kubeconfig_status" -eq 0 ] ||
          fail "kubeconfig dir with spaces: the launcher's --dry-run failed (exit $kubeconfig_status): $dry_out"
        expect_contains "kubeconfig dir with spaces" "$dry_out" \
          "--add (live-shared): $work/kube configs"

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
        expect_lacks "precedence secrets" "$dry_out" "defaults-name-"
        expect_contains "precedence secrets" "$dry_out" \
          "--add (live-shared): $work/mono $HOME/kube/configs $HOME/kube/configs"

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
        rm -f "$TMPDIR"/start-agent-secret-* 2>/dev/null || true
        reset_records
        set +e
        launch_out="$(FAKE_KEEPASS_STATUS=3 bash "$launcher" --dry-run 2>&1)"
        set -e
        kept="$(find "$TMPDIR" -maxdepth 1 -type f -name 'start-agent-secret-GITHUB_TOKEN-*' | head -n 1)"
        [ -n "$kept" ] || fail "stderr failure: the failed retrieval kept no helper stderr file"
        grep -Fq -- 'keepass stub: fixture diagnosis' "$kept" ||
          fail "stderr failure: the kept file does not hold the helper's own stderr"

        reset_records
        unset FAKE_KEEPASS_STATUS
        dry_out="$(dry_run "non-disclosure")"
        for value in "$KEEPASS_VALUE_FOUR" "$KEEPASS_VALUE_TWO" "$CAT_VALUE"; do
          expect_lacks "non-disclosure" "$dry_out" "$value"
          expect_lacks "non-disclosure" "$(records)" "$value"
        done
        expect_contains "non-disclosure" "$dry_out" "GITHUB_TOKEN"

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

        shipped="$personaLaunchLib"
        grep -Fq -- 'readonly LAUNCH_SECRET_STDERR_DIR="/tmp"' "$shipped" ||
          fail "fixed stderr dir: the shipped library no longer keeps its files under a literal /tmp"
        if grep -Fq -- 'TMPDIR' "$shipped"; then
          fail "fixed stderr dir: the shipped library reads TMPDIR"
        fi
        grep -Fq -- 'readonly LAUNCH_SECRET_STDERR_DIR="''${TMPDIR:?}"' "$launcher" ||
          fail "fixed stderr dir: only the build-time harness variant is redirected"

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

        rm -rf "$personas/shared/agent"
        reset_records
        dry_out="$(dry_run "no shared agent tree" --profile work)"
        expect_contains "no shared agent tree" "$dry_out" \
          "shared agent tree:   $personas/shared/agent (absent -- personas/<name>/agent/ is the only agent config tree layered in)"
        expect_contains "no shared agent tree" "$dry_out" \
          "agent config tree:   $personas/work/agent"
        expect_secrets "no shared agent tree" "$dry_out" \
          "EXA_API_KEY GITHUB_TOKEN LLAMA_API_KEY KUBECONFIG"

        touch $out
      '';
}
