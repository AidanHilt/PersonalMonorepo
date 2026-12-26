#!/bin/bash
# Harness for pf2monster-lint, run as the flake check "pf2monster-lint-test".
# Every table below is synthetic: no published benchmark data, and no rules
# text, is used or shipped. Fixtures are written into a temporary directory.

: "${SCRIPT_PACKAGE:=}" # set by the flake check to the built Go package

binary="${SCRIPT_PACKAGE}/bin/pf2monster-lint"
PATH="${SCRIPT_PACKAGE}/bin:${PATH}"
export PATH

failures=0
out=""
status=0

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- assertion helpers -----------------------------------------------------

fail() {
  failures=$((failures + 1))
  printf 'FAIL: %s\n' "$*" >&2
}

# run_lint <args...>: run the linter, merging stderr into stdout, and record
# its exit status. errexit is suspended so a non-zero exit is an expectation,
# not an abort.
run_lint() {
  set +e
  out="$("$binary" "$@" 2>&1)"
  status=$?
  set -e
}

assert_status() {
  local want="$1" label="$2"
  if [[ "$status" -ne "$want" ]]; then
    fail "$label: expected exit $want, got $status"
    printf '  output: %s\n' "$out" >&2
  fi
}

assert_output_has() {
  local needle="$1" label="$2"
  if [[ "$out" != *"$needle"* ]]; then
    fail "$label: output does not mention '$needle'"
    printf '  output: %s\n' "$out" >&2
  fi
}

assert_output_lacks() {
  local needle="$1" label="$2"
  if [[ "$out" == *"$needle"* ]]; then
    fail "$label: output unexpectedly mentions '$needle'"
  fi
}

# --- fixtures --------------------------------------------------------------

# Synthetic tables covering level -1, 0 and 24 with a deliberate gap at every
# other level, one explicit null category, and two tables left out entirely so
# the "absent table" path is exercised.
cat >"$work/rules.json" <<'JSON'
{
  "version": 1,
  "source": "synthetic fixture tables, not published benchmark data",
  "tables": {
    "ac": {
      "-1": { "low": 5, "moderate": [10, 12], "high": 14 },
      "0": { "low": 6, "moderate": [11, 13], "high": 15, "unused": null },
      "24": { "low": 30, "moderate": [40, 42], "high": 44 }
    },
    "hp": {
      "0": { "low": [5, 8], "moderate": [9, 12], "high": [13, 16] },
      "24": { "low": [50, 60], "moderate": [70, 80], "high": [90, 100] }
    },
    "ability": {
      "0": { "low": 0, "moderate": 2, "high": 4 }
    },
    "perception": {
      "0": { "moderate": 3 }
    },
    "skill": {
      "0": { "moderate": 3 }
    },
    "save": {
      "0": { "low": 1, "moderate": 3, "high": 5 }
    },
    "strike_attack": {
      "0": { "low": 4, "moderate": 6, "high": 8 }
    },
    "strike_damage": {
      "0": {
        "low": { "expression": "2d6", "average": 7 },
        "moderate": { "expression": "2d6+3", "average": 10 },
        "high": { "expression": "4d6", "average": 14 }
      }
    },
    "resistance_weakness": {
      "-1": { "range": [1, 2] },
      "0": { "range": [3, 6] },
      "1": null,
      "24": { "range": [10, 15] }
    }
  }
}
JSON

cat >"$work/clean.json" <<'JSON'
{
  "name": "synthetic clean creature",
  "level": 0,
  "ac": { "value": 11, "benchmark": "moderate", "note": "" },
  "hp": { "value": 14, "benchmark": "high" },
  "perception": { "value": 3 },
  "athletics": { "value": 3 },
  "fortitude": { "value": 3 },
  "strikes": [
    { "name": "claw", "attack": "+6", "damage": "2d6+3 piercing", "type": "Melee" }
  ]
}
JSON

