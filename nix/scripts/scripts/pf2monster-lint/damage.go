package main

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// damageVocabulary is the damage-type and qualifier vocabulary a strike
// expression may carry after its dice and flat terms.
var damageVocabulary = map[string]bool{
	"acid": true, "bleed": true, "bludgeoning": true, "cold": true,
	"electricity": true, "fire": true, "force": true, "mental": true,
	"negative": true, "nonlethal": true, "persistent": true, "piercing": true,
	"poison": true, "positive": true, "precision": true, "slashing": true,
	"sonic": true, "spirit": true, "splash": true, "untyped": true,
	"vitality": true, "void": true, "damage": true,
}

var (
	inlineAveragePattern   = regexp.MustCompile(`\(\s*([0-9]+)\s*\)\s*$`)
	parenPattern           = regexp.MustCompile(`\(([^()]*)\)`)
	diceTermPattern        = regexp.MustCompile(`^([+-]?)[ \t]*([0-9]*)[ \t]*[dD][ \t]*([0-9]+)`)
	flatTermPattern        = regexp.MustCompile(`^([+-]?)[ \t]*([0-9]+)`)
	orPattern              = regexp.MustCompile(`(?i)\s+or\s+`)
	damageSeparatorPattern = regexp.MustCompile(`(?i)\s+(?:plus|and)\s+|;|,`)
)

// damageTerm is one dice or flat term of a damage expression.
type damageTerm struct {
	Count    int
	Sides    int
	Flat     int
	IsDice   bool
	Negative bool
}

func (t damageTerm) average() float64 {
	var value float64
	if t.IsDice {
		value = float64(t.Count) * float64(t.Sides+1) / 2
	} else {
		value = float64(t.Flat)
	}
	if t.Negative {
		return -value
	}
	return value
}

// damagePart is one component of a damage expression, e.g. "2d6+3 piercing".
type damagePart struct {
	Raw          string
	Terms        []damageTerm
	Types        string
	Average      float64
	Conditional  bool
	Persistent   bool
	Unrecognized bool
	Reason       string
}

// expression renders the parsed terms in canonical dice form, e.g. "2d6+3".
func (p damagePart) expression() string {
	var out strings.Builder
	for index, term := range p.Terms {
		core := strconv.Itoa(term.Flat)
		if term.IsDice {
			core = fmt.Sprintf("%dd%d", term.Count, term.Sides)
		}
		switch {
		case term.Negative:
			out.WriteString("-")
		case index > 0:
			out.WriteString("+")
		}
		out.WriteString(core)
	}
	return out.String()
}

// damageParse is a whole strike damage expression, split into components.
type damageParse struct {
	Raw              string
	Parts            []damagePart
	InlineAverage    float64
	HasInlineAverage bool
	Summable         bool
	Total            float64
	Conditional      []string
	Persistent       []string
	Unrecognized     []string
}

// parseDamageExpression reads a strike damage string, keeping conditional,
// persistent and unrecognized components visible instead of guessing at them.
func parseDamageExpression(raw string) damageParse {
	out := damageParse{Raw: raw, Summable: true}
	rest := strings.TrimSpace(raw)
	if rest == "" {
		out.Summable = false
		return out
	}
	if match := inlineAveragePattern.FindStringSubmatch(rest); match != nil {
		if average, err := strconv.Atoi(match[1]); err == nil {
			out.InlineAverage, out.HasInlineAverage = float64(average), true
			rest = strings.TrimSpace(rest[:len(rest)-len(match[0])])
		}
	}

	// A parenthetical that only restates damage types is an annotation; any
	// other parenthetical makes the component conditional.
	var qualifiers []string
	rest = parenPattern.ReplaceAllStringFunc(rest, func(match string) string {
		groups := parenPattern.FindStringSubmatch(match)
		inner := ""
		if len(groups) > 1 {
			inner = strings.TrimSpace(groups[1])
		}
		if inner != "" && damageWordsKnown(inner) {
			return " " + inner
		}
		qualifiers = append(qualifiers, inner)
		return " "
	})
	for _, qualifier := range qualifiers {
		out.Conditional = append(out.Conditional, fmt.Sprintf("parenthetical qualifier %q", qualifier))
		out.Summable = false
	}

	for _, chunk := range damageSeparatorPattern.Split(rest, -1) {
		chunk = strings.TrimSpace(chunk)
		if chunk == "" {
			continue
		}
		if orPattern.MatchString(chunk) {
			alternatives := orPattern.Split(chunk, -1)
			for i := range alternatives {
				alternatives[i] = strings.TrimSpace(alternatives[i])
			}
			out.Conditional = append(out.Conditional, fmt.Sprintf("alternatives %q", strings.Join(alternatives, " / ")))
			out.Summable = false
			continue
		}
		part := parseDamagePart(chunk)
		out.Parts = append(out.Parts, part)
		switch {
		case part.Unrecognized:
			out.Summable = false
			out.Unrecognized = append(out.Unrecognized, fmt.Sprintf("%q (%s)", part.Raw, part.Reason))
		case part.Persistent:
			out.Summable = false
			out.Persistent = append(out.Persistent, part.Raw)
		default:
			out.Total += part.Average
		}
	}
	return out
}

