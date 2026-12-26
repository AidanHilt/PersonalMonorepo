package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"sort"
	"strconv"
	"strings"
)

// rulesVersion is the only rules-file grammar this linter accepts.
const rulesVersion = 1

// Supported creature levels, and therefore supported rules-file level keys.
const (
	minLevel = -1
	maxLevel = 24
)

// tableKind is the value grammar a benchmark table uses.
type tableKind int

const (
	kindNumeric tableKind = iota
	kindDamage
	kindResistance
)

// tableKinds maps every benchmark table name of the rules-file contract to
// the value grammar it must follow.
var tableKinds = map[string]tableKind{
	"ac":                  kindNumeric,
	"hp":                  kindNumeric,
	"ability":             kindNumeric,
	"perception":          kindNumeric,
	"skill":               kindNumeric,
	"save":                kindNumeric,
	"strike_attack":       kindNumeric,
	"strike_damage":       kindDamage,
	"spell_dc":            kindNumeric,
	"spell_attack":        kindNumeric,
	"resistance_weakness": kindResistance,
}

// resistanceCategoryName labels the single range a resistance_weakness level
// row carries in diagnostics. That table publishes one resistance and weakness
// benchmark per level rather than a set of named categories.
const resistanceCategoryName = "typical"

// benchCat is one category value at one level. Exactly one representation is
// populated, matching the owning table's kind. A JSON null is recorded as a
// nil *benchCat: present in the rules file, deliberately absent as a value.
type benchCat struct {
	Name       string
	Number     *float64
	Range      *[2]float64
	Expression string
	Average    float64
	hasAverage bool
}

// benchRow is one level's categories.
type benchRow struct {
	Level int
	Cats  map[string]*benchCat
}

// benchTable is one benchmark table.
type benchTable struct {
	Name string
	Kind tableKind
	Rows map[int]*benchRow
}

// benchRules is the parsed external rules file.
type benchRules struct {
	Path    string
	Version int
	Source  string
	Tables  map[string]*benchTable
}

// ruleProblems collects every rules-file defect so they are reported together.
type ruleProblems struct {
	items []string
}

func (p *ruleProblems) addf(format string, args ...interface{}) {
	p.items = append(p.items, fmt.Sprintf(format, args...))
}

// loadRules reads and validates the external rules file. Structural defects
// return an error naming every problem; tolerated oddities come back as
// warnings.
func loadRules(path string) (*benchRules, []diagnostic, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, nil, fmt.Errorf("cannot read rules file: %v", err)
	}
	var root map[string]json.RawMessage
	if err := json.Unmarshal(data, &root); err != nil {
		return nil, nil, fmt.Errorf("%s: rules file is not a JSON object: %v", path, err)
	}
	if root == nil {
		return nil, nil, fmt.Errorf("%s: rules file is not a JSON object (got null)", path)
	}

	rules := &benchRules{Path: path, Tables: map[string]*benchTable{}}
	problems := &ruleProblems{}
	var warnings []diagnostic

	for _, key := range sortedKeys(root) {
		switch key {
		case "version", "source", "tables":
		default:
			warnings = append(warnings, diagnostic{
				Sev:     sevWarn,
				Field:   key,
				Message: "unknown key in the rules file is ignored",
			})
		}
	}

	if raw, ok := root["version"]; !ok {
		problems.addf("version: required integer field is missing (must be %d)", rulesVersion)
	} else if version, err := decodeInt(raw); err != nil {
		problems.addf("version: %v", err)
	} else if version != rulesVersion {
		problems.addf("version: unsupported rules version %d (this linter implements version %d)", version, rulesVersion)
	} else {
		rules.Version = version
	}

	if raw, ok := root["source"]; !ok {
		problems.addf("source: required string field is missing")
	} else if source, err := decodeString(raw); err != nil {
		problems.addf("source: %v", err)
	} else {
		rules.Source = source
		if strings.TrimSpace(source) == "" {
			warnings = append(warnings, diagnostic{
				Sev:     sevWarn,
				Field:   "source",
				Message: "rules source is empty; record where the tables came from",
			})
		}
	}

	if raw, ok := root["tables"]; !ok {
		problems.addf("tables: required object field is missing")
	} else {
		rules.loadTables(raw, problems, &warnings)
	}

	if len(problems.items) > 0 {
		return nil, nil, fmt.Errorf("%s: invalid rules file:\n  - %s", path, strings.Join(problems.items, "\n  - "))
	}
	return rules, warnings, nil
}

