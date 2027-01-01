#!/bin/bash

#include printing-and-output
#include args-and-help

set -euo pipefail

args_description "Reclaims Docker disk space: prunes stopped containers, unused images and the build cache"
args_example "$(basename "$0")"

args_parse "$@" || {
  rc=$?
  exit "$(args_rc "$rc")"
}

docker container prune --force
docker image prune -a --force
docker builder prune --force
