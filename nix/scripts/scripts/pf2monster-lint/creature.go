package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// fieldShape is the JSON shape a known creature key must have.
type fieldShape int

const (
	shapeString fieldShape = iota
	shapeStringOrNumber
	shapeNumber
	shapeStringArray
	shapeObjectArray
	shapeStat
)

// statFieldNames lists every stat-object key of the pf2monster schema,
// including the hazard-only ones, so they are never reported as unknown.
var statFieldNames = []string{
	"perception",
	"strength", "dexterity", "constitution", "intelligence", "wisdom", "charisma",
	"acrobatics", "arcana", "athletics", "crafting", "deception", "diplomacy",
	"intimidation", "medicine", "nature", "occultism", "performance", "religion",
	"society", "stealth", "survival", "thievery", "lore", "lorealt",
	"spellattack", "spelldc", "minprof",
	"ac", "hp", "fortitude", "reflex", "will",
	"resistance", "weakness", "immunity",
	"disable",
}

// textStats are stat objects whose value is free text rather than a number.
var textStats = map[string]bool{
	"resistance": true,
	"weakness":   true,
	"immunity":   true,
	"disable":    true,
}

// knownCreatureFields maps every key the pf2monster schema documents to the
// shape this linter understands. Unknown keys are tolerated with a warning.
var knownCreatureFields = map[string]fieldShape{
	"name": shapeString, "traits": shapeString, "alignment": shapeString,
	"size": shapeString, "type": shapeString, "creature": shapeString,
	"languages": shapeString, "description": shapeString, "items": shapeString,
	"speed": shapeString, "imgurl": shapeString, "savenote": shapeString,
	"roadmap": shapeString, "info": shapeString, "spelltype": shapeString,
	"ritualtype": shapeString, "rituals": shapeString, "constant": shapeString,

	"level": shapeNumber, "showlevel": shapeNumber, "adjust": shapeNumber,
	"focuspoints": shapeNumber, "cantriplevel": shapeStringOrNumber,

	"tags": shapeStringArray, "spells": shapeStringArray,
	"specials": shapeObjectArray, "strikes": shapeObjectArray, "morespells": shapeObjectArray,
}

// strikeFieldNames lists the keys a strikes entry may carry.
var strikeFieldNames = map[string]bool{
	"name": true, "traits": true, "attack": true, "damage": true, "type": true,
}

func init() {
	for _, name := range statFieldNames {
		knownCreatureFields[name] = shapeStat
	}
}

// creature is a loaded pf2monster JSON document.
type creature struct {
	path      string
	fields    map[string]json.RawMessage
	level     int
	hasLevel  bool
	kind      string
	adjust    float64
	hasAdjust bool
	invalid   map[string]bool
}

// loadCreature reads one creature JSON file.
func loadCreature(path string) (*creature, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("cannot read creature file: %v", err)
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(data, &fields); err != nil {
		return nil, fmt.Errorf("%s: creature JSON is not a single statblock object: %v", path, err)
	}
	if fields == nil {
		return nil, fmt.Errorf("%s: creature JSON is not a single statblock object (got null)", path)
	}
	return &creature{path: path, fields: fields, invalid: map[string]bool{}}, nil
}

// validate reports structural defects for every known field and records which
// fields cannot be evaluated because of them.
func (c *creature) validate(d *diags) {
	for _, key := range sortedKeys(c.fields) {
		raw := c.fields[key]
		shape, known := knownCreatureFields[key]
		if !known {
			d.warnf(key, "unknown key is ignored")
			continue
		}
		switch shape {
		case shapeString:
			if isJSONNull(raw) {
				continue
			}
			if _, err := decodeString(raw); err != nil {
				c.invalid[key] = true
				d.errorf(key, "%v", err)
			}
		case shapeStringOrNumber:
			if isJSONNull(raw) {
				continue
			}
			if _, ok := decodeNumber(raw); ok {
				continue
			}
			if _, err := decodeString(raw); err != nil {
				c.invalid[key] = true
				d.errorf(key, "expected a string or a number, got %s", jsonKind(raw))
			}
		case shapeNumber:
			if isJSONNull(raw) {
				continue
			}
			if _, ok := decodeNumber(raw); !ok {
				c.invalid[key] = true
				d.errorf(key, "expected a number, got %s", jsonKind(raw))
			}
		case shapeStringArray:
			c.validateStringArray(key, raw, d)
		case shapeObjectArray:
			c.validateObjectArray(key, raw, d)
		case shapeStat:
			if !c.validateStat(key, raw, d) {
				c.invalid[key] = true
			}
		}
	}
	c.readLevel(d)
	if raw, ok := c.fields["adjust"]; ok && !c.invalid["adjust"] {
		if value, ok := decodeNumber(raw); ok {
			c.adjust, c.hasAdjust = value, true
		}
	}
	if raw, ok := c.fields["type"]; ok && !isJSONNull(raw) {
		if value, err := decodeString(raw); err == nil {
			c.kind = value
		}
	}
}

