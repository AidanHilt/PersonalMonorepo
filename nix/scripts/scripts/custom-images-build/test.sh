#!/bin/bash
# Harness for custom-images-build, run as the flake check
# "custom-images-build-test" (see mkTest in nix/scripts/flake.nix).
#
# It runs the REAL built script ($SCRIPT_PACKAGE/bin/custom-images-build) with
# Git, Nix and crane replaced by mocks, so nothing here reads a Nix store,
# builds an image or contacts a registry. Only the outside world is faked:
#
#   - the mocks are three small scripts in a throwaway bin directory, handed to
#     the script through its documented CUSTOM_IMAGES_BUILD_{GIT,NIX,CRANE}
#     overrides;
#   - every invocation of them appends one line to a shared call log, which is
#     what the ordering and "the branch tag is only touched last" assertions
#     are made against;
#   - the nix mock writes a realistic buildImage output (one regular file of
#     image JSON) and answers a staging push with a digest derived from the
#     image path it was handed, so the index the script assembles really can be
#     checked for digest pinning;
#   - MOCK_GIT_BRANCH/MOCK_GIT_DIRTY/MOCK_FAIL_PUSH/MOCK_BUILD_OUTPUT drive the
#     scenarios.
#
# Nothing here invokes Nix, Git, agent-validate, or a project formatter or
# linter. Assertion helpers always return 0 and only count failures, so one
# broken expectation cannot hide the rest under the builder's errexit.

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

no_calls() {
  # no_calls <label>: a refused or dry run must not have built or pushed
  # anything at all.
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
  # pushed, so an absent digest entry means the ref was never written.
  local ref="$1" label="$2"
  if [[ -f "$STATE/digest/$(slug_of "$ref")" ]]; then
    fail "$label: '$ref' must not have been written"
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

mkdir -p "$BIN" "$FLAKE/images/it-tools"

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
  # Called OUTSIDE any command substitution, so the globals the assertions read
  # are set in the harness's own shell.
  STATE="$WORK_DIR/state-$1"
  OUT="$WORK_DIR/out-$1.log"
  rm -rf "$STATE"
  mkdir -p "$STATE"
}

run_case() {
  # run_case <branch> <dirty:0|1> [script args...]: runs the built script
  # against the fixture checkout, writing to the STATE/OUT start_case chose,
  # and prints its exit status. MOCK_FAIL_PUSH, when set by the caller, is
  # forwarded.
  local branch="$1" dirty="$2"
  shift 2
  local status=0
  export MOCK_STATE="$STATE"
  export MOCK_GIT_ROOT="$REPO"
  export MOCK_GIT_BRANCH="$branch"
  export MOCK_GIT_HEAD="$HEAD_SHA"
  export MOCK_GIT_DIRTY="$dirty"
  export MOCK_FAIL_PUSH="${MOCK_FAIL_PUSH:-}"
  export MOCK_BUILD_OUTPUT="${MOCK_BUILD_OUTPUT:-}"
  export CUSTOM_IMAGES_BUILD_GIT="$BIN/git"
  export CUSTOM_IMAGES_BUILD_NIX="$BIN/nix"
  export CUSTOM_IMAGES_BUILD_CRANE="$BIN/crane"
  if "$SCRIPT" "$@" >"$OUT" 2>&1; then
    status=0
  else
    status=$?
  fi
  printf '%s\n' "$status"
}

# --- a full publish --------------------------------------------------------

