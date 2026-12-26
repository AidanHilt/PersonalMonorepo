package main

import (
	"fmt"
	"math"
	"sort"
	"strconv"
	"strings"
)

// verdict kinds.
const (
	verdictMatch   = "match"
	verdictBetween = "between"
	verdictBelow   = "below"
	verdictAbove   = "above"
)

// catBound is one category's numeric span at one level, with the description
// used in diagnostics.
type catBound struct {
	Name string
	Lo   float64
	Hi   float64
	Text string
}

// tableLookup is a benchmark table resolved at one level.
type tableLookup struct {
	Table   string
	Level   int
	Bounds  []catBound
	Problem string
}

// lookup resolves table at level. Problem is set, and Bounds empty, when the
// rules file cannot answer for that table and level (a gap): callers report it
// instead of inventing a value.
func (r *benchRules) lookup(table string, level int) tableLookup {
	out := tableLookup{Table: table, Level: level}
	bench, ok := r.Tables[table]
	if !ok {
		out.Problem = fmt.Sprintf("no benchmark table %q in the rules file (tables present: %s)", table, r.tableList())
		return out
	}
	row, ok := bench.Rows[level]
	if !ok {
		out.Problem = fmt.Sprintf("table %q has no row for level %d (%s)", table, level, bench.levelSpan())
		return out
	}
	for _, name := range sortedCategoryNames(row) {
		cat := row.Cats[name]
		if cat == nil {
			continue
		}
		switch bench.Kind {
		case kindNumeric:
			if b, ok := numericBound(cat); ok {
				out.Bounds = append(out.Bounds, b)
			}
		case kindDamage:
			if !cat.hasAverage {
				continue
			}
			out.Bounds = append(out.Bounds, catBound{
				Name: name,
				Lo:   cat.Average,
				Hi:   cat.Average,
				Text: fmt.Sprintf("%q (%s, average %s)", name, cat.Expression, formatNumber(cat.Average)),
			})
		case kindResistance:
			if cat.Range == nil {
				continue
			}
			out.Bounds = append(out.Bounds, rangeBound(name, cat.Range[0], cat.Range[1]))
		}
	}
	sort.SliceStable(out.Bounds, func(i, j int) bool {
		if out.Bounds[i].Lo != out.Bounds[j].Lo {
			return out.Bounds[i].Lo < out.Bounds[j].Lo
		}
		return out.Bounds[i].Hi < out.Bounds[j].Hi
	})
	if len(out.Bounds) == 0 {
		out.Problem = fmt.Sprintf("table %q row for level %d has no category values to compare against", table, level)
	}
	return out
}

func numericBound(cat *benchCat) (catBound, bool) {
	switch {
	case cat.Number != nil:
		return rangeBound(cat.Name, *cat.Number, *cat.Number), true
	case cat.Range != nil:
		return rangeBound(cat.Name, cat.Range[0], cat.Range[1]), true
	}
	return catBound{}, false
}

func rangeBound(name string, lo, hi float64) catBound {
	return catBound{
		Name: name,
		Lo:   lo,
		Hi:   hi,
		Text: fmt.Sprintf("%q (%s)", name, formatSpan(lo, hi)),
	}
}

// hasCategory reports whether the level row defines the named category.
func (l tableLookup) hasCategory(name string) bool {
	for _, bound := range l.Bounds {
		if bound.Name == name {
			return true
		}
	}
	return false
}

func (r *benchRules) tableList() string {
	if len(r.Tables) == 0 {
		return "none"
	}
	names := make([]string, 0, len(r.Tables))
	for name := range r.Tables {
		names = append(names, name)
	}
	sort.Strings(names)
	return strings.Join(names, ", ")
}

func (t *benchTable) levelSpan() string {
	if len(t.Rows) == 0 {
		return "the table has no rows"
	}
	low, high := maxLevel, minLevel
	for level := range t.Rows {
		if level < low {
			low = level
		}
		if level > high {
			high = level
		}
	}
	return fmt.Sprintf("%d of %d levels present, %d..%d", len(t.Rows), maxLevel-minLevel+1, low, high)
}

