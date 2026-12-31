#!/bin/bash
# Single-choice arrow-key picker, pulled into a run.sh with
# "#include arrow-select". README.md holds the interface and limitations.

# arrow_select_apply_key <key> <candidate-count> <index>
# Prints "index:<n>", "accept" or "ignore" for one keypress.
#shellcheck disable=SC2329
arrow_select_apply_key() {
  local key="$1" count="$2" index="$3" action="ignore"
  if [[ "$count" -ge 1 ]]; then
    case "$key" in
    up) action="index:$(((index - 1 + count) % count))" ;;
    down) action="index:$(((index + 1) % count))" ;;
    enter) action="accept" ;;
    esac
  fi
  printf '%s\n' "$action"
}

# arrow_select_render <prompt> <candidate-count> <index> <candidate>...
# Draws the prompt and one line per candidate on stderr, marking the highlight.
#shellcheck disable=SC2329
arrow_select_render() {
  local prompt="$1" count="$2" index="$3"
  shift 3
  local -a candidates=("$@")
  local i marker
  printf '%s\n' "$prompt" >&2
  for ((i = 0; i < count; i += 1)); do
    marker=" "
    if [[ "$i" -eq "$index" ]]; then
      marker=">"
    fi
    printf '%s %s\n' "$marker" "${candidates[$i]}" >&2
  done
}

# arrow_select_read_key
# Prints "up", "down", "enter" or "other"; fails at end of input.
#shellcheck disable=SC2329
arrow_select_read_key() {
  local char="" second="" third=""
  if ! IFS= read -rsn1 char; then
    return 1
  fi
  case "$char" in
  "")
    printf 'enter\n'
    return 0
    ;;
  $'\033')
    IFS= read -rsn1 -t 0.1 second || true
    if [[ "$second" == "[" || "$second" == "O" ]]; then
      IFS= read -rsn1 -t 0.1 third || true
      case "$third" in
      A)
        printf 'up\n'
        return 0
        ;;
      B)
        printf 'down\n'
        return 0
        ;;
      esac
    fi
    ;;
  esac
  printf 'other\n'
  return 0
}

# arrow_select <prompt> <candidate>...
# Prompts on stderr and prints the selection on stdout: returns 1 with no
# candidates, 2 without a terminal or when input ends before Enter.
#shellcheck disable=SC2329
arrow_select() {
  local prompt="$1"
  shift
  local count="$#"
  local -a candidates=("$@")
  local index=0 lines key action

  if [[ "$count" -lt 1 ]]; then
    printf 'arrow-select: no candidates to choose from\n' >&2
    return 1
  fi
  if [[ ! -t 0 ]]; then
    printf 'arrow-select: stdin is not a terminal, so there is nothing to prompt on\n' >&2
    return 2
  fi

  # The prompt line plus one per candidate: the cursor-up distance on redraw.
  lines=$((count + 1))
  arrow_select_render "$prompt" "$count" "$index" "${candidates[@]}"
  while true; do
    if ! key="$(arrow_select_read_key)"; then
      printf '\n' >&2
      return 2
    fi
    action="$(arrow_select_apply_key "$key" "$count" "$index")"
    case "$action" in
    accept)
      printf '\n' >&2
      printf '%s\n' "${candidates[$index]}"
      return 0
      ;;
    index:*)
      index="${action#index:}"
      printf '\033[%dA' "$lines" >&2
      arrow_select_render "$prompt" "$count" "$index" "${candidates[@]}"
      ;;
    esac
  done
}