# A slash and a capital in the branch name have to come out as one lowercase
# kebab tag, both architectures have to be built from the same checkout, and
# the branch tag may only be written after the index was assembled and read
# back from the registry.
scenario_publish() {
  local status x86_digest arm_digest index_pairs count
  start_case publish
  status="$(run_case "Feature/My_Thing" 0 it-tools)"

  assert_status "$status" 0 "publish: exit status"
  assert_output_contains "branch: Feature/My_Thing" "publish: the branch is reported"
  assert_output_contains "branch tag: feature-my_thing" "publish: the tag is the sanitized branch"
  assert_output_contains "final ref: ${IMAGE_REPO}:feature-my_thing" "publish: the final ref is reported"
  assert_output_contains "source checkout: ${REPO} at ${HEAD_SHA}" "publish: the source state is reported"
  assert_output_contains "published ${IMAGE_REPO}:feature-my_thing@sha256:" "publish: the published ref is reported"
  assert_output_contains "retained staging refs:" "publish: the retained staging refs are reported"

  assert_log_contains "nix build path:${FLAKE}#packages.x86_64-linux.it-tools" "publish: the x86_64 build comes from the checkout"
  assert_log_contains "nix build path:${FLAKE}#packages.aarch64-linux.it-tools" "publish: the aarch64 build comes from the same checkout"
  assert_log_contains "nix run github:nlewo/nix2container/${N2C_REV}#skopeo-nix2container" "publish: the push uses the pinned host-native skopeo"
  assert_log_contains "push ${IMAGE_REPO}:staging-feature-my_thing-x86_64-linux-" "publish: the x86_64 image goes to its own staging ref"
  assert_log_contains "push ${IMAGE_REPO}:staging-feature-my_thing-aarch64-linux-" "publish: the aarch64 image goes to its own staging ref"

  assert_call_order "nix build path:${FLAKE}#packages.x86_64-linux.it-tools" "push ${IMAGE_REPO}:staging-feature-my_thing-x86_64-linux-" "publish: the x86_64 build precedes its push"
  assert_call_order "nix build path:${FLAKE}#packages.aarch64-linux.it-tools" "crane index append" "publish: the index is only assembled after both builds"
  assert_call_order "crane manifest ${IMAGE_REPO}:staging-feature-my_thing-index-" "crane copy" "publish: the index is verified before it is published"
  assert_log_matches "^crane copy ${IMAGE_REPO}:staging-feature-my_thing-index-[^ ]+ ${IMAGE_REPO}:feature-my_thing$" "publish: only the verified index becomes the branch tag"

  # The branch tag is never an intermediate: nothing but the final copy may
  # name it.
  count="$(grep -c -E -- "crane copy .* ${IMAGE_REPO}:feature-my_thing" "$STATE/calls.log" || true)"
  if [[ "$count" != "1" ]]; then
    fail "publish: exactly one call may name the branch tag as a destination, got ${count}"
    dump_state
  fi

  # Digest pinning: the index must reference the two digests the registry
  # reported for the staged images, one per architecture.
  x86_digest="sha256:$(slug_of "$STATE/store/x86_64-linux/image.json")"
  arm_digest="sha256:$(slug_of "$STATE/store/aarch64-linux/image.json")"
  index_pairs="$("$JQ" -r '.manifests[] | (.platform.os + "/" + .platform.architecture) + " " + .digest' "$STATE/last-index.json")"
  count="$(printf '%s\n' "$index_pairs" | grep -c . || true)"
  if [[ "$count" != "2" ]]; then
    fail "publish: the index must hold exactly two manifests, got ${count}: ${index_pairs}"
    dump_state
  fi
  if ! grep -q -x -F -- "linux/amd64 ${x86_digest}" <<<"$index_pairs"; then
    fail "publish: the index must pin the staged x86_64 digest ${x86_digest}, got: ${index_pairs}"
  fi
  if ! grep -q -x -F -- "linux/arm64 ${arm_digest}" <<<"$index_pairs"; then
    fail "publish: the index must pin the staged aarch64 digest ${arm_digest}, got: ${index_pairs}"
  fi

  assert_log_absent ":latest" "publish: latest is never touched"
  assert_log_absent "crane delete" "publish: no manifest is ever deleted"
}

# --- dry run ---------------------------------------------------------------