func (c *creature) readLevel(d *diags) {
	if c.invalid["level"] {
		return
	}
	raw, ok := c.fields["level"]
	if !ok {
		return
	}
	if isJSONNull(raw) {
		return
	}
	level, err := decodeInt(raw)
	if err != nil {
		c.invalid["level"] = true
		d.errorf("level", "%v", err)
		return
	}
	if level < minLevel || level > maxLevel {
		c.invalid["level"] = true
		d.errorf("level", "level %d is outside the supported range %d..%d", level, minLevel, maxLevel)
		return
	}
	c.level, c.hasLevel = level, true
}

func (c *creature) validateStringArray(key string, raw json.RawMessage, d *diags) {
	if isJSONNull(raw) {
		return
	}
	var items []json.RawMessage
	if err := json.Unmarshal(raw, &items); err != nil {
		c.invalid[key] = true
		d.errorf(key, "expected an array of strings, got %s", jsonKind(raw))
		return
	}
	for index, item := range items {
		if isJSONNull(item) {
			continue
		}
		if _, err := decodeString(item); err != nil {
			c.invalid[key] = true
			d.errorf(fmt.Sprintf("%s[%d]", key, index), "%v", err)
		}
	}
}

func (c *creature) validateObjectArray(key string, raw json.RawMessage, d *diags) {
	if isJSONNull(raw) {
		return
	}
	var items []json.RawMessage
	if err := json.Unmarshal(raw, &items); err != nil {
		c.invalid[key] = true
		d.errorf(key, "expected an array of objects, got %s", jsonKind(raw))
		return
	}
	for index, item := range items {
		field := fmt.Sprintf("%s[%d]", key, index)
		if isJSONNull(item) {
			continue
		}
		var obj map[string]json.RawMessage
		if err := json.Unmarshal(item, &obj); err != nil {
			d.errorf(field, "expected an object, got %s", jsonKind(item))
			continue
		}
		// Only strike entries are evaluated; specials and extra spell blocks
		// carry prose this linter does not analyse.
		if key != "strikes" {
			continue
		}
		c.validateStrike(field, obj, d)
	}
}

func (c *creature) validateStrike(field string, obj map[string]json.RawMessage, d *diags) {
	for _, sub := range sortedKeys(obj) {
		raw := obj[sub]
		if isJSONNull(raw) {
			continue
		}
		switch sub {
		case "name", "traits", "type", "damage":
			if _, err := decodeString(raw); err != nil {
				d.errorf(field+"."+sub, "%v", err)
			}
		case "attack":
			if _, ok := decodeNumber(raw); ok {
				continue
			}
			if _, _, err := statNumberValue(raw); err != nil {
				d.errorf(field+".attack", "%v", err)
			}
		default:
			if !strikeFieldNames[sub] {
				d.warnf(field, "unknown strike key %q is ignored", sub)
			}
		}
	}
}

func (c *creature) validateStat(key string, raw json.RawMessage, d *diags) bool {
	if isJSONNull(raw) {
		return true
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		d.errorf(key, "expected an object {value, benchmark, note}, got %s", jsonKind(raw))
		return false
	}
	valid := true
	for _, sub := range sortedKeys(obj) {
		member := obj[sub]
		switch sub {
		case "value":
			if !c.validateStatValue(key, member, d) {
				valid = false
			}
		case "benchmark", "note", "name":
			if isJSONNull(member) {
				continue
			}
			if _, err := decodeString(member); err != nil {
				d.errorf(key+"."+sub, "%v", err)
				valid = false
			}
		default:
			d.warnf(key, "unknown key %q in a stat object is ignored", sub)
		}
	}
	return valid
}

