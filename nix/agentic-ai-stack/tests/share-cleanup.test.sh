#!/usr/bin/env bash
# Standalone regression harness for the stack's macOS live-share ACL traversal
# (`share_darwin_acl`, reached through share_grant/share_release in
# scripts/libs/share/lib.sh).
#
# Wired into the flake as the `share-cleanup` check
# (checks/nix/share-cleanup.nix), which lays this file, the source-side
# aggregator scripts/lib-common.sh and scripts/libs/ out in the
# <stack>/{tests,scripts} tree this file resolves its own libraries from, and
# runs it there.
# Standalone it needs bash, coreutils and findutils; run it directly with
#
#   bash <stack>/tests/share-cleanup.test.sh
#
# from anywhere.
#
# What it pins:
#
#   - ONE tree walk per share_darwin_acl call, however many ACL principals are
#     being applied. The cleanup path (share_release) used to walk the shared
#     tree three times per principal, six times in total.
#   - the exact ACEs that reach each kind of entry: a directory takes the
#     directory ACE plus the inherit-only file ACE, a regular file takes the
#     file ACE, and only `pi` is granted execute on files.
#   - paths containing spaces survive the walk and reach chmod as one argument
#     each.
#   - symlinks are never handed to chmod, matching `find -type d`/`-type f`.
#   - a non-directory path takes no walk at all.
#   - batched chmod invocations rather than one process per path.
#   - share_release walks once for both principals, share_grant once per op.
#
# Nothing is mutated for real: `uname` reports Darwin, `sudo` is a pass-through,
# and PI_STACK_CHMOD_BIN records the operations instead of applying NFSv4 ACEs
# (which only macOS understands). `find` is wrapped only to count walks; it
# still runs the real tree walk.

set -uo pipefail

# The stack's libraries are read from THIS harness's own tree -- the harness sits
# in <stack>/tests/ beside <stack>/scripts/ -- so the stack directory can be
# called anything and laid out anywhere.
LIB_COMMON="$(cd "$(dirname "${BASH_SOURCE[0]}")/../scripts" && pwd)/lib-common.sh"

if [ ! -r "$LIB_COMMON" ]; then
  printf 'share-cleanup: cannot read %s\n' "$LIB_COMMON" >&2
  exit 1
fi

failures=0

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
  return 0
}

assert_eq() {
  # assert_eq LABEL EXPECTED ACTUAL
  if [ "$2" != "$3" ]; then
    fail "$1: expected '$2', got '$3'"
  fi
  return 0
}

work="$(mktemp -d "${TMPDIR:-/tmp}/pi-share-cleanup.XXXXXX")" || exit 1
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work/bin"
PI_TEST_LOG="$work/calls.log"
: >"$PI_TEST_LOG"
export PI_TEST_LOG
PI_TEST_REAL_FIND="$(command -v find)"
export PI_TEST_REAL_FIND

# `find` wrapper: records every traversal so the tests can count them, and
# short-circuits the `-user pi` ownership search share_release runs under sudo
# (there is no user pi to match here, and chown is not what is under test).
cat >"$work/bin/find" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
  -user)
    printf 'find-owner\n' >>"$PI_TEST_LOG"
    exit 0
    ;;
  -print0)
    printf 'walk\n' >>"$PI_TEST_LOG"
    exec "$PI_TEST_REAL_FIND" "$@"
    ;;
  esac
done
printf 'find-other\n' >>"$PI_TEST_LOG"
exec "$PI_TEST_REAL_FIND" "$@"
STUB

# The chmod share_darwin_acl applies its ACEs with. Records one tab-separated
# line per invocation: `chmod`, op, ACE, then one field per path.
cat >"$work/bin/chmod" <<'STUB'
#!/usr/bin/env bash
op="$1"
shift
printf 'chmod\t%s' "$op" >>"$PI_TEST_LOG"
for arg in "$@"; do
  printf '\t%s' "$arg" >>"$PI_TEST_LOG"
done
printf '\n' >>"$PI_TEST_LOG"
exit 0
STUB

# The macOS branches of the share helpers are what is under test, so the OS
# probe and the privileged steps are faked.
cat >"$work/bin/uname" <<'STUB'
#!/usr/bin/env bash
printf 'Darwin\n'
STUB

cat >"$work/bin/sudo" <<'STUB'
#!/usr/bin/env bash
# Pass-through: drop sudo's own options (and the user after -u), run the rest.
while [ $# -gt 0 ]; do
  case "$1" in
  -u) shift 2 ;;
  -n | --) shift ;;
  -*) shift ;;
  *) break ;;
  esac
done
exec "$@"
STUB

chmod +x "$work/bin/find" "$work/bin/chmod" "$work/bin/uname" "$work/bin/sudo"
export PATH="$work/bin:$PATH"
export PI_STACK_CHMOD_BIN="$work/bin/chmod"

