#include stack-paths
#include pi-writes

# Preparation: everything that lays this persona's agent dir and this session's
# scratch state down as `pi`, plus the --dry-run report that shows what a launch
# would do without doing any of it.
#
# The seeding invariants are unchanged: never delete the agent dir, only
# add/overwrite specific paths, `sudo -u pi` for every write under
# /var/lib/pi, tar-pipe copies for the config trees.

# build_stack_bundle BUNDLE: builds one of the stack's runtime bundles
# (pi-extra-extensions, pi-extra-skills) from the selected instance and prints its
# store path. The reference is stack_flake_ref's, never a bare path: see that
# function for why the `path:` scheme decides whether the answer is the package
# output or the stack's own source tree.
#
# An output that is not the expected bundle is refused rather than seeded. There
# is deliberately no fallback: a source tree in an agent dir would quietly
# replace this launch's extensions or skills with repository files.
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
    # The one entry every build of this bundle carries and a source tree does
    # not: the shared, hoisted node_modules (picrophone's app bundle included).
    [ -d "$out/node_modules" ] || missing="node_modules/"
    ;;
  pi-extra-skills)
    # pi discovers a skill as a directory holding a SKILL.md.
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

# tar_copy_to_pi SRC DEST: streams SRC (a file or a directory) into DEST as
# `pi`, through a pipe rather than by granting either user direct filesystem
# access into the other's trust domain.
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

# seed_bundle_as_pi lays a built bundle (pi-extra-extensions, pi-extra-skills)
# into a pi-owned directory, keeping the source's file modes: the store's exec
# bits are what make picrophone's helper and Picrophone.app's binary runnable.
# shellcheck disable=SC2329
seed_bundle_as_pi() {
  local src="$1" dest="$2"
  sudo -u pi mkdir -p "$dest"
  # A destination left read-only by an interrupted seed blocks the copy.
  sudo -u pi chmod -R u+w "$dest"
  # --preserve=mode carries the exec bits onto the copy, and restores them on
  # a destination file that already exists without them.
  sudo -u pi cp -R --preserve=mode "$src/." "$dest/"
  # Store modes are read-only and this directory is reseeded in place on every
  # launch. File modes are not part of a Mach-O code signature.
  sudo -u pi chmod -R u+w "$dest"
}

# seed_shared_auth_link AGENT_DIR: for a persona whose runtime settings select
# the shared OAuth store -- points this agent dir's auth.json at
# $FIXED_PI_HOME/auth.json. An auth.json that already exists in any form
# (notably a real file from an earlier login) is left untouched: an existing
# credential is never overwritten, merged, deleted or logged.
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

# print_dry_run: the resolved command, every grant it would make, and every
# directory it would create. Performs no directory creation, no sudo, no helper
# start and no nono call -- secrets are named, never shown.
# shellcheck disable=SC2329
print_dry_run() {
  local nono_run_line payload_line git_identity_note discovered
  local runtime_file runtime_state go_note nix_note auth_note launch_state workdir_note
  echo "==> --dry-run: no directories created, no helper started, no sudo/nono/setfacl/chmod commands run." >&2
  echo "Resolved (illustrative -- the real webhook URL/profile path are only known once this actually runs):" >&2
  # A broken persona directory has to fail the report, not print an empty
  # discovery line: `awk` alone would swallow persona_discover's exit status.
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
