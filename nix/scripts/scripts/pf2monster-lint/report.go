package main

import (
	"fmt"
	"io"
)

// severity orders findings from fatal to informational.
type severity int

const (
	sevError severity = iota
	sevWarn
	sevNote
	sevOK
)

func (s severity) label() string {
	switch s {
	case sevError:
		return "error"
	case sevWarn:
		return "warn"
	case sevNote:
		return "note"
	default:
		return "ok"
	}
}

// diagnostic is one finding about one creature field or rules-file location.
type diagnostic struct {
	Sev     severity
	Field   string
	Message string
}

// diags accumulates findings for one report section.
type diags struct {
	items []diagnostic
}

func (d *diags) addf(sev severity, field, format string, args ...interface{}) {
	d.items = append(d.items, diagnostic{Sev: sev, Field: field, Message: fmt.Sprintf(format, args...)})
}

func (d *diags) errorf(field, format string, args ...interface{}) {
	d.addf(sevError, field, format, args...)
}

func (d *diags) warnf(field, format string, args ...interface{}) {
	d.addf(sevWarn, field, format, args...)
}

func (d *diags) notef(field, format string, args ...interface{}) {
	d.addf(sevNote, field, format, args...)
}

func (d *diags) okf(field, format string, args ...interface{}) {
	d.addf(sevOK, field, format, args...)
}

// count returns how many findings have exactly this severity.
func (d *diags) count(sev severity) int {
	total := 0
	for _, item := range d.items {
		if item.Sev == sev {
			total++
		}
	}
	return total
}

// print writes the section's findings. Successful classifications are only
// printed for callers that asked for the full report.
func (d *diags) print(w io.Writer, showMatches bool) {
	for _, item := range d.items {
		if item.Sev == sevOK && !showMatches {
			continue
		}
		fmt.Fprintf(w, "  %-5s %s: %s\n", item.Sev.label(), item.Field, item.Message)
	}
}

// countSeverities tallies every severity across a set of report sections.
type severityCounts struct {
	Errors   int
	Warnings int
	Notes    int
	Matches  int
}

func (c *severityCounts) add(d *diags) {
	c.Errors += d.count(sevError)
	c.Warnings += d.count(sevWarn)
	c.Notes += d.count(sevNote)
	c.Matches += d.count(sevOK)
}