func (r *benchRules) loadTables(raw json.RawMessage, problems *ruleProblems, warnings *[]diagnostic) {
	var tables map[string]json.RawMessage
	if err := json.Unmarshal(raw, &tables); err != nil {
		problems.addf("tables: expected an object keyed by table name: %v", err)
		return
	}
	if len(tables) == 0 {
		*warnings = append(*warnings, diagnostic{
			Sev:     sevWarn,
			Field:   "tables",
			Message: "rules file defines no benchmark tables",
		})
	}
	for _, name := range sortedKeys(tables) {
		kind, known := tableKinds[name]
		if !known {
			problems.addf("tables.%s: unknown benchmark table (expected one of %s)", name, strings.Join(knownTableNames(), ", "))
			continue
		}
		r.Tables[name] = loadTable(name, kind, tables[name], problems, warnings)
	}
}

func loadTable(name string, kind tableKind, raw json.RawMessage, problems *ruleProblems, warnings *[]diagnostic) *benchTable {
	table := &benchTable{Name: name, Kind: kind, Rows: map[int]*benchRow{}}
	var rows map[string]json.RawMessage
	if err := json.Unmarshal(raw, &rows); err != nil {
		problems.addf("tables.%s: expected an object keyed by level: %v", name, err)
		return table
	}
	if len(rows) == 0 {
		*warnings = append(*warnings, diagnostic{
			Sev:     sevWarn,
			Field:   "tables." + name,
			Message: "table has no level rows",
		})
	}
	for _, key := range sortedKeys(rows) {
		level, err := strconv.Atoi(strings.TrimSpace(key))
		if err != nil {
			problems.addf("tables.%s.%s: level keys must be stringified integers from %d to %d", name, key, minLevel, maxLevel)
			continue
		}
		if level < minLevel || level > maxLevel {
			problems.addf("tables.%s.%s: level %d is outside the supported range %d..%d", name, key, level, minLevel, maxLevel)
			continue
		}
		var row *benchRow
		if kind == kindResistance {
			row = loadResistanceRow(name, key, level, rows[key], problems)
		} else {
			row = loadRow(name, key, level, kind, rows[key], problems, warnings)
		}
		if row != nil {
			table.Rows[level] = row
		}
	}
	return table
}

func loadRow(table, levelKey string, level int, kind tableKind, raw json.RawMessage, problems *ruleProblems, warnings *[]diagnostic) *benchRow {
	base := fmt.Sprintf("tables.%s.%s", table, levelKey)
	var cats map[string]json.RawMessage
	if err := json.Unmarshal(raw, &cats); err != nil {
		problems.addf("%s: expected an object keyed by category: %v", base, err)
		return nil
	}
	row := &benchRow{Level: level, Cats: map[string]*benchCat{}}
	for _, name := range sortedKeys(cats) {
		path := base + "." + name
		if strings.TrimSpace(name) == "" {
			problems.addf("%s: category name must not be empty", base)
			continue
		}
		switch kind {
		case kindDamage:
			row.Cats[name] = loadDamageCat(path, name, cats[name], problems, warnings)
		default:
			row.Cats[name] = loadNumericCat(path, name, cats[name], problems)
		}
	}
	return row
}

func loadNumericCat(path, name string, raw json.RawMessage, problems *ruleProblems) *benchCat {
	if isJSONNull(raw) {
		return nil
	}
	if number, ok := decodeNumber(raw); ok {
		return &benchCat{Name: name, Number: &number}
	}
	var items []json.RawMessage
	if err := json.Unmarshal(raw, &items); err != nil {
		problems.addf("%s: expected a number, an inclusive [min,max] range, or null, got %s", path, jsonKind(raw))
		return nil
	}
	return rangeCategory(path, name, items, problems)
}

// loadResistanceRow reads one resistance_weakness level row. Unlike every other
// table the row is the range itself, {"range":[min,max]}, not an object keyed
// by category name.
func loadResistanceRow(table, levelKey string, level int, raw json.RawMessage, problems *ruleProblems) *benchRow {
	base := fmt.Sprintf("tables.%s.%s", table, levelKey)
	row := &benchRow{Level: level, Cats: map[string]*benchCat{}}
	if isJSONNull(raw) {
		return row
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		problems.addf("%s: expected {\"range\":[min,max]} or null, got %s", base, jsonKind(raw))
		return nil
	}
	for _, key := range sortedKeys(obj) {
		if key != "range" {
			problems.addf("%s.%s: unexpected field in a resistance_weakness row (only \"range\" is allowed)", base, key)
		}
	}
	rangeRaw, ok := obj["range"]
	if !ok {
		problems.addf("%s.range: required field is missing", base)
		return row
	}
	var items []json.RawMessage
	if err := json.Unmarshal(rangeRaw, &items); err != nil {
		problems.addf("%s.range: expected an inclusive [min,max] range, got %s", base, jsonKind(rangeRaw))
		return row
	}
	if cat := rangeCategory(base+".range", resistanceCategoryName, items, problems); cat != nil {
		row.Cats[resistanceCategoryName] = cat
	}
	return row
}