export PERSONAL_MONOREPO_LOCATION="$work/monorepo"
export PI_STACK_SESSIONS_ROOT="$work/sessions"
export PI_STACK_NONO_BIN="$work/bin/nono"
mkdir -p "$PERSONAL_MONOREPO_LOCATION" "$PI_STACK_SESSIONS_ROOT"
: >"$PI_STACK_NONO_BIN"
chmod +x "$PI_STACK_NONO_BIN"

# shellcheck disable=SC1090 # resolved at run time from the repository layout
. "$LIB_COMMON"

# The ACEs the share helpers must apply, restated here instead of derived from
# lib-common.sh so the test fails if the contract drifts either way. `pi` gets
# execute on files; everybody else must not, or access(2)-based tools like
# pre-commit's check-executables-have-shebangs see every shared file as
# executable.
base_perms='delete,readattr,writeattr,readextattr,writeextattr,readsecurity'
pi_file="user:pi allow read,write,append,execute,$base_perms"
pi_dir="user:pi allow list,search,add_file,add_subdirectory,delete_child,$base_perms,directory_inherit"
pi_dir_inherit="user:pi allow read,write,append,execute,$base_perms,file_inherit,only_inherit"
sharer_file="user:sharer allow read,write,append,$base_perms"
sharer_dir="user:sharer allow list,search,add_file,add_subdirectory,delete_child,$base_perms,directory_inherit"
sharer_dir_inherit="user:sharer allow read,write,append,$base_perms,file_inherit,only_inherit"

# The principal the helpers derive themselves. It is `pi` when this harness runs
# as the sandbox user, in which case both principals collapse into one (exactly
# as they did before) and the invoking-user assertions are skipped.
me="$(id -un)"

reset_log() {
  : >"$PI_TEST_LOG"
}

count_lines() {
  local n
  n="$(grep -cE -- "$1" "$PI_TEST_LOG")" || n=0
  printf '%s' "$n"
}

count_walks() {
  count_lines '^walk$'
}

count_chmods() {
  count_lines '^chmod'
}

assert_no_match() {
  # assert_no_match LABEL LITERAL
  if grep -qF -- "$2" "$PI_TEST_LOG"; then
    fail "$1: log mentions '$2': $(grep -F -- "$2" "$PI_TEST_LOG" | head -n 1)"
  fi
  return 0
}

