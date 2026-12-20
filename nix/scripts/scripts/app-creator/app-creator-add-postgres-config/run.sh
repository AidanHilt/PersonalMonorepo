#!/bin/bash

set -euo pipefail

#include printing-and-output
#include env-checks

# EXE_yq_go is a flake runtime-dependency placeholder (see nix/scripts/IMPLEMENTERS.md);
# it resolves to mikefarah's yq, which is the one whose `eval` syntax is used below.
: "${EXE_yq_go:=}" # runtime-dependency placeholder, substituted at build time
readonly YQ="${EXE_yq_go}"

show_help() {
  echo "Usage: $0 [OPTIONS]"
  echo ""
  echo "Add application entries (role and databases) to the postgres-config chart's"
  echo "application catalog. Each application becomes one top-level entry keyed by its"
  echo "name, disabled by default, so enabling the master-stack app is what turns it on:"
  echo ""
  echo "  <application>:"
  echo "    enabled: false"
  echo "    role: <application>"
  echo "    databases:"
  echo "      <database>:"
  echo "        owner: <application>"
  echo ""
  echo "OPTIONS:"
  echo "  --application NAME            Add a catalog entry for NAME. Can be provided multiple times"
  echo "  --username NAME               Alias for --application; the entry key is also the role name"
  echo "  --database DB_NAME APPLICATION"
  echo "                                Add database DB_NAME, owned by APPLICATION. Can be provided"
  echo "                                multiple times"
  echo "  --help, -h                    Show this help"
  echo ""
  echo "Run with no options to be prompted for each application and its databases."
}

APP_NAMES=()
DB_NAMES=()
DB_OWNERS=()

add_app() {
  local app="$1" existing
  for existing in "${APP_NAMES[@]+"${APP_NAMES[@]}"}"; do
    [[ "$existing" == "$app" ]] && return 0
  done
  APP_NAMES+=("$app")
}

add_db() {
  local db="$1" owner="$2"
  add_app "$owner"
  DB_NAMES+=("$db")
  DB_OWNERS+=("$owner")
}

if [[ $# -eq 0 ]]; then
  while true; do
    read -rp "Enter application name (or leave blank to finish): " app

    if [[ -z "$app" ]]; then
      break
    fi

    add_app "$app"

    read -rp "Would you like to add databases owned by $app? (y/n): " create_dbs

    if [[ "$create_dbs" =~ ^[Yy]$ ]]; then
      while true; do
        read -rp "Enter database name (or leave blank to finish): " db

        if [[ -z "$db" ]]; then
          break
        fi

        add_db "$db" "$app"
      done
    fi
  done
else
  while [[ $# -gt 0 ]]; do
    case $1 in
    --application | --username)
      add_app "$2"
      shift 2
      ;;
    --database)
      add_db "$2" "$3"
      shift 3
      ;;
    --help | -h)
      show_help
      exit 0
      ;;
    *)
      print_error "Unknown argument: $1"
      exit 1
      ;;
    esac
  done
fi

require_monorepo

VALUES_FILE="$PERSONAL_MONOREPO_LOCATION/kubernetes/helm-charts/k8s-resources/postgres-config/values.yaml"

if [[ ! -f "$VALUES_FILE" ]]; then
  print_error "No postgres-config values file at $VALUES_FILE"
  exit 1
fi

# yq quotes the key, so application names that yq would otherwise read as path syntax
# or arithmetic (firefly-iii) survive. Assigning each read before comparing it keeps a
# failing yq (unreadable or invalid values file) a hard error instead of an empty value
# that reads as "already present".
ensure_app_entry() {
  local app="$1" current

  current="$("$YQ" eval ".[\"$app\"]" "$VALUES_FILE")"
  if [[ "$current" == "null" ]]; then
    "$YQ" eval -i ".[\"$app\"].enabled = false" "$VALUES_FILE"
    print_debug "Created disabled catalog entry $app"
  fi

  current="$("$YQ" eval ".[\"$app\"].role" "$VALUES_FILE")"
  if [[ "$current" == "null" ]]; then
    "$YQ" eval -i ".[\"$app\"].role = \"$app\"" "$VALUES_FILE"
    print_debug "Set role $app on catalog entry $app"
  fi
}

for app in "${APP_NAMES[@]+"${APP_NAMES[@]}"}"; do
  print_debug "Processing application: $app"
  ensure_app_entry "$app"
done

for i in "${!DB_NAMES[@]}"; do
  db="${DB_NAMES[$i]}"
  owner="${DB_OWNERS[$i]}"
  print_debug "Processing database: $db owned by $owner"

  "$YQ" eval -i ".[\"$owner\"].databases.[\"$db\"].owner = \"$owner\"" "$VALUES_FILE"
done

print_status "Successfully updated postgres configuration"
print_status "Catalog entries are disabled by default: enabling the master-stack app is what renders its role and databases."
