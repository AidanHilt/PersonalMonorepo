package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestIPCAccessGrantsOnlySearchAndWrite(t *testing.T) {
	rules := ipcAccessRules("/tmp/pi-sound-abc", "/tmp/pi-sound-abc/alert.sock", "pi")
	if len(rules) != 2 {
		t.Fatalf("the helper grants %d ACL entries, it must grant exactly two", len(rules))
	}
	if rules[0].entry() != "user:pi allow search" || rules[0].path != "/tmp/pi-sound-abc" {
		t.Fatalf("the first rule is %q on %s", rules[0].entry(), rules[0].path)
	}
	if rules[1].entry() != "user:pi allow write" || rules[1].path != "/tmp/pi-sound-abc/alert.sock" {
		t.Fatalf("the second rule is %q on %s", rules[1].entry(), rules[1].path)
	}
	for _, rule := range rules {
		if strings.Contains(rule.entry(), "delete") || strings.Contains(rule.entry(), "read") {
			t.Fatalf("a rule %q grants more than the socket needs", rule.entry())
		}
	}
}

func TestACLGrantedReadsTheListing(t *testing.T) {
	listing := "drwx------+ 2 me staff 64 Jan 1 00:00 /tmp/pi-sound-abc\n" +
		"\t0: user:pi allow search\n" +
		"\t1: user:pi allow write,file_inherit\n"

	if !aclGranted(listing, "pi", "search") {
		t.Fatal("search was granted but not read from the listing")
	}
	if !aclGranted(listing, "pi", "write") {
		t.Fatal("write was granted but not read from the listing")
	}
	if aclGranted(listing, "other", "search") {
		t.Fatal("the listing grants nothing to another account")
	}
	if aclGranted(listing, "pi", "delete") {
		t.Fatal("the listing carries no delete permission")
	}
}

func TestValidateAbsoluteFileRejectsUnsafeTargets(t *testing.T) {
	dir := t.TempDir()
	sound := filepath.Join(dir, "alert.aiff")
	if err := os.WriteFile(sound, []byte("aiff"), 0o644); err != nil {
		t.Fatalf("writing the fixture sound: %v", err)
	}
	if _, err := validateAbsoluteFile(sound, false); err != nil {
		t.Fatalf("a plain readable file was rejected: %v", err)
	}
	if _, err := validateAbsoluteFile(sound, true); err == nil {
		t.Fatal("a file without an exec bit was accepted as the playback binary")
	}

	if err := os.Chmod(sound, 0o666); err != nil {
		t.Fatalf("making the fixture world-writable: %v", err)
	}
	if _, err := validateAbsoluteFile(sound, false); err == nil {
		t.Fatal("a world-writable sound file was accepted")
	}
	if err := os.Chmod(sound, 0o644); err != nil {
		t.Fatalf("restoring the fixture mode: %v", err)
	}

	link := filepath.Join(dir, "link.aiff")
	if err := os.Symlink(sound, link); err != nil {
		t.Fatalf("linking the fixture sound: %v", err)
	}
	if _, err := validateAbsoluteFile(link, false); err == nil {
		t.Fatal("a symlink was accepted")
	}

	for _, bad := range []string{"", "relative.aiff", "/tmp/../tmp/x.aiff", "/tmp/a\x00b"} {
		if _, err := validateAbsoluteFile(bad, false); err == nil {
			t.Fatalf("%q was accepted as the fixed sound", bad)
		}
	}
}

func TestValidatePlaybackNamesTheFixedSequence(t *testing.T) {
	if playbackBinary != "/usr/bin/afplay" {
		t.Fatalf("the playback binary is %q, it is fixed", playbackBinary)
	}
	wanted := []string{
		"/System/Library/Sounds/Ping.aiff",
		"/System/Library/Sounds/Submarine.aiff",
		"/System/Library/Sounds/Submarine.aiff",
	}
	if !slices.Equal(alertSounds, wanted) {
		t.Fatalf("the alert sounds are %q, the fixed sequence is %q", alertSounds, wanted)
	}
}
