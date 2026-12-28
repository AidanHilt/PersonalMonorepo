# pf2monster-lint

Lints a [monster.pf2.tools](https://monster.pf2.tools) creature JSON file
against PF2 creature-building benchmark tables that the caller supplies.

The benchmark data is external, user-supplied JSON: this package embeds no
rules tables, no published numbers and no rules text. `--rules` is required
and is read at run time. The tool therefore ships nothing licenseable and
keeps working if the tables are revised, at the cost of needing a rules file
before it can say anything.

It reports how a statblock's numbers relate to the published table for its
level. It is a lint, not a balance judgement: a statblock outside every
benchmark is a deliberate design choice more often than a mistake, so
numerical findings are warnings.

## Invocation

```sh
nix run .#pf2monster-lint -- --rules ~/rules/pf2-rules.json creature.json
```

With more than one creature path every file is reported in turn and the exit
status covers all of them.

| Flag | Meaning |
| --- | --- |
| `--rules <path>` | External benchmark rules JSON. Required. |
| `--mode <mode>` | `warn` (default) or `report`. See "Modes and exit codes". |
| `--field <name>` | Evaluate only the named field or field group. Repeatable, also comma-separated. |

Field selectors are the pf2monster keys themselves (`ac`, `hp`, `perception`,
`athletics`, `lore`, `fortitude`, `spellattack`, `spelldc`, `resistance`,
`weakness`, `strikes`) plus the groups `saves` (`fortitude`, `reflex`, `will`),
`abilities` (the six modifiers), `skills` (every skill key, including `lore`
and `lorealt`), `spells` (`spellattack`, `spelldc`) and `strikes`. `all` is
the default.

## Rules file contract

```json
{
  "version": 1,
  "source": "synthetic example — not real benchmark data",
  "tables": {
    "ac": {
      "-1": { "low": 5, "moderate": [10, 12], "high": 14 },
      "0": { "low": 6, "moderate": [11, 13], "high": 15 }
    },
    "strike_damage": {
      "0": {
        "moderate": { "expression": "2d6+3", "average": 10 }
      }
    },
    "resistance_weakness": {
      "-1": { "range": [1, 2] },
      "0": { "range": [3, 6] }
    }
  }
}
```

- `version` — integer, currently must be `1`.
- `source` — string recording where the tables came from. An empty value is
  warned about, not rejected.
- `tables` — object keyed by table name. Table names are fixed:

  | Table | Value grammar |
  | --- | --- |
  | `ac`, `hp`, `ability`, `perception`, `skill`, `save`, `strike_attack`, `spell_dc`, `spell_attack` | number, inclusive ascending `[min,max]`, or `null` |
  | `strike_damage` | `{"expression":"2d6+3","average":10}` or `null` |
  | `resistance_weakness` | `{"range":[min,max]}` or `null` |

- Each table is an object keyed by the stringified level, `"-1"` through
  `"24"`. Levels outside that range, and non-integer level keys, make the
  rules file invalid.
- A level row of every table except `resistance_weakness` is an object keyed
  by category name. The category names are whatever the rules file calls them
  (`low`/`moderate`/`high`, `extreme`/`terrible`, ...); the linter never
  assumes a naming scheme.
- A `resistance_weakness` level row is the range itself, not a category map:
  the table publishes one resistance and weakness benchmark per level, and the
  same range is used for both free-text fields. It is reported under the label
  `typical`. Any other member of that row is an error.
- `null` means "this category has no value at this level". It is skipped when
  the published spans are computed, and never treated as zero. A `null`
  `resistance_weakness` row is a row with no comparable range.
- A missing table, a missing level row, or a row whose categories are all
  `null` is not invented: the affected creature fields are reported as
  uncomparable.

Validation is strict about structure and permissive about extras. Missing or
wrongly-typed required members, non-ascending ranges, unknown table names,
unknown members of a `resistance_weakness` row and unknown rules versions are
errors naming the exact JSON path (`tables.hp.3.high`,
`tables.resistance_weakness.0.range`). Unknown keys in a `strike_damage`
category are warnings; unknown top-level keys are warnings.

## Modes and exit codes

The two modes differ only in what is printed. Neither one fails on a warning:
benchmark deviations, coverage gaps and creature prose this linter cannot
interpret are all reported as warnings.

| Mode | Prints |
| --- | --- |
| `warn` (default) | errors, warnings and the notes that explain a skipped comparison |
| `report` | everything `warn` prints, plus every successful classification (`ok`) |

Both modes accept `--field`. `report` is the mode to reach for when the
question is "how does this statblock line up", `warn` when it is "is anything
wrong with it".

| Exit | Meaning |
| --- | --- |
| `0` | no failing findings, with or without warnings |
| `1` | failing findings: structural errors and unsupported content |
| `2` | usage error (bad flag, missing `--rules`, no creature path) |
| `3` | operational error: the rules file is unreadable or invalid |

Findings carry one of four severities, printed per field: `error` (structural,
including the unsupported hazard type), `warn` (a numerical or coverage
finding — including resistance and weakness prose that could not be fully
parsed, since that is valid creature text rather than an invalid file), `note`
(informational, e.g. a nonzero `adjust`) and `ok` (a classification that
matched, printed only under `--mode report`).

## Creature validation

Known pf2monster keys are checked for shape and reported as `error` when
malformed: `level`/`showlevel`/`adjust`/`focuspoints` must be numbers,
strings must be strings, `tags`/`spells` string arrays, `specials`/`strikes`/
`morespells` arrays of objects, and every stat object
`{value, benchmark, note}`. A stat `value` may be a number or a numeric
string such as `"+19"`; trailing text after the number is noted and ignored.
`resistance`, `weakness`, `immunity` and `disable` carry free text instead.

Missing fields are fine, and are skipped rather than reported. Unknown keys
are warnings, since the format tolerates extra keys. Malformed JSON is an
error.

`type: "hazard"` is explicitly unsupported: hazard statblocks suppress the
fields these tables describe, so the creature is reported as an error instead
of being benchmarked as a creature.

A nonzero `adjust` is noted. Benchmarks are compared against the base values
in the file, not against the elite/weak-shifted values the tool renders.

## Field to table mapping

| Creature field | Table |
| --- | --- |
| `perception` | `perception` |
| `strength` ... `charisma` | `ability` |
| every skill object, including `lore`, `lorealt` | `skill` |
| `ac` | `ac` |
| `hp` | `hp` |
| `fortitude`, `reflex`, `will` | `save` |
| `spellattack` | `spell_attack` |
| `spelldc` | `spell_dc` |
| `strikes[].attack` | `strike_attack` |
| `strikes[].damage` | `strike_damage` |
| `resistance`, `weakness` | `resistance_weakness` |

`immunity` and `minprof` have no benchmark table and are not evaluated.

## Classification

For a number, the level row's category values define the published spans
(a plain number spans only itself, a range spans `[min,max]` inclusively):

- inside a span — `ok`, naming every category that contains the value;
- above the highest span or below the lowest — `warn`, naming the outermost
  category it fell outside;
- in a hole between two spans — `warn`, naming the neighbouring categories on
  either side.

Values are never rounded into a category. When a stat object also declares a
`benchmark` name that the level row does not define, that is a warning too —
usually a stale or misspelled aid.

## Strike damage

The expression is split on `plus`, `and`, `;` and `,` into components. Each
component's dice and flat terms are summed into an average
(`NdM` averages `N*(M+1)/2`). Then:

1. the expression text is compared with the published `expression` strings,
   ignoring case and whitespace, and an exact match is reported as `ok`;
2. otherwise the computed average is classified against the published
   averages for the level, using the rules above.

Components are kept visible instead of being guessed at: a component with an
`or` alternative, a parenthetical qualifier that is not just a damage type, a
`persistent` component, or an unrecognized damage-type word is reported on its
own and the total average is *not* compared. A trailing bare parenthetical
average, e.g. `(22)`, is noted and otherwise ignored.

## Resistance and weakness

The free text is split on commas outside parentheses, and each entry is read
as a damage type followed by one magnitude, preserving any `(except ...)`
qualifier or `except ...` tail verbatim in the report. Every parsed magnitude
is classified against that level's `resistance_weakness` range, which is one
range per level shared by both fields. An entry with no number, several
numbers, or no damage type is reported as an uncompared coverage warning and
not compared — an immunity-style line such as `poison, death effects` is not
silently accepted as a resistance, and its prose does not fail the run.

## What this does not do

- no hazard benchmarks, no `immunity`/`minprof` benchmarks;
- no special-ability prose analysis, no spell list analysis;
- no overall balance verdict, and no changes to a creature file;
- no network access, and no rules data of its own.
