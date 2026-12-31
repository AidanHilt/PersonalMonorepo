#!/usr/bin/env bash
# nix run .#update-pi-extensions -- keeps the "pre-built npm/git extensions"
# convenience path (../extra-extensions.nix, ../extensions/) in sync.
set -euo pipefail

AGENTIC_AI_STACK="$PERSONAL_MONOREPO_LOCATION/nix/agentic-ai-stack"
EXTENSIONS_DIR="$AGENTIC_AI_STACK/extensions"
GIT_EXTENSIONS_FILE="$EXTENSIONS_DIR/git-extensions.nix"
EXTRA_EXTENSIONS_FILE="$AGENTIC_AI_STACK/extra-extensions.nix"
LOCK_FILE="$EXTENSIONS_DIR/package-lock.json"

# The "not yet computed" marker git-extensions.nix's header documents, i.e.
# pkgs.lib.fakeHash spelled out for a bash/grep pass.
FAKE_HASH="sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

echo "==> Refreshing $LOCK_FILE from package.json..."
(
  cd "$EXTENSIONS_DIR"
  npm install --package-lock-only
)
echo "==> package-lock.json refreshed."

# picrophone 0.10.3 declares an optionalDependency on the never-published
# picrophone-win32, so lockfile regeneration drops it and `npm ci` rejects the
# lockfile. Re-add the version-only placeholder `npm ci` accepts.
PICROPHONE_WIN32_KEY="node_modules/picrophone/node_modules/picrophone-win32"

picrophone_version="$(jq -r '.packages["node_modules/picrophone"].version // empty' "$LOCK_FILE")"
if [ -z "$picrophone_version" ]; then
  echo "==> picrophone is not in the lockfile; no placeholder needed."
elif jq -e --arg k "$PICROPHONE_WIN32_KEY" '.packages[$k] != null' "$LOCK_FILE" >/dev/null; then
  echo "==> $PICROPHONE_WIN32_KEY placeholder already present."
else
  echo "==> Re-adding $PICROPHONE_WIN32_KEY placeholder (picrophone@$picrophone_version)..."
  jq --arg k "$PICROPHONE_WIN32_KEY" --arg v "$picrophone_version" \
    '.packages[$k] = { "version": $v, "optional": true }' \
    "$LOCK_FILE" >"$LOCK_FILE.tmp" && mv "$LOCK_FILE.tmp" "$LOCK_FILE"
fi

echo "==> Checking for lock entries missing 'integrity' (registry-fetched)..."

# Every "node_modules/..." entry with a `resolved` field but no `integrity`.
# fetchNpmDeps/importNpmLock need `integrity` on all of these.
mapfile -t MISSING_INTEGRITY_KEYS < <(
  jq -r '
    .packages
    | to_entries[]
    | select(.value.resolved != null and .value.integrity == null)
    | .key
  ' "$LOCK_FILE"
)

if [ "${#MISSING_INTEGRITY_KEYS[@]}" -eq 0 ]; then
  echo "==> No missing-integrity entries found."
