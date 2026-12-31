#!/usr/bin/env bash
# lib-common.sh -- source-side aggregator for the stack's shared shell
# libraries.
#
# The stack's own apps do NOT source this file: each script carries
# `#include <library>` directives that the flake resolves at build time through
# nix/scripts' exported assembler (`scripts.lib.assembleScript`, with
# `customLibraryDir = ./scripts/libs`), inlining every library in
# dependency-first order. This aggregator exists so a standalone harness can
# pull the same library set into a plain shell with `. lib-common.sh` --
# tests/share-cleanup.test.sh does exactly that through the `share-cleanup`
# check, and the checks that exercise one helper in isolation source it too.
#
# A library's own `#include` lines are inert when it is sourced, so the list
# below must be the libraries' full dependency order. The picrophone socket
# library is deliberately NOT sourced: nothing on a shutdown path may so much as
# know that directory's name (see the picrophone-socket check).
#
# shellcheck shell=bash

: "${PERSONAL_MONOREPO_LOCATION:?PERSONAL_MONOREPO_LOCATION must point at the monorepo checkout}"
# Resolved from THIS file's own location, so the aggregator works wherever the
# <stack>/scripts tree has been laid out (the share-cleanup and persona-discovery
# checks copy it into a fixture tree of their own naming).
_lib_common_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The stack instance this aggregator belongs to -- this file's own directory's
# parent -- so a harness runs against the tree it was laid out in and the stack
# directory can be called anything. A flake app wrapper exports the same value
# ahead of sourcing this file, which wins when there is one.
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

unset _lib_common_dir
