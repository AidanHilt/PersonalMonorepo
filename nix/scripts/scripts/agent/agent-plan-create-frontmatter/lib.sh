#!/bin/bash
# Frontmatter rewriting for one dispatch's IMPLEMENT-<n> agent definition:
# exact-match bash allow rules, an optional model pin and an optional max_turns
# override. Included by agent-plan-create; the caller owns the target path, so
# nothing here resolves a definition of its own.

#include printing-and-output

#shellcheck disable=SC2329
is_positive_turn_limit() {
  # Exactly the values that survive being emitted as a plain positive YAML
  # integer: no sign, no leading zero, no fraction, no exponent, no unlimited
  # zero, and nothing above a signed 32-bit int.
  local value="$1"

  [[ "$value" =~ ^[1-9][0-9]*$ ]] || return 1
  ((${#value} <= 10)) || return 1
  ((value <= 2147483647))
}

#shellcheck disable=SC2329
run_frontmatter() {
  # Internal to run_create ONLY: it merges the dispatch's exact-match bash
  # allow rules, an optional model pin, and an optional max_turns override into
  # the per-dispatch agent definition run_create just created. The target is
  # never caller-supplied (it is always the ${agents_dir}/IMPLEMENT-<n>.md this
  # run allocated), so there is no outside-the-agents-dir write path here and no
  # public subcommand that reaches this helper: every value is planning
  # metadata, supplied on the same invocation that writes the plan.
  #
  # Every rule arrives as `--allow-bash <cmd>`, in merge order: the always-on
  # plain `agent-validate` rule first, then any user rules in the order they
  # were given (so a more specific allow lands after a broader one).
  # `--model <id>` writes `.model` and nothing else; `--max-turns <n>` writes
  # `.max_turns` as a YAML integer and nothing else.
  #
  # Returns non-zero on failure instead of exiting: a failed merge must not
  # leak the slot run_create just allocated, so the caller removes the
  # definition.
  local agent_file="$1"
  shift

  if ! command -v yq >/dev/null 2>&1; then
    print_error "'yq' (mikefarah/yq) is required on PATH for frontmatter merging but was not found"
    return 1
  fi

  if [[ ! -f "$agent_file" ]]; then
    print_error "Internal error: per-dispatch agent definition '$agent_file' does not exist"
    return 1
  fi

  # Locate the frontmatter delimiters: line 1 must be exactly "---", and
  # the next bare "---" line closes the block.
  local first_line
  first_line="$(sed -n '1p' "$agent_file")"
  if [[ "$first_line" != "---" ]]; then
    print_error "'$agent_file' does not start with a '---' frontmatter delimiter"
    return 1
  fi

  local end_line
  end_line="$(awk 'NR>1 && $0=="---" {print NR; exit}' "$agent_file")"
  if [[ -z "$end_line" ]]; then
    print_error "'$agent_file' has no closing '---' frontmatter delimiter"
    return 1
  fi

  local tmp_dir
  tmp_dir="$(mktemp -d)"
  # shellcheck disable=SC2064 # intentional: expand tmp_dir now so cleanup
  # does not depend on the local variable's scope at EXIT time
  trap "rm -rf '$tmp_dir'" EXIT

  local frontmatter_file="$tmp_dir/frontmatter.yaml"
  local body_file="$tmp_dir/body.md"

  sed -n "2,$((end_line - 1))p" "$agent_file" >"$frontmatter_file"
  sed -n "$((end_line + 1)),\$p" "$agent_file" >"$body_file"

  local cmd escaped_cmd expected_allow_line model="" max_turns=""
  local -a expected_allow_lines=()
  local placeholder_key='__AGENT_PLAN_ALLOW_PLACEHOLDER__'
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --allow-bash)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--allow-bash requires a non-empty value"
        return 1
      fi
      cmd="$2"
      print_debug "Allowing bash command '$cmd'"

      # go-yaml's emitter (mikefarah/yq v4) switches to YAML's explicit-key
      # form ('? key' / ': allow') for any mapping key longer than 128
      # chars, which the pi permission system does not parse, silently
      # falling through to deny. A user --allow-bash rule can be arbitrarily
      # long (plain `agent-validate` never is, but every merged rule goes
      # through the same path so none can slip through), so we can't let yq
      # write a long key directly: set a short placeholder key instead (short
      # keys keep yq's plain one-line form), then hand-rewrite that one line
      # into a single-line double-quoted key via awk, with the real command
      # value passed through the environment (never interpolated into the awk
      # program text).
      yq eval -i ".permission.bash[\"${placeholder_key}\"] = \"allow\"" "$frontmatter_file" || {
        print_error "Could not merge the allow rule '$cmd' into '$frontmatter_file'"
        return 1
      }

      if ! grep -q -F -- "$placeholder_key" "$frontmatter_file"; then
        print_error "Internal error: placeholder key '$placeholder_key' not found in '$frontmatter_file' after yq merge"
        return 1
      fi

      # Escape backslash then double-quote for a YAML double-quoted scalar.
      escaped_cmd="${cmd//\\/\\\\}"
      escaped_cmd="${escaped_cmd//\"/\\\"}"

      PLACEHOLDER="$placeholder_key" ESCAPED_CMD="$escaped_cmd" awk '
        index($0, ENVIRON["PLACEHOLDER"]) {
          match($0, /^[ \t]*/)
          indent = substr($0, RSTART, RLENGTH)
          print indent "\"" ENVIRON["ESCAPED_CMD"] "\": allow"
          next
        }
        { print }
      ' "$frontmatter_file" >"$frontmatter_file.tmp"
      mv "$frontmatter_file.tmp" "$frontmatter_file"

      expected_allow_lines+=("\"${escaped_cmd}\": allow")
      shift 2
      ;;
    --model)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--model requires a non-empty value"
        return 1
      fi
      model="$2"
      shift 2
      ;;
    --max-turns)
      if [[ $# -lt 2 || -z "$2" ]]; then
        print_error "--max-turns requires a positive integer value"
        return 1
      fi
      max_turns="$2"
      shift 2
      ;;
    *)
      print_error "Internal error: unexpected argument '$1' (run_frontmatter accepts only --allow-bash <cmd>, --model <id> and --max-turns <n>)"
      return 1
      ;;
    esac
  done

  if [[ -n "$model" || -n "$max_turns" ]]; then
    # A locked agent ignores dispatch-time overrides, so the lock is what makes
    # both overrides stick: it has to survive the rewrite untouched.
    local locked_before
    locked_before="$(yq eval '.locked' "$frontmatter_file" 2>/dev/null || true)"

    if [[ -n "$model" ]]; then
      print_debug "Pinning model '$model'"
      # strenv keeps the value in the environment instead of the yq expression,
      # so an id containing quotes or spaces cannot change the expression.
      if ! AGENT_MODEL="$model" yq eval -i '.model = strenv(AGENT_MODEL)' "$frontmatter_file"; then
        print_error "Could not pin model '$model' in '$frontmatter_file'"
        return 1
      fi
      local written_model
      written_model="$(yq eval '.model' "$frontmatter_file" 2>/dev/null || true)"
      if [[ "$written_model" != "$model" ]]; then
        print_error "Internal error: model '$model' was not written to '$frontmatter_file' (read back '$written_model')"
        return 1
      fi
    fi

    if [[ -n "$max_turns" ]]; then
      print_debug "Setting max_turns '$max_turns'"
      # tonumber is what makes the value an unquoted YAML integer rather than a
      # string; the value itself still arrives through the environment.
      if ! AGENT_MAX_TURNS="$max_turns" yq eval -i '.max_turns = (strenv(AGENT_MAX_TURNS) | tonumber)' "$frontmatter_file"; then
        print_error "Could not set max_turns '$max_turns' in '$frontmatter_file'"
        return 1
      fi
      local written_max_turns
      written_max_turns="$(yq eval '.max_turns' "$frontmatter_file" 2>/dev/null || true)"
      if [[ "$written_max_turns" != "$max_turns" ]]; then
        print_error "Internal error: max_turns '$max_turns' was not written to '$frontmatter_file' (read back '$written_max_turns')"
        return 1
      fi
    fi

    if [[ "$(yq eval '.locked' "$frontmatter_file" 2>/dev/null || true)" != "$locked_before" ]]; then
      print_error "Internal error: the 'locked' key of '$frontmatter_file' changed while rewriting the frontmatter"
      return 1
    fi
  fi

  # Both checks run on the finished frontmatter, so what they accept is what
  # gets written back.
  for expected_allow_line in "${expected_allow_lines[@]+"${expected_allow_lines[@]}"}"; do
    if ! grep -q -F -- "$expected_allow_line" "$frontmatter_file"; then
      print_error "Internal error: expected allow rule line not found in '$frontmatter_file' after merge"
      return 1
    fi
  done
  if grep -q '^[[:space:]]*? ' "$frontmatter_file"; then
    print_error "Internal error: '$frontmatter_file' contains a YAML explicit-key ('? ') line after merge -- the allow rule would not be parsed by the permission system"
    return 1
  fi

  {
    printf -- '---\n'
    cat "$frontmatter_file"
    printf -- '---\n'
    cat "$body_file"
  } >"$tmp_dir/merged.md"

  mv "$tmp_dir/merged.md" "$agent_file"

  print_status "Merged frontmatter into $agent_file"
}
