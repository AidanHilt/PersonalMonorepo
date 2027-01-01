#!/usr/bin/env bash
# shellcheck shell=bash

: "${PERSONAL_MONOREPO_LOCATION:?PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout}"
_lib_common_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${PI_STACK_INSTANCE:=$(cd "$_lib_common_dir/.." && pwd)}"
_lib_common_dir="$_lib_common_dir/libs"

# shellcheck source=libs/stack-paths/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/stack-paths/lib.sh"
# shellcheck source=libs/personas/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/personas/lib.sh"
# shellcheck source=libs/persona-launch/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/persona-launch/lib.sh"
# shellcheck source=libs/agent-dirs/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/agent-dirs/lib.sh"
# shellcheck source=libs/session/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/session/lib.sh"
# shellcheck source=libs/share/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/share/lib.sh"
# shellcheck source=libs/session-bookkeeping/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/session-bookkeeping/lib.sh"
# shellcheck source=libs/git-env/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/git-env/lib.sh"
# shellcheck source=libs/helm-repos/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/helm-repos/lib.sh"
# shellcheck source=libs/launcher-sound/lib.sh
# shellcheck disable=SC1091
. "$_lib_common_dir/launcher-sound/lib.sh"

unset _lib_common_dir
