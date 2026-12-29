#!/bin/bash
#include printing-and-output
#include args-and-help
#include arrow-select

set -euo pipefail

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
# Leaves room for the longest "-aarch64-linux" architecture suffix inside the
# 128-character registry tag limit.
readonly MAX_BRANCH_TAG_LENGTH=114

IMAGE_NAME=""
DRY_RUN=false
NIX2CONTAINER_FLAKE=""

# Set by select_image_name, which cannot print it: a die inside a command
# substitution ends only the subshell.
SELECTED_IMAGE_NAME=""

# Per-architecture digests read back from the registry after each push, keyed by
# system. Only ever filled once a push and its platform check passed.
declare -A PUSHED_DIGEST=()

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

# Prints the names of the image directories directly under <images-dir>, one per
# line and sorted. Only directories holding both default.nix and values.nix count.
discover_image_names() {
  local images_dir="$1" entry
  for entry in "$images_dir"/*/; do
    if [[ -d "$entry" ]] && [[ -f "${entry}default.nix" ]] && [[ -f "${entry}values.nix" ]]; then
      entry="${entry%/}"
      printf '%s\n' "${entry##*/}"
    fi
  done
}

# Offers the images under <images-dir> in an arrow-key picker and sets
# SELECTED_IMAGE_NAME, failing rather than guessing when there is nothing to offer
# or no terminal to prompt on.
select_image_name() {
  local images_dir="$1" name joined
  local -a names=()
  while IFS= read -r name; do
    names+=("$name")
  done < <(discover_image_names "$images_dir")

  if [[ "${#names[@]}" -eq 0 ]]; then
    die "no images found under ${images_dir}: an image directory holds both default.nix and values.nix, so there is nothing to choose from"
  fi

  joined="${names[0]}"
  for name in "${names[@]:1}"; do
    joined="${joined}, ${name}"
  done
  if ! SELECTED_IMAGE_NAME="$(arrow_select "Select an image from ${IMAGE_FLAKE_REL_PATH}/images:" "${names[@]}")"; then
    die "no image was selected: ${IMAGE_FLAKE_REL_PATH}/images holds ${joined}, so pass one of them as IMAGE (prompting needs an interactive terminal)"
  fi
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

# Maps a branch name onto the registry tag grammar ([a-z0-9] followed by
# [a-z0-9._-]): lowercase, everything outside the allowed set becomes "-", runs
# of "-" collapse, ends are trimmed, and the result is cut to
# MAX_BRANCH_TAG_LENGTH. Two long branches can sanitize to the same tag; that
# collision is accepted, because the tag is meant to read as the branch.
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
# cocogitto tag form, and "latest".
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
  # is what skopeo's `nix:` transport reads.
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

# Pushes one architecture's image out of the Nix store and reads it back from
# the registry: the digest and platform come from crane, never from the push,
# and a wrong platform aborts before any index is assembled. The push goes
# through the host-native skopeo-nix2container, whose `nix:` transport reads the
# image nix2container built; it must never be the image's own Linux-built
# copyToRegistry wrapper, which cannot execute on a Darwin host.
push_image() {
  local nix2container_flake="$1" system="$2" image_path="$3" image_ref="$4"
  local digest platform expected
  print_status "pushing the ${system} image to ${image_ref}"
  if ! "$NIX" run "${nix2container_flake}#skopeo-nix2container" -- --insecure-policy copy "nix:${image_path}" "docker://${image_ref}"; then
    print_error "pushing the ${system} image to ${image_ref} failed"
    return 1
  fi
  if ! digest="$("$CRANE" digest "$image_ref")"; then
    print_error "could not read back the digest of ${image_ref}"
    return 1
  fi
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    print_error "${image_ref} reported an unusable digest '${digest}'"
    return 1
  fi
  if ! platform="$("$CRANE" config "$image_ref" | "$JQ" -r '(.os // "") + "/" + (.architecture // "")')"; then
    print_error "could not read back the image config of ${image_ref}"
    return 1
  fi
  expected="$(platform_of_system "$system")"
  if [[ "$platform" != "$expected" ]]; then
    print_error "${image_ref} is ${platform}, but ${system} has to be ${expected}; refusing to publish"
    return 1
  fi
  PUSHED_DIGEST["$system"]="$digest"
  print_status "${system}: ${image_ref}@${digest} (${platform})"
}

# Assembles the multi-arch index at the branch tag from both digest-pinned
# image manifests, then reads it back and verifies it pins exactly those two
# digests with their expected platforms. No manifest is ever deleted.
publish_index() {
  local image_repo="$1" final_ref="$2" system
  local index_digest index_manifest index_entries platform digest seen mismatched
  local matched expected
  local -a manifests=()

  for system in "${SYSTEMS[@]}"; do
    manifests+=(-m "${image_repo}@${PUSHED_DIGEST[$system]}")
  done

  if "$CRANE" digest "$final_ref" >/dev/null 2>&1; then
    print_status "${final_ref} already exists: replacing it with a fresh index"
  fi
  print_status "assembling a multi-arch index at ${final_ref}"
  if ! "$CRANE" index append "${manifests[@]}" -t "$final_ref"; then
    print_error "assembling the multi-arch index at ${final_ref} failed"
    return 1
  fi
  if ! index_digest="$("$CRANE" digest "$final_ref")"; then
    print_error "could not read back the digest of ${final_ref}"
    return 1
  fi
  if ! index_manifest="$("$CRANE" manifest "$final_ref")"; then
    print_error "could not read back the manifest of ${final_ref}"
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
      if [[ "$expected" == "$platform" ]] && [[ "$digest" == "${PUSHED_DIGEST[$system]}" ]]; then
        matched="yes"
      fi
    done
    if [[ -z "$matched" ]]; then
      mismatched="${mismatched} ${platform}=${digest}"
    fi
  done <<<"$index_entries"
  if [[ -n "$mismatched" || "$seen" -ne 2 ]]; then
    print_error "${final_ref} does not pin exactly the two pushed digests with their expected platforms (found ${seen} manifest(s):${mismatched})"
    return 1
  fi
  print_status "published ${final_ref}@${index_digest}"
}

main() {
  local repo_root flake_dir branch head_sha host tag image_repo final_ref status_output
  local nix2container_flake system image_ref

  if [[ -n "$IMAGE_NAME" ]] && [[ ! "$IMAGE_NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    die "image '${IMAGE_NAME}' is not a lowercase-kebab-case directory name under ${IMAGE_FLAKE_REL_PATH}/images"
  fi

  repo_root="$(resolve_repo_root)"
  flake_dir="${repo_root}/${IMAGE_FLAKE_REL_PATH}"
  # Only reached with no IMAGE argument, so --help and a named image never prompt.
  if [[ -z "$IMAGE_NAME" ]]; then
    select_image_name "${flake_dir}/images"
    IMAGE_NAME="$SELECTED_IMAGE_NAME"
  fi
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
  print_status "image: ${IMAGE_NAME}"
  print_status "source checkout: ${repo_root} at ${head_sha}"

  status_output="$("$GIT" status --porcelain)"
  if [[ -n "$status_output" ]]; then
    print_warning "the working tree has uncommitted changes; both images build from the working tree (a path: flake ref), so ${final_ref} does not correspond to commit ${head_sha} alone"
  fi
  if [[ "$host" != "x86_64-linux" && "$host" != "aarch64-linux" ]]; then
    print_warning "host ${host} is not a Linux system: both image builds need a configured remote Linux builder, and pushes use the host-native skopeo-nix2container rather than a Linux copyToRegistry wrapper"
  fi

  if [[ "$DRY_RUN" == true ]]; then
    print_status "dry run: nothing is built, pushed or published"
    for system in "${SYSTEMS[@]}"; do
      print_status "would build path:${flake_dir}#packages.${system}.${IMAGE_NAME}"
      print_status "would push ${image_repo}:${tag}-${system}"
    done
    print_status "would assemble and verify ${final_ref} from both pushed digests"
    return 0
  fi

  nix2container_flake="$(resolve_nix2container_flake "$flake_dir")"

  for system in "${SYSTEMS[@]}"; do
    image_ref="${image_repo}:${tag}-${system}"
    print_status "building ${IMAGE_NAME} for ${system} from ${flake_dir}"
    if ! build_image "$flake_dir" "$system"; then
      die "${system} was not built, so ${final_ref} was not written"
    fi
    if ! push_image "$nix2container_flake" "$system" "$BUILT_IMAGE_PATH" "$image_ref"; then
      die "${system} was not pushed, so ${final_ref} was not written"
    fi
  done

  if ! publish_index "$image_repo" "$final_ref"; then
    die "no index was published at ${final_ref}"
  fi

  print_status "${final_ref} is a mutable branch tag: every run replaces it, so consumers have to pull fresh (imagePullPolicy: Always) and be restarted to pick a new build up"
}

args_description "Build the nix/custom-images image for x86_64-linux and aarch64-linux from this
checkout, then publish both as one multi-arch index tagged with the current Git
branch name.

With no IMAGE argument the image directories under nix/custom-images/images are
offered in an arrow-key picker (up/down move, Enter confirms). Only directories
holding both default.nix and values.nix are offered, nothing is created, and no
subdirectory is ever traversed. Prompting needs an interactive terminal: with
no terminal the run fails instead of guessing an image, and nothing is built,
pushed or reported. --help and an IMAGE argument never prompt.

The branch name is sanitized into a registry tag (lowercased, anything outside
[a-z0-9._-] becomes '-', runs collapse, ends trimmed, cut to ${MAX_BRANCH_TAG_LENGTH}
characters), so 'Feature/My_Thing' publishes as ':feature-my_thing'. Each
architecture is pushed to '<tag>-<system>' and the branch tag is reassembled
from both digests on every run, so both are mutable. Two branches that sanitize
to the same tag, and two concurrent runs, overwrite each other: the last
writer wins.

Refused, because CI owns those refs: 'latest', anything shaped like a release
version ('1.2.3', 'v1.2.3') and a cocogitto tag ('<name>-v1.2.3'). A detached
HEAD is refused too, since there is no branch name to tag with. No versioned
release tag and no 'latest' is ever written, and no manifest is ever deleted.

Images build from the working tree (a path: flake ref), including uncommitted
changes, so on a Darwin host both builds need a configured remote Linux builder,
and pushes use the host-native skopeo-nix2container rather than the image's
Linux-built copyToRegistry wrapper."

args_example "$(basename "$0")"
args_example "$(basename "$0") it-tools"
args_example "$(basename "$0") --dry-run it-tools"
args_example "$(basename "$0") --dry-run"
args_value "" "--nix2container-flake" NIX2CONTAINER_FLAKE "FLAKE" "Flake ref exposing skopeo-nix2container (default: the nix2container revision pinned in nix/custom-images/flake.lock)"
args_flag "" "--dry-run" DRY_RUN "Report the tag and the refs that would be written, without building or pushing anything"
args_positional "IMAGE" IMAGE_NAME "Image directory name under nix/custom-images/images (e.g. it-tools); omit it to pick one from a list" optional

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

main
