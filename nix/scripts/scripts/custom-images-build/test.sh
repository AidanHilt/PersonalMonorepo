#!/bin/bash
# Harness for custom-images-build, run as the flake check
# "custom-images-build-test" (see mkTest in nix/scripts/flake.nix).
#
# The real built script runs against mocks for git, nix and crane, handed to it
# through its documented CUSTOM_IMAGES_BUILD_{GIT,NIX,CRANE} overrides: nothing
# here reads a Nix store, builds an image or contacts a registry. Every mock
# call appends one line to a shared call log, which is what the ordering and
# "which refs were written" assertions are made against. MOCK_* variables drive
# the scenarios.
#
# Every run gets its stdin from /dev/null: choosing an image is interactive, so
# the harness reaches only the prompt's refusal paths.

# Only for the index assertions below; the script itself uses its own
# build-time-substituted jq.
: "${EXE_jq:=}" # runtime-dependency placeholder, substituted at build time
JQ="${EXE_jq}"

failures=0

if [[ -z "${SCRIPT_PACKAGE:-}" || -z "$JQ" ]]; then
  printf '%s\n' 'custom-images-build: SCRIPT_PACKAGE and EXE_jq must be set; this harness needs the built script and jq' >&2
  exit 1
fi

SCRIPT="$SCRIPT_PACKAGE/bin/custom-images-build"

# --- assertion helpers -----------------------------------------------------

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

dump_state() {
  printf -- '--- output ---\n' >&2
  cat "$OUT" >&2
  if [[ -f "$STATE/calls.log" ]]; then
    printf -- '--- calls ---\n' >&2
    cat "$STATE/calls.log" >&2
  fi
  return 0
}

assert_status() {
  # assert_status <actual> <expected> <label>
  local actual="$1" expected="$2" label="$3"
  if [[ "$actual" != "$expected" ]]; then
    fail "$label: expected exit $expected, got $actual"
    dump_state
  fi
  return 0
}

assert_nonzero() {
  # assert_nonzero <actual> <label>
  local actual="$1" label="$2"
  if [[ "$actual" == "0" ]]; then
    fail "$label: expected a non-zero exit, got 0"
    dump_state
  fi
  return 0
}

assert_output_contains() {
  # assert_output_contains <literal> <label>
  local literal="$1" label="$2"
  if ! grep -q -F -- "$literal" "$OUT"; then
    fail "$label: expected '$literal' in the output"
    dump_state
  fi
  return 0
}

assert_output_absent() {
  # assert_output_absent <literal> <label>
  local literal="$1" label="$2"
  if grep -q -F -- "$literal" "$OUT"; then
    fail "$label: '$literal' must not appear in the output"
    dump_state
  fi
  return 0
}

assert_log_contains() {
  # assert_log_contains <literal> <label>
  local literal="$1" label="$2"
  if ! grep -q -F -- "$literal" "$STATE/calls.log" 2>/dev/null; then
    fail "$label: expected '$literal' in the call log"
    dump_state
  fi
  return 0
}

assert_log_matches() {
  # assert_log_matches <regex> <label>
  local regex="$1" label="$2"
  if ! grep -q -E -- "$regex" "$STATE/calls.log" 2>/dev/null; then
    fail "$label: expected a call matching '$regex'"
    dump_state
  fi
  return 0
}

assert_log_absent() {
  # assert_log_absent <literal> <label>
  local literal="$1" label="$2"
  if grep -q -F -- "$literal" "$STATE/calls.log" 2>/dev/null; then
    fail "$label: '$literal' must never appear in the call log"
    dump_state
  fi
  return 0
}

assert_log_count() {
  # assert_log_count <literal> <expected> <label>
  local literal="$1" expected="$2" label="$3" count
  count="$(grep -c -F -- "$literal" "$STATE/calls.log" 2>/dev/null || true)"
  if [[ "$count" != "$expected" ]]; then
    fail "$label: expected $expected call(s) containing '$literal', got $count"
    dump_state
  fi
  return 0
}

no_calls() {
  # no_calls <label>: a refused or dry run must not have built or pushed
  local label="$1"
  if [[ -s "$STATE/calls.log" ]]; then
    fail "$label: nothing may be built or pushed, but the mocks were called"
    dump_state
  fi
  return 0
}

call_line_of() {
  # call_line_of <literal>: 1-based line number of the first matching call, or
  # nothing when absent.
  grep -n -F -m 1 -- "$1" "$STATE/calls.log" 2>/dev/null | cut -d: -f1
  return 0
}