func parseDamagePart(raw string) damagePart {
	part := damagePart{Raw: raw}
	rest := strings.TrimSpace(raw)
	for {
		if match := diceTermPattern.FindStringSubmatch(rest); match != nil {
			count := 1
			if match[2] != "" {
				parsed, err := strconv.Atoi(match[2])
				if err != nil || parsed == 0 {
					part.Unrecognized, part.Reason = true, "invalid dice count"
					return part
				}
				count = parsed
			}
			sides, err := strconv.Atoi(match[3])
			if err != nil || sides == 0 {
				part.Unrecognized, part.Reason = true, "invalid die size"
				return part
			}
			part.Terms = append(part.Terms, damageTerm{Count: count, Sides: sides, IsDice: true, Negative: match[1] == "-"})
			rest = strings.TrimSpace(rest[len(match[0]):])
			continue
		}
		if match := flatTermPattern.FindStringSubmatch(rest); match != nil {
			parsed, err := strconv.Atoi(match[2])
			if err != nil {
				part.Unrecognized, part.Reason = true, "invalid flat modifier"
				return part
			}
			part.Terms = append(part.Terms, damageTerm{Flat: parsed, Negative: match[1] == "-"})
			rest = strings.TrimSpace(rest[len(match[0]):])
			continue
		}
		break
	}
	if len(part.Terms) == 0 {
		part.Unrecognized, part.Reason = true, "no dice or flat damage term"
		return part
	}
	part.Types = strings.TrimSpace(rest)
	for _, word := range damageWords(rest) {
		lower := strings.ToLower(word)
		if lower == "persistent" {
			part.Persistent = true
			continue
		}
		if !damageVocabulary[lower] {
			part.Unrecognized, part.Reason = true, fmt.Sprintf("unrecognized damage type word %q", word)
			return part
		}
	}
	for _, term := range part.Terms {
		part.Average += term.average()
	}
	return part
}

func damageWords(text string) []string {
	return strings.FieldsFunc(text, func(r rune) bool {
		switch r {
		case ' ', '\t', ',', ';', '/', '+':
			return true
		}
		return false
	})
}

func damageWordsKnown(text string) bool {
	words := damageWords(text)
	if len(words) == 0 {
		return false
	}
	for _, word := range words {
		if !damageVocabulary[strings.ToLower(word)] {
			return false
		}
	}
	return true
}

// evaluateStrikeDamage compares one strike's damage expression with the
// published dice expressions and averages for level.
func evaluateStrikeDamage(rules *benchRules, level int, field, text string, d *diags) {
	parsed := parseDamageExpression(text)
	if parsed.HasInlineAverage {
		d.notef(field, "ignores the inline average %s in %q", formatNumber(parsed.InlineAverage), text)
	}
	for _, conditional := range parsed.Conditional {
		d.warnf(field, "conditional damage component %s in %q; the average is not compared", conditional, text)
	}
	for _, unrecognized := range parsed.Unrecognized {
		d.warnf(field, "unrecognized damage component %s in %q; the average is not compared", unrecognized, text)
	}
	for _, persistent := range parsed.Persistent {
		d.warnf(field, "persistent damage component %q is per round and is not summed into the average", persistent)
	}
	if len(parsed.Parts) == 0 && len(parsed.Conditional) == 0 && len(parsed.Unrecognized) == 0 {
		d.warnf(field, "could not parse damage expression %q", text)
		return
	}
	lookup := rules.lookup("strike_damage", level)
	if lookup.Problem != "" {
		d.warnf(field, "%s; %q is not compared", lookup.Problem, text)
		return
	}
	if !parsed.Summable {
		d.notef(field, "understood components average %s; not compared against published damage", formatNumber(parsed.Total))
		return
	}

	candidates := []string{normaliseExpression(text)}
	if len(parsed.Parts) == 1 {
		if canonical := parsed.Parts[0].expression(); canonical != "" {
			candidates = append(candidates, normaliseExpression(canonical))
		}
	}
	if published, ok := rules.publishedExpressionMatch(level, candidates); ok {
		d.okf(field, "expression %q matches published %q (%s) at level %d", text, published.Expression, published.Name, level)
		return
	}
	result := classify(parsed.Total, lookup.Bounds)
	if result.Kind == verdictMatch {
		d.okf(field, "average %s of %q matches %s at level %d", formatNumber(parsed.Total), text, joinBounds(result.Matches), level)
		return
	}
	d.warnf(field, "average %s of %q %s in strike_damage at level %d", formatNumber(parsed.Total), text, result.phrase(), level)
}