func rangeCategory(path, name string, items []json.RawMessage, problems *ruleProblems) *benchCat {
	if len(items) != 2 {
		problems.addf("%s: range must have exactly two numbers [min,max], got %d element(s)", path, len(items))
		return nil
	}
	low, lowOK := decodeNumber(items[0])
	high, highOK := decodeNumber(items[1])
	if !lowOK || !highOK {
		problems.addf("%s: both range bounds must be numbers, got %s and %s", path, jsonKind(items[0]), jsonKind(items[1]))
		return nil
	}
	if low > high {
		problems.addf("%s: range [%s,%s] is not ascending (min must not exceed max)", path, formatNumber(low), formatNumber(high))
		return nil
	}
	bounds := [2]float64{low, high}
	return &benchCat{Name: name, Range: &bounds}
}

func loadDamageCat(path, name string, raw json.RawMessage, problems *ruleProblems, warnings *[]diagnostic) *benchCat {
	if isJSONNull(raw) {
		return nil
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		problems.addf("%s: expected {\"expression\":\"2d6+3\",\"average\":10} or null, got %s", path, jsonKind(raw))
		return nil
	}
	cat := &benchCat{Name: name}
	for _, key := range sortedKeys(obj) {
		switch key {
		case "expression":
			expression, err := decodeString(obj[key])
			if err != nil {
				problems.addf("%s.expression: %v", path, err)
				continue
			}
			if strings.TrimSpace(expression) == "" {
				problems.addf("%s.expression: must not be empty", path)
				continue
			}
			cat.Expression = expression
		case "average":
			average, ok := decodeNumber(obj[key])
			if !ok {
				problems.addf("%s.average: expected a number, got %s", path, jsonKind(obj[key]))
				continue
			}
			cat.Average, cat.hasAverage = average, true
		default:
			*warnings = append(*warnings, diagnostic{
				Sev:     sevWarn,
				Field:   path + "." + key,
				Message: "unknown key in a strike_damage category is ignored",
			})
		}
	}
	if cat.Expression == "" {
		problems.addf("%s.expression: required field is missing", path)
	}
	if !cat.hasAverage {
		problems.addf("%s.average: required field is missing", path)
	}
	return cat
}

func knownTableNames() []string {
	names := make([]string, 0, len(tableKinds))
	for name := range tableKinds {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}

// decodeNumber requires a JSON number literal; strings and null are rejected.
func decodeNumber(raw json.RawMessage) (float64, bool) {
	if jsonKind(raw) != "a number" {
		return 0, false
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	var number json.Number
	if err := decoder.Decode(&number); err != nil {
		return 0, false
	}
	value, err := number.Float64()
	if err != nil {
		return 0, false
	}
	return value, true
}

// decodeInt requires an integral JSON number.
func decodeInt(raw json.RawMessage) (int, error) {
	value, ok := decodeNumber(raw)
	if !ok {
		return 0, fmt.Errorf("expected an integer, got %s", jsonKind(raw))
	}
	if value != math.Trunc(value) {
		return 0, fmt.Errorf("expected an integer, got %s", formatNumber(value))
	}
	return int(value), nil
}

// decodeString requires a JSON string; null is rejected.
func decodeString(raw json.RawMessage) (string, error) {
	if isJSONNull(raw) {
		return "", fmt.Errorf("expected a string, got null")
	}
	var value string
	if err := json.Unmarshal(raw, &value); err != nil {
		return "", fmt.Errorf("expected a string, got %s", jsonKind(raw))
	}
	return value, nil
}

func isJSONNull(raw json.RawMessage) bool {
	return strings.TrimSpace(string(raw)) == "null"
}

// jsonKind names the JSON type of the raw value, for error messages.
func jsonKind(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return "no value"
	}
	switch trimmed[0] {
	case '{':
		return "an object"
	case '[':
		return "an array"
	case '"':
		return "a string"
	case 't', 'f':
		return "a boolean"
	case 'n':
		return "null"
	default:
		return "a number"
	}
}

func sortedKeys(values map[string]json.RawMessage) []string {
	keys := make([]string, 0, len(values))
	for key := range values {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}

func sortedCategoryNames(row *benchRow) []string {
	names := make([]string, 0, len(row.Cats))
	for name := range row.Cats {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}
