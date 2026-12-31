package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// The IPC path is owner-only; the sandboxed account gets exactly two entries
// and nobody gets a group or world bit.
func TestIPCAccessRulesGrantOnlyTheSandboxedAccount(t *testing.T) {
	dir := "/tmp/pi-voice-abc"
	sock := filepath.Join(dir, socketName)
	rules := ipcAccessRules(dir, sock, "pi")
	want := []ipcAccessRule{
		{path: dir, account: "pi", permission: "search"},
		{path: sock, account: "pi", permission: "write"},
	}
	if len(rules) != len(want) {
		t.Fatalf("ipcAccessRules = %v, want %v", rules, want)
	}
	for i := range want {
		if rules[i] != want[i] {
			t.Fatalf("ipcAccessRules[%d] = %v, want %v", i, rules[i], want[i])
		}
	}
	if got := rules[0].entry(); got != "user:pi allow search" {
		t.Errorf("directory entry = %q", got)
	}
	if got := rules[1].entry(); got != "user:pi allow write" {
		t.Errorf("socket entry = %q", got)
	}
	if got := strings.Join(rules[1].chmodArgv(), " "); got != "+a user:pi allow write "+sock {
		t.Errorf("socket chmod argv = %q", got)
	}

	// The modes stay owner-only: nothing about 0700/0600 admits a group or
	// world bit, which is what the ACLs exist instead of.
	if socketDirPerm != 0o700 {
		t.Errorf("socketDirPerm = %#o, want 0700", socketDirPerm)
	}
	if socketPerm != 0o600 {
		t.Errorf("socketPerm = %#o, want 0600", socketPerm)
	}
	if chmodBinary != "/bin/chmod" || lsBinary != "/bin/ls" {
		t.Errorf("ACLs must come from %s and %s, not a PATH lookup", "/bin/chmod", "/bin/ls")
	}
}

// applyIPCAccess must run the real macOS tools by absolute path, directory
// first, and re-read each entry.
func TestApplyIPCAccessRunsTheFixedMacOSCommands(t *testing.T) {
	dir := "/tmp/pi-voice-abc"
	sock := filepath.Join(dir, socketName)
	var binaries []string
	var invocations [][]string
	original := runCommand
	t.Cleanup(func() { runCommand = original })
	runCommand = func(binary string, argv []string) (string, error) {
		binaries = append(binaries, binary)
		invocations = append(invocations, append([]string(nil), argv...))
		if binary == lsBinary {
			return "drwx------+ 2 user staff 64 Jan  1 00:00 " + argv[1] + "\n" +
				" 0: user:pi allow search\n 0: user:pi allow write\n", nil
		}
		return "", nil
	}

	if err := applyIPCAccess(dir, sock, "pi"); err != nil {
		t.Fatalf("applyIPCAccess: %v", err)
	}
	wantBinaries := []string{chmodBinary, chmodBinary, lsBinary, lsBinary}
	wantArgv := [][]string{
		{"+a", "user:pi allow search", dir},
		{"+a", "user:pi allow write", sock},
		{"-lde", dir},
		{"-lde", sock},
	}
	if len(invocations) != len(wantArgv) {
		t.Fatalf("applyIPCAccess ran %v, want %v", invocations, wantArgv)
	}
	for i := range wantArgv {
		if binaries[i] != wantBinaries[i] {
			t.Errorf("invocation %d used %q, want %q", i, binaries[i], wantBinaries[i])
		}
		if strings.Join(invocations[i], " ") != strings.Join(wantArgv[i], " ") {
			t.Errorf("invocation %d = %q, want %q", i, invocations[i], wantArgv[i])
		}
	}
}

