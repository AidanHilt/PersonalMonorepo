#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: gen-profile.sh --base <profile.base.json> --out <file> \
  --webhook-url <url> --workdir <path> \
  [--add <path>]... [--clone <path>]... [--state-dir <path>] \
  [--read <path>]... [--allow-var NAME]... [--exec-dir <path>]... \
  [--common-profile <path>] [--unix-socket <path>]... [--os linux|darwin]
       gen-profile.sh --self-test

  --allow-var NAME   Allow-list the environment variable NAME in the
                      generated profile's top-level environment.
                      allow_vars (repeatable). NAMES only -- values are
                      never passed here or written to the profile.
  --common-profile PATH
                      The shared base profile this persona's profile
                      extends by name. Read only when --exec-dir is given
                      and the base profile declares no
                      command_policies.commands of its own: its deny-only
                      commands object is then repeated verbatim into the
                      generated document, which is what licenses
                      executable_dirs there. A deny declared locally
                      resolves identically to the same deny inherited, so
                      nothing is granted; without it the composition fails
                      rather than dropping the exec-dir entries.
  --exec-dir PATH    Append PATH to the generated profile's top-level
                      command_policies.executable_dirs array (repeatable),
                      creating that array if the base profile has none.
                      Used for multi-call tools' libexec directories (e.g.
                      git's libexec/git-core), which nono's tool sandbox
                      denies for exec unless they are reachable through
                      PATH or listed in executable_dirs. The profile
                      document nono is handed must declare its own
                      command_policies.commands object, because nono
                      validates a document before it resolves extends; see
                      --common-profile for the inherited case.
  --unix-socket PATH Append PATH to filesystem.unix_socket -- the CONNECT
                      grant -- (repeatable), creating that array if the
                      base profile has none. Used for a per-launch host
                      socket (the voice launch helper's), so the grant names
                      exactly one path instead of a directory range.
EOF
}

BASE=""
OUT=""
WEBHOOK_URL=""
WORKDIR=""
STATE_DIR=""
OS_OVERRIDE=""
ADD_PATHS=()
CLONE_PATHS=()
READ_PATHS=()
ALLOW_VARS=()
EXEC_DIRS=()
COMMON_PROFILE_SRC=""
UNIX_SOCKETS=()
SELF_TEST=0

validate_var_name() {
  local name="$1"
  if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "gen-profile.sh: invalid --allow-var name: $name (must match ^[A-Za-z_][A-Za-z0-9_]*$)" >&2
    return 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --base)
    BASE="${2:?--base requires a path argument}"
    shift 2
    ;;
  --out)
    OUT="${2:?--out requires a path argument}"
    shift 2
    ;;
  --webhook-url)
    WEBHOOK_URL="${2:?--webhook-url requires a URL argument}"
    shift 2
    ;;
  --workdir)
    WORKDIR="${2:?--workdir requires a path argument}"
    shift 2
    ;;
  --state-dir)
    STATE_DIR="${2:?--state-dir requires a path argument}"
    shift 2
    ;;
  --add)
    ADD_PATHS+=("${2:?--add requires a path argument}")
    shift 2
    ;;
  --clone)
    CLONE_PATHS+=("${2:?--clone requires a path argument}")
    shift 2
    ;;
  --read)
    READ_PATHS+=("${2:?--read requires a path argument}")
    shift 2
    ;;
  --allow-var)
    allow_var="${2:?--allow-var requires a NAME argument}"
    validate_var_name "$allow_var" || exit 1
    ALLOW_VARS+=("$allow_var")
    shift 2
    ;;
  --exec-dir)
    EXEC_DIRS+=("${2:?--exec-dir requires a path argument}")
    shift 2
    ;;
  --common-profile)
    COMMON_PROFILE_SRC="${2:?--common-profile requires a path argument}"
    shift 2
    ;;
  --unix-socket)
    UNIX_SOCKETS+=("${2:?--unix-socket requires a path argument}")
    shift 2
    ;;
  --os)
    OS_OVERRIDE="${2:?--os requires linux or darwin}"
    shift 2
    ;;
  --self-test)
    SELF_TEST=1
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "gen-profile.sh: unknown argument: $1" >&2
    usage >&2
    exit 1
    ;;
  esac