assert_call_order() {
  # assert_call_order <first-literal> <second-literal> <label>
  local first="$1" second="$2" label="$3"
  local first_line second_line
  first_line="$(call_line_of "$first")"
  second_line="$(call_line_of "$second")"
  if [[ -z "$first_line" || -z "$second_line" ]]; then
    fail "$label: could not find both calls (first='$first_line' second='$second_line')"
    dump_state
    return 0
  fi
  if [[ "$first_line" -ge "$second_line" ]]; then
    fail "$label: expected '$first' (line $first_line) before '$second' (line $second_line)"
    dump_state
  fi
  return 0
}

slug_of() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

assert_ref_absent() {
  # assert_ref_absent <ref> <label>: the mock crane only knows a ref once it was
  # pushed or tagged, so a missing digest entry means the ref was never written.
  local ref="$1" label="$2"
  if [[ -f "$STATE/digest/$(slug_of "$ref")" ]]; then
    fail "$label: '$ref' must not have been written"
    dump_state
  fi
  return 0
}

assert_ref_written() {
  # assert_ref_written <ref> <label>
  local ref="$1" label="$2"
  if [[ ! -f "$STATE/digest/$(slug_of "$ref")" ]]; then
    fail "$label: '$ref' must have been written"
    dump_state
  fi
  return 0
}

# --- fixture ---------------------------------------------------------------

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/bin"
REPO="$WORK_DIR/repo"
FLAKE="$REPO/nix/custom-images"
HEAD_SHA="0123456789abcdef0123456789abcdef01234567"
N2C_REV="76be9608a7f4d6c985d28b0e7be903ae2547df3e"
IMAGE_REPO="ghcr.io/aidanhilt/it-tools"

# Set by start_case for the assertion helpers.
STATE=""
OUT=""

mkdir -p "$BIN" "$FLAKE/images/it-tools" "$FLAKE/images/transmission" \
  "$FLAKE/images/draft" "$FLAKE/images/sketch"
# A repo whose images directory holds no image at all, for the "nothing to
# offer" path.
REPO_NO_IMAGES="$WORK_DIR/repo-no-images"
FLAKE_NO_IMAGES="$REPO_NO_IMAGES/nix/custom-images"
mkdir -p "$FLAKE_NO_IMAGES/images"

cat >"$FLAKE/flake.lock" <<EOF
{
  "nodes": {
    "nix2container": {
      "locked": {
        "rev": "${N2C_REV}",
        "type": "github"
      }
    }
  },
  "root": "root",
  "version": 7
}
EOF
: >"$FLAKE/images/it-tools/values.nix"
: >"$FLAKE/images/it-tools/default.nix"
: >"$FLAKE/images/transmission/values.nix"
: >"$FLAKE/images/transmission/default.nix"
# Half an image directory each, so neither is offered; the explicit-IMAGE path
# keys off values.nix alone.
: >"$FLAKE/images/draft/values.nix"
: >"$FLAKE/images/sketch/default.nix"
: >"$FLAKE/images/README.md"

write_mock_git() {
  cat >"$BIN/git" <<'MOCK'
#!/bin/bash
set -euo pipefail
case "${1:-}" in
rev-parse)
  case "${2:-}" in
  --show-toplevel)
    [[ -n "${MOCK_GIT_ROOT:-}" ]] || exit 128
    printf '%s\n' "$MOCK_GIT_ROOT"
    ;;
  --abbrev-ref) printf '%s\n' "${MOCK_GIT_BRANCH:-HEAD}" ;;
  HEAD | --verify) printf '%s\n' "${MOCK_GIT_HEAD:-0123456789abcdef}" ;;
  *) exit 1 ;;
  esac
  ;;
status)
  if [[ "${MOCK_GIT_DIRTY:-0}" == "1" ]]; then
    printf '%s\n' ' M nix/custom-images/images/it-tools/values.nix'
  fi
  ;;
*) exit 1 ;;
esac
MOCK
}