cat >"$work/between.json" <<'JSON'
{ "level": 0, "ac": { "value": 14 }, "hp": { "value": 20 }, "strength": { "value": 1 } }
JSON

cat >"$work/gap.json" <<'JSON'
{ "level": 5, "ac": { "value": 11 } }
JSON

cat >"$work/boundary-low.json" <<'JSON'
{ "level": -1, "ac": { "value": 14 } }
JSON

cat >"$work/boundary-high.json" <<'JSON'
{ "level": 24, "ac": { "value": 44 }, "hp": { "value": 100 } }
JSON

cat >"$work/level-out-of-range.json" <<'JSON'
{ "level": 25, "ac": { "value": 44 } }
JSON

cat >"$work/null-category.json" <<'JSON'
{ "level": 0, "ac": { "value": 11, "benchmark": "unused" } }
JSON

cat >"$work/adjust.json" <<'JSON'
{ "level": 0, "adjust": 2, "ac": { "value": 11 } }
JSON

cat >"$work/unknown-key.json" <<'JSON'
{ "level": 0, "gmNotes": "kept for the DM", "ac": { "value": 11 } }
JSON

cat >"$work/bad-type.json" <<'JSON'
{ "level": "5", "ac": { "value": 11 } }
JSON

cat >"$work/hazard.json" <<'JSON'
{ "level": 0, "type": "hazard", "ac": { "value": 11 } }
JSON

cat >"$work/spellattack.json" <<'JSON'
{ "level": 0, "spellattack": { "value": "+6" } }
JSON

cat >"$work/strikes.json" <<'JSON'
{
  "level": 0,
  "strikes": [
    { "attack": "+9", "damage": "2d4-3 slashing" },
    { "damage": "1d6 piercing or 1d6 fire" },
    { "damage": "1d6 psychic" },
    { "damage": "1d6 persistent fire" }
  ]
}
JSON

cat >"$work/mixed.json" <<'JSON'
{ "level": 0, "ac": { "value": 11 }, "hp": { "value": 20 } }
JSON

cat >"$work/resist.json" <<'JSON'
{
  "level": 0,
  "resistance": { "value": "fire 4 (except fire)" },
  "weakness": { "value": "poison, death effects" }
}
JSON

cat >"$work/resist-levels.json" <<'JSON'
{ "level": -1, "resistance": { "value": "fire 2" } }
JSON

cat >"$work/resist-high.json" <<'JSON'
{ "level": 24, "weakness": { "value": "cold 12, slashing 20" } }
JSON

cat >"$work/resist-null.json" <<'JSON'
{ "level": 1, "resistance": { "value": "fire 4" } }
JSON

cat >"$work/fieldsel.json" <<'JSON'
{ "level": 0, "ac": { "value": 14 }, "hp": { "value": 20 } }
JSON

printf '{' >"$work/bad-creature.json"

cat >"$work/extra-rules.json" <<'JSON'
{
  "version": 1,
  "source": "synthetic",
  "reviewed": "not part of the contract",
  "tables": { "ac": { "0": { "moderate": 11 } } }
}
JSON

cat >"$work/bad-version.json" <<'JSON'
{ "version": 2, "source": "synthetic", "tables": {} }
JSON

cat >"$work/bad-range.json" <<'JSON'
{ "version": 1, "source": "synthetic", "tables": { "ac": { "0": { "low": [12, 5] } } } }
JSON

cat >"$work/bad-table.json" <<'JSON'
{ "version": 1, "source": "synthetic", "tables": { "accc": { "0": {} } } }
JSON

cat >"$work/bad-damage.json" <<'JSON'
{ "version": 1, "source": "synthetic", "tables": { "strike_damage": { "0": { "low": { "expression": "1d6" } } } } }
JSON

cat >"$work/no-tables.json" <<'JSON'
{ "version": 1, "source": "synthetic" }
JSON

