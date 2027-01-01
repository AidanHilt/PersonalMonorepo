#include stack-paths
#include pi-writes

# shellcheck disable=SC2329
build_stack_bundle() {
  local bundle="$1" ref out present=0 missing="" skill_md
  ref="$(stack_flake_ref)#$bundle"
  if ! out="$(nix build "$ref" --no-link --print-out-paths)"; then
    echo "error: failed to build $bundle from the stack instance $STACK_DIR (flake reference $ref)." >&2
    return 1
  fi
  if [ -z "$out" ]; then
    echo "error: nix build $ref printed no output path." >&2
    return 1
  fi
  case "$bundle" in
  pi-extra-extensions)
    [ -d "$out/node_modules" ] || missing="node_modules/"
    ;;
  pi-extra-skills)
    for skill_md in "$out"/*/SKILL.md; do
      if [ -f "$skill_md" ]; then
        present=1
        break
      fi
    done
    [ "$present" = 1 ] || missing="<skill>/SKILL.md"
    ;;
  *)
    echo "error: build_stack_bundle does not know the bundle '$bundle'." >&2
    return 1
    ;;
  esac
  if [ -n "$missing" ]; then
    echo "error: $ref produced $out, which has no $missing -- not a $bundle bundle, so nothing is seeded. A stack source tree answers this way for a flake reference with no explicit path: scheme (stack_flake_ref)." >&2
    return 1
  fi
  printf '%s\n' "$out"
}

# shellcheck disable=SC2329
tar_copy_to_pi() {
  local src="$1" dest="$2"
  sudo -u pi mkdir -p "$dest"
  if [ -d "$src" ]; then
    tar -cf - -C "$src" . | sudo -u pi tar -xf - -C "$dest"
  else
    tar -cf - -C "$(dirname "$src")" "$(basename "$src")" | sudo -u pi tar -xf - -C "$dest"
  fi
}

# shellcheck disable=SC2329
layer_agent_config_trees() {
  local shared="$1" persona="$2" dest="$3"
  if [ -d "$shared" ]; then
    tar_copy_to_pi "$shared" "$dest"
    sudo -u pi chmod -R u+w "$dest"
  fi
  tar_copy_to_pi "$persona" "$dest"
  sudo -u pi chmod -R u+w "$dest"
}

# shellcheck disable=SC2329
seed_bundle_as_pi() {
  local src="$1" dest="$2"
  sudo -u pi mkdir -p "$dest"
  sudo -u pi chmod -R u+w "$dest"
  sudo -u pi cp -R --preserve=mode "$src/." "$dest/"
  sudo -u pi chmod -R u+w "$dest"
}

# shellcheck disable=SC2329
seed_shared_auth_link() {
  local agent_dir="$1" shared="$FIXED_PI_HOME/auth.json"
  if sudo -u pi test -e "$agent_dir/auth.json" || sudo -u pi test -L "$agent_dir/auth.json"; then
    echo "==> note: $agent_dir/auth.json already exists -- leaving it as-is (no shared-auth symlink created)." >&2
    return 0
  fi
  if ! sudo -u pi test -e "$shared"; then
    sudo -u pi mkdir -p "$FIXED_PI_HOME"
    printf '{}\n' | sudo -u pi tee "$shared" >/dev/null
    sudo -u pi chmod 600 "$shared"
    echo "==> created the shared auth store $shared (pi-owned, mode 0600)." >&2
  fi
  sudo -u pi ln -s "$shared" "$agent_dir/auth.json"
  echo "==> linked $agent_dir/auth.json -> $shared (one OAuth store shared across profiles)." >&2
}

# shellcheck disable=SC2329
print_dry_run() {
  local nono_run_line payload_line git_identity_note discovered shared_agent_state
  local runtime_file runtime_state go_note nix_note auth_note launch_state workdir_note
  echo "==> --dry-run: no directories created, no helper started, no sudo/nono/setfacl/chmod commands run." >&2
  echo "Resolved (illustrative -- the real webhook URL/profile path are only known once this actually runs):" >&2
  discovered="$(persona_discover)" || return 1
  echo "  nono:                $NONO_BIN" >&2
  echo "  pi:                  $PI_BIN" >&2
  echo "  session name:        $SESSION_NAME" >&2
  echo "  stack source:        $STACK_DIR (the selected stack instance: this launch's personas, gen-profile.sh, lib-common.sh and bundle builds all resolve from it, whatever the stack directory is called)" >&2
  echo "  profile:             $PROFILE_FLAG" >&2
  echo "  personas discovered: $(printf '%s\n' "$discovered" | awk 'NF {printf "%s ", $0}')[every discovered persona launches; behaviours come from personas/<name>/runtime.json, not from the name]" >&2
  runtime_file="$PERSONAS_DIR/$PROFILE_FLAG/$PERSONA_RUNTIME_BASENAME"
  if [ -f "$runtime_file" ]; then
    runtime_state="present"
  else
    runtime_state="absent -- minimal defaults"
  fi
  echo "  runtime settings:    $runtime_file ($runtime_state): gitIdentity=$(persona_runtime_field "$PROFILE_FLAG" gitIdentity) go=$(persona_runtime_field "$PROFILE_FLAG" go) mediatedNix=$(persona_runtime_field "$PROFILE_FLAG" mediatedNix) auth=$(persona_runtime_field "$PROFILE_FLAG" auth)" >&2
  if [ -e "$LAUNCH_SETTINGS_FILE" ]; then
    launch_state="present"
  else
    launch_state="absent -- no default flags, no default workdir and no configured secrets"
  fi
  echo "  launch settings:     $LAUNCH_SETTINGS_FILE ($launch_state)" >&2
  echo "  launch settings:     configured secrets ${LAUNCH_SETTINGS_SECRETS:-<none>} (retrieved for this launch: ${LAUNCH_RETRIEVED_SECRETS:-<none>}), workdir default ${LAUNCH_WORKDIR_PATH:-<none>} (create=$LAUNCH_WORKDIR_CREATE)" >&2
  if [ "$GO_ENABLED" = "1" ]; then
    go_note="$GO_CACHE_DIR and $GO_PATH_DIR (created and exported)"
  else
    go_note="off for this persona"
  fi
  if [ "$MEDIATED_NIX_ENABLED" = "1" ]; then
    nix_note="$NIX_COMMAND_HOME (created)"
  else
    nix_note="off for this persona"
  fi
  if [ "$AUTH_MODE" = "shared" ]; then
    auth_note="linked to the shared store $FIXED_PI_HOME/auth.json unless this persona already has one"
  else
    auth_note="left alone (this persona keeps its own credentials)"
  fi
  echo "  base profile:        $BASE_PROFILE (extends the shared base $COMMON_PROFILE, installed as $SESSIONS_ROOT/$SESSION_NAME/$COMMON_PROFILE_NAME.json beside the launch profile)" >&2
  echo "  agent config tree:   $CONFIG_AGENT_DIR" >&2
  if [ -d "$SHARED_AGENT_DIR" ]; then
    shared_agent_state="present -- layered in first, so a same-path persona file wins"
  else
    shared_agent_state="absent -- personas/<name>/agent/ is the only agent config tree layered in"
  fi
  echo "  shared agent tree:   $SHARED_AGENT_DIR ($shared_agent_state)" >&2
  echo "  agent dir (PI_CODING_AGENT_DIR): $AGENT_DIR" >&2
  workdir_note=""
  if [ -n "$WORKDIR_FLAG" ]; then
    workdir_note=" (from --workdir)"
  fi
  if [ "$LAUNCH_WORKDIR_FROM_SETTINGS" = "1" ]; then
    workdir_note=" (from the launch settings)"
  fi
  echo "  workdir (live-shared): $WORKDIR$workdir_note" >&2
  echo "  nono process HOME:   $HOME (inherited untouched -- nono's own environment is never rewritten)" >&2
  echo "  payload HOME:        $PI_USER_HOME (the 'pi' user's own home; assigned to the command nono launches, never to nono itself. The invoking user's HOME=$HOME stays host-side only.)" >&2
  echo "  read roots:          ${READ_ROOTS[*]}" >&2
  echo "  voice socket dir:    $PICROPHONE_SOCKET_DIR (macOS only: would be created pi-owned, mode 0700, before nono starts -- both profiles grant bind on its direct children)" >&2
  if [ "$VOICE_FLAG" = "1" ]; then
    echo "  voice:               ON (macOS) -- would start the host-side voice-launch-helper as you, then grant the generated profile connect access to its one per-session socket; /voice then launches Picrophone.app through it (the sandbox keeps NO LaunchServices access)" >&2
    echo "  voice socket ACLs:   /bin/chmod +a 'user:$(id -un) allow search' $PICROPHONE_SOCKET_DIR; /bin/chmod +a 'user:$(id -un) allow write,file_inherit,only_inherit' $PICROPHONE_SOCKET_DIR (persistent -- no launch removes them, including one without --voice)" >&2
  else
    echo "  voice:               off (no host-side launch helper is started; /voice reports an actionable warning)" >&2
  fi
  echo "  sound alerts:        'sound_play system-ping' -- macOS starts the host-side sound-alert-helper as you (fixed /usr/bin/afplay system sound, one per-session socket granted connect) in both modes; Linux rings the terminal bell in an interactive session and reports unavailable otherwise; a shell session carries no alert helper, so system-ping reports unavailable there" >&2
  echo "  sound config:        $FIXED_PI_HOME/agent/sound/sounds.json (created silent only when absent; an existing file is never rewritten)" >&2
  echo "  CA bundle:           $CA_BUNDLE (parent dir $CA_BUNDLE_DIR read-granted)" >&2
  echo "  helper log:          ${TMPDIR:-/tmp}/pi-sandbox-helper-$SESSION_NAME.XXXXXX (created by mktemp, mode 0600 -- this launch's approval/voice helper diagnostics; a helper's stdout, which carries the approval helper's bearer token, is discarded and never logged)" >&2
  echo "  extra packages:      ${EXTRA_PKGS:-<none>}" >&2
  echo "  helm (HELM_*):       config=$HELM_CONFIG_HOME cache=$HELM_CACHE_HOME data=$HELM_DATA_HOME (from the profile's environment.set_vars); $HELM_REPOSITORY_CONFIG seeded from $HELM_CHARTS_DIR's Chart.lock files if it doesn't exist yet" >&2
  echo "  exec dirs (command_policies.executable_dirs): ${EXEC_DIRS[*]:-<none>}" >&2
  echo "  extra PATH prefix:   ${EXTRA_PATH:-<none>}" >&2
  echo "  --add (live-shared): ${ADD_PATHS[*]:-<none>}" >&2
  echo "  --clone (live-shared, as --add): ${CLONE_PATHS[*]:-<none>}" >&2
  echo "  secrets (names only, values redacted): ${SECRET_NAMES[*]:-<none>}" >&2
  echo "  allow-listed into profile.json environment.allow_vars (names only): ${ALLOW_VAR_NAMES[*]:-<none>}" >&2
  git_identity_note=""
  [ "$GIT_IDENTITY_MODE" = "--optional" ] && git_identity_note=" (best-effort for this persona: a missing identity only warns)"
  echo "  git config (GIT_CONFIG_* env): safe.directory for every shared path, plus the author identity (user.name/user.email) resolved from $WORKDIR$git_identity_note" >&2
  echo "  Go toolchain env (GOCACHE/GOPATH): $go_note" >&2
  echo "  mediated nix scratch HOME: $nix_note" >&2
  echo "  auth.json:           $auth_note" >&2
  echo >&2
  echo "Live-sharing actions that would be run for each of: ${SHARE_PATHS[*]}" >&2
  case "$(uname -s)" in
  Linux)
    echo "  setfacl -R -m u:pi:rwX <path>; on directories also: find <path> -type d -exec setfacl -m d:u:pi:rwX {} +; find <path> -type d -exec setfacl -m d:u:$(id -un):rwX {} +" >&2
    echo "  setfacl -m u:pi:x <each parent dir of <path>, up to (excluding) '/'>" >&2
    ;;
  Darwin)
    echo "  chmod -R +a 'user:pi allow ...' <path>; chmod -R +a 'user:$(id -un) allow ...' <path>" >&2
    echo "  chmod +a 'user:pi allow search' <each parent dir of <path>, up to (excluding) '/'>" >&2
    ;;
  esac
  echo >&2
  echo "Resolved command (would run as the 'pi' user):" >&2
  nono_run_line="  $NONO_BIN run --profile $SESSIONS_ROOT/$SESSION_NAME/profile.json --allow-cwd"
  [ "$AUDIT_FLAG" = "1" ] && nono_run_line="$nono_run_line --audit-integrity"
  [ "$DETACHED_FLAG" = "1" ] && nono_run_line="$nono_run_line --detached"
  nono_run_line="$nono_run_line --name $SESSION_NAME --"
  payload_line="sh -c \"export HOME=\\\"$PI_USER_HOME\\\"; exec \\\"\$@\\\"\" sh $PI_BIN"
  [ "$RESUME_FLAG" = "1" ] && payload_line="$payload_line --resume"
  {
    echo "  sudo -u pi --preserve-env=$PRESERVE_LIST -- \\"
    echo "    sh -c \"cd \\\"\$1\\\"; shift; export PATH=\\\"${EXTRA_PATH:+$EXTRA_PATH:}\$PATH\\\"; exec \\\"\$@\\\"\" sh $WORKDIR \\"
    echo "    $nono_run_line \\"
    echo "      $payload_line"
  } >&2
}