done

order_preserving_dedupe() {
  awk '!seen[$0]++'
}

closure_of() {
  local root="$1"
  if [[ -n "${GEN_PROFILE_CLOSURE_CMD:-}" ]]; then
    # shellcheck disable=SC2086
    $GEN_PROFILE_CLOSURE_CMD "$root"
  else
    nix-store -qR "$root"
  fi
}

detect_os() {
  if [[ -n "$OS_OVERRIDE" ]]; then
    printf '%s\n' "$OS_OVERRIDE"
    return
  fi
  case "$(uname -s)" in
  Darwin) printf 'darwin\n' ;;
  *) printf 'linux\n' ;;
  esac
}

build_profile() {
  local out="$1" base="$2" webhook_url="$3" os="$4" workdir="$5" state_dir="$6"
  shift 6

  local read_paths=() add_paths=() clone_paths=() allow_var_names=()
  local exec_dir_paths=() unix_socket_paths=()
  local section=read
  local arg
  for arg in "$@"; do
    if [[ "$arg" == "--" ]]; then
      case "$section" in
      read) section=add ;;
      add) section=clone ;;
      clone) section=allow_var ;;
      allow_var) section=exec_dir ;;
      exec_dir) section=unix_socket ;;
      esac
      continue
    fi
    case "$section" in
    read) read_paths+=("$arg") ;;
    add) add_paths+=("$arg") ;;
    clone) clone_paths+=("$arg") ;;
    allow_var) allow_var_names+=("$arg") ;;
    exec_dir) exec_dir_paths+=("$arg") ;;
    unix_socket) unix_socket_paths+=("$arg") ;;
    esac
  done

  if [[ ! -f "$base" ]]; then
    echo "gen-profile.sh: base profile not found: $base" >&2
    return 1
  fi

  local tmp_profile
  tmp_profile="$(mktemp)"

  jq --arg url "$webhook_url" \
    'walk(if type == "string" then gsub("__APPROVAL_WEBHOOK_URL__"; $url) else . end)' \
    "$base" >"$tmp_profile"

  local reads_file
  reads_file="$(mktemp)"
  local merged_file
  merged_file="$(mktemp)"
  local cp_file
  cp_file="$(mktemp)"
  local allow_vars_file
  allow_vars_file="$(mktemp)"
  local exec_dirs_file
  exec_dirs_file="$(mktemp)"
  local exec_dirs_profile
  exec_dirs_profile="$(mktemp)"
  local common_commands_file
  common_commands_file="$(mktemp)"
  local unix_sockets_file
  unix_sockets_file="$(mktemp)"
  local unix_sockets_profile
  unix_sockets_profile="$(mktemp)"
  trap 'rm -f "${tmp_profile:-}" "${reads_file:-}" "${merged_file:-}" "${cp_file:-}" "${allow_vars_file:-}" "${exec_dirs_file:-}" "${exec_dirs_profile:-}" "${common_commands_file:-}" "${unix_sockets_file:-}" "${unix_sockets_profile:-}"; trap - RETURN' RETURN

  process_read_arg() {
    local rp="$1" closure_out
    if [[ "$rp" == /nix/store/* ]]; then
      if closure_out="$(closure_of "$rp" 2>/dev/null)"; then
        printf '%s\n' "$closure_out"
      else
        printf '%s\n' "$rp"
      fi
    else
      printf '%s\n' "$rp"
    fi
  }

  if [[ "$os" == "linux" ]]; then
    {
      closure_of "/run/current-system/sw" || true
      local rp
      for rp in "${read_paths[@]}"; do
        process_read_arg "$rp"
      done
    } | order_preserving_dedupe >"$reads_file"
  else
    {
      local rp
      for rp in "${read_paths[@]}"; do
        printf '%s\n' "$rp"
      done
    } | order_preserving_dedupe >"$reads_file"
  fi

  local non_store_reads=()
  local rp
  for rp in "${read_paths[@]}"; do
    [[ "$rp" == /nix/store/* ]] || non_store_reads+=("$rp")
  done

  local rw_paths=("$workdir")
  if [[ -n "$state_dir" ]]; then
    rw_paths+=("$state_dir")
  fi
  local p
  for p in "${add_paths[@]}"; do
    rw_paths+=("$p")
  done
  for p in "${clone_paths[@]}"; do
    rw_paths+=("$p")
  done
  local rw_json
  rw_json="$(printf '%s\n' "${rw_paths[@]}" | jq -R -s -c 'split("\n") | map(select(length > 0))')"

  jq --rawfile reads "$reads_file" --argjson rw "$rw_json" '
    .filesystem.read = ((.filesystem.read // []) + ($reads | split("\n") | map(select(length > 0)))) |
    .filesystem.allow = ((.filesystem.allow // []) + $rw)
  ' "$tmp_profile" >"$merged_file"

  local non_store_json
  non_store_json="$(printf '%s\n' "${non_store_reads[@]:-}" | jq -R -s -c 'split("\n") | map(select(length > 0))')"
  jq --argjson extra "$non_store_json" '
    if (($extra | length) > 0) and ((.command_policies.commands | type) == "object") then
      .command_policies.commands |= with_entries(
        (try (.value.from.session.sandbox.fs_read) catch null) as $fsread |
        if ($fsread | type) == "array" then
          .value.from.session.sandbox.fs_read = ($fsread + $extra)
        else . end
      )
    else . end
  ' "$merged_file" >"$cp_file"

  local allow_vars_json
  allow_vars_json="$(printf '%s\n' "${allow_var_names[@]:-}" | jq -R -s -c 'split("\n") | map(select(length > 0))')"
  jq --argjson extra "$allow_vars_json" '
    if (($extra | length) > 0) then
      .environment.allow_vars = ((.environment.allow_vars // []) + $extra)
    else . end
  ' "$cp_file" >"$allow_vars_file"

  # Step 7: nono validates the document it is handed BEFORE it resolves
  # `extends`, and rejects command_policies.executable_dirs on one that declares
  # no command_policies.commands of its own (inherited commands do not count).
  # A persona profile that inherits its commands from the shared base therefore
  # gets that base's deny-only commands repeated here verbatim -- a deny declared
  # locally resolves identically to the same deny inherited, so this grants
  # nothing and merely makes the document self-licensing. Without such a base the
  # composition fails rather than dropping the exec-dir entries.
  local exec_base="$allow_vars_file"
  if [[ "${#exec_dir_paths[@]}" -gt 0 ]]; then
    if ! jq -e '((.command_policies.commands | type) == "object") and ((.command_policies.commands | length) > 0)' \
      "$exec_base" >/dev/null 2>&1; then
      if [[ -z "$COMMON_PROFILE_SRC" ]]; then
        echo "gen-profile.sh: $base declares no command_policies.commands of its own, so nono would reject the --exec-dir entries (${exec_dir_paths[*]}): declare the profile's deny-only command policy in the profile file itself, as personas/dm/profile.base.json does, or pass --common-profile <the shared base it extends>." >&2
        return 1
      fi
      if [[ ! -f "$COMMON_PROFILE_SRC" ]]; then
        echo "gen-profile.sh: --common-profile does not name a file: $COMMON_PROFILE_SRC" >&2
        return 1
      fi
      if ! jq -e '((.command_policies.commands | type) == "object") and ((.command_policies.commands | length) > 0)' \
        "$COMMON_PROFILE_SRC" >/dev/null 2>&1; then
        echo "gen-profile.sh: neither $base nor its shared base $COMMON_PROFILE_SRC declares a non-empty command_policies.commands, so nono would reject the --exec-dir entries (${exec_dir_paths[*]}) and there is nothing to repeat." >&2
        return 1
      fi
      jq --slurpfile common "$COMMON_PROFILE_SRC" '
        .command_policies = ((.command_policies // {}) + {"commands": $common[0].command_policies.commands})
      ' "$allow_vars_file" >"$common_commands_file"
      exec_base="$common_commands_file"
      echo "gen-profile.sh: note: $base declares no command_policies.commands of its own, so the shared base's deny-only commands were repeated into this launch profile to license command_policies.executable_dirs (nono validates the document before it resolves extends)." >&2
    fi
    {
      jq -r '(.command_policies.executable_dirs // []) | .[]' "$exec_base"
      printf '%s\n' "${exec_dir_paths[@]}"
    } | order_preserving_dedupe >"$exec_dirs_file"
    jq --rawfile exec_dirs "$exec_dirs_file" '
      .command_policies.executable_dirs =
        ($exec_dirs | split("\n") | map(select(length > 0)))
    ' "$exec_base" >"$exec_dirs_profile"
  else
    cp "$allow_vars_file" "$exec_dirs_profile"
  fi

  # Step 8: filesystem.unix_socket (the CONNECT grant) gains every
  # --unix-socket path, merged through the same dedupe. Nothing is written when
  # none is given.
  if [[ "${#unix_socket_paths[@]}" -gt 0 ]]; then
    {
      jq -r '(.filesystem.unix_socket // []) | .[]' "$exec_dirs_profile"
      printf '%s\n' "${unix_socket_paths[@]}"
    } | order_preserving_dedupe >"$unix_sockets_file"
    jq --rawfile sockets "$unix_sockets_file" '
      .filesystem.unix_socket = ($sockets | split("\n") | map(select(length > 0)))
    ' "$exec_dirs_profile" >"$unix_sockets_profile"
  else
    cp "$exec_dirs_profile" "$unix_sockets_profile"
  fi

  # Step 9: validate and write atomically.
  if ! jq empty "$unix_sockets_profile" 2>/dev/null; then
    echo "gen-profile.sh: generated profile is not valid JSON" >&2
    return 1
  fi

  local out_dir out_tmp
  out_dir="$(dirname "$out")"
  mkdir -p "$out_dir"
  out_tmp="$(mktemp "$out_dir/.gen-profile.XXXXXX")"
  mv "$unix_sockets_profile" "$out_tmp"
  mv -f "$out_tmp" "$out"
}

self_test() {
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir:-}"; trap - RETURN' RETURN

  local base="$tmp_dir/base.json"
  cat >"$base" <<'EOF'
{
  "extends": "default",
  "network": {
    "approval_backends": {
      "dialog": { "type": "webhook", "url": "__APPROVAL_WEBHOOK_URL__" }
    }
  },
  "environment": { "allow_vars": ["PATH", "PI_*"] },
  "filesystem": { "allow": [], "read": [], "unix_socket": [] },
  "command_policies": {
    "commands": {
      "update": { "from": { "session": "deny" } },
      "nix": {
        "from": {
          "session": {
            "sandbox": {
              "fs_read": ["/nix/store", "/nix/var/nix"]
            }
          }
        }
      }
    }
  }
}
EOF

  local fake_closure="$tmp_dir/fake-closure.sh"
  cat >"$fake_closure" <<'EOF'
#!/usr/bin/env bash
case "$1" in
/run/current-system/sw)
  printf '/nix/store/aaa-base\n/nix/store/bbb-shared\n/nix/store/aaa-base\n'
  ;;
/nix/store/good-closure-root)
  printf '/nix/store/bbb-shared\n/nix/store/ccc-extra\n'
  ;;
/nix/store/bad-closure-root)
  exit 1
  ;;
*)
  printf '/UNEXPECTED-CLOSURE-CALL\n'
  ;;
esac
EOF
  chmod +x "$fake_closure" 2>/dev/null || true

  local fail=0

  # --- Linux build: d
  local out_linux="$tmp_dir/out-linux.json"
  GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
    "$out_linux" "$base" "http://127.0.0.1:9999/tok" "linux" \
    "$tmp_dir/workdir" "" \
    "/nix/store/good-closure-root" "/nix/store/bad-closure-root" "$tmp_dir/plain-read" -- -- -- \
    "MY_FIRST_SECRET" "MY_SECOND_SECRET" "MY_THIRD_SECRET" -- \
    "/nix/store/git-pkg/libexec/git-core" \
    "/nix/store/git-pkg/libexec/git-core" >/dev/null

  local url
  url="$(jq -r '.network.approval_backends.dialog.url' "$out_linux")"
  if [[ "$url" != "http://127.0.0.1:9999/tok" ]]; then
    echo "self-test FAIL: webhook url not substituted: $url" >&2
    fail=1
  fi

  local reads
  reads="$(jq -c '.filesystem.read' "$out_linux")"
  local expected_reads="[\"/nix/store/aaa-base\",\"/nix/store/bbb-shared\",\"/nix/store/ccc-extra\",\"/nix/store/bad-closure-root\",\"$tmp_dir/plain-read\"]"
  if [[ "$reads" != "$expected_reads" ]]; then
    echo "self-test FAIL: linux filesystem.read mismatch: got $reads want $expected_reads" >&2
    fail=1
  fi

  local allow
  allow="$(jq -c '.filesystem.allow' "$out_linux")"
  if [[ "$allow" != "[\"$tmp_dir/workdir\"]" ]]; then
    echo "self-test FAIL: workdir not granted read-write: $allow" >&2
    fail=1
  fi

  local nix_fs_read
  nix_fs_read="$(jq -c '.command_policies.commands.nix.from.session.sandbox.fs_read' "$out_linux")"
  local expected_nix_fs_read="[\"/nix/store\",\"/nix/var/nix\",\"$tmp_dir/plain-read\"]"
  if [[ "$nix_fs_read" != "$expected_nix_fs_read" ]]; then
    echo "self-test FAIL: nix command_policies fs_read mismatch: got $nix_fs_read want $expected_nix_fs_read" >&2
    fail=1
  fi

  local update_policy
  update_policy="$(jq -c '.command_policies.commands.update' "$out_linux")"
  if [[ "$update_policy" != '{"from":{"session":"deny"}}' ]]; then
    echo "self-test FAIL: deny-only command_policies entry was mutated: $update_policy" >&2
    fail=1
  fi

  # --allow-var names are appended, in order, after the base's own entries.
  local allow_vars
  allow_vars="$(jq -c '.environment.allow_vars' "$out_linux")"
  local expected_allow_vars='["PATH","PI_*","MY_FIRST_SECRET","MY_SECOND_SECRET","MY_THIRD_SECRET"]'
  if [[ "$allow_vars" != "$expected_allow_vars" ]]; then
    echo "self-test FAIL: environment.allow_vars mismatch: got $allow_vars want $expected_allow_vars" >&2
    fail=1
  fi

  # --exec-dir paths are merged into command_policies.executable_dirs: created
  # here (the base fixture has none), duplicate argument deduped.
  local exec_dirs_linux
  exec_dirs_linux="$(jq -c '.command_policies.executable_dirs' "$out_linux")"
  local expected_exec_dirs_linux='["/nix/store/git-pkg/libexec/git-core"]'
  if [[ "$exec_dirs_linux" != "$expected_exec_dirs_linux" ]]; then
    echo "self-test FAIL: command_policies.executable_dirs not created/deduped: got $exec_dirs_linux want $expected_exec_dirs_linux" >&2
    fail=1
  fi

  # --- Darwin build
  local out_darwin="$tmp_dir/out-darwin.json"
  GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
    "$out_darwin" "$base" "http://127.0.0.1:9999/tok" "darwin" \
    "$tmp_dir/workdir" "" \
    "/nix/store/good-closure-root" "$tmp_dir/plain-read2" -- -- -- -- -- \
    "$tmp_dir/launch.sock" >/dev/null

  local reads_darwin
  reads_darwin="$(jq -c '.filesystem.read' "$out_darwin")"
  local expected_reads_darwin="[\"/nix/store/good-closure-root\",\"$tmp_dir/plain-read2\"]"
  if [[ "$reads_darwin" != "$expected_reads_darwin" ]]; then
    echo "self-test FAIL: darwin filesystem.read mismatch: got $reads_darwin want $expected_reads_darwin" >&2
    fail=1
  fi

  local allow_vars_darwin
  allow_vars_darwin="$(jq -c '.environment.allow_vars' "$out_darwin")"
  if [[ "$allow_vars_darwin" != '["PATH","PI_*"]' ]]; then
    echo "self-test FAIL: darwin environment.allow_vars mismatch: got $allow_vars_darwin want [\"PATH\",\"PI_*\"]" >&2
    fail=1
  fi

  local exec_dirs_darwin
  exec_dirs_darwin="$(jq -c '.command_policies.executable_dirs' "$out_darwin")"
  if [[ "$exec_dirs_darwin" != "null" ]]; then
    echo "self-test FAIL: command_policies.executable_dirs was added without any --exec-dir: $exec_dirs_darwin" >&2
    fail=1
  fi

  local unix_sockets_darwin
  unix_sockets_darwin="$(jq -c '.filesystem.unix_socket' "$out_darwin")"
  local expected_unix_sockets_darwin="[\"$tmp_dir/launch.sock\"]"
  if [[ "$unix_sockets_darwin" != "$expected_unix_sockets_darwin" ]]; then
    echo "self-test FAIL: filesystem.unix_socket mismatch: got $unix_sockets_darwin want $expected_unix_sockets_darwin" >&2
    fail=1
  fi

  local unix_sockets_linux
  unix_sockets_linux="$(jq -c '.filesystem.unix_socket' "$out_linux")"
  if [[ "$unix_sockets_linux" != "[]" ]]; then
    echo "self-test FAIL: filesystem.unix_socket changed without any --unix-socket: $unix_sockets_linux" >&2
    fail=1
  fi

  local base_with_exec="$tmp_dir/base-with-exec-dirs.json"
  jq '.command_policies.executable_dirs = ["/opt/already-there", "/nix/store/git-pkg/libexec/git-core"]' \
    "$base" >"$base_with_exec"

  local out_exec_append="$tmp_dir/out-exec-append.json"
  GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
    "$out_exec_append" "$base_with_exec" "http://127.0.0.1:9999/tok" "darwin" \
    "$tmp_dir/workdir" "" \
    -- -- -- -- \
    "/nix/store/git-pkg/libexec/git-core" \
    "/nix/store/new-pkg/libexec/helpers" >/dev/null

  local exec_dirs_append
  exec_dirs_append="$(jq -c '.command_policies.executable_dirs' "$out_exec_append")"
  local expected_exec_dirs_append='["/opt/already-there","/nix/store/git-pkg/libexec/git-core","/nix/store/new-pkg/libexec/helpers"]'
  if [[ "$exec_dirs_append" != "$expected_exec_dirs_append" ]]; then
    echo "self-test FAIL: command_policies.executable_dirs append mismatch: got $exec_dirs_append want $expected_exec_dirs_append" >&2
    fail=1
  fi

  # A deny-only commands entry is a declaration of its own, so --exec-dir is
  # composed beside it: that is the shape personas/dm/profile.base.json relies
  # on (its six deny-only commands license the launcher's exec dir).
  local base_deny_only="$tmp_dir/base-deny-only.json"
  jq 'del(.command_policies.commands.nix)' "$base" >"$base_deny_only"
  local out_deny_only="$tmp_dir/out-deny-only.json"
  GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
    "$out_deny_only" "$base_deny_only" "http://127.0.0.1:9999/tok" "darwin" \
    "$tmp_dir/workdir" "" -- -- -- -- \
    "/nix/store/git-pkg/libexec/git-core" >/dev/null

  local exec_dirs_deny_only
  exec_dirs_deny_only="$(jq -c '.command_policies.executable_dirs' "$out_deny_only")"
  if [[ "$exec_dirs_deny_only" != '["/nix/store/git-pkg/libexec/git-core"]' ]]; then
    echo "self-test FAIL: --exec-dir was not composed beside a deny-only commands declaration: $exec_dirs_deny_only" >&2
    fail=1
  fi

  # A profile document with no command_policies.commands of its own (absent, or
  # an empty object) cannot carry executable_dirs: nono rejects the document
  # before it resolves extends, so composition refuses instead.
  local variant
  for variant in no-commands empty-commands; do
    case "$variant" in
    no-commands) jq 'del(.command_policies)' "$base" >"$tmp_dir/base-$variant.json" ;;
    empty-commands) jq '.command_policies = {"commands": {}}' "$base" >"$tmp_dir/base-$variant.json" ;;
    esac
    local out_variant="$tmp_dir/out-$variant.json"
    if GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
      "$out_variant" "$tmp_dir/base-$variant.json" "http://127.0.0.1:9999/tok" "darwin" \
      "$tmp_dir/workdir" "" -- -- -- -- \
      "/nix/store/git-pkg/libexec/git-core" >/dev/null 2>&1; then
      echo "self-test FAIL: --exec-dir was accepted for a base profile with no command_policies.commands of its own ($variant)" >&2
      fail=1
    fi
    if [[ -e "$out_variant" ]]; then
      echo "self-test FAIL: a rejected --exec-dir composition still wrote $out_variant" >&2
      fail=1
    fi
  done

  # The inherited-common-base case: a persona profile that declares no commands
  # of its own still launches when the shared base it extends carries the
  # deny-only policy. That policy is repeated into the generated document
  # verbatim -- a deny declared locally resolves identically to the same deny
  # inherited -- so the --exec-dir entries are never dropped and nothing is
  # granted.
  local common_with_denies="$tmp_dir/common-with-denies.json"
  cat >"$common_with_denies" <<'EOF'
{
  "command_policies": {
    "commands": {
      "update": { "from": { "session": "deny" } },
      "nixos-rebuild": { "from": { "session": "deny" } }
    }
  }
}
EOF
  local expected_repeated
  expected_repeated="$(jq -c '.command_policies.commands' "$common_with_denies")"
  for variant in no-commands empty-commands; do
    COMMON_PROFILE_SRC="$common_with_denies"
    local out_common="$tmp_dir/out-common-$variant.json"
    if ! GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
      "$out_common" "$tmp_dir/base-$variant.json" "http://127.0.0.1:9999/tok" "darwin" \
      "$tmp_dir/workdir" "" -- -- -- -- \
      "/nix/store/git-pkg/libexec/git-core" >/dev/null; then
      echo "self-test FAIL: --exec-dir was refused for a profile inheriting its commands from the shared base ($variant)" >&2
      fail=1
    elif [[ ! -f "$out_common" ]]; then
      echo "self-test FAIL: an accepted --exec-dir composition wrote nothing ($variant)" >&2
      fail=1
    else
      local repeated_commands
      repeated_commands="$(jq -c '.command_policies.commands' "$out_common")"
      if [[ "$repeated_commands" != "$expected_repeated" ]]; then
        echo "self-test FAIL: the shared base's deny-only commands were not repeated verbatim ($variant): got $repeated_commands want $expected_repeated" >&2
        fail=1
      fi
      local exec_dirs_common
      exec_dirs_common="$(jq -c '.command_policies.executable_dirs' "$out_common")"
      if [[ "$exec_dirs_common" != '["/nix/store/git-pkg/libexec/git-core"]' ]]; then
        echo "self-test FAIL: --exec-dir was not composed for a profile inheriting its commands ($variant): $exec_dirs_common" >&2
        fail=1
      fi
    fi
  done

  # A shared base that declares no commands of its own either licenses nothing:
  # refuse, and write no output.
  local common_no_commands="$tmp_dir/common-no-commands.json"
  jq 'del(.command_policies)' "$common_with_denies" >"$common_no_commands"
  COMMON_PROFILE_SRC="$common_no_commands"
  local out_common_none="$tmp_dir/out-common-none.json"
  if GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
    "$out_common_none" "$tmp_dir/base-no-commands.json" "http://127.0.0.1:9999/tok" "darwin" \
    "$tmp_dir/workdir" "" -- -- -- -- \
    "/nix/store/git-pkg/libexec/git-core" >/dev/null 2>&1; then
    echo "self-test FAIL: --exec-dir was accepted for a shared base with no command_policies.commands either" >&2
    fail=1
  fi
  if [[ -e "$out_common_none" ]]; then
    echo "self-test FAIL: a rejected --exec-dir composition still wrote $out_common_none" >&2
    fail=1
  fi
  COMMON_PROFILE_SRC=""

  local extends_scalar
  extends_scalar="$(jq -c '.extends' "$out_linux")"
  if [[ "$extends_scalar" != '"default"' ]]; then
    echo "self-test FAIL: a scalar extends entry was rewritten: $extends_scalar" >&2
    fail=1
  fi

  local base_inheriting="$tmp_dir/base-inheriting.json"
  jq '.extends = ["pi-sandbox-common"]' "$base" >"$base_inheriting"
  local out_inheriting="$tmp_dir/out-inheriting.json"
  GEN_PROFILE_CLOSURE_CMD="bash $fake_closure" build_profile \
    "$out_inheriting" "$base_inheriting" "http://127.0.0.1:9999/tok" "darwin" \
    "$tmp_dir/workdir" "" -- -- -- -- -- -- >/dev/null

  local extends_array
  extends_array="$(jq -c '.extends' "$out_inheriting")"
  if [[ "$extends_array" != '["pi-sandbox-common"]' ]]; then
    echo "self-test FAIL: an extends array was resolved or rewritten: $extends_array" >&2
    fail=1
  fi

  if [[ "$fail" -eq 0 ]]; then
    echo "self-test: PASS"
    return 0
  fi
  return 1
}

main() {
  if [[ "$SELF_TEST" -eq 1 ]]; then
    self_test
    exit $?
  fi

  if [[ -z "$BASE" || -z "$OUT" || -z "$WEBHOOK_URL" || -z "$WORKDIR" ]]; then
    echo "gen-profile.sh: --base, --out, --webhook-url, and --workdir are required" >&2
    usage >&2
    exit 1
  fi

  local os
  os="$(detect_os)"

  if [[ "$os" == "darwin" ]]; then
    :
  fi

  local args=()
  local rp
  for rp in "${READ_PATHS[@]}"; do
    args+=("$rp")
  done
  args+=("--")
  local p
  for p in "${ADD_PATHS[@]}"; do
    args+=("$p")
  done
  args+=("--")
  for p in "${CLONE_PATHS[@]}"; do
    args+=("$p")
  done
  args+=("--")
  local av
  for av in "${ALLOW_VARS[@]:-}"; do
    [ -n "$av" ] || continue
    args+=("$av")
  done
  args+=("--")
  local ed
  for ed in "${EXEC_DIRS[@]:-}"; do
    [ -n "$ed" ] || continue
    args+=("$ed")
  done
  args+=("--")
  local us
  for us in "${UNIX_SOCKETS[@]:-}"; do
    [ -n "$us" ] || continue
    args+=("$us")
  done

  build_profile "$OUT" "$BASE" "$WEBHOOK_URL" "$os" "$WORKDIR" "$STATE_DIR" "${args[@]}"
  echo "gen-profile.sh: wrote $OUT"
}

main