cat >"$work/bad-resist-range.json" <<'JSON'
{ "version": 1, "source": "synthetic", "tables": { "resistance_weakness": { "0": { "range": [9, 3] } } } }
JSON

cat >"$work/bad-resist-missing.json" <<'JSON'
{ "version": 1, "source": "synthetic", "tables": { "resistance_weakness": { "0": {} } } }
JSON

cat >"$work/bad-resist-nested.json" <<'JSON'
{
  "version": 1,
  "source": "synthetic",
  "tables": { "resistance_weakness": { "0": { "typical": { "range": [3, 6] } } } }
}
JSON

printf '{"version": 1,' >"$work/bad-rules.json"

# --- invocation, usage and operational errors ------------------------------

run_lint
assert_status 2 "no arguments is a usage error"
assert_output_has "--rules is required" "no arguments names the required flag"

run_lint --help
assert_status 0 "--help succeeds"
assert_output_has "Usage:" "--help prints usage"

run_lint --rules "$work/rules.json" --field nonsense "$work/clean.json"
assert_status 2 "unknown --field is a usage error"
assert_output_has "unknown field" "unknown --field is named"

run_lint --rules "$work/rules.json" --mode loud "$work/clean.json"
assert_status 2 "unknown --mode is a usage error"

run_lint --rules "$work/missing.json" "$work/clean.json"
assert_status 3 "a missing rules file is an operational error"
assert_output_has "cannot read rules file" "a missing rules file is named"

run_lint --rules "$work/bad-rules.json" "$work/clean.json"
assert_status 3 "malformed rules JSON is an operational error"
assert_output_has "rules file is not a JSON object" "malformed rules JSON is named"

run_lint --rules "$work/bad-version.json" "$work/clean.json"
assert_status 3 "an unsupported rules version is an operational error"
assert_output_has "unsupported rules version 2" "the rejected version is named"

run_lint --rules "$work/bad-range.json" "$work/clean.json"
assert_status 3 "a non-ascending range makes the rules file invalid"
assert_output_has "tables.ac.0.low" "the non-ascending range is located by JSON path"
assert_output_has "not ascending" "the non-ascending range is explained"

run_lint --rules "$work/bad-table.json" "$work/clean.json"
assert_status 3 "an unknown benchmark table makes the rules file invalid"
assert_output_has "unknown benchmark table" "the unknown table is explained"

run_lint --rules "$work/bad-damage.json" "$work/clean.json"
assert_status 3 "a strike_damage category without an average is invalid"
assert_output_has "average: required field is missing" "the missing average is named"

run_lint --rules "$work/no-tables.json" "$work/clean.json"
assert_status 3 "a rules file without tables is invalid"
assert_output_has "tables: required object field is missing" "the missing tables object is named"

run_lint --rules "$work/bad-resist-range.json" "$work/clean.json"
assert_status 3 "a non-ascending resistance_weakness range makes the rules file invalid"
assert_output_has "tables.resistance_weakness.0.range" "the non-ascending resistance range is located by JSON path"
assert_output_has "not ascending" "the non-ascending resistance range is explained"

run_lint --rules "$work/bad-resist-missing.json" "$work/clean.json"
assert_status 3 "a resistance_weakness row without a range is invalid"
assert_output_has "tables.resistance_weakness.0.range: required field is missing" "the missing resistance range is named"

run_lint --rules "$work/bad-resist-nested.json" "$work/clean.json"
assert_status 3 "a category-keyed resistance_weakness row is invalid"
assert_output_has 'tables.resistance_weakness.0.typical: unexpected field' "a category-keyed resistance row is rejected by JSON path"

# --- classification --------------------------------------------------------

run_lint --rules "$work/rules.json" "$work/clean.json"
assert_status 0 "an in-benchmark creature passes in warn mode"
assert_output_has "result pass" "a clean creature reports pass"
assert_output_lacks "  ok " "warn mode hides successful classifications"