// Anything short of both entries actually landing stops startup.
func TestApplyIPCAccessFailsClosed(t *testing.T) {
	dir := "/tmp/pi-voice-abc"
	sock := filepath.Join(dir, socketName)

	t.Run("chmod fails", func(t *testing.T) {
		var ran []string
		original := runCommand
		t.Cleanup(func() { runCommand = original })
		runCommand = func(binary string, argv []string) (string, error) {
			ran = append(ran, binary)
			return "chmod: /tmp/x: Operation not supported\n", errors.New("exit status 1")
		}
		err := applyIPCAccess(dir, sock, "pi")
		if err == nil {
			t.Fatal("applyIPCAccess accepted a chmod failure")
		}
		if !strings.Contains(err.Error(), chmodBinary) || !strings.Contains(err.Error(), "Operation not supported") {
			t.Fatalf("error = %v, want the failing chmod and its output", err)
		}
		if len(ran) != 1 || ran[0] != chmodBinary {
			t.Fatalf("applyIPCAccess went on after a chmod failure: ran %v", ran)
		}
	})

	t.Run("entry did not take", func(t *testing.T) {
		original := runCommand
		t.Cleanup(func() { runCommand = original })
		runCommand = func(binary string, argv []string) (string, error) {
			if binary == lsBinary {
				return "drwx------+ 2 user staff 64 Jan  1 00:00 " + argv[1] + "\n 0: group:everyone deny delete\n", nil
			}
			return "", nil
		}
		err := applyIPCAccess(dir, sock, "pi")
		if err == nil {
			t.Fatal("applyIPCAccess accepted a listing without the entry")
		}
		if !strings.Contains(err.Error(), "user:pi allow search") {
			t.Fatalf("error = %v, want the missing entry named", err)
		}
	})

	t.Run("ls fails", func(t *testing.T) {
		original := runCommand
		t.Cleanup(func() { runCommand = original })
		runCommand = func(binary string, argv []string) (string, error) {
			if binary == lsBinary {
				return "", errors.New("exit status 1")
			}
			return "", nil
		}
		if err := applyIPCAccess(dir, sock, "pi"); err == nil {
			t.Fatal("applyIPCAccess accepted a failed listing")
		}
	})
}

func TestACLGranted(t *testing.T) {
	listing := "drwx------+ 2 user staff 64 Jan  1 00:00 /tmp/x\n" +
		" 0: user:pi allow search\n" +
		" 1: user:pi allow write,file_inherit\n" +
		" 2: user:other deny delete\n" +
		" 3: group:staff allow read\n"
	for _, tc := range []struct {
		name       string
		account    string
		permission string
		want       bool
	}{
		{"search granted", "pi", "search", true},
		{"write granted inside a permission list", "pi", "write", true},
		{"a permission nobody was granted", "pi", "delete", false},
		{"another account's grant", "other", "search", false},
		{"a group entry is not a user grant", "staff", "read", false},
		{"nothing at all", "", "search", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := aclGranted(listing, tc.account, tc.permission); got != tc.want {
				t.Fatalf("aclGranted(%q, %q) = %v, want %v", tc.account, tc.permission, got, tc.want)
			}
		})
	}
}

// The real /bin/chmod and /bin/ls: what applyIPCAccess prints is what the
// helper actually gets. Skipped off macOS, and on a filesystem without ACLs.
func TestApplyIPCAccessOnRealFiles(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS ACLs and /bin/chmod +a are Darwin-only")
	}
	dir := shortTempDir(t)
	if err := os.Chmod(dir, socketDirPerm); err != nil {
		t.Fatalf("setting the fixture directory's mode: %v", err)
	}
	sock := socketFixture(t, dir, socketName)
	if err := os.Chmod(sock, socketPerm); err != nil {
		t.Fatalf("setting the fixture socket's mode: %v", err)
	}
	account := currentAccount(t)
	if err := applyIPCAccess(dir, sock, account); err != nil {
		t.Skipf("this filesystem does not carry ACLs: %v", err)
	}
	for _, rule := range ipcAccessRules(dir, sock, account) {
		listing, err := exec.Command(lsBinary, "-lde", rule.path).Output()
		if err != nil {
			t.Fatalf("%s -lde %s: %v", lsBinary, rule.path, err)
		}
		if !aclGranted(string(listing), account, rule.permission) {
			t.Fatalf("%s does not list %q: %s", rule.path, rule.entry(), listing)
		}
	}
	// The modes the ACLs complement stay owner-only.
	if fi, err := os.Lstat(sock); err != nil {
		t.Fatalf("statting the fixture socket: %v", err)
	} else if perm := fi.Mode().Perm(); perm != socketPerm {
		t.Fatalf("socket mode = %#o, want %#o", perm, socketPerm)
	}
	if fi, err := os.Stat(dir); err != nil {
		t.Fatalf("statting the fixture directory: %v", err)
	} else if perm := fi.Mode().Perm(); perm != socketDirPerm {
		t.Fatalf("directory mode = %#o, want %#o", perm, socketDirPerm)
	}
}