write_mock_nix() {
  cat >"$BIN/nix" <<'MOCK'
#!/bin/bash
set -euo pipefail
state="${MOCK_STATE:?MOCK_STATE must be set}"
mkdir -p "$state/store" "$state/digest" "$state/platform"
push_log() {
  printf '%s\n' "$*" >>"${state}/calls.log"
}
push_slug() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}
case "${1:-}" in
build)
  ref="${2:?nix build needs a flake ref}"
  push_log "nix build ${ref}"
  if [[ -n "${MOCK_FAIL_BUILD:-}" ]] && [[ "$ref" == *"$MOCK_FAIL_BUILD"* ]]; then
    push_log "build-failed ${ref}"
    printf 'error: builder for %s failed\n' "$ref" >&2
    exit 1
  fi
  system="${ref##*packages.}"
  system="${system%%.*}"
  case "$system" in
  x86_64-linux) image_arch=amd64 ;;
  aarch64-linux) image_arch=arm64 ;;
  *)
    printf 'nix build %s: unsupported system %s\n' "$ref" "$system" >&2
    exit 1
    ;;
  esac
  image_dir="${state}/store/${system}"
  mkdir -p "$image_dir"
  image="${image_dir}/image.json"
  # buildImage's single output is one regular file holding the image JSON.
  # MOCK_BUILD_OUTPUT stands in for a build that produced something else.
  case "${MOCK_BUILD_OUTPUT:-}" in
  missing) ;;
  directory) mkdir -p "$image" ;;
  garbage) printf 'not an image\n' >"$image" ;;
  *) printf '{"architecture":"%s","os":"linux","config":{},"layers":[]}\n' "$image_arch" >"$image" ;;
  esac
  printf '%s\n' "$image"
  ;;
run)
  flake="${2:?nix run needs a flake ref}"
  push_log "nix run ${flake}"
  shift 2
  if [[ "${1:-}" == "--" ]]; then
    shift
  fi
  src=""
  dst=""
  for arg in "$@"; do
    case "$arg" in
    nix:*) src="${arg#nix:}" ;;
    docker://*) dst="${arg#docker://}" ;;
    esac
  done
  if [[ -z "$src" || -z "$dst" ]]; then
    printf 'nix run %s: unexpected arguments\n' "$flake" >&2
    exit 1
  fi
  if [[ -n "${MOCK_FAIL_PUSH:-}" ]] && [[ "$dst" == *"$MOCK_FAIL_PUSH"* ]]; then
    push_log "push-failed ${dst}"
    printf 'denied: copy to %s failed\n' "$dst" >&2
    exit 1
  fi
  push_log "push ${dst} from ${flake}"
  hex="$(printf '%s' "$src" | sha256sum | cut -d' ' -f1)"
  printf 'sha256:%s' "$hex" >"${state}/digest/$(push_slug "$dst")"
  case "$src" in
  */x86_64-linux/image.json) printf '%s' amd64 >"${state}/platform/${hex}" ;;
  */aarch64-linux/image.json) printf '%s' arm64 >"${state}/platform/${hex}" ;;
  esac
  ;;
*)
  printf 'nix: unsupported invocation\n' >&2
  exit 1
  ;;
esac
MOCK
}

write_mock_crane() {
  cat >"$BIN/crane" <<'MOCK'
#!/bin/bash
set -euo pipefail
state="${MOCK_STATE:?MOCK_STATE must be set}"
mkdir -p "$state/digest" "$state/manifest"
crane_log() {
  printf '%s\n' "$*" >>"${state}/calls.log"
}
crane_slug() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}
crane_known() {
  [[ -f "${state}/digest/$(crane_slug "$1")" ]]
}
case "${1:-}" in
digest)
  ref="${2:?crane digest needs a ref}"
  crane_log "crane digest ${ref}"
  if ! crane_known "$ref"; then
    printf 'MANIFEST_UNKNOWN: %s\n' "$ref" >&2
    exit 1
  fi
  cat "${state}/digest/$(crane_slug "$ref")"
  ;;
config)
  ref="${2:?crane config needs a ref}"
  crane_log "crane config ${ref}"
  arch=arm64
  if [[ "$ref" == *x86_64* ]]; then
    arch=amd64
  fi
  # MOCK_PLATFORM_ARCH stands in for a registry serving the wrong platform.
  if [[ -n "${MOCK_PLATFORM_ARCH:-}" ]]; then
    arch="$MOCK_PLATFORM_ARCH"
  fi
  printf '{"architecture":"%s","os":"linux"}\n' "$arch"
  ;;
manifest)
  ref="${2:?crane manifest needs a ref}"
  crane_log "crane manifest ${ref}"
  if [[ -f "${state}/manifest/$(crane_slug "$ref")" ]]; then
    cat "${state}/manifest/$(crane_slug "$ref")"
  else
    printf '{"mediaType":"application/vnd.oci.image.manifest.v1+json"}\n'
  fi
  ;;