func (c *creature) validateStatValue(key string, raw json.RawMessage, d *diags) bool {
	field := key + ".value"
	if isJSONNull(raw) {
		return true
	}
	if textStats[key] {
		if _, ok := decodeNumber(raw); ok {
			return true
		}
		if _, err := decodeString(raw); err != nil {
			d.errorf(field, "expected free text, got %s", jsonKind(raw))
			return false
		}
		return true
	}
	_, rest, err := statNumberValue(raw)
	if err != nil {
		d.errorf(field, "%v", err)
		return false
	}
	if rest != "" {
		d.notef(field, "ignored trailing text %q after the numeric value", rest)
	}
	return true
}

// statRead is one stat object's decoded value, benchmark and free text.
type statRead struct {
	Value     float64
	HasValue  bool
	Text      string
	HasText   bool
	Benchmark string
}

// stat reads a stat object without reporting anything: structural problems
// were already reported by validate.
func (c *creature) stat(key string) statRead {
	var out statRead
	raw, ok := c.fields[key]
	if !ok || isJSONNull(raw) {
		return out
	}
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(raw, &obj); err != nil {
		return out
	}
	if rawValue, ok := obj["value"]; ok && !isJSONNull(rawValue) {
		if textStats[key] {
			if text, err := decodeString(rawValue); err == nil {
				out.Text, out.HasText = text, true
			} else if number, ok := decodeNumber(rawValue); ok {
				out.Text, out.HasText = formatNumber(number), true
			}
		} else if number, _, err := statNumberValue(rawValue); err == nil {
			out.Value, out.HasValue = number, true
		}
	}
	if rawBenchmark, ok := obj["benchmark"]; ok && !isJSONNull(rawBenchmark) {
		if benchmark, err := decodeString(rawBenchmark); err == nil {
			out.Benchmark = benchmark
		}
	}
	return out
}

// strike is one decoded strikes entry.
type strike struct {
	HasAttack bool
	Attack    float64
	Damage    string
}

// strikes decodes every strikes entry, skipping malformed ones.
func (c *creature) strikes() []strike {
	raw, ok := c.fields["strikes"]
	if !ok || isJSONNull(raw) || c.invalid["strikes"] {
		return nil
	}
	var items []json.RawMessage
	if err := json.Unmarshal(raw, &items); err != nil {
		return nil
	}
	out := make([]strike, 0, len(items))
	for _, item := range items {
		var obj map[string]json.RawMessage
		if err := json.Unmarshal(item, &obj); err != nil {
			out = append(out, strike{})
			continue
		}
		var entry strike
		if rawAttack, ok := obj["attack"]; ok && !isJSONNull(rawAttack) {
			if number, _, err := statNumberValue(rawAttack); err == nil {
				entry.HasAttack, entry.Attack = true, number
			}
		}
		if rawDamage, ok := obj["damage"]; ok && !isJSONNull(rawDamage) {
			if damage, err := decodeString(rawDamage); err == nil {
				entry.Damage = strings.TrimSpace(damage)
			}
		}
		out = append(out, entry)
	}
	return out
}

// statNumberValue decodes a stat value as a number, accepting a numeric
// string such as "+19". Any trailing text is returned for diagnostics.
func statNumberValue(raw json.RawMessage) (float64, string, error) {
	if isJSONNull(raw) {
		return 0, "", fmt.Errorf("expected a number or numeric string, got null")
	}
	if number, ok := decodeNumber(raw); ok {
		return number, "", nil
	}
	text, err := decodeString(raw)
	if err != nil {
		return 0, "", fmt.Errorf("expected a number or numeric string, got %s", jsonKind(raw))
	}
	return parseLeadingNumber(text)
}

// parseLeadingNumber reads an optionally signed integer or decimal at the
// start of text.
func parseLeadingNumber(text string) (float64, string, error) {
	trimmed := strings.TrimSpace(text)
	end := 0
	if end < len(trimmed) && (trimmed[end] == '+' || trimmed[end] == '-') {
		end++
	}
	digits := 0
	for end < len(trimmed) && trimmed[end] >= '0' && trimmed[end] <= '9' {
		end++
		digits++
	}
	if end < len(trimmed) && trimmed[end] == '.' {
		end++
		for end < len(trimmed) && trimmed[end] >= '0' && trimmed[end] <= '9' {
			end++
			digits++
		}
	}
	if digits == 0 {
		return 0, "", fmt.Errorf("expected a number or numeric string, got %q", text)
	}
	value, err := strconv.ParseFloat(trimmed[:end], 64)
	if err != nil {
		return 0, "", fmt.Errorf("cannot read %q as a number", trimmed[:end])
	}
	return value, strings.TrimSpace(trimmed[end:]), nil
}