else
  echo "==> Found ${#MISSING_INTEGRITY_KEYS[@]} entr$([ "${#MISSING_INTEGRITY_KEYS[@]}" -eq 1 ] && echo y || echo ies) missing 'integrity'; backfilling from the registry..."

  for key in "${MISSING_INTEGRITY_KEYS[@]}"; do
    resolved="$(jq -r --arg k "$key" '.packages[$k].resolved' "$LOCK_FILE")"
    version="$(jq -r --arg k "$key" '.packages[$k].version' "$LOCK_FILE")"

    # Only plain registry tarball URLs. A git/tarball dependency also lacks
    # `integrity`, but needs git-extensions.nix or packageSourceOverrides.
    if [[ "$resolved" != https://registry.npmjs.org/* ]]; then
      echo "!! Skipping $key: resolved URL is not a plain registry tarball ($resolved)." >&2
      echo "   This looks like a git/tarball dependency -- fix via git-extensions.nix or packageSourceOverrides instead." >&2
      continue
    fi

    # Everything under node_modules/ up to the last path segment, i.e. with
    # any nested "node_modules/.../" prefix stripped.
    pkg_name="${key##*node_modules/}"

    echo "==> Querying registry for $pkg_name@$version..."
    integrity="$(npm view "${pkg_name}@${version}" dist.integrity 2>/dev/null || true)"

    if [ -z "$integrity" ]; then
      echo "!! Failed to fetch integrity for $pkg_name@$version (key: $key); leaving lock entry as-is." >&2
      continue
    fi

    echo "==> $key -> $integrity"
    jq --arg k "$key" --arg i "$integrity" \
      '.packages[$k].integrity = $i' \
      "$LOCK_FILE" >"$LOCK_FILE.tmp" && mv "$LOCK_FILE.tmp" "$LOCK_FILE"
  done

  echo "==> Integrity backfill complete."
fi

echo "==> Recomputing npm dependency FOD hash (npmDepsHash)..."

# Rewrites the single `npmDepsHash = "...";` line in extra-extensions.nix.
# '|' as the sed delimiter avoids clashing with '/' and '+' in SRI hashes
# (base64 contains neither '|' nor '"').
set_npm_deps_hash() {
  sed -i -E \
    's|^([[:space:]]*npmDepsHash[[:space:]]*=[[:space:]]*")[^"]*(";.*)$|\1'"$1"'\2|' \
    "$EXTRA_EXTENSIONS_FILE"
}

# Reset to the placeholder first, so the fixed-output npm-deps fetch is forced
# to recompute and report the real hash. (A stale-but-valid hash would just
# build successfully and print nothing to capture.)
set_npm_deps_hash "$FAKE_HASH"

# Build with the fake hash so Nix reports the real one as a fixed-output
# mismatch. The build is expected to fail here; only 'got:' is wanted.
build_out="$(nix build "$AGENTIC_AI_STACK#pi-extra-extensions" --no-link 2>&1 || true)"
NPM_DEPS_HASH="$(printf '%s\n' "$build_out" | grep -iE 'got:' | grep -oE 'sha256-[A-Za-z0-9+/]+=*' | head -n1 || true)"

if [[ "$NPM_DEPS_HASH" != sha256-* ]]; then
  echo "!! Could not extract npmDepsHash from the build output." >&2
  echo "   Left the placeholder in $EXTRA_EXTENSIONS_FILE; the next real build" >&2
  echo "   will fail with a fixed-output hash mismatch that prints the correct" >&2
  echo "   'got: sha256-...' value to paste into the npmDepsHash line." >&2
  echo "   (Full output of the probe build follows.)" >&2
  printf '%s\n' "$build_out" >&2
else
  echo "==> npmDepsHash -> $NPM_DEPS_HASH"
  set_npm_deps_hash "$NPM_DEPS_HASH"
fi

echo "==> Scanning $GIT_EXTENSIONS_FILE for unset git extension hashes..."

# Matches lines of the form
#   "git:github.com/owner/repo@rev" = "sha256-...";
# and ignores commented-out examples.
mapfile -t PENDING_LINES < <(
  grep -nE '^\s*"git:github\.com/[^"]+@[^"]+"\s*=\s*"'"$FAKE_HASH"'"\s*;\s*$' \
    "$GIT_EXTENSIONS_FILE" || true
)

if [ "${#PENDING_LINES[@]}" -eq 0 ]; then
  echo "==> No unset git extension hashes found; nothing to prefetch."
  exit 0
fi

for entry in "${PENDING_LINES[@]}"; do
  line_no="${entry%%:*}"
  line_content="${entry#*:}"

  spec="$(printf '%s' "$line_content" | grep -oE 'git:github\.com/[^"]+@[^"]+')"
  owner_repo="${spec#git:github.com/}"
  owner="${owner_repo%%/*}"
  repo_rev="${owner_repo#*/}"
  repo="${repo_rev%@*}"
  rev="${repo_rev##*@}"

  echo "==> Prefetching $owner/$repo@$rev..."
  new_hash="$(nix-prefetch-github "$owner" "$repo" --rev "$rev" |
    grep -oE '"hash"\s*:\s*"[^"]+"' |
    sed -E 's/.*"hash"\s*:\s*"([^"]+)".*/\1/')"

  if [ -z "$new_hash" ]; then
    echo "!! Failed to compute hash for $spec (line $line_no); leaving as-is." >&2
    continue
  fi

  echo "==> $spec -> $new_hash"

  sed -i "${line_no}s|${FAKE_HASH}|${new_hash}|" "$GIT_EXTENSIONS_FILE"
done

echo "==> Done."