run_lint --rules "$work/rules.json" --mode report "$work/clean.json"
assert_status 0 "an in-benchmark creature passes in report mode"
assert_output_has "  ok " "report mode prints successful classifications"
assert_output_has 'expression "2d6+3 piercing" matches published "2d6+3"' "a published dice expression is matched exactly"

run_lint --rules "$work/rules.json" "$work/between.json"
assert_status 0 "numerical warnings do not fail warn mode"
assert_output_has "falls between" "a value between categories is called out"
assert_output_has "is above every published category" "a value above the outer bounds is called out"
assert_output_has "result pass with warnings" "warnings are still reported"
assert_output_lacks "  ok " "warn mode stays free of successful classifications"

run_lint --rules "$work/rules.json" --mode report "$work/between.json"
assert_status 0 "numerical warnings do not fail report mode"
assert_output_has "result pass with warnings" "report mode still reports the warnings it finds"

run_lint --rules "$work/rules.json" --mode report "$work/mixed.json"
assert_status 0 "report mode passes with a mix of matches and warnings"
assert_output_has "  ok " "report mode prints successful classifications alongside warnings"
assert_output_has "ac: value 11 matches" "a matching value is classified in report mode"
assert_output_has "hp: value 20 is above" "a deviating value is warned about in report mode"

run_lint --rules "$work/rules.json" "$work/gap.json"
assert_status 0 "a missing level row does not fail warn mode"
assert_output_has 'table "ac" has no row for level 5' "a level gap is named"

run_lint --rules "$work/rules.json" --mode report "$work/boundary-low.json"
assert_status 0 "level -1 is evaluated"
assert_output_has 'matches "high" (14)' "the lowest supported level matches"

run_lint --rules "$work/rules.json" --mode report "$work/boundary-high.json"
assert_status 0 "level 24 is evaluated"
assert_output_has 'value 44 matches "high" (44)' "the highest supported level matches"

run_lint --rules "$work/rules.json" "$work/level-out-of-range.json"
assert_status 1 "a level outside -1..24 is an error"
assert_output_has "outside the supported range" "the supported level range is named"

run_lint --rules "$work/rules.json" "$work/null-category.json"
assert_status 0 "a null category is skipped, not invented"
assert_output_has 'declares benchmark "unused"' "a benchmark name absent at this level is warned about"

run_lint --rules "$work/rules.json" "$work/adjust.json"
assert_status 0 "a nonzero adjust does not fail warn mode"
assert_output_has "adjust 2" "a nonzero adjust is noted"

run_lint --rules "$work/rules.json" "$work/unknown-key.json"
assert_status 0 "an unknown creature key does not fail warn mode"
assert_output_has "unknown key is ignored" "an unknown creature key is warned about"

run_lint --rules "$work/extra-rules.json" "$work/clean.json"
assert_status 0 "an unknown rules-file key does not fail warn mode"
assert_output_has "unknown key in the rules file is ignored" "an unknown rules-file key is warned about"

run_lint --rules "$work/rules.json" "$work/bad-type.json"
assert_status 1 "a wrongly-typed known field is an error"
assert_output_has "level: expected a number" "the incompatible field type is named"

run_lint --rules "$work/rules.json" --mode report "$work/bad-type.json"
assert_status 1 "a structural error fails report mode too"
assert_output_has "level: expected a number" "the structural error is printed in report mode"

run_lint --rules "$work/rules.json" "$work/bad-creature.json"
assert_status 1 "malformed creature JSON is an error"
assert_output_has "not a single statblock object" "malformed creature JSON is named"

run_lint --rules "$work/rules.json" "$work/hazard.json"
assert_status 1 "hazards are explicitly unsupported"
assert_output_has 'unsupported: creature type "hazard"' "the unsupported hazard type is named"

run_lint --rules "$work/rules.json" --mode report "$work/hazard.json"
assert_status 1 "an unsupported hazard type fails report mode too"
assert_output_has 'unsupported: creature type "hazard"' "the hazard error is printed in report mode"

