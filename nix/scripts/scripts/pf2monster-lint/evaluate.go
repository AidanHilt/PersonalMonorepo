package main

import (
	"fmt"
	"sort"
	"strings"
)

// numericTarget is a stat object compared against a benchmark table.
type numericTarget struct {
	Name  string
	Table string
}

// numericTargets lists every stat object that is benchmarked, in report order.
var numericTargets = []numericTarget{
	{Name: "perception", Table: "perception"},

	{Name: "strength", Table: "ability"},
	{Name: "dexterity", Table: "ability"},
	{Name: "constitution", Table: "ability"},
	{Name: "intelligence", Table: "ability"},
	{Name: "wisdom", Table: "ability"},
	{Name: "charisma", Table: "ability"},

	{Name: "acrobatics", Table: "skill"},
	{Name: "arcana", Table: "skill"},
	{Name: "athletics", Table: "skill"},
	{Name: "crafting", Table: "skill"},
	{Name: "deception", Table: "skill"},
	{Name: "diplomacy", Table: "skill"},
	{Name: "intimidation", Table: "skill"},
	{Name: "medicine", Table: "skill"},
	{Name: "nature", Table: "skill"},
	{Name: "occultism", Table: "skill"},
	{Name: "performance", Table: "skill"},
	{Name: "religion", Table: "skill"},
	{Name: "society", Table: "skill"},
	{Name: "stealth", Table: "skill"},
	{Name: "survival", Table: "skill"},
	{Name: "thievery", Table: "skill"},
	{Name: "lore", Table: "skill"},
	{Name: "lorealt", Table: "skill"},

	{Name: "ac", Table: "ac"},
	{Name: "hp", Table: "hp"},

	{Name: "fortitude", Table: "save"},
	{Name: "reflex", Table: "save"},
	{Name: "will", Table: "save"},

	{Name: "spellattack", Table: "spell_attack"},
	{Name: "spelldc", Table: "spell_dc"},
}

// otherTargets are the non-stat selectors: strikes, resistance and weakness.
const (
	targetStrikes    = "strikes"
	targetResistance = "resistance"
	targetWeakness   = "weakness"
)

// fieldGroups expand a single --field value into several selectors.
var fieldGroups = map[string][]string{
	"saves":     {"fortitude", "reflex", "will"},
	"abilities": {"strength", "dexterity", "constitution", "intelligence", "wisdom", "charisma"},
	"spells":    {"spellattack", "spelldc"},
	"skills": {
		"acrobatics", "arcana", "athletics", "crafting", "deception", "diplomacy",
		"intimidation", "medicine", "nature", "occultism", "performance", "religion",
		"society", "stealth", "survival", "thievery", "lore", "lorealt",
	},
	targetStrikes: {targetStrikes},
}

// selectableFields returns every valid --field value.
func selectableFields() []string {
	names := make([]string, 0, len(numericTargets)+8)
	for _, target := range numericTargets {
		names = append(names, target.Name)
	}
	names = append(names, targetStrikes, targetResistance, targetWeakness)
	for group := range fieldGroups {
		names = append(names, group)
	}
	names = append(names, "all")
	sort.Strings(names)
	return names
}

// selection limits evaluation to the requested fields.
type selection struct {
	explicit bool
	names    map[string]bool
}

func newSelection(fields []string) (selection, error) {
	out := selection{names: map[string]bool{}}
	for _, field := range fields {
		if field == "all" {
			return selection{names: map[string]bool{}}, nil
		}
		if members, ok := fieldGroups[field]; ok {
			out.explicit = true
			for _, member := range members {
				out.names[member] = true
			}
			continue
		}
		if !isSelectableField(field) {
			return selection{}, fmt.Errorf("unknown field %q (valid values: %s)", field, strings.Join(selectableFields(), ", "))
		}
		out.explicit = true
		out.names[field] = true
	}
	return out, nil
}

func isSelectableField(name string) bool {
	for _, target := range numericTargets {
		if target.Name == name {
			return true
		}
	}
	switch name {
	case targetStrikes, targetResistance, targetWeakness:
		return true
	}
	return false
}

// enabled reports whether a selector should be evaluated.
func (s selection) enabled(name string) bool {
	if !s.explicit {
		return true
	}
	return s.names[name]
}