index)
  [[ "${2:-}" == "append" ]] || exit 1
  shift 2
  tag=""
  entries=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -m)
      src="${2:?crane index append needs a manifest}"
      shift 2
      digest="${src##*@}"
      hex="${digest#sha256:}"
      arch="unknown"
      if [[ -f "${state}/platform/${hex}" ]]; then
        arch="$(cat "${state}/platform/${hex}")"
      fi
      entries="${entries}{\"digest\":\"${digest}\",\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"platform\":{\"architecture\":\"${arch}\",\"os\":\"linux\"},\"size\":1},"
      ;;
    -t)
      tag="${2:?crane index append needs a tag}"
      shift 2
      ;;
    *) shift ;;
    esac
  done
  if [[ -z "$tag" ]]; then
    printf 'crane index append: no tag\n' >&2
    exit 1
  fi
  crane_log "crane index append -t ${tag}"
  # MOCK_INDEX_EXTRA stands in for an index carrying a stale third manifest.
  if [[ "${MOCK_INDEX_EXTRA:-0}" == "1" ]]; then
    zeros="$(printf '0%.0s' {1..64})"
    entries="${entries}{\"digest\":\"sha256:${zeros}\",\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"platform\":{\"architecture\":\"amd64\",\"os\":\"linux\"},\"size\":1},"
  fi
  body="{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[${entries%,}]}"
  printf '%s\n' "$body" >"${state}/manifest/$(crane_slug "$tag")"
  printf '%s\n' "$body" >"${state}/last-index.json"
  printf 'sha256:%s' "$(printf '%s' "$body" | sha256sum | cut -d' ' -f1)" >"${state}/digest/$(crane_slug "$tag")"
  ;;
copy)
  src="${2:?crane copy needs a source}"
  dst="${3:?crane copy needs a destination}"
  crane_log "crane copy ${src} ${dst}"
  if ! crane_known "$src"; then
    printf 'MANIFEST_UNKNOWN: %s\n' "$src" >&2
    exit 1
  fi
  cp "${state}/digest/$(crane_slug "$src")" "${state}/digest/$(crane_slug "$dst")"
  if [[ -f "${state}/manifest/$(crane_slug "$src")" ]]; then
    cp "${state}/manifest/$(crane_slug "$src")" "${state}/manifest/$(crane_slug "$dst")"
  fi
  ;;
*)
  printf 'crane: unsupported invocation\n' >&2
  exit 1
  ;;
esac
MOCK
}

write_mock_git
write_mock_nix
write_mock_crane
chmod +x "$BIN/git" "$BIN/nix" "$BIN/crane"

start_case() {
  # start_case <name>: fresh mock state and output file for one scenario.
  STATE="$WORK_DIR/state-$1"
  OUT="$WORK_DIR/out-$1.log"
  rm -rf "$STATE"
  mkdir -p "$STATE"
}