run_lint --rules "$work/rules.json" "$work/spellattack.json"
assert_status 0 "an absent benchmark table does not fail warn mode"
assert_output_has 'no benchmark table "spell_attack"' "an absent benchmark table is named"

# --- strike damage ---------------------------------------------------------

run_lint --rules "$work/rules.json" "$work/strikes.json"
assert_status 0 "damage parsing findings do not fail warn mode"
assert_output_has "strikes[0].attack: value 9 is above every published category" "a strike attack outside the bounds is called out"
assert_output_has 'average 2 of "2d4-3 slashing" is below every published category' "a computed damage average is classified"
assert_output_has "alternatives" "an or-alternative damage component is exposed"
assert_output_has 'unrecognized damage type word "psychic"' "an unrecognized damage component is exposed"
assert_output_has "persistent damage component" "a persistent damage component is exposed"

run_lint --rules "$work/rules.json" --mode report "$work/strikes.json"
assert_status 0 "partially parsed damage does not fail report mode"
assert_output_has "persistent damage component" "a persistent damage component is reported in report mode too"

# --- resistance and weakness ----------------------------------------------

run_lint --rules "$work/rules.json" "$work/resist.json"
assert_status 0 "resistance parsing findings do not fail warn mode"
assert_output_has 'unsupported entry "poison"' "an entry without a magnitude is reported"
assert_output_has 'unsupported entry "death effects"' "each uninterpreted entry is reported"
assert_output_lacks "  ok " "warn mode hides successful classifications"

run_lint --rules "$work/rules.json" --mode report "$work/resist.json"
assert_status 0 "uninterpreted resistance prose does not fail report mode"
assert_output_has 'entry "fire 4 (except fire)" magnitude 4 matches "typical" (3-6) at level 0' "a resistance entry keeps its exception text and is compared with the level range"

run_lint --rules "$work/rules.json" --mode report "$work/resist-levels.json"
assert_status 0 "a resistance entry compares at the lowest level"
assert_output_has 'magnitude 2 matches "typical" (1-2) at level -1' "the level -1 resistance range is used"

run_lint --rules "$work/rules.json" --mode report "$work/resist-high.json"
assert_status 0 "weakness entries compare at the highest level"
assert_output_has 'magnitude 12 matches "typical" (10-15) at level 24' "a weakness magnitude inside the level 24 range matches"
assert_output_has 'magnitude 20 is above every published category (highest is "typical" (10-15))' "a weakness above the level 24 range is called out"

run_lint --rules "$work/rules.json" "$work/resist-null.json"
assert_status 0 "a null resistance_weakness row does not fail the run"
assert_output_has "has no category values to compare against" "a null row is reported as uncomparable instead of invented"

# --- field selection -------------------------------------------------------

run_lint --rules "$work/rules.json" --field ac "$work/fieldsel.json"
assert_status 0 "field selection does not change the exit status"
assert_output_has "ac: value 14 falls between" "the selected field is evaluated"
assert_output_lacks "hp:" "unselected fields are not evaluated"

# --- permission integration ------------------------------------------------
# The DM permission config grants "pf2monster-lint" and "pf2monster-lint *",
# which match the command name and its arguments. That config is not readable
# from the build sandbox, so the check here is that the command resolves on
# PATH under exactly that name and that the documented flag form works, while
# a bare invocation is a usage error instead of a silent no-op.
set +e
out="$(pf2monster-lint --rules "$work/rules.json" --mode report --field ac "$work/clean.json" 2>&1)"
status=$?
set -e
assert_status 0 "the documented invocation shape succeeds when run by name"
assert_output_has "summary:" "the documented invocation shape reports a summary"

# --- result ----------------------------------------------------------------

if [[ "$failures" -ne 0 ]]; then
  printf '%d failure(s)\n' "$failures" >&2
  exit 1
fi
printf 'pf2monster-lint harness: all scenarios passed\n'
