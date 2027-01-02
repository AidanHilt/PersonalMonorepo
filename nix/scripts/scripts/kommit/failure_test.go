package main

import (
	"errors"
	"strings"
	"testing"
)

// failingGit is the error runGit returns for args with the given exit status and
// combined output.
func failingGit(status int, output string, args ...string) error {
	return &gitCommandError{
		args:   args,
		status: status,
		output: output,
		err:    errors.New("exit status 1"),
	}
}

func TestSummarizeFailureNamesTheCommitStageAndStatus(t *testing.T) {
	report := summarizeFailure(failingGit(1, "", "commit", "-F", ".git/KOMMIT_MSG.txt"))

	if got, want := report.String(), "git commit failed (exit status 1)"; got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
	if len(report.hooks) != 0 {
		t.Errorf("summary invented hooks for hook-free output: %v", report.hooks)
	}
}

func TestSummarizeFailureOmitsAnUnknownExitStatus(t *testing.T) {
	report := summarizeFailure(failingGit(0, "", "status", "--porcelain"))

	if got, want := report.String(), "git status failed"; got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
}

func TestSummarizeFailureDegradesAnUnlabeledSubcommand(t *testing.T) {
	report := summarizeFailure(failingGit(1, "", "config", "user.name"))

	if got, want := report.String(), "git failed (exit status 1)"; got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
}

func TestSummarizeFailureKeepsOpaqueErrorsGeneric(t *testing.T) {
	report := summarizeFailure(errors.New("nothing to commit for /home/alice/secret-project"))

	if got, want := report.String(), "kommit failed"; got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
	if strings.Contains(report.String(), "alice") {
		t.Errorf("summary repeats the error text: %q", report.String())
	}
}

func TestSummarizeFailureRecognizesBothAllowlistedHooks(t *testing.T) {
	output := strings.Join([]string{
		"detect-secrets................................................Failed",
		"- hook id: detect-secrets",
		"- exit code: 1",
		"",
		"sync pi extensions............................................Failed",
		"- hook id: sync-pi-extensions",
	}, "\n")

	report := summarizeFailure(failingGit(1, output, "commit", "-F", ".git/KOMMIT_MSG.txt"))

	want := []string{"detect-secrets", "sync-pi-extensions"}
	if strings.Join(report.hooks, ",") != strings.Join(want, ",") {
		t.Errorf("hooks = %v, want %v", report.hooks, want)
	}
	if got, want := report.String(), "git commit failed (exit status 1)"; got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
}

func TestSummarizeFailureDeduplicatesRecognizedHooks(t *testing.T) {
	output := "- hook id: detect-secrets\n- hook id: detect-secrets\n- hook id: detect-secrets"

	report := summarizeFailure(failingGit(1, output, "commit", "-F", ".git/KOMMIT_MSG.txt"))

	if len(report.hooks) != 1 || report.hooks[0] != "detect-secrets" {
		t.Errorf("hooks = %v, want one detect-secrets", report.hooks)
	}
}

// Output that merely resembles pre-commit's failure line does not name a hook
// unless it carries one of the two allowlisted IDs: the text is untrusted.
func TestSummarizeFailureIgnoresUnrecognizedHookText(t *testing.T) {
	output := strings.Join([]string{
		"- hook id: audit-my-passwords",
		"- hook id: /home/alice/private/hook.sh",
		"- hook id: detect-secrets-extra",
		"- hook id: detect-secrets ",
		"Failed to run hook /home/alice/secret-project/hook.sh",
	}, "\n")

	report := summarizeFailure(failingGit(1, output, "commit", "-F", ".git/KOMMIT_MSG.txt"))

	if len(report.hooks) != 1 || report.hooks[0] != "detect-secrets" {
		t.Errorf("hooks = %v, want only detect-secrets", report.hooks)
	}
	for _, hook := range report.hooks {
		if strings.Contains(hook, "alice") || strings.Contains(hook, "audit") {
			t.Errorf("an unrecognized hook ID reached the summary: %q", hook)
		}
	}
}

// A failed retry reports the retry's own failure, not the first attempt's.
func TestSummarizeFailureReportsTheRetryFailureOfACommit(t *testing.T) {
	retryErr := failingGit(1, "- hook id: sync-pi-extensions", "commit", "-F", ".git/KOMMIT_MSG.txt")
	err := commitFailureError(retryErr, "/repo/.git/KOMMIT_MSG.txt")

	report := summarizeFailure(err)
	if got, want := report.String(), "git commit failed (exit status 1)"; got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
	if len(report.hooks) != 1 || report.hooks[0] != "sync-pi-extensions" {
		t.Errorf("hooks = %v, want the retry's sync-pi-extensions", report.hooks)
	}
}

// The terminal keeps the whole detail a message must not carry: the combined
// output and the preserved commit message path.
func TestCommitFailureKeepsTheDetailOnTheTerminal(t *testing.T) {
	output := "- hook id: detect-secrets\nSecret scanning failed in src/config.yaml"
	err := commitFailureError(failingGit(1, output, "commit", "-F", "/repo/.git/KOMMIT_MSG.txt"), "/repo/.git/KOMMIT_MSG.txt")

	for _, want := range []string{"git commit -F /repo/.git/KOMMIT_MSG.txt", "Secret scanning failed in src/config.yaml", "commit message preserved at: /repo/.git/KOMMIT_MSG.txt"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("terminal error is missing %q:\n%s", want, err.Error())
		}
	}
}