run_case() {
  # run_case <branch> <dirty:0|1> [script args...]: runs the built script
  # against the fixture checkout, writing to the STATE/OUT start_case chose, and
  # prints its exit status. The MOCK_* variables set by the caller are
  # forwarded.
  local branch="$1" dirty="$2"
  shift 2
  local status=0
  export MOCK_STATE="$STATE"
  export MOCK_GIT_ROOT="${CASE_REPO:-$REPO}"
  export MOCK_GIT_BRANCH="$branch"
  export MOCK_GIT_HEAD="$HEAD_SHA"
  export MOCK_GIT_DIRTY="$dirty"
  export MOCK_FAIL_PUSH="${MOCK_FAIL_PUSH:-}"
  export MOCK_FAIL_BUILD="${MOCK_FAIL_BUILD:-}"
  export MOCK_BUILD_OUTPUT="${MOCK_BUILD_OUTPUT:-}"
  export MOCK_PLATFORM_ARCH="${MOCK_PLATFORM_ARCH:-}"
  export MOCK_INDEX_EXTRA="${MOCK_INDEX_EXTRA:-}"
  export CUSTOM_IMAGES_BUILD_GIT="$BIN/git"
  export CUSTOM_IMAGES_BUILD_NIX="$BIN/nix"
  export CUSTOM_IMAGES_BUILD_CRANE="$BIN/crane"
  if "$SCRIPT" "$@" >"$OUT" 2>&1 </dev/null; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

# --- a full publish --------------------------------------------------------

assert_index_pins_both() {
  # assert_index_pins_both <label>: the last index the mock wrote pins exactly
  # the two architectures' digests, one manifest each.
  local label="$1" x86_digest arm_digest index_pairs count
  x86_digest="sha256:$(slug_of "$STATE/store/x86_64-linux/image.json")"
  arm_digest="sha256:$(slug_of "$STATE/store/aarch64-linux/image.json")"
  index_pairs="$("$JQ" -r '.manifests[] | (.platform.os + "/" + .platform.architecture) + " " + .digest' "$STATE/last-index.json")"
  count="$(printf '%s\n' "$index_pairs" | grep -c . || true)"
  if [[ "$count" != "2" ]]; then
    fail "$label: the index must hold exactly two manifests, got ${count}: ${index_pairs}"
    dump_state
    return 0
  fi
  if ! grep -q -x -F -- "linux/amd64 ${x86_digest}" <<<"$index_pairs"; then
    fail "$label: the index must pin the pushed x86_64 digest ${x86_digest}, got: ${index_pairs}"
  fi
  if ! grep -q -x -F -- "linux/arm64 ${arm_digest}" <<<"$index_pairs"; then
    fail "$label: the index must pin the pushed aarch64 digest ${arm_digest}, got: ${index_pairs}"
  fi
  return 0
}

# Both architectures build from the same checkout, each is pushed to its own
# stable ref, and the branch tag is assembled once, from both digests.
scenario_publish() {
  local status x86_push arm_push
  start_case publish
  status="$(run_case "Feature/My_Thing" 0 it-tools)"

  assert_status "$status" 0 "publish: exit status"
  assert_output_contains "branch: Feature/My_Thing" "publish: the branch is reported"
  assert_output_contains "branch tag: feature-my_thing" "publish: the tag is the sanitized branch"
  assert_output_contains "final ref: ${IMAGE_REPO}:feature-my_thing" "publish: the final ref is reported"
  assert_output_contains "image: it-tools" "publish: the explicit image is used as given"
  assert_output_contains "source checkout: ${REPO} at ${HEAD_SHA}" "publish: the source state is reported"
  assert_output_contains "published ${IMAGE_REPO}:feature-my_thing@sha256:" "publish: the published index is reported"
  assert_output_contains "is a mutable branch tag" "publish: the run says the tag is mutable"
  assert_output_absent "staging" "publish: no staging ref is named"

  assert_log_contains "nix build path:${FLAKE}#packages.x86_64-linux.it-tools" "publish: the x86_64 build comes from the checkout"
  assert_log_contains "nix build path:${FLAKE}#packages.aarch64-linux.it-tools" "publish: the aarch64 build comes from the same checkout"
  assert_log_contains "nix run github:nlewo/nix2container/${N2C_REV}#skopeo-nix2container" "publish: the push uses the pinned host-native skopeo"
  assert_log_matches "^push ${IMAGE_REPO}:feature-my_thing-x86_64-linux from " "publish: the x86_64 image goes to its stable ref"
  assert_log_matches "^push ${IMAGE_REPO}:feature-my_thing-aarch64-linux from " "publish: the aarch64 image goes to its stable ref"
  assert_log_absent "staging" "publish: no staging ref is ever pushed"

  # Publication is direct: one index assembled at the branch tag, never via a
  # copied intermediate.
  assert_log_matches "^crane index append -t ${IMAGE_REPO}:feature-my_thing$" "publish: the index is assembled at the branch tag"
  assert_log_absent "crane copy" "publish: no intermediate index is copied onto the branch tag"
  assert_log_count "crane index append" 1 "publish: the index is assembled once"

  x86_push="push ${IMAGE_REPO}:feature-my_thing-x86_64-linux from "
  arm_push="push ${IMAGE_REPO}:feature-my_thing-aarch64-linux from "
  assert_call_order "nix build path:${FLAKE}#packages.x86_64-linux.it-tools" "$x86_push" "publish: the x86_64 build precedes its push"
  assert_call_order "nix build path:${FLAKE}#packages.aarch64-linux.it-tools" "$arm_push" "publish: the aarch64 build precedes its push"
  assert_call_order "$x86_push" "crane index append" "publish: the index is only assembled after the x86_64 push"
  assert_call_order "$arm_push" "crane index append" "publish: the index is only assembled after the aarch64 push"

  assert_index_pins_both "publish"
  assert_ref_written "${IMAGE_REPO}:feature-my_thing" "publish: the branch tag is written"
  assert_ref_written "${IMAGE_REPO}:feature-my_thing-x86_64-linux" "publish: the x86_64 ref is written"
  assert_ref_written "${IMAGE_REPO}:feature-my_thing-aarch64-linux" "publish: the aarch64 ref is written"
  assert_log_absent ":latest" "publish: latest is never touched"
  assert_log_absent "crane delete" "publish: no manifest is ever deleted"
}

# --- repeated runs and colliding tags --------------------------------------

# The refs are stable, so a second run on a tag that already exists replaces
# both images and the index instead of appending to them, and two branches that
# sanitize to the same tag simply overwrite each other.
scenario_repeat_overwrite() {
  local status
  start_case repeat
  status="$(run_case "Feature/X" 0 it-tools)"
  assert_status "$status" 0 "repeat: first run exit status"
  status="$(run_case "feature/x" 0 it-tools)"
  assert_status "$status" 0 "repeat: second run exit status"

  assert_output_contains "already exists: replacing it with a fresh index" "repeat: the existing tag is replaced, not appended to"
  assert_log_count "crane index append -t ${IMAGE_REPO}:feature-x" 2 "repeat: both runs assemble the index at the same tag"
  assert_log_count "push ${IMAGE_REPO}:feature-x-x86_64-linux from " 2 "repeat: both runs reuse the same x86_64 ref"
  assert_log_count "push ${IMAGE_REPO}:feature-x-aarch64-linux from " 2 "repeat: both runs reuse the same aarch64 ref"
  assert_index_pins_both "repeat"
}

# --- dry run ---------------------------------------------------------------

scenario_dry_run() {
  local status
  start_case dry-run
  status="$(run_case "feature/dry" 0 --dry-run it-tools)"

  assert_status "$status" 0 "dry run: exit status"
  assert_output_contains "would build path:${FLAKE}#packages.x86_64-linux.it-tools" "dry run: the x86_64 build is reported"
  assert_output_contains "would build path:${FLAKE}#packages.aarch64-linux.it-tools" "dry run: the aarch64 build is reported"
  assert_output_contains "would push ${IMAGE_REPO}:feature-dry-x86_64-linux" "dry run: the x86_64 ref is reported"
  assert_output_contains "would push ${IMAGE_REPO}:feature-dry-aarch64-linux" "dry run: the aarch64 ref is reported"
  assert_output_contains "would assemble and verify ${IMAGE_REPO}:feature-dry" "dry run: the final ref is reported"
  assert_output_absent "staging" "dry run: no staging ref is named"
  no_calls "dry run"
}

# --- refusals --------------------------------------------------------------

scenario_detached_head() {
  local status
  start_case detached-head
  status="$(run_case "HEAD" 0 it-tools)"

  assert_nonzero "$status" "detached HEAD"
  assert_output_contains "detached HEAD" "detached HEAD: the reason is reported"
  no_calls "detached HEAD"
}

scenario_reserved_tags() {
  local branch status
  for branch in latest Latest v1.2.3 1.2.3 2025.10 feat-v0.1.0; do
    start_case "reserved-${branch}"
    status="$(run_case "$branch" 0 it-tools)"
    assert_nonzero "$status" "reserved tag ($branch)"
    no_calls "reserved tag ($branch)"
  done
}

scenario_empty_tag() {
  local branch status
  for branch in "___" "..." "///"; do
    start_case "empty-${branch//\//slash}"
    status="$(run_case "$branch" 0 it-tools)"
    assert_nonzero "$status" "empty tag ($branch)"
    no_calls "empty tag ($branch)"
  done
}

scenario_unknown_image() {
  local status
  start_case unknown-image
  status="$(run_case "feature/unknown" 0 no-such-image)"

  assert_nonzero "$status" "unknown image"
  assert_output_contains "no image named 'no-such-image'" "unknown image: the reason is reported"
  no_calls "unknown image"
}

# --- branch name cleanup ---------------------------------------------------

# A branch whose sanitized form starts with "staging-" is a normal branch tag.
scenario_staging_prefix_branch() {
  local status
  start_case staging-prefix
  status="$(run_case "staging/mine" 0 it-tools)"

  assert_status "$status" 0 "staging-prefix branch: exit status"
  assert_output_contains "final ref: ${IMAGE_REPO}:staging-mine" "staging-prefix branch: the tag is the sanitized branch"
  assert_ref_written "${IMAGE_REPO}:staging-mine" "staging-prefix branch: the branch tag is written"
}

# A long branch is cut to the tag budget instead of being rejected, and the
# per-architecture refs still fit the 128-character registry tag limit.
scenario_long_branch() {
  local branch status tag_line tag arch_tag
  branch="$(printf 'a%.0s' {1..120})"
  start_case long-branch
  status="$(run_case "$branch" 0 it-tools)"

  assert_status "$status" 0 "long branch: exit status"
  tag_line="$(grep -m 1 -o -E 'branch tag: [a-z0-9._-]+' "$OUT")"
  tag="${tag_line#branch tag: }"
  if [[ ${#tag} -ne 114 ]]; then
    fail "long branch: expected the tag to be cut to 114 characters, got ${#tag} ('${tag}')"
    dump_state
  fi
  arch_tag="${tag}-aarch64-linux"
  if [[ ${#arch_tag} -gt 128 ]]; then
    fail "long branch: the per-architecture tag must fit 128 characters, got ${#arch_tag} ('${arch_tag}')"
    dump_state
  fi
  assert_log_contains "push ${IMAGE_REPO}:${arch_tag} from " "long branch: the aarch64 ref carries the cut tag"
}

# A dirty tree is published, but the run has to say that the image is not the
# commit alone.
scenario_dirty_tree() {
  local status
  start_case dirty-tree
  status="$(run_case "feature/dirty" 1 it-tools)"

  assert_status "$status" 0 "dirty tree: exit status"
  assert_output_contains "uncommitted changes" "dirty tree: the run warns about uncommitted changes"
  assert_output_contains "at ${HEAD_SHA}" "dirty tree: the HEAD sha is reported"
}

# --- failure handling ------------------------------------------------------

# A build that returns something other than buildImage's single image-JSON file
# is refused before anything is pushed: missing path, a directory, and a file
# that is not image JSON.
scenario_build_output_contract() {
  local kind status
  for kind in missing directory garbage; do
    MOCK_BUILD_OUTPUT="$kind"
    start_case "build-output-${kind}"
    status="$(run_case "feature/badbuild" 0 it-tools)"
    MOCK_BUILD_OUTPUT=""

    assert_nonzero "$status" "build output (${kind})"
    assert_log_contains "nix build path:${FLAKE}#packages.x86_64-linux.it-tools" "build output (${kind}): the x86_64 build was attempted"
    assert_log_absent "push " "build output (${kind}): a rejected build is never pushed"
    assert_log_absent "crane index append" "build output (${kind}): no index is assembled"
    assert_ref_absent "${IMAGE_REPO}:feature-badbuild" "build output (${kind}): the branch tag is never written"
    case "$kind" in
    garbage) assert_output_contains "is not a nix2container image JSON" "build output (${kind}): the reason is reported" ;;
    *) assert_output_contains "did not produce an image JSON file" "build output (${kind}): the reason is reported" ;;
    esac
  done
}

# A failed aarch64 build must abort before the index exists and leave the
# branch tag unwritten.
scenario_build_fails() {
  local status
  MOCK_FAIL_BUILD="aarch64-linux"
  start_case build-fails
  status="$(run_case "feature/buildfail" 0 it-tools)"
  MOCK_FAIL_BUILD=""

  assert_nonzero "$status" "build failure"
  assert_log_contains "build-failed path:${FLAKE}#packages.aarch64-linux.it-tools" "build failure: the aarch64 build was attempted and failed"
  assert_log_absent "crane index append" "build failure: no index is assembled"
  assert_ref_absent "${IMAGE_REPO}:feature-buildfail-aarch64-linux" "build failure: the aarch64 ref is never written"
  assert_ref_absent "${IMAGE_REPO}:feature-buildfail" "build failure: the branch tag is never written"
  assert_output_contains "aarch64-linux was not built" "build failure: the run says the branch tag was not written"
}

# A failed aarch64 push must abort before the index exists and leave the branch
# tag unwritten.
scenario_push_fails() {
  local system status
  for system in aarch64-linux x86_64-linux; do
    MOCK_FAIL_PUSH="$system"
    start_case "push-fails-${system}"
    status="$(run_case "feature/pushfail" 0 it-tools)"
    MOCK_FAIL_PUSH=""

    assert_nonzero "$status" "push failure (${system})"
    assert_log_count "push-failed ${IMAGE_REPO}:feature-pushfail-${system}" 1 "push failure (${system}): the push was attempted and failed"
    assert_log_absent "crane index append" "push failure (${system}): no index is assembled"
    assert_log_absent "crane copy" "push failure (${system}): nothing is published"
    assert_ref_absent "${IMAGE_REPO}:feature-pushfail-${system}" "push failure (${system}): the failed ref is never written"
    assert_ref_absent "${IMAGE_REPO}:feature-pushfail" "push failure (${system}): the branch tag is never written"
    assert_output_contains "${system} was not pushed" "push failure (${system}): the run says the branch tag was not written"
  done
}

# A pushed image whose registry-reported platform is not the one its system
# needs is refused before any index is assembled.
scenario_wrong_platform() {
  local status
  MOCK_PLATFORM_ARCH="arm64"
  start_case wrong-platform
  status="$(run_case "feature/platform" 0 it-tools)"
  MOCK_PLATFORM_ARCH=""

  assert_nonzero "$status" "wrong platform"
  assert_output_contains "refusing to publish" "wrong platform: the reason is reported"
  assert_log_absent "crane index append" "wrong platform: no index is assembled"
  assert_ref_absent "${IMAGE_REPO}:feature-platform" "wrong platform: the branch tag is never written"
}

# An index that does not pin exactly the two pushed digests (a stale third
# manifest, say) fails verification.
scenario_index_verification() {
  local status
  MOCK_INDEX_EXTRA="1"
  start_case index-verification
  status="$(run_case "feature/verify" 0 it-tools)"
  MOCK_INDEX_EXTRA=""

  assert_nonzero "$status" "index verification"
  assert_output_contains "does not pin exactly the two pushed digests" "index verification: the reason is reported"
  assert_log_count "crane index append -t ${IMAGE_REPO}:feature-verify" 1 "index verification: the index was assembled before it was checked"
}

# --- prompt for the image ------------------------------------------------

# With no IMAGE the script would offer the discovered images in a picker, which
# needs a terminal: the run has to refuse, name what it found, and touch no tool.
scenario_prompt_requires_terminal() {
  local status
  start_case prompt-no-terminal
  status="$(run_case "feature/pick" 0)"

  assert_nonzero "$status" "prompt without a terminal"
  assert_output_contains "holds it-tools, transmission" "prompt without a terminal: the images that have both files are offered, in order"
  assert_output_absent "draft" "prompt without a terminal: a directory without default.nix is not offered"
  assert_output_absent "sketch" "prompt without a terminal: a directory without values.nix is not offered"
  assert_output_absent "README" "prompt without a terminal: a plain file in images/ is not offered"
  assert_output_contains "pass one of them as IMAGE" "prompt without a terminal: the fix is reported"
  no_calls "prompt without a terminal"
}

# A dry run still has to choose an image first, so without a terminal it fails
# before reporting anything buildable.
scenario_prompt_dry_run() {
  local status
  start_case prompt-dry-run
  status="$(run_case "feature/pick" 0 --dry-run)"

  assert_nonzero "$status" "dry run without an image"
  assert_output_absent "would build" "dry run without an image: nothing is reported as buildable"
  no_calls "dry run without an image"
}

# Nothing to choose from is its own message, not a prompt over an empty list.
scenario_prompt_no_images() {
  local status
  start_case prompt-no-images
  CASE_REPO="$REPO_NO_IMAGES"
  status="$(run_case "feature/pick" 0)"
  CASE_REPO=""

  assert_nonzero "$status" "prompt with no images"
  assert_output_contains "no images found under" "prompt with no images: the reason is reported"
  no_calls "prompt with no images"
}

# --- help ------------------------------------------------------------------

scenario_help() {
  local status
  start_case help
  status="$(run_case "feature/help" 0 --help)"

  assert_status "$status" 0 "help: exit status"
  assert_output_contains "Usage:" "help: usage is printed"
  assert_output_contains "[IMAGE]" "help: the image argument is optional"
  assert_output_contains "arrow-key picker" "help: the picker is described"
  assert_output_contains "--dry-run" "help: the dry-run option is listed"
  assert_output_contains "--nix2container-flake" "help: the tool override option is listed"
  assert_output_absent "staging" "help: no staging ref is described"
  no_calls "help"
}

scenario_publish
scenario_repeat_overwrite
scenario_dry_run
scenario_detached_head
scenario_reserved_tags
scenario_empty_tag
scenario_unknown_image
scenario_staging_prefix_branch
scenario_long_branch
scenario_dirty_tree
scenario_build_output_contract
scenario_build_fails
scenario_push_fails
scenario_wrong_platform
scenario_index_verification
scenario_prompt_requires_terminal
scenario_prompt_dry_run
scenario_prompt_no_images
scenario_help

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'custom-images-build: all assertions passed\n'