# --dry-run reports what would happen and touches nothing at all.
scenario_dry_run() {
  local status
  start_case dry-run
  status="$(run_case "feature/dry" 0 --dry-run it-tools)"

  assert_status "$status" 0 "dry run: exit status"
  assert_output_contains "would build path:${FLAKE}#packages.x86_64-linux.it-tools" "dry run: the x86_64 build is reported"
  assert_output_contains "would build path:${FLAKE}#packages.aarch64-linux.it-tools" "dry run: the aarch64 build is reported"
  assert_output_contains "would publish ${IMAGE_REPO}:feature-dry" "dry run: the final ref is reported"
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
  for branch in latest v1.2.3 1.2.3 2025.10 staging-mine feat-v0.1.0; do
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

# --- normalization edge cases ---------------------------------------------

# A long branch is cut to the tag budget instead of being rejected, and the
# staging refs still fit the 128-character registry tag limit.
scenario_long_branch() {
  local branch status tag_line tag staging_ref staging_tag
  branch="$(printf 'a%.0s' {1..120})"
  start_case long-branch
  status="$(run_case "$branch" 0 it-tools)"

  assert_status "$status" 0 "long branch: exit status"
  tag_line="$(grep -m 1 -o -E 'branch tag: [a-z0-9._-]+' "$OUT")"
  tag="${tag_line#branch tag: }"
  if [[ ${#tag} -ne 72 ]]; then
    fail "long branch: expected the tag to be cut to 72 characters, got ${#tag} ('${tag}')"
    dump_state
  fi
  staging_ref="$(grep -m 1 -o -E "push ${IMAGE_REPO}:[^ ]+" "$STATE/calls.log" || true)"
  staging_ref="${staging_ref#push }"
  staging_tag="${staging_ref#*:}"
  if [[ -z "$staging_tag" || ${#staging_tag} -gt 128 ]]; then
    fail "long branch: the staging tag must fit 128 characters, got '${staging_tag}'"
    dump_state
  fi
  assert_log_contains "push ${IMAGE_REPO}:staging-${tag}-x86_64-linux-" "long branch: the staging ref carries the cut tag"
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

# A failed second-architecture push must abort before the index exists, and
# must leave the branch tag untouched.
scenario_second_arch_fails() {
  local status
  MOCK_FAIL_PUSH="aarch64-linux"
  start_case arm-fails
  status="$(run_case "feature/armfail" 0 it-tools)"
  unset MOCK_FAIL_PUSH

  assert_nonzero "$status" "arm push failure"
  assert_log_contains "push-failed ${IMAGE_REPO}:staging-feature-armfail-aarch64-linux-" "arm push failure: the aarch64 push was attempted and failed"
  assert_log_absent "crane index append" "arm push failure: no index is assembled"
  assert_log_absent "crane copy" "arm push failure: nothing is published"
  assert_output_contains "left untouched" "arm push failure: the run says the branch tag is untouched"
  assert_ref_absent "${IMAGE_REPO}:feature-armfail" "arm push failure: the branch tag is never written"
}

# A build that returns something other than buildImage's single image-JSON file
# is refused before anything is pushed: missing path, a directory, and a file
# that is not image JSON.
scenario_build_output_contract() {
  local kind status
  for kind in missing directory garbage; do
    MOCK_BUILD_OUTPUT="$kind"
    start_case "build-output-${kind}"
    status="$(run_case "feature/badbuild" 0 it-tools)"
    unset MOCK_BUILD_OUTPUT

    assert_nonzero "$status" "build output (${kind})"
    assert_log_contains "nix build path:${FLAKE}#packages.x86_64-linux.it-tools" "build output (${kind}): the x86_64 build was attempted"
    assert_log_absent "push " "build output (${kind}): a rejected build is never pushed"
    assert_output_contains "left untouched" "build output (${kind}): the run says the branch tag is untouched"
    assert_ref_absent "${IMAGE_REPO}:feature-badbuild" "build output (${kind}): the branch tag is never written"
    case "$kind" in
    garbage) assert_output_contains "is not a nix2container image JSON" "build output (${kind}): the reason is reported" ;;
    *) assert_output_contains "did not produce an image JSON file" "build output (${kind}): the reason is reported" ;;
    esac
  done
}

# --- help ------------------------------------------------------------------

scenario_help() {
  local status
  start_case help
  status="$(run_case "feature/help" 0 --help)"

  assert_status "$status" 0 "help: exit status"
  assert_output_contains "Usage:" "help: usage is printed"
  assert_output_contains "--dry-run" "help: the dry-run option is listed"
  assert_output_contains "--nix2container-flake" "help: the tool override option is listed"
  no_calls "help"
}

scenario_publish
scenario_dry_run
scenario_detached_head
scenario_reserved_tags
scenario_empty_tag
scenario_unknown_image
scenario_long_branch
scenario_dirty_tree
scenario_second_arch_fails
scenario_build_output_contract
scenario_help

if [[ "$failures" -ne 0 ]]; then
  printf '%s assertion(s) failed\n' "$failures" >&2
  exit 1
fi

printf 'custom-images-build: all assertions passed\n'