// evaluateCreature reports every benchmark comparison for one creature.
func evaluateCreature(rules *benchRules, c *creature, sel selection, d *diags) {
	if strings.EqualFold(strings.TrimSpace(c.kind), "hazard") {
		d.errorf("type", "unsupported: creature type %q is not benchmarked (hazard statblocks suppress the fields these tables describe)", c.kind)
		return
	}
	if !c.hasLevel {
		d.warnf("level", "no usable level is present, so no benchmark row can be looked up")
		return
	}
	if c.hasAdjust && c.adjust != 0 {
		d.notef("adjust", "adjust %s: rendered values are shifted, while benchmarks are compared against base values", formatNumber(c.adjust))
	}

	evaluated := 0
	for _, target := range numericTargets {
		if !sel.enabled(target.Name) {
			continue
		}
		raw, present := c.fields[target.Name]
		if !present || isJSONNull(raw) {
			if sel.explicit {
				d.notef(target.Name, "field is absent; nothing to evaluate")
			}
			continue
		}
		if c.invalid[target.Name] {
			continue
		}
		stat := c.stat(target.Name)
		if !stat.HasValue {
			if sel.explicit {
				d.notef(target.Name, "has no value; nothing to evaluate")
			}
			continue
		}
		evaluated++
		evaluateNumericTarget(rules, c, target, stat, d)
	}

	for _, key := range []string{targetResistance, targetWeakness} {
		if !sel.enabled(key) {
			continue
		}
		raw, present := c.fields[key]
		if !present || isJSONNull(raw) {
			if sel.explicit {
				d.notef(key, "field is absent; nothing to evaluate")
			}
			continue
		}
		if c.invalid[key] {
			continue
		}
		text, ok := c.resistanceText(key)
		if !ok {
			if sel.explicit {
				d.notef(key, "has no value; nothing to evaluate")
			}
			continue
		}
		evaluated++
		evaluateResistanceWeakness(rules, c.level, key, text, d)
	}

	if sel.enabled(targetStrikes) {
		evaluated += evaluateStrikes(rules, c, d)
	}

	if evaluated == 0 {
		d.notef("creature", "no evaluable benchmark fields were found")
	}
}

func evaluateNumericTarget(rules *benchRules, c *creature, target numericTarget, stat statRead, d *diags) {
	lookup := rules.lookup(target.Table, c.level)
	if lookup.Problem != "" {
		d.warnf(target.Name, "%s; value %s is not compared", lookup.Problem, formatNumber(stat.Value))
		return
	}
	result := classify(stat.Value, lookup.Bounds)
	if result.Kind == verdictMatch {
		d.okf(target.Name, "value %s matches %s at level %d", formatNumber(stat.Value), joinBounds(result.Matches), c.level)
	} else {
		d.warnf(target.Name, "value %s %s in %s at level %d", formatNumber(stat.Value), result.phrase(), target.Table, c.level)
	}
	if stat.Benchmark != "" && !lookup.hasCategory(stat.Benchmark) {
		d.warnf(target.Name, "declares benchmark %q, which table %q does not define at level %d", stat.Benchmark, target.Table, c.level)
	}
}

// evaluateStrikes reports attack and damage comparisons, returning how many
// strike fields were evaluated.
func evaluateStrikes(rules *benchRules, c *creature, d *diags) int {
	entries := c.strikes()
	if len(entries) == 0 {
		return 0
	}
	evaluated := 0
	for index, entry := range entries {
		if entry.HasAttack {
			evaluated++
			field := fmt.Sprintf("strikes[%d].attack", index)
			lookup := rules.lookup("strike_attack", c.level)
			if lookup.Problem != "" {
				d.warnf(field, "%s; attack %s is not compared", lookup.Problem, formatNumber(entry.Attack))
			} else {
				result := classify(entry.Attack, lookup.Bounds)
				if result.Kind == verdictMatch {
					d.okf(field, "value %s matches %s at level %d", formatNumber(entry.Attack), joinBounds(result.Matches), c.level)
				} else {
					d.warnf(field, "value %s %s in strike_attack at level %d", formatNumber(entry.Attack), result.phrase(), c.level)
				}
			}
		}
		if entry.Damage != "" {
			evaluated++
			evaluateStrikeDamage(rules, c.level, fmt.Sprintf("strikes[%d].damage", index), entry.Damage, d)
		}
	}
	return evaluated
}
