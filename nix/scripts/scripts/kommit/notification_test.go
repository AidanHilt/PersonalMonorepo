package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// readInbox returns every published message in dir as name -> body, and fails
// the test on any hidden leftover: a reader of the inbox treats non-hidden
// files as messages, so a hidden temporary file must never survive a run.
func readInbox(t *testing.T, dir string) map[string]string {
	t.Helper()

	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("reading the inbox %q: %v", dir, err)
	}
	messages := map[string]string{}
	for _, entry := range entries {
		if entry.IsDir() {
			t.Errorf("unexpected directory in the inbox: %s", entry.Name())
			continue
		}
		if strings.HasPrefix(entry.Name(), ".") {
			t.Errorf("hidden temporary file left behind in the inbox: %s", entry.Name())
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			t.Fatalf("reading message %q: %v", entry.Name(), err)
		}
		messages[entry.Name()] = string(data)
	}
	return messages
}

func TestCompletionMessageReportsACommittedRun(t *testing.T) {
	header, body := completionMessage(runOutcome{committed: true, push: pushSucceeded})

	if header != "kommit-complete-exit-0" {
		t.Errorf("header = %q, want %q", header, "kommit-complete-exit-0")
	}
	for _, want := range []string{"Commit: created\n", "Push: pushed\n"} {
		if !strings.Contains(body, want) {
			t.Errorf("body is missing %q:\n%s", want, body)
		}
	}
}

func TestCompletionMessageNeverClaimsACommitThatFailed(t *testing.T) {
	commitErr := errors.New("nothing to commit; no changes found\ngit status --porcelain: exit status 1")
	header, body := completionMessage(runOutcome{err: commitErr})

	if header != "kommit-complete-exit-1" {
		t.Errorf("header = %q, want %q", header, "kommit-complete-exit-1")
	}
	if strings.Contains(body, "Commit: created") {
		t.Errorf("body claims a commit that did not happen:\n%s", body)
	}
	for _, want := range []string{
		"Commit: not confirmed\n",
		"Error: nothing to commit; no changes found\n",
		"Push: not attempted\n",
	} {
		if !strings.Contains(body, want) {
			t.Errorf("body is missing %q:\n%s", want, body)
		}
	}
	if strings.Contains(body, "git status --porcelain") {
		t.Errorf("body repeats the whole error instead of its first line:\n%s", body)
	}
}

func TestCompletionMessageReportsAPushFailureOnACommittedRun(t *testing.T) {
	// A failed push is only ever warned about, so the run still succeeded and
	// the message has to say both things.
	header, body := completionMessage(runOutcome{committed: true, push: pushFailed})

	if header != "kommit-complete-exit-0" {
		t.Errorf("header = %q, want %q", header, "kommit-complete-exit-0")
	}
	for _, want := range []string{"Commit: created\n", "Push: failed"} {
		if !strings.Contains(body, want) {
			t.Errorf("body is missing %q:\n%s", want, body)
		}
	}
}

func TestCompletionMessageBoundsTheReportedError(t *testing.T) {
	long := strings.Join([]string{strings.Repeat("x", 2*maxErrorSummaryLen), "second line"}, "\n")
	_, body := completionMessage(runOutcome{err: errors.New(long)})

	var reported string
	found := false
	for _, line := range strings.Split(body, "\n") {
		if summary, ok := strings.CutPrefix(line, "Error: "); ok {
			reported = summary
			found = true
		}
	}
	if !found {
		t.Fatalf("body has no Error line:\n%s", body)
	}
	runes := []rune(reported)
	if len(runes) != maxErrorSummaryLen+len("...") {
		t.Errorf("Error line is %d runes, want %d characters", len(runes), maxErrorSummaryLen+len("..."))
	}
	if !strings.HasSuffix(reported, "...") {
		t.Errorf("a truncated Error line should say so: %q", reported)
	}
}

