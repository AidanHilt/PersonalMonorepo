package main

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// messageInboxDir is the message inbox the Pi extension watches: every
// non-hidden regular file in it is one message, its file name is the header and
// its UTF-8 contents are the body. The extension owns the directory and creates
// it; kommit only ever adds files to it, never creates it and never relaxes its
// permissions. Absence is normal and only ever downgrades a publication to a
// warning.
const messageInboxDir = "/tmp/pi-agent-messages"

// messageFileMode is the mode of a published message: world-readable, so the
// sandboxed agent can read it whatever group it happens to belong to.
const messageFileMode os.FileMode = 0o644

// maxPublishAttempts bounds the numeric suffixes one header may gain before
// publication is given up, so a pathological inbox cannot spin.
const maxPublishAttempts = 50

// messageTimeLayout is the completion time in a header: UTC, second resolution,
// and free of ':' so the header is a portable file name everywhere.
const messageTimeLayout = "2006-01-02T15-04-05Z"

// maxErrorSummaryLen bounds the one line of kommit's own error a message body
// repeats, so a body stays bounded whatever git printed.
const maxErrorSummaryLen = 200

// pushOutcome records what happened to the post-commit push, so a completion
// message never claims a push that did not happen.
type pushOutcome int

const (
	pushNotAttempted pushOutcome = iota
	pushSkippedByFlag
	pushSkippedNoUpstream
	pushSucceeded
	pushFailed
)

func (p pushOutcome) String() string {
	switch p {
	case pushSkippedByFlag:
		return "skipped (--no-push or KOMMIT_NO_PUSH)"
	case pushSkippedNoUpstream:
		return "skipped (no upstream configured for the current branch)"
	case pushSucceeded:
		return "pushed"
	case pushFailed:
		return "failed (kommit's exit status is unchanged)"
	default:
		return "not attempted"
	}
}

// runOutcome is what one kommit invocation did, which is what its completion
// message reports. It is deliberately not derived from git state: a run that
// returned an error confirms no commit, even when a split run had already
// committed some of its packages.
type runOutcome struct {
	err       error
	committed bool
	push      pushOutcome
}

// exitCode is the status kommit exits with: its own result, never the
// notification's.
func exitCode(outcome runOutcome) int {
	if outcome.err != nil {
		return 1
	}
	return 0
}

// completionMessage builds the header and body of the one completion message
// for outcome, completed at at. The header describes how the invocation
// finished and when, because the file name is what a reader sees first and a
// name that only names the exit status is reused by every later run.
func completionMessage(outcome runOutcome, at time.Time) (header, body string) {
	header = fmt.Sprintf("kommit-complete-exit-%d-%s", exitCode(outcome), at.UTC().Format(messageTimeLayout))

	var b strings.Builder
	if outcome.committed {
		b.WriteString("kommit finished successfully.\n")
		b.WriteString("Commit: created\n")
	} else {
		b.WriteString("kommit finished with an error, so no commit was made by this run.\n")
		b.WriteString("Commit: not confirmed\n")
		if summary := errorSummary(outcome.err); summary != "" {
			fmt.Fprintf(&b, "Error: %s\n", summary)
		}
	}
	fmt.Fprintf(&b, "Push: %s\n", outcome.push)
	b.WriteString("Read kommit's own output where it ran for the full detail.\n")
	return header, b.String()
}

// errorSummary is the first non-empty line of err, length-capped, so a message
// body carries a bounded summary rather than a whole git transcript.
func errorSummary(err error) string {
	if err == nil {
		return ""
	}
	for _, line := range strings.Split(err.Error(), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if runes := []rune(line); len(runes) > maxErrorSummaryLen {
			return string(runes[:maxErrorSummaryLen]) + "..."
		}
		return line
	}
	return ""
}

// notify publishes the run's one completion message unless the run opted out
// with --no-notify. It is best-effort by design: a failure warns, naming the
// inbox, and never touches what kommit already did or the status it exits with.
// inboxDir and at are parameters rather than lookups so a test can point them at
// a throwaway directory and a fixed completion time; --no-notify stays the only
// user-facing override.
func notify(inboxDir string, opts cliOptions, outcome runOutcome, at time.Time) error {
	if opts.noNotify {
		debugf("completion notification suppressed by --no-notify")
		return nil
	}
	header, body := completionMessage(outcome, at)
	published, err := publishMessage(inboxDir, header, body)
	if err != nil {
		warnf("no completion message published: %v", err)
		return err
	}
	statusf("completion message published to %s", published)
	return nil
}

// publishMessage writes body in full to a hidden temporary file inside inboxDir
// and then links it onto a unique non-hidden name, so a reader watching the
// directory only ever sees non-hidden complete messages and an existing message
// is never replaced. A link rather than a rename is what makes "this name is
// free" and "this name now holds the message" one atomic step: renaming would
// replace an existing message instead of stepping past it.
func publishMessage(inboxDir, header, body string) (string, error) {
	info, err := os.Stat(inboxDir)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return "", fmt.Errorf("the message inbox %q does not exist (the Pi extension creates it)", inboxDir)
		}
		return "", fmt.Errorf("cannot reach the message inbox %q: %w", inboxDir, err)
	}
	if !info.IsDir() {
		return "", fmt.Errorf("the message inbox %q is not a directory", inboxDir)
	}

	// The temporary file lives in the inbox itself, so the link below stays
	// within one filesystem, and its leading dot keeps it out of the set of
	// non-hidden files a reader treats as messages.
	tmp, err := os.CreateTemp(inboxDir, ".message.*")
	if err != nil {
		return "", fmt.Errorf("cannot create a temporary file in the message inbox %q: %w", inboxDir, err)
	}
	tmpName := tmp.Name()

	// Every failure past this point has to remove the temporary file, so a
	// broken notification never leaves an orphan behind in a watched
	// directory. After a successful link the temporary name is just a second
	// name for the published message, so removing it leaves the message alone.
	defer os.Remove(tmpName)

	if _, err := io.WriteString(tmp, body); err != nil {
		tmp.Close()
		return "", fmt.Errorf("cannot write the completion message: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return "", fmt.Errorf("cannot write the completion message: %w", err)
	}
	if err := os.Chmod(tmpName, messageFileMode); err != nil {
		return "", fmt.Errorf("cannot make the completion message readable: %w", err)
	}

	for attempt := 0; attempt < maxPublishAttempts; attempt++ {
		name := header
		if attempt > 0 {
			name = fmt.Sprintf("%s.%d", header, attempt)
		}
		dest := filepath.Join(inboxDir, name)
		linkErr := os.Link(tmpName, dest)
		if linkErr == nil {
			return dest, nil
		}
		if errors.Is(linkErr, fs.ErrExist) {
			continue
		}
		return "", fmt.Errorf("cannot publish the completion message as %q: %w", dest, linkErr)
	}

	return "", fmt.Errorf("%d names derived from %q are already taken in the message inbox %q", maxPublishAttempts, header, inboxDir)
}
