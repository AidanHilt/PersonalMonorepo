package main

import (
	"io"
	"strings"
	"testing"
)

// parseArgs parses args through kommit's own flag set, so a test never reaches
// a prompt, a git call or the message inbox.
func parseArgs(args ...string) (cliOptions, error) {
	var opts cliOptions
	err := newFlagSet(&opts, io.Discard).Parse(args)
	return opts, err
}

func TestParseFlagsKeepsNotificationsOnByDefault(t *testing.T) {
	opts, err := parseArgs()
	if err != nil {
		t.Fatalf("parsing no arguments: %v", err)
	}

	if opts.silent {
		t.Error("notifications are suppressed without --silent")
	}
}

func TestParseFlagsSilent(t *testing.T) {
	opts, err := parseArgs("--silent")
	if err != nil {
		t.Fatalf("parsing --silent: %v", err)
	}

	if !opts.silent {
		t.Error("--silent did not suppress the completion notification")
	}
}

func TestParseFlagsRejectsTheRetiredNoNotifyFlag(t *testing.T) {
	if opts, err := parseArgs("--no-notify"); err == nil {
		t.Fatalf("--no-notify is still accepted, which set silent to %t", opts.silent)
	}
}

func TestHelpDocumentsSilentOnly(t *testing.T) {
	opts := cliOptions{}
	var help strings.Builder
	showHelp(&help, newFlagSet(&opts, &help))

	if !strings.Contains(help.String(), "--silent") {
		t.Errorf("help does not mention --silent:\n%s", help.String())
	}
	if strings.Contains(help.String(), "no-notify") {
		t.Errorf("help still mentions --no-notify:\n%s", help.String())
	}
}