func TestNotifyPublishesOneCompleteMessage(t *testing.T) {
	dir := t.TempDir()
	outcome := runOutcome{committed: true, push: pushSucceeded}

	if err := notify(dir, cliOptions{}, outcome); err != nil {
		t.Fatalf("notify: %v", err)
	}

	messages := readInbox(t, dir)
	if len(messages) != 1 {
		t.Fatalf("inbox holds %d messages, want 1: %v", len(messages), messages)
	}
	_, want := completionMessage(outcome)
	body, ok := messages["kommit-complete-exit-0"]
	if !ok {
		t.Fatalf("no message named %q, got %v", "kommit-complete-exit-0", messages)
	}
	if body != want {
		t.Errorf("published body = %q, want %q", body, want)
	}

	info, err := os.Stat(filepath.Join(dir, "kommit-complete-exit-0"))
	if err != nil {
		t.Fatalf("stat of the published message: %v", err)
	}
	if mode := info.Mode().Perm(); mode != messageFileMode {
		t.Errorf("published message mode = %o, want %o", mode, messageFileMode)
	}
}

func TestNotifyAddsAMessageInsteadOfReplacingOne(t *testing.T) {
	dir := t.TempDir()
	outcome := runOutcome{committed: true, push: pushSucceeded}
	_, want := completionMessage(outcome)

	for i := 0; i < 3; i++ {
		if err := notify(dir, cliOptions{}, outcome); err != nil {
			t.Fatalf("notify (run %d): %v", i+1, err)
		}
	}

	messages := readInbox(t, dir)
	if len(messages) != 3 {
		t.Fatalf("inbox holds %d messages after 3 runs, want 3: %v", len(messages), messages)
	}
	for _, name := range []string{"kommit-complete-exit-0", "kommit-complete-exit-0.1", "kommit-complete-exit-0.2"} {
		if _, ok := messages[name]; !ok {
			t.Errorf("missing message %q, got %v", name, messages)
		}
	}
	for name, body := range messages {
		if body != want {
			t.Errorf("message %q is not the complete message: %q", name, body)
		}
	}
}

func TestNotifyIsSuppressedByNoNotify(t *testing.T) {
	dir := t.TempDir()

	if err := notify(dir, cliOptions{noNotify: true}, runOutcome{committed: true, push: pushSucceeded}); err != nil {
		t.Fatalf("notify with --no-notify returned an error: %v", err)
	}

	if messages := readInbox(t, dir); len(messages) != 0 {
		t.Errorf("--no-notify still published %v", messages)
	}
}

func TestNotifyNeverCreatesTheInbox(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "absent-inbox")

	err := notify(dir, cliOptions{}, runOutcome{committed: true, push: pushSucceeded})
	if err == nil {
		t.Fatal("notify succeeded against a missing inbox")
	}
	if !strings.Contains(err.Error(), dir) {
		t.Errorf("error does not name the inbox: %v", err)
	}
	if _, statErr := os.Stat(dir); !errors.Is(statErr, fs.ErrNotExist) {
		t.Errorf("notify created or otherwise touched the inbox %q (stat error: %v)", dir, statErr)
	}
}

func TestNotificationFailureNeverChangesTheExitStatus(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can write to a 0500 directory, so it cannot stand in for an unwritable inbox")
	}

	dir := t.TempDir()
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatalf("making the inbox unwritable: %v", err)
	}
	t.Cleanup(func() { os.Chmod(dir, 0o700) })

	succeeded := runOutcome{committed: true, push: pushSucceeded}
	if err := notify(dir, cliOptions{}, succeeded); err == nil {
		t.Fatal("notify succeeded against an unwritable inbox")
	}
	if code := exitCode(succeeded); code != 0 {
		t.Errorf("a notification failure changed a successful run's exit status to %d", code)
	}

	failed := runOutcome{err: errors.New("commit aborted")}
	if err := notify(dir, cliOptions{}, failed); err == nil {
		t.Fatal("notify succeeded against an unwritable inbox")
	}
	if code := exitCode(failed); code != 1 {
		t.Errorf("a notification failure changed a failed run's exit status to %d", code)
	}

	if messages := readInbox(t, dir); len(messages) != 0 {
		t.Errorf("an unwritable inbox somehow holds %v", messages)
	}
}
