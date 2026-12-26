package main

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

var (
	numberPattern = regexp.MustCompile(`[0-9]+`)
	exceptPattern = regexp.MustCompile(`(?i)\bexcept\b[ \t]*(.*)$`)
)

// rwEntry is one parsed resistance or weakness entry.
type rwEntry struct {
	Raw        string
	Types      string
	Magnitude  float64
	Qualifier  string
	Exceptions string
}

// rwUnsupported is one entry whose magnitude could not be read.
type rwUnsupported struct {
	Raw    string
	Reason string
}

// rwParse is a whole resistance or weakness string split into entries.
type rwParse struct {
	Raw         string
	Entries     []rwEntry
	Unsupported []rwUnsupported
}

// parseResistanceText splits free-text resistance/weakness into entries,
// preserving exception and qualifier text verbatim.
func parseResistanceText(text string) rwParse {
	out := rwParse{Raw: text}
	for _, chunk := range splitTopLevel(text, ',') {
		chunk = strings.TrimSpace(chunk)
		if chunk == "" {
			continue
		}
		entry := rwEntry{Raw: chunk}
		work := chunk

		var qualifiers []string
		for _, match := range parenPattern.FindAllStringSubmatch(work, -1) {
			qualifiers = append(qualifiers, strings.TrimSpace(match[1]))
		}
		work = parenPattern.ReplaceAllString(work, " ")

		if match := exceptPattern.FindStringSubmatch(work); match != nil {
			entry.Exceptions = strings.TrimSpace(match[1])
			work = exceptPattern.ReplaceAllString(work, " ")
		}

		numbers := numberPattern.FindAllString(work, -1)
		switch len(numbers) {
		case 0:
			out.Unsupported = append(out.Unsupported, rwUnsupported{Raw: chunk, Reason: "no numeric magnitude"})
			continue
		case 1:
			magnitude, err := strconv.Atoi(numbers[0])
			if err != nil {
				out.Unsupported = append(out.Unsupported, rwUnsupported{Raw: chunk, Reason: fmt.Sprintf("cannot read %q as a magnitude", numbers[0])})
				continue
			}
			entry.Magnitude = float64(magnitude)
		default:
			out.Unsupported = append(out.Unsupported, rwUnsupported{Raw: chunk, Reason: fmt.Sprintf("%d numeric values, so the magnitude is ambiguous", len(numbers))})
			continue
		}
		work = numberPattern.ReplaceAllString(work, " ")
		entry.Types = strings.TrimSpace(work)
		entry.Qualifier = strings.Join(qualifiers, "; ")
		if entry.Types == "" {
			out.Unsupported = append(out.Unsupported, rwUnsupported{Raw: chunk, Reason: "no damage type before the magnitude"})
			continue
		}
		out.Entries = append(out.Entries, entry)
	}
	return out
}

// splitTopLevel splits on sep at parenthesis depth zero.
func splitTopLevel(text string, sep byte) []string {
	var out []string
	depth := 0
	start := 0
	for index := 0; index < len(text); index++ {
		switch text[index] {
		case '(':
			depth++
		case ')':
			if depth > 0 {
				depth--
			}
		case sep:
			if depth == 0 {
				out = append(out, text[start:index])
				start = index + 1
			}
		}
	}
	return append(out, text[start:])
}

// evaluateResistanceWeakness compares the magnitudes in free-text resistance
// or weakness entries against the published range for the creature's level.
func evaluateResistanceWeakness(rules *benchRules, level int, key, text string, d *diags) {
	parsed := parseResistanceText(text)
	for _, unsupported := range parsed.Unsupported {
		d.warnf(key, "unsupported entry %q: %s; it is not compared", unsupported.Raw, unsupported.Reason)
	}
	for _, entry := range parsed.Entries {
		lookup := rules.lookup("resistance_weakness", level)
		if lookup.Problem != "" {
			d.warnf(key, "%s; entry %q is not compared", lookup.Problem, entry.Raw)
			continue
		}
		result := classify(entry.Magnitude, lookup.Bounds)
		label := fmt.Sprintf("entry %q", entry.Raw)
		switch result.Kind {
		case verdictMatch:
			d.okf(key, "%s magnitude %s matches %s at level %d", label, formatNumber(entry.Magnitude), joinBounds(result.Matches), level)
		default:
			d.warnf(key, "%s magnitude %s %s in resistance_weakness at level %d", label, formatNumber(entry.Magnitude), result.phrase(), level)
		}
	}
}

// resistanceText reports the free text of a resistance-strength stat object.
func (c *creature) resistanceText(key string) (string, bool) {
	stat := c.stat(key)
	if !stat.HasText || strings.TrimSpace(stat.Text) == "" {
		return "", false
	}
	return stat.Text, true
}
