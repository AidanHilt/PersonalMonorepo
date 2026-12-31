PERSONAL_MONOREPO_LOCATION="${PERSONAL_MONOREPO_LOCATION:?PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout}"
PI_STACK_INSTANCE="${PI_STACK_INSTANCE:?PI_STACK_INSTANCE must point at the selected stack instance}"
# shellcheck disable=SC2034 # read by the scripts that source this library
STACK_DIR="$PI_STACK_INSTANCE"
export PI_STACK_INSTANCE
# shellcheck disable=SC2034 # read by the scripts that source this library
PERSONAS_DIR="$STACK_DIR/personas"

# shellcheck disable=SC2034 # read by the scripts that source this library
SESSIONS_ROOT="${PI_STACK_SESSIONS_ROOT:-/tmp/pi-sessions}"

# shellcheck disable=SC2329 # invoked by the launcher and by the checks
stack_flake_ref() {
  printf 'path:%s\n' "$STACK_DIR"
}
