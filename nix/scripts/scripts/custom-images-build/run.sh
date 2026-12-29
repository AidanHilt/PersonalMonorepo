#!/bin/bash
#include printing-and-output
#include args-and-help

set -euo pipefail

# Runtime-dependency placeholders (see nix/scripts/IMPLEMENTERS.md's "Runtime
# dependencies"). Each `:=` line only exists so shellcheck does not flag an
# unset variable: the real value is substituted at build time, so the defaults
# below are store paths, never whatever happens to be on PATH.
: "${PKG_crane:=}" # runtime-dependency placeholder, substituted at build time
: "${PKG_nix:=}"   # runtime-dependency placeholder, substituted at build time
: "${EXE_git:=}"   # runtime-dependency placeholder, substituted at build time
: "${EXE_jq:=}"    # runtime-dependency placeholder, substituted at build time

# Every external command is reached through one of these four, so a harness can
# swap in mocks without a Nix store or a registry.
NIX="${CUSTOM_IMAGES_BUILD_NIX:-${PKG_nix}/bin/nix}"
CRANE="${CUSTOM_IMAGES_BUILD_CRANE:-${PKG_crane}/bin/crane}"
GIT="${CUSTOM_IMAGES_BUILD_GIT:-${EXE_git}}"
JQ="${CUSTOM_IMAGES_BUILD_JQ:-${EXE_jq}}"

readonly REGISTRY="ghcr.io"
readonly REGISTRY_NAMESPACE="aidanhilt"
readonly IMAGE_FLAKE_REL_PATH="nix/custom-images"
readonly SYSTEMS=("x86_64-linux" "aarch64-linux")
readonly STAGING_PREFIX="staging"
# 72 leaves room for "staging-<tag>-aarch64-linux-<nonce>" inside the
# 128-character registry tag limit, so the staging refs never need truncating.
readonly MAX_BRANCH_TAG_LENGTH=72
readonly MAX_TAG_LENGTH=128

IMAGE_NAME=""
DRY_RUN=false
NIX2CONTAINER_FLAKE=""

# Per-architecture digests read back from the registry after each staging push,
# keyed by system. Only ever filled once a push and its platform check passed.
declare -A STAGED_DIGEST=()

# Set by build_image. A builder's stdout carries its own status and error
# lines, so the store path comes back through a variable instead of through
# command substitution, which would swallow them.
BUILT_IMAGE_PATH=""

die() {
  print_error "$1" >&2
  exit 1
}

host_system() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"
  case "${os}/${arch}" in
  Linux/x86_64) printf '%s\n' "x86_64-linux" ;;
  Linux/aarch64 | Linux/arm64) printf '%s\n' "aarch64-linux" ;;
  Darwin/arm64) printf '%s\n' "aarch64-darwin" ;;
  Darwin/x86_64) printf '%s\n' "x86_64-darwin" ;;
  *) printf '%s\n' "unknown" ;;
  esac
}

platform_of_system() {
  case "$1" in
  x86_64-linux) printf '%s\n' "linux/amd64" ;;
  aarch64-linux) printf '%s\n' "linux/arm64" ;;
  *) return 1 ;;
  esac
}

resolve_repo_root() {
  local root
  if ! root="$("$GIT" rev-parse --show-toplevel 2>/dev/null)"; then
    die "'git rev-parse --show-toplevel' failed: run this from inside the monorepo checkout"
  fi
  if [[ -z "$root" ]]; then
    die "'git rev-parse --show-toplevel' returned nothing, so there is no checkout to build from"
  fi
  printf '%s\n' "$root"
}

resolve_branch() {
  local branch
  if ! branch="$("$GIT" rev-parse --abbrev-ref HEAD 2>/dev/null)"; then
    die "'git rev-parse --abbrev-ref HEAD' failed: there is no branch to name the image tag after"
  fi
  branch="${branch#refs/heads/}"
  if [[ "$branch" == "HEAD" ]]; then
    die "the checkout is on a detached HEAD, so there is no branch name to publish under; check out a branch first"
  fi
  printf '%s\n' "$branch"
}

