package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestRunRequiresAnInfoFile(t *testing.T) {
	dir := shortTempDir(t)
	app := filepath.Join(dir, appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	var stdout, stderr strings.Builder
	err := run([]string{"--app", app}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), "--info-file") {
		t.Fatalf("run without --info-file returned %v, want a --info-file error", err)
	}
}

// A bad --app is refused before anything is bound.
func TestRunRefusesAnUnpinnedApp(t *testing.T) {
	var stdout, stderr strings.Builder
	err := run([]string{"--app", "/Applications/" + appBundleName, "--info-file", filepath.Join(shortTempDir(t), "info.json")}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), "--app") {
		t.Fatalf("run with an outside-store app returned %v", err)
	}
}

// A pinned app without its sibling picrophone CLI stops startup.
func TestRunRefusesAnUnpinnedTTSBinary(t *testing.T) {
	store := shortTempDir(t)
	binDir := filepath.Join(store, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin")
	app := filepath.Join(binDir, appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	if err := os.Chmod(app, 0o555); err != nil {
		t.Fatalf("making the fixture bundle read-only: %v", err)
	}
	original := storeRootPrefix
	storeRootPrefix = store
	t.Cleanup(func() { storeRootPrefix = original })

	var stdout, stderr strings.Builder
	err := run([]string{"--app", app, "--info-file", filepath.Join(shortTempDir(t), "info.json")}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), ttsBinaryName) {
		t.Fatalf("run without a pinned tts binary returned %v, want it named", err)
	}
}

func TestNewTokenIsLongAndUnique(t *testing.T) {
	first, err := newToken()
	if err != nil {
		t.Fatalf("newToken: %v", err)
	}
	second, err := newToken()
	if err != nil {
		t.Fatalf("newToken: %v", err)
	}
	if len(first) != 64 {
		t.Errorf("token length = %d, want 64 hex characters", len(first))
	}
	if first == second {
		t.Error("two tokens came out identical")
	}
}

// storeFixture builds a pinned-bundle shape inside a throwaway store root and
// points storeRootPrefix at it for the duration of the test. The picrophone CLI
// sits beside the app bundle, as it does in the real output.
func storeFixture(t *testing.T) string {
	t.Helper()
	store := shortTempDir(t)
	binDir := filepath.Join(store, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin")
	app := filepath.Join(binDir, appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	if err := os.Chmod(app, 0o555); err != nil {
		t.Fatalf("making the fixture bundle read-only: %v", err)
	}
	if err := os.WriteFile(filepath.Join(binDir, ttsBinaryName), []byte("#!/bin/sh\n"), 0o555); err != nil {
		t.Fatalf("creating the fixture tts binary: %v", err)
	}
	if err := os.Chmod(filepath.Join(binDir, ttsBinaryName), 0o555); err != nil {
		t.Fatalf("making the fixture tts binary read-only: %v", err)
	}
	original := storeRootPrefix
	storeRootPrefix = store
	t.Cleanup(func() { storeRootPrefix = original })
	return app
}

// deadPID is far above the maximum pid any Darwin or Linux kernel hands out,
// so watchParent sees ESRCH on its first tick and shuts the helper down.
const deadPID = 1 << 20

// A full startup publishes only the info file, with owner-only modes on
// everything it creates, and removes the socket directory on shutdown.
func TestRunPublishesNoSecretAndCleansUp(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the helper only runs on macOS")
	}
	app := storeFixture(t)
	sttDir := shortTempDir(t)
	socketRoot := shortTempDir(t)
	infoDir := shortTempDir(t)
	infoFile := filepath.Join(infoDir, "info.json")

	stdout := &strings.Builder{}
	stderr := &strings.Builder{}
	done := make(chan error, 1)
	go func() {
		done <- run([]string{
			"--app", app, "--info-file", infoFile, "--stt-dir", sttDir,
			"--socket-root", socketRoot, "--pi-user", currentAccount(t),
			"--parent-pid", strconv.Itoa(deadPID),
		}, stdout, stderr)
	}()

	var info startupInfo
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		data, err := os.ReadFile(infoFile)
		if err == nil && len(data) > 0 {
			if err := json.Unmarshal(bytes.TrimSpace(data), &info); err != nil {
				t.Fatalf("parsing the startup info %q: %v", data, err)
			}
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if info.Socket == "" || info.Token == "" {
		<-done
		t.Fatalf("no startup info was published (stderr: %s)", stderr.String())
	}

	// The published socket sits in an owner-only directory of its own.
	if filepath.Dir(info.Socket) == socketRoot {
		t.Fatalf("the socket was bound directly in %s", socketRoot)
	}
	if fi, err := os.Stat(filepath.Dir(info.Socket)); err != nil {
		t.Fatalf("statting the socket directory: %v", err)
	} else if perm := fi.Mode().Perm(); perm != socketDirPerm {
		t.Fatalf("socket directory mode = %#o, want %#o", perm, socketDirPerm)
	}
	if fi, err := os.Lstat(info.Socket); err != nil {
		t.Fatalf("statting the socket: %v", err)
	} else {
		if fi.Mode()&os.ModeSocket == 0 {
			t.Fatalf("%s is not a socket", info.Socket)
		}
		if perm := fi.Mode().Perm(); perm != socketPerm {
			t.Fatalf("socket mode = %#o, want %#o", perm, socketPerm)
		}
	}
	if fi, err := os.Stat(infoFile); err != nil {
		t.Fatalf("statting the info file: %v", err)
	} else if perm := fi.Mode().Perm(); perm != 0o600 {
		t.Fatalf("info file mode = %#o, want 0600", perm)
	}

	if err := <-done; err != nil {
		t.Fatalf("run returned %v (stderr: %s)", err, stderr.String())
	}
	// The whole socket directory goes with the process, on every exit path.
	if entries, err := os.ReadDir(socketRoot); err != nil {
		t.Fatalf("listing the socket root: %v", err)
	} else if len(entries) != 0 {
		t.Fatalf("the socket directory survived shutdown: %v", entries)
	}
	// The token reaches exactly one place: the info file the launcher reads.
	for name, out := range map[string]string{"stdout": stdout.String(), "stderr": stderr.String()} {
		if strings.Contains(out, info.Token) {
			t.Fatalf("%s carries the session token: %q", name, out)
		}
	}
	if !strings.Contains(stdout.String(), info.Socket) {
		t.Fatalf("stdout does not announce the socket it published: %q", stdout.String())
	}
}

// An ACL that cannot be applied stops the helper before it publishes anything
// the launcher could turn into a profile grant.
func TestRunWritesNoInfoFileWhenTheACLCannotBeApplied(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the helper only runs on macOS")
	}
	app := storeFixture(t)
	sttDir := shortTempDir(t)
	socketRoot := shortTempDir(t)
	infoFile := filepath.Join(shortTempDir(t), "info.json")

	original := runCommand
	t.Cleanup(func() { runCommand = original })
	runCommand = func(binary string, argv []string) (string, error) {
		if binary == chmodBinary {
			return "chmod: Operation not supported\n", errors.New("exit status 1")
		}
		return original(binary, argv)
	}

	var stdout, stderr strings.Builder
	err := run([]string{
		"--app", app, "--info-file", infoFile, "--stt-dir", sttDir,
		"--socket-root", socketRoot, "--pi-user", currentAccount(t),
	}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), "Operation not supported") {
		t.Fatalf("run returned %v, want the chmod failure", err)
	}
	if _, statErr := os.Stat(infoFile); !os.IsNotExist(statErr) {
		t.Fatalf("a failed ACL still published --info-file: %v", statErr)
	}
	if entries, listErr := os.ReadDir(socketRoot); listErr != nil {
		t.Fatalf("listing the socket root: %v", listErr)
	} else if len(entries) != 0 {
		t.Fatalf("a failed startup left the socket directory behind: %v", entries)
	}
}

// An --info-file already at the path is somebody else's; the token is never
// written into it.
func TestRunRefusesAnExistingInfoFile(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the helper only runs on macOS")
	}
	app := storeFixture(t)
	infoFile := filepath.Join(shortTempDir(t), "info.json")
	if err := os.WriteFile(infoFile, []byte("squatter\n"), 0o600); err != nil {
		t.Fatalf("creating the squatter info file: %v", err)
	}
	socketRoot := shortTempDir(t)

	var stdout, stderr strings.Builder
	err := run([]string{
		"--app", app, "--info-file", infoFile, "--stt-dir", shortTempDir(t),
		"--socket-root", socketRoot, "--pi-user", currentAccount(t),
	}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), "--info-file") {
		t.Fatalf("run returned %v, want an --info-file refusal", err)
	}
	if data, readErr := os.ReadFile(infoFile); readErr != nil || string(data) != "squatter\n" {
		t.Fatalf("the squatter's file was modified: %q (%v)", data, readErr)
	}
}