func TestSocketValidatorAcceptsTheSessionsOwnSocket(t *testing.T) {
	dir := shortTempDir(t)
	path := socketFixture(t, dir, "stt-4242-1700000000.sock")
	validator, err := newSocketValidator(dir, uint32(os.Getuid()))
	if err != nil {
		t.Fatalf("newSocketValidator: %v", err)
	}
	got, err := validator.validate(path)
	if err != nil {
		t.Fatalf("validate(%q): %v", path, err)
	}
	realDir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatalf("resolving the fixture directory: %v", err)
	}
	if got != filepath.Join(realDir, "stt-4242-1700000000.sock") {
		t.Errorf("validate = %q, want the resolved path inside %q", got, realDir)
	}
}

func TestSocketValidatorRejectsAnythingElse(t *testing.T) {
	dir := shortTempDir(t)
	path := socketFixture(t, dir, "stt-4242-1700000000.sock")
	otherPath := socketFixture(t, shortTempDir(t), "stt-1-1.sock")
	plain := filepath.Join(dir, "stt-2-2.sock")
	if err := os.WriteFile(plain, []byte("not a socket\n"), 0o644); err != nil {
		t.Fatalf("creating the plain-file fixture: %v", err)
	}
	if err := os.Symlink(path, filepath.Join(dir, "stt-3-3.sock")); err != nil {
		t.Fatalf("creating the symlink fixture: %v", err)
	}
	if err := os.Mkdir(filepath.Join(dir, "stt-4-4.sock"), 0o700); err != nil {
		t.Fatalf("creating the directory fixture: %v", err)
	}

	validator, err := newSocketValidator(dir, uint32(os.Getuid()))
	if err != nil {
		t.Fatalf("newSocketValidator: %v", err)
	}
	for _, tc := range []struct {
		name string
		path string
	}{
		{"empty", ""},
		{"relative", "stt-4242-1700000000.sock"},
		{"another directory", otherPath},
		{"traversal", dir + "/../" + filepath.Base(dir) + "/stt-4242-1700000000.sock"},
		{"a subdirectory", filepath.Join(dir, "sub", "stt-4242-1700000000.sock")},
		{"another name", filepath.Join(dir, "voice-launch.sock")},
		{"no timestamp", filepath.Join(dir, "stt-4242.sock")},
		{"plain file", plain},
		{"symlink", filepath.Join(dir, "stt-3-3.sock")},
		{"directory", filepath.Join(dir, "stt-4-4.sock")},
		{"absent", filepath.Join(dir, "stt-9-9.sock")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := validator.validate(tc.path); err == nil {
				t.Fatalf("validate(%q) accepted a path that is not this session's socket", tc.path)
			}
		})
	}

	notPi, err := newSocketValidator(dir, uint32(os.Getuid())+1)
	if err != nil {
		t.Fatalf("newSocketValidator: %v", err)
	}
	if _, err := notPi.validate(path); err == nil {
		t.Fatal("validate accepted a socket the pi account does not own")
	}
}
