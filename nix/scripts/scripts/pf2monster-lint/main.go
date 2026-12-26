// Command pf2monster-lint checks monster.pf2.tools creature JSON against an
// externally supplied benchmark rules file.
package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
)

// Exit codes, documented in README.md.
const (
	exitPass        = 0
	exitFindings    = 1
	exitUsage       = 2
	exitOperational = 3
)

// Modes decide how much of the report is printed. They never change the exit
// status: numerical, coverage and prose findings are warnings in both modes.
const (
	modeWarn   = "warn"
	modeReport = "report"
)

const toolName = "pf2monster-lint"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

// stringList collects a repeatable flag, also accepting comma-separated values.
type stringList []string

func (l *stringList) String() string {
	return strings.Join(*l, ",")
}

func (l *stringList) Set(value string) error {
	for _, part := range strings.Split(value, ",") {
		if part = strings.TrimSpace(part); part != "" {
			*l = append(*l, part)
		}
	}
	return nil
}

func run(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet(toolName, flag.ContinueOnError)
	flags.SetOutput(stderr)
	var (
		rulesPath string
		mode      = modeWarn
		fields    stringList
	)
	flags.StringVar(&rulesPath, "rules", "", "path to the benchmark rules JSON (required)")
	flags.StringVar(&mode, "mode", modeWarn, "finding threshold: warn or report")
	flags.Var(&fields, "field", "limit evaluation to a field or field group (repeatable)")
	flags.Usage = func() { usage(stderr) }

	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return exitPass
		}
		return exitUsage
	}
	if rulesPath == "" {
		fmt.Fprintf(stderr, "%s: --rules is required: pass the path to the external benchmark rules JSON\n", toolName)
		usage(stderr)
		return exitUsage
	}
	if mode != modeWarn && mode != modeReport {
		fmt.Fprintf(stderr, "%s: unknown --mode %q (want %q or %q)\n", toolName, mode, modeWarn, modeReport)
		return exitUsage
	}
	sel, err := newSelection(fields)
	if err != nil {
		fmt.Fprintf(stderr, "%s: %v\n", toolName, err)
		return exitUsage
	}
	if flags.NArg() == 0 {
		fmt.Fprintf(stderr, "%s: no creature JSON path given\n", toolName)
		usage(stderr)
		return exitUsage
	}

	rules, rulesWarnings, err := loadRules(rulesPath)
	if err != nil {
		fmt.Fprintf(stderr, "%s: %v\n", toolName, err)
		return exitOperational
	}

	showMatches := mode == modeReport
	fmt.Fprintf(stdout, "%s: mode %s\n", toolName, mode)
	fmt.Fprintf(stdout, "rules: %s (version %d, source %q)\n", rulesPath, rules.Version, rules.Source)
	rulesSection := &diags{items: rulesWarnings}
	rulesSection.print(stdout, showMatches)

	totals := &severityCounts{}
	totals.add(rulesSection)
	for _, path := range flags.Args() {
		fmt.Fprintf(stdout, "creature: %s\n", path)
		section := &diags{}
		c, err := loadCreature(path)
		if err != nil {
			section.errorf("file", "%v", err)
		} else {
			c.validate(section)
			evaluateCreature(rules, c, sel, section)
		}
		section.print(stdout, showMatches)
		totals.add(section)
	}

	failing := totals.Errors
	result := "pass"
	switch {
	case failing > 0:
		result = "fail"
	case totals.Warnings > 0:
		result = "pass with warnings"
	}
	fmt.Fprintf(stdout, "summary: %d creature(s), %d error(s), %d warning(s), %d note(s), %d match(es); mode %s; result %s\n",
		flags.NArg(), totals.Errors, totals.Warnings, totals.Notes, totals.Matches, mode, result)
	if failing > 0 {
		return exitFindings
	}
	return exitPass
}

func usage(w io.Writer) {
	fmt.Fprintf(w, `%s checks monster.pf2.tools creature JSON against a benchmark rules file.

Usage:
  %s --rules <rules.json> [--mode warn|report] [--field <name>]... <creature.json>...

Flags:
  --rules <path>  External benchmark rules JSON. Required, and never bundled:
                  the benchmark data is supplied by the caller.
  --mode <mode>   warn (default): errors, warnings and coverage notes only.
                  report: every finding, including successful classifications.
                  Neither mode fails on a warning.
  --field <name>  Evaluate only this creature field or field group; repeatable
                  and comma-separated. Groups: all, saves, abilities, skills,
                  spells, strikes. Individual fields are the pf2monster keys
                  (ac, hp, perception, athletics, resistance, ...).

Exit codes:
  0  no failing findings
  1  failing findings (errors: structural and unsupported content)
  2  usage error
  3  operational error: the rules file is unreadable or invalid

Hazard statblocks are not supported.
`, toolName, toolName)
}
