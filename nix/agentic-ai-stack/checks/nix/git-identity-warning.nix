{
  pkgs,
  pkgsUnstable,
  self,
  system,
}:

let
  gitEnvLib = ../../scripts/libs/git-env/lib.sh;

  gitStub = pkgs.writeShellScript "git-identity-warning-stub" ''
    printf '%s\n' "$*" >>"$GIT_STUB_LOG"
    case "$*" in
    *' config --get user.name') printf '%s' "$GIT_STUB_NAME" ;;
    *' config --get user.email') printf '%s' "$GIT_STUB_EMAIL" ;;
    esac
  '';
in
{
  git-identity-warning =
    pkgs.runCommand "git-identity-warning-check"
      {
        nativeBuildInputs = [
          pkgs.bash
          pkgs.coreutils
          pkgs.gnugrep
        ];
      }
      ''
        set -eu

        fail() {
          echo "git-identity-warning-check FAIL: $*" >&2
          exit 1
        }

        work="$PWD/work"
        mkdir -p "$work/bin" "$work/repo"
        ln -s ${gitStub} "$work/bin/git"
        export PATH="$work/bin:$PATH"
        export GIT_STUB_LOG="$work/git.log"
        : >"$GIT_STUB_LOG"

        assert_read_only_git() {
          if grep -v -E '^-C [^ ]+ config --get user\.(name|email)$' "$GIT_STUB_LOG"; then
            fail "$1: git_author_identity_env ran a git command other than a user.name/user.email lookup (see above)"
          fi
          [ "$(wc -l <"$GIT_STUB_LOG")" -eq 2 ] ||
            fail "$1: expected exactly the two user.name/user.email lookups, got: $(cat "$GIT_STUB_LOG")"
        }

        git_env_lib=${gitEnvLib}
        # shellcheck disable=SC1090
        . "$git_env_lib"

        export GIT_STUB_NAME="" GIT_STUB_EMAIL=""
        export GIT_CONFIG_COUNT=0
        : >"$GIT_STUB_LOG"
        status=0
        warning="$(git_author_identity_env "$work/repo" --optional 2>&1)" || status=$?
        [ "$status" -eq 0 ] ||
          fail "optional mode aborted on a missing identity (status $status): $warning"
        case "$warning" in
        *"a git commit inside this session would fail with 'Author identity unknown'"*) ;;
        *) fail "optional-mode warning does not carry the literal 'git commit' text: $warning" ;;
        esac
        case "$warning" in
        *"warning: no git author identity could be resolved from $work/repo"*) ;;
        *) fail "optional-mode warning lost its prefix or the repository it names: $warning" ;;
        esac
        [ "$GIT_CONFIG_COUNT" = 0 ] ||
          fail "optional mode forwarded an identity it could not resolve (GIT_CONFIG_COUNT=$GIT_CONFIG_COUNT)"
        assert_read_only_git "optional mode"

        : >"$GIT_STUB_LOG"
        status=0
        error="$(git_author_identity_env "$work/repo" 2>&1)" || status=$?
        [ "$status" -eq 1 ] ||
          fail "required mode did not abort on a missing identity (status $status): $error"
        case "$error" in
        *"error: cannot resolve a git author identity from $work/repo"*) ;;
        *) fail "required-mode error lost its message or the repository it names: $error" ;;
        esac
        case "$error" in
        *"git -C '$work/repo' config user.name 'Your Name'"*) ;;
        *) fail "required-mode error does not name the user.name command to run: $error" ;;
        esac
        assert_read_only_git "required mode"

        export GIT_STUB_NAME="Check Person" GIT_STUB_EMAIL="check@example.invalid"
        export GIT_CONFIG_COUNT=0
        : >"$GIT_STUB_LOG"
        git_author_identity_env "$work/repo"
        [ "$GIT_CONFIG_COUNT" = 2 ] ||
          fail "a resolvable identity must forward exactly two pairs (GIT_CONFIG_COUNT=$GIT_CONFIG_COUNT)"
        [ "$GIT_CONFIG_KEY_0" = "user.name" ] ||
          fail "GIT_CONFIG_KEY_0 is '$GIT_CONFIG_KEY_0', expected user.name"
        [ "$GIT_CONFIG_VALUE_0" = "Check Person" ] ||
          fail "GIT_CONFIG_VALUE_0 is '$GIT_CONFIG_VALUE_0', expected the resolved user.name"
        [ "$GIT_CONFIG_KEY_1" = "user.email" ] ||
          fail "GIT_CONFIG_KEY_1 is '$GIT_CONFIG_KEY_1', expected user.email"
        [ "$GIT_CONFIG_VALUE_1" = "check@example.invalid" ] ||
          fail "GIT_CONFIG_VALUE_1 is '$GIT_CONFIG_VALUE_1', expected the resolved user.email"
        for tracked in GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1; do
          case " ''${GIT_SAFE_DIR_ENV_VARS[*]} " in
          *" $tracked "*) ;;
          *) fail "$tracked is not tracked in GIT_SAFE_DIR_ENV_VARS, so --preserve-env would drop it" ;;
          esac
        done
        assert_read_only_git "resolvable identity"

        touch $out
      '';
}