// verdict is how a value compares with a level's published categories.
type verdict struct {
	Kind    string
	Matches []catBound
	Lower   *catBound
	Upper   *catBound
}

// classify places value against bounds without rounding: a containing
// category is a match, otherwise the neighbouring categories on either side
// are reported, so a value outside the outermost span is called out as such.
func classify(value float64, bounds []catBound) verdict {
	const epsilon = 1e-9
	var matches []catBound
	for _, bound := range bounds {
		if value >= bound.Lo-epsilon && value <= bound.Hi+epsilon {
			matches = append(matches, bound)
		}
	}
	if len(matches) > 0 {
		return verdict{Kind: verdictMatch, Matches: matches}
	}
	out := verdict{Kind: verdictBetween}
	for i := range bounds {
		if bounds[i].Hi < value && (out.Lower == nil || bounds[i].Hi > out.Lower.Hi) {
			out.Lower = &bounds[i]
		}
		if bounds[i].Lo > value && (out.Upper == nil || bounds[i].Lo < out.Upper.Lo) {
			out.Upper = &bounds[i]
		}
	}
	switch {
	case out.Lower == nil && out.Upper != nil:
		out.Kind = verdictBelow
	case out.Lower != nil && out.Upper == nil:
		out.Kind = verdictAbove
	}
	return out
}

// phrase renders the verdict as the tail of a diagnostic message.
func (v verdict) phrase() string {
	switch v.Kind {
	case verdictMatch:
		return "matches " + joinBounds(v.Matches)
	case verdictBelow:
		if v.Upper == nil {
			return "does not fall in any published category"
		}
		return fmt.Sprintf("is below every published category (lowest is %s)", v.Upper.Text)
	case verdictAbove:
		if v.Lower == nil {
			return "does not fall in any published category"
		}
		return fmt.Sprintf("is above every published category (highest is %s)", v.Lower.Text)
	default:
		if v.Lower == nil || v.Upper == nil {
			return "does not fall in any published category"
		}
		return fmt.Sprintf("falls between %s and %s without rounding", v.Lower.Text, v.Upper.Text)
	}
}

func joinBounds(bounds []catBound) string {
	texts := make([]string, 0, len(bounds))
	for _, bound := range bounds {
		texts = append(texts, bound.Text)
	}
	return strings.Join(texts, ", ")
}

// damageCategory is one published strike_damage category.
type damageCategory struct {
	Name       string
	Expression string
	Average    float64
}

// publishedExpressionMatch reports the published strike_damage category whose
// dice expression matches any candidate exactly (case and whitespace aside).
func (r *benchRules) publishedExpressionMatch(level int, candidates []string) (damageCategory, bool) {
	bench, ok := r.Tables["strike_damage"]
	if !ok {
		return damageCategory{}, false
	}
	row, ok := bench.Rows[level]
	if !ok {
		return damageCategory{}, false
	}
	for _, name := range sortedCategoryNames(row) {
		cat := row.Cats[name]
		if cat == nil || cat.Expression == "" {
			continue
		}
		published := normaliseExpression(cat.Expression)
		for _, candidate := range candidates {
			if candidate == published {
				return damageCategory{Name: name, Expression: cat.Expression, Average: cat.Average}, true
			}
		}
	}
	return damageCategory{}, false
}

// normaliseExpression strips whitespace and case so published and creature
// dice expressions compare as text.
func normaliseExpression(text string) string {
	return strings.ToLower(strings.Join(strings.Fields(text), ""))
}

// formatNumber prints a float without a trailing ".0".
func formatNumber(value float64) string {
	if value == math.Trunc(value) && math.Abs(value) < 1e15 {
		return strconv.FormatInt(int64(value), 10)
	}
	return strconv.FormatFloat(value, 'f', -1, 64)
}

func formatSpan(lo, hi float64) string {
	if lo == hi {
		return formatNumber(lo)
	}
	return formatNumber(lo) + "-" + formatNumber(hi)
}