resolve_head() {
  local sha
  if ! sha="$("$GIT" rev-parse HEAD 2>/dev/null)"; then
    die "'git rev-parse HEAD' failed: this checkout has no commit to report as the image source state"
  fi
  printf '%s\n' "$sha"
}

# Maps a branch name onto the registry tag grammar
# ([a-z0-9] followed by [a-z0-9._-], at most 128 characters): lowercase,
# everything outside the allowed set becomes "-", runs of "-" collapse, leading
# and trailing separators are trimmed, and the result is cut to
# MAX_BRANCH_TAG_LENGTH. Truncation means two long branches can sanitize to the
# same tag; that collision is accepted rather than disambiguated with a hash,
# because the tag is meant to read as the branch.
sanitize_branch_tag() {
  local raw="$1" tag
  tag="$(printf '%s' "$raw" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -c 'a-z0-9._-' '-')"
  while [[ "$tag" == *--* ]]; do
    tag="${tag//--/-}"
  done
  while [[ "$tag" == [-._]* ]]; do
    tag="${tag:1}"
  done
  while [[ "$tag" == *[-._] ]]; do
    tag="${tag%?}"
  done
  if [[ ${#tag} -gt $MAX_BRANCH_TAG_LENGTH ]]; then
    tag="${tag:0:$MAX_BRANCH_TAG_LENGTH}"
    while [[ "$tag" == *[-._] ]]; do
      tag="${tag%?}"
    done
  fi
  printf '%s' "$tag"
}

# Refuses anything that could collide with a ref CI owns: the arch-less release
# tag, its "-<system>" per-architecture siblings, the "<name>-v<version>"
# cocogitto tag form, "latest", and this script's own staging namespace.
assert_publishable_tag() {
  local tag="$1"
  if [[ -z "$tag" ]]; then
    die "the branch name sanitizes to an empty tag, so there is no safe ref to publish"
  fi
  if [[ ! "$tag" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
    die "the sanitized tag '${tag}' is not a valid registry tag ([a-z0-9] then [a-z0-9._-])"
  fi
  if [[ "$tag" == "latest" ]]; then
    die "refusing to publish the branch tag 'latest': 'latest' and the release tags are published by CI only, and a branch build must never overwrite one"
  fi
  if [[ "$tag" == "${STAGING_PREFIX}-"* ]]; then
    die "refusing to publish the branch tag '${tag}': the '${STAGING_PREFIX}-' prefix is reserved for this script's per-run staging refs"
  fi
  if [[ "$tag" =~ ^v?[0-9]+$ ]] || [[ "$tag" =~ ^v?[0-9]+([.][0-9]+)+$ ]]; then
    die "refusing to publish the branch tag '${tag}': it looks like a release version, which CI owns"
  fi
  if [[ "$tag" =~ (^|-)v[0-9]+([.][0-9]+)+ ]]; then
    die "refusing to publish the branch tag '${tag}': it matches the '<name>-v<version>' release tag form, which CI owns"
  fi
}

resolve_nix2container_flake() {
  local flake_dir="$1" lock rev
  if [[ -n "$NIX2CONTAINER_FLAKE" ]]; then
    printf '%s\n' "$NIX2CONTAINER_FLAKE"
    return 0
  fi
  lock="${flake_dir}/flake.lock"
  if [[ ! -f "$lock" ]]; then
    die "${lock} is missing, so the pinned nix2container revision cannot be read; pass --nix2container-flake"
  fi
  rev="$("$JQ" -r '.nodes.nix2container.locked.rev // empty' "$lock")"
  if [[ -z "$rev" ]]; then
    die "no nix2container revision in ${lock}; pass --nix2container-flake with a flake exposing skopeo-nix2container"
  fi
  printf '%s\n' "github:nlewo/nix2container/${rev}"
}

build_image() {
  local flake_dir="$1" system="$2" image_path
  BUILT_IMAGE_PATH=""
  if ! image_path="$("$NIX" build "path:${flake_dir}#packages.${system}.${IMAGE_NAME}" --no-link --print-out-paths)"; then
    print_error "building ${IMAGE_NAME} for ${system} failed"
    print_error "if this host cannot build ${system} itself, a remote builder for it has to be configured (see nix/custom-images/IMPLEMENTERS.md)"
    return 1
  fi
  # nix2container's buildImage has one output: a single image-JSON file, which
  # is what skopeo's `nix:` transport reads. A directory, or a missing or
  # unparseable file, is a build that cannot be pushed.
  if [[ -z "$image_path" || ! -f "$image_path" ]]; then
    print_error "the ${system} build did not produce an image JSON file ('${image_path}')"
    return 1
  fi
  if ! "$JQ" -e 'type == "object"' "$image_path" >/dev/null 2>&1; then
    print_error "'${image_path}' is not a nix2container image JSON, so the ${system} image cannot be pushed"
    return 1
  fi
  BUILT_IMAGE_PATH="$image_path"
}

# Pushes one architecture's image out of the Nix store and reads the result back
# from the registry: the digest and platform come from crane, never from the
# push itself, and a wrong platform aborts before any index exists. The push
# goes through the host-native skopeo-nix2container, whose `nix:` transport
# reads the image nix2container built; it must never be the image's own
# Linux-built copyToRegistry wrapper, which cannot execute on a Darwin host.
stage_image() {
  local nix2container_flake="$1" system="$2" image_path="$3" staging_ref="$4"
  local digest platform expected
  print_status "staging the ${system} image at ${staging_ref}"
  if ! "$NIX" run "${nix2container_flake}#skopeo-nix2container" -- --insecure-policy copy "nix:${image_path}" "docker://${staging_ref}"; then
    print_error "pushing the ${system} image to ${staging_ref} failed"
    return 1
  fi
  if ! digest="$("$CRANE" digest "$staging_ref")"; then
    print_error "could not read back the digest of ${staging_ref}"
    return 1
  fi
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    print_error "${staging_ref} reported an unusable digest '${digest}'"
    return 1
  fi
  if ! platform="$("$CRANE" config "$staging_ref" | "$JQ" -r '(.os // "") + "/" + (.architecture // "")')"; then
    print_error "could not read back the image config of ${staging_ref}"
    return 1
  fi
  expected="$(platform_of_system "$system")"
  if [[ "$platform" != "$expected" ]]; then
    print_error "${staging_ref} is ${platform}, but ${system} has to be ${expected}; refusing to publish a mismatched index"
    return 1
  fi
  STAGED_DIGEST["$system"]="$digest"
  print_status "${system}: ${staging_ref}@${digest} (${platform})"
}

# Assembles and verifies the index under its own fresh staging tag, then moves
# that verified index onto the branch tag. Nothing ever writes the branch tag
# from an incompletely built or incompletely uploaded set, and no manifest is
# ever deleted: a crane delete by digest can invalidate other tags pointing at
# the same manifest, so stale refs are retained instead.
publish_index() {
  local image_repo="$1" staging_index_ref="$2" final_ref="$3" system
  local index_digest index_manifest published index_entries platform digest seen mismatched
  local matched expected
  local -a manifests=()

  for system in "${SYSTEMS[@]}"; do
    manifests+=(-m "${image_repo}@${STAGED_DIGEST[$system]}")
  done

  if "$CRANE" digest "$staging_index_ref" >/dev/null 2>&1; then
    print_error "the staging index ref ${staging_index_ref} already exists; refusing to append to an existing index"
    return 1
  fi
  print_status "assembling a fresh multi-arch index at ${staging_index_ref}"
  if ! "$CRANE" index append "${manifests[@]}" -t "$staging_index_ref"; then
    print_error "assembling the multi-arch index failed; ${final_ref} was left untouched"
    return 1
  fi
  if ! index_digest="$("$CRANE" digest "$staging_index_ref")"; then
    print_error "could not read back the digest of ${staging_index_ref}"
    return 1
  fi
  if ! index_manifest="$("$CRANE" manifest "$staging_index_ref")"; then
    print_error "could not read back the manifest of ${staging_index_ref}"
    return 1
  fi

  index_entries="$("$JQ" -r '.manifests[] | (.platform.os + "/" + .platform.architecture) + " " + .digest' <<<"$index_manifest")"
  seen=0
  mismatched=""
  while read -r platform digest; do
    [[ -n "$platform" ]] || continue
    seen=$((seen + 1))
    matched=""
    for system in "${SYSTEMS[@]}"; do
      expected="$(platform_of_system "$system")"
      if [[ "$expected" == "$platform" ]] && [[ "$digest" == "${STAGED_DIGEST[$system]}" ]]; then
        matched="yes"
      fi
    done
    if [[ -z "$matched" ]]; then
      mismatched="${mismatched} ${platform}=${digest}"
    fi
  done <<<"$index_entries"
  if [[ -n "$mismatched" || "$seen" -ne 2 ]]; then
    print_error "${staging_index_ref} does not pin exactly the two staged digests with their expected platforms (found ${seen} manifest(s):${mismatched}); ${final_ref} was left untouched"
    return 1
  fi
  print_status "verified index ${staging_index_ref}@${index_digest}"

  print_status "publishing ${final_ref} from the verified index"
  if ! "$CRANE" copy "$staging_index_ref" "$final_ref"; then
    print_error "publishing ${final_ref} failed; whatever that tag held before is unchanged"
    return 1
  fi
  if ! published="$("$CRANE" digest "$final_ref")"; then
    print_error "${final_ref} was written but its digest could not be read back"
    return 1
  fi
  if [[ "$published" != "$index_digest" ]]; then
    print_error "${final_ref} resolves to ${published}, not to the verified index ${index_digest}"
    return 1
  fi
  print_status "published ${final_ref}@${published}"
}

main() {
  local repo_root flake_dir branch head_sha host tag image_repo final_ref status_output
  local nix2container_flake nonce staging_index_ref system staging_ref staging_tag
  local -a staging_refs=()

  if [[ ! "$IMAGE_NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    die "image '${IMAGE_NAME}' is not a lowercase-kebab-case directory name under ${IMAGE_FLAKE_REL_PATH}/images"
  fi

  repo_root="$(resolve_repo_root)"
  flake_dir="${repo_root}/${IMAGE_FLAKE_REL_PATH}"
  if [[ ! -f "${flake_dir}/images/${IMAGE_NAME}/values.nix" ]]; then
    die "no image named '${IMAGE_NAME}': ${flake_dir}/images/${IMAGE_NAME}/values.nix does not exist"
  fi
  branch="$(resolve_branch)"
  head_sha="$(resolve_head)"
  tag="$(sanitize_branch_tag "$branch")"
  assert_publishable_tag "$tag"

  image_repo="${REGISTRY}/${REGISTRY_NAMESPACE}/${IMAGE_NAME}"
  final_ref="${image_repo}:${tag}"
  host="$(host_system)"

  print_status "branch: ${branch}"
  print_status "branch tag: ${tag}"
  print_status "final ref: ${final_ref}"
  print_status "source checkout: ${repo_root} at ${head_sha}"

  status_output="$("$GIT" status --porcelain)"
  if [[ -n "$status_output" ]]; then
    print_warning "the working tree has uncommitted changes; both images build from the working tree (a path: flake ref), so ${final_ref} does not correspond to commit ${head_sha} alone"
  fi
  if [[ "$host" != "x86_64-linux" && "$host" != "aarch64-linux" ]]; then
    print_warning "host ${host} is not a Linux system: both image builds need a configured remote Linux builder, and pushes use the host-native skopeo-nix2container rather than a Linux copyToRegistry wrapper"
  fi

  nonce="$(date -u +%Y%m%dT%H%M%S)-$$-${RANDOM}"

  if [[ "$DRY_RUN" == true ]]; then
    print_status "dry run: nothing is built, pushed or published"
    for system in "${SYSTEMS[@]}"; do
      print_status "would build path:${flake_dir}#packages.${system}.${IMAGE_NAME}"
      print_status "would stage ${image_repo}:${STAGING_PREFIX}-${tag}-${system}-${nonce}"
    done
    print_status "would publish ${final_ref} from a fresh index of the two verified manifests"
    return 0
  fi

  nix2container_flake="$(resolve_nix2container_flake "$flake_dir")"
  staging_index_ref="${image_repo}:${STAGING_PREFIX}-${tag}-index-${nonce}"

  for system in "${SYSTEMS[@]}"; do
    staging_ref="${image_repo}:${STAGING_PREFIX}-${tag}-${system}-${nonce}"
    # The registry limit is on the tag, not on the whole repository reference.
    staging_tag="${staging_ref##*:}"
    if [[ ${#staging_tag} -gt $MAX_TAG_LENGTH ]]; then
      die "staging tag ${staging_tag} exceeds the ${MAX_TAG_LENGTH}-character registry tag limit"
    fi
    print_status "building ${IMAGE_NAME} for ${system} from ${flake_dir}"
    if ! build_image "$flake_dir" "$system"; then
      die "${system} was not built, so ${final_ref} was left untouched"
    fi
    if ! stage_image "$nix2container_flake" "$system" "$BUILT_IMAGE_PATH" "$staging_ref"; then
      die "${system} was not staged, so ${final_ref} was left untouched"
    fi
    staging_refs+=("$staging_ref")
  done

  publish_index "$image_repo" "$staging_index_ref" "$final_ref"

  print_status "retained staging refs: ${staging_refs[*]} ${staging_index_ref}"
  print_status "${final_ref} is a mutable branch tag: every run republishes it, so consumers have to pull fresh (imagePullPolicy: Always) and be restarted to pick a new build up"
}

args_description "Build the nix/custom-images image for x86_64-linux and aarch64-linux from this
checkout, then publish both as one multi-arch index tagged with the current Git
branch name.

The branch name is sanitized into a registry tag (lowercased, anything outside
[a-z0-9._-] becomes '-', runs collapse, ends trimmed, cut to ${MAX_BRANCH_TAG_LENGTH}
characters), so 'Feature/My_Thing' publishes as ':feature-my_thing'. Two branches
that sanitize to the same tag collide on purpose: the tag is meant to read as the
branch, and the last run wins.

Refused, because CI owns those refs: 'latest', anything shaped like a release
version ('1.2.3', 'v1.2.3') or a cocogitto tag ('<name>-v1.2.3'), and anything
starting with 'staging-' (this script's own staging namespace). A detached HEAD
is refused too, since there is no branch name to tag with.

Each architecture is pushed to its own staging ref and read back (digest and
platform) before the index is assembled and verified under a staging ref of its
own; only then is the branch tag moved onto that verified index. No versioned
release tag and no 'latest' is ever written, and no manifest is ever deleted.

Images build from the working tree (a path: flake ref), including uncommitted
changes, so on a Darwin host both builds need a configured remote Linux builder,
and pushes use the host-native skopeo-nix2container rather than the image's
Linux-built copyToRegistry wrapper."

args_example "$(basename "$0") it-tools"
args_example "$(basename "$0") --dry-run it-tools"
args_value "" "--nix2container-flake" NIX2CONTAINER_FLAKE "FLAKE" "Flake ref exposing skopeo-nix2container (default: the nix2container revision pinned in nix/custom-images/flake.lock)"
args_flag "" "--dry-run" DRY_RUN "Report the tag and the refs that would be written, without building or pushing anything"
args_positional "IMAGE" IMAGE_NAME "Image directory name under nix/custom-images/images (e.g. it-tools)" required

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

main