# assert_paths LABEL OP ACE PATH...: the FIRST recorded chmod call for (OP, ACE)
# must have named exactly those paths (order-insensitive).
assert_paths() {
  local label="$1" op="$2" ace="$3"
  shift 3
  local pattern line got want
  pattern="$(printf 'chmod\t%s\t%s\t' "$op" "$ace")"
  line="$(grep -F -- "$pattern" "$PI_TEST_LOG" | head -n 1)"
  if [ -z "$line" ]; then
    fail "$label: no chmod call recorded for op '$op' with ACE '$ace'"
    return 0
  fi
  got="$(printf '%s\n' "${line#*$'\t'*$'\t'*$'\t'}" | tr '\t' '\n' | sort)"
  want="$(printf '%s\n' "$@" | sort)"
  if [ "$got" != "$want" ]; then
    fail "$label: paths differ for op '$op' with ACE '$ace': got [$got] want [$want]"
  fi
  return 0
}

# arg_count OP ACE: total number of path arguments recorded across every chmod
# call for (OP, ACE), i.e. how many entries the batching actually covered.
arg_count() {
  local pattern total=0 line n
  pattern="$(printf 'chmod\t%s\t%s\t' "$1" "$2")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    n="$(printf '%s' "$line" | awk -F'\t' '{print NF - 3}')"
    total=$((total + n))
  done < <(grep -F -- "$pattern" "$PI_TEST_LOG")
  printf '%s' "$total"
}

# --- fixture ---------------------------------------------------------------

tree="$work/tree"
mkdir -p "$tree/dir with space/sub"
printf 'x\n' >"$tree/top file.txt"
printf 'x\n' >"$tree/dir with space/file one.txt"
printf 'x\n' >"$tree/dir with space/sub/nested.txt"
ln -s "dir with space/file one.txt" "$tree/link"

dirs=("$tree" "$tree/dir with space" "$tree/dir with space/sub")
files=("$tree/top file.txt" "$tree/dir with space/file one.txt" "$tree/dir with space/sub/nested.txt")

# --- one walk, both principals, exact ACEs ---------------------------------

reset_log
if ! share_darwin_acl +a "$tree" pi sharer; then
  fail "share_darwin_acl +a: returned non-zero"
fi

assert_eq "grant: tree walks" 1 "$(count_walks)"
assert_eq "grant: chmod invocations" 6 "$(count_chmods)"

assert_paths "grant: pi directory ACE" +a "$pi_dir" "${dirs[@]}"
assert_paths "grant: pi inherit-only ACE" +a "$pi_dir_inherit" "${dirs[@]}"
assert_paths "grant: pi file ACE" +a "$pi_file" "${files[@]}"
assert_paths "grant: sharer directory ACE" +a "$sharer_dir" "${dirs[@]}"
assert_paths "grant: sharer inherit-only ACE" +a "$sharer_dir_inherit" "${dirs[@]}"
assert_paths "grant: sharer file ACE" +a "$sharer_file" "${files[@]}"

assert_no_match "grant: the invoking user gets no execute" "user:sharer allow read,write,append,execute"

# A symlink is neither a directory nor a regular file: find -type d / -type f
# never matched one, and neither may this walk.
assert_no_match "grant: symlink left alone" "$tree/link"

# --- removal uses the same single walk and the same ACEs -------------------

reset_log
if ! share_darwin_acl -a "$tree" pi sharer; then
  fail "share_darwin_acl -a: returned non-zero"
fi

assert_eq "release: tree walks" 1 "$(count_walks)"
assert_eq "release: chmod invocations" 6 "$(count_chmods)"

assert_paths "release: pi directory ACE" -a "$pi_dir" "${dirs[@]}"
assert_paths "release: pi inherit-only ACE" -a "$pi_dir_inherit" "${dirs[@]}"
assert_paths "release: pi file ACE" -a "$pi_file" "${files[@]}"
assert_paths "release: sharer directory ACE" -a "$sharer_dir" "${dirs[@]}"
assert_paths "release: sharer inherit-only ACE" -a "$sharer_dir_inherit" "${dirs[@]}"
assert_paths "release: sharer file ACE" -a "$sharer_file" "${files[@]}"

# --- a plain file needs no walk --------------------------------------------

single="$tree/top file.txt"
reset_log
if ! share_darwin_acl +a "$single" pi sharer; then
  fail "share_darwin_acl +a (single file): returned non-zero"
fi

assert_eq "single file: tree walks" 0 "$(count_walks)"
assert_eq "single file: chmod invocations" 2 "$(count_chmods)"
assert_paths "single file: pi file ACE" +a "$pi_file" "$single"
assert_paths "single file: sharer file ACE" +a "$sharer_file" "$single"

# --- many entries are batched, not one chmod per path ----------------------

many="$work/many"
mkdir -p "$many"
i=0
while [ "$i" -lt 300 ]; do
  : >"$many/file $i.txt"
  i=$((i + 1))
done

reset_log
if ! share_darwin_acl +a "$many" pi sharer; then
  fail "share_darwin_acl +a (many files): returned non-zero"
fi

assert_eq "many files: tree walks" 1 "$(count_walks)"
assert_eq "many files: pi file ACE covers every entry" 300 "$(arg_count +a "$pi_file")"
if [ "$(count_chmods)" -ge 300 ]; then
  fail "many files: one chmod per path ($(count_chmods) invocations for 300 files)"
fi

# --- share_release: one walk for both principals ---------------------------

reset_log
if ! share_release "$tree" --self-run share-cleanup-test; then
  fail "share_release: returned non-zero"
fi

assert_eq "share_release: tree walks" 1 "$(count_walks)"
assert_paths "share_release: pi directory ACE" -a "$pi_dir" "${dirs[@]}"
assert_paths "share_release: pi inherit-only ACE" -a "$pi_dir_inherit" "${dirs[@]}"
assert_paths "share_release: pi file ACE" -a "$pi_file" "${files[@]}"
if [ "$me" != "pi" ]; then
  assert_paths "share_release: invoking-user directory ACE" -a \
    "user:$me allow list,search,add_file,add_subdirectory,delete_child,$base_perms,directory_inherit" "${dirs[@]}"
  assert_paths "share_release: invoking-user file ACE" -a \
    "user:$me allow read,write,append,$base_perms" "${files[@]}"
fi

# --- share_grant: one walk per op, across both principals ------------------

reset_log
if ! share_grant "$tree"; then
  fail "share_grant: returned non-zero"
fi

assert_eq "share_grant: tree walks" 2 "$(count_walks)"
for ace in "$pi_dir" "$pi_dir_inherit" "$pi_file"; do
  if ! grep -qF -- "$(printf 'chmod\t-a\t%s\t' "$ace")" "$PI_TEST_LOG"; then
    fail "share_grant: no removal recorded for ACE '$ace'"
  fi
  if ! grep -qF -- "$(printf 'chmod\t+a\t%s\t' "$ace")" "$PI_TEST_LOG"; then
    fail "share_grant: no grant recorded for ACE '$ace'"
  fi
done

# --- summary ---------------------------------------------------------------

if [ "$failures" -ne 0 ]; then
  printf 'share-cleanup: %s failure(s)\n' "$failures" >&2
  exit 1
fi
printf 'share-cleanup: all checks passed\n'
