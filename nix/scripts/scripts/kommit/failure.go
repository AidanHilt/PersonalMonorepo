package main

import (
	"errors"
	"fmt"
	"slices"
	"strings"
)

// failureStage labels the kommit step a run failed in. A completion message may
// only ever carry these fixed labels: kommit's own error text and everything git
// or a hook printed stay on the terminal.
type failureStage string

const (
	stageKommit failureStage = "kommit"
	stageGit    failureStage = "git"
)

// gitStageLabels maps the git subcommands kommit itself runs onto the labels a
// message may use, so an unlisted subcommand reports the generic "git".
var gitStageLabels = map[string]string{
	"add":       "git add",
	"commit":    "git commit",
	"diff":      "git diff",
	"push":      "git push",
	"reset":     "git reset",
	"rev-parse": "git rev-parse",
	"status":    "git status",
}

// reportedHooks are the only hook IDs a message may name. Both print their
// failures as standard pre-commit "- hook id:" lines, so kommit can recognize
// them without copying arbitrary hook text.
var reportedHooks = []string{"detect-secrets", "sync-pi-extensions"}

const (
	hookFailureLinePrefix = "- hook id:"
	maxReportedHooks      = 3
)

// failureReport is the safe summary of a run failure: a fixed stage label, a
// numeric status when the failing command had one, and the allowlisted hook IDs
// that reported the failure.
type failureReport struct {
	stage  failureStage
	status int
	hooks  []string
}

func (r failureReport) String() string {
	if r.status > 0 {
		return fmt.Sprintf("%s failed (exit status %d)", r.stage, r.status)
	}
	return fmt.Sprintf("%s failed", r.stage)
}

// summarizeFailure is the only route from a run's error to its completion
// message. An error it cannot recognize degrades to the generic kommit stage,
// so no upstream text is ever repeated.
func summarizeFailure(err error) failureReport {
	report := failureReport{stage: stageKommit}
	var cmdErr *gitCommandError
	if errors.As(err, &cmdErr) {
		report.stage = cmdErr.stageLabel()
		report.status = cmdErr.status
		report.hooks = recognizedHooks(cmdErr.output)
	}
	return report
}

// recognizedHooks returns the allowlisted hook IDs named by pre-commit's
// standard failure lines, deduplicated and bounded. Text that only resembles a
// hook ID, and every other line of output, is ignored.
func recognizedHooks(output string) []string {
	var hooks []string
	for _, line := range strings.Split(output, "\n") {
		id, ok := strings.CutPrefix(strings.TrimSpace(line), hookFailureLinePrefix)
		if !ok {
			continue
		}
		id = strings.TrimSpace(id)
		if !slices.Contains(reportedHooks, id) || slices.Contains(hooks, id) {
			continue
		}
		hooks = append(hooks, id)
		if len(hooks) == maxReportedHooks {
			break
		}
	}
	return hooks
}
