package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"
)

// shortTempDir keeps a temporary directory's path short enough for a Unix
// socket address, which is what every socket fixture here needs.
func shortTempDir(t *testing.T) string {
	t.Helper()
	if dir, err := os.MkdirTemp("/tmp", "vlt-"); err == nil {
		t.Cleanup(func() { os.RemoveAll(dir) })
		return dir
	}
	return t.TempDir()
}

// socketFixture binds a real Unix socket named like picrophone's and returns
// its path.
func socketFixture(t *testing.T, dir, name string) string {
	t.Helper()
	path := filepath.Join(dir, name)
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatalf("binding the fixture socket %s: %v", path, err)
	}
	t.Cleanup(func() { listener.Close() })
	return path
}

// currentAccount names the account running the test, which stands in for the
// sandboxed `pi` account everywhere an ACL is applied for real.
func currentAccount(t *testing.T) string {
	t.Helper()
	account, err := user.LookupId(strconv.Itoa(os.Getuid()))
	if err != nil {
		t.Fatalf("looking up the running account: %v", err)
	}
	return account.Username
}

// fakeAddr is the address fakeConn reports; nothing reads it.
type fakeAddr struct{}

func (fakeAddr) Network() string { return "fake" }
func (fakeAddr) String() string  { return "fake" }

// fakeConn is one request/response exchange with no socket behind it: the
// helper reads the request bytes and writes its answer into a buffer. That
// keeps every handle() test independent of accept loops, of connect(2), and of
// whether the test host lets one process reach another's socket.
type fakeConn struct {
	in     *bytes.Reader
	out    bytes.Buffer
	closed bool
}

func (c *fakeConn) Read(p []byte) (int, error)       { return c.in.Read(p) }
func (c *fakeConn) Write(p []byte) (int, error)      { return c.out.Write(p) }
func (c *fakeConn) Close() error                     { c.closed = true; return nil }
func (c *fakeConn) LocalAddr() net.Addr              { return fakeAddr{} }
func (c *fakeConn) RemoteAddr() net.Addr             { return fakeAddr{} }
func (c *fakeConn) SetDeadline(time.Time) error      { return nil }
func (c *fakeConn) SetReadDeadline(time.Time) error  { return nil }
func (c *fakeConn) SetWriteDeadline(time.Time) error { return nil }

// harness serves one request through a server whose app launch is stubbed,
// capturing the argv the helper would have handed to /usr/bin/open.
type harness struct {
	srv      *server
	sttDir   string
	launched []string
}

func newHarness(t *testing.T, token string) *harness {
	t.Helper()
	sttDir := shortTempDir(t)
	socketFixture(t, sttDir, "stt-77-1700000000.sock")
	validator, err := newSocketValidator(sttDir, uint32(os.Getuid()))
	if err != nil {
		t.Fatalf("newSocketValidator: %v", err)
	}
	h := &harness{srv: newServer("/nix/store/x/Picrophone.app", validator, token, nil), sttDir: sttDir}
	h.srv.runOpen = func(_ context.Context, argv []string) (string, error) {
		h.launched = argv
		return "", nil
	}
	return h
}

func (h *harness) sttSocket(t *testing.T, name string) string {
	t.Helper()
	path := filepath.Join(h.sttDir, name)
	if _, err := os.Lstat(path); err != nil {
		socketFixture(t, h.sttDir, name)
	}
	return path
}

// do serves one request through handle() and returns both the decoded answer
// and its raw bytes.
func (h *harness) do(t *testing.T, request string) (launchResponse, string) {
	t.Helper()
	conn := &fakeConn{in: bytes.NewReader([]byte(request))}
	h.srv.handle(conn)
	raw := conn.out.String()
	var resp launchResponse
	if err := json.NewDecoder(strings.NewReader(raw)).Decode(&resp); err != nil {
		t.Fatalf("decoding the helper's answer %q: %v", raw, err)
	}
	return resp, raw
}

func TestParseSttArgvAcceptsPicrophoneSttOptions(t *testing.T) {
	opts, err := parseSttArgv([]string{
		"stt", "--socket", "/tmp/picrophone/stt-12-34.sock",
		"--silence-ms", "900", "--locale", "en-US", "--on-device",
		"--engine", "whisper", "--model", "base.en",
	})
	if err != nil {
		t.Fatalf("parseSttArgv: %v", err)
	}
	if opts.socket != "/tmp/picrophone/stt-12-34.sock" {
		t.Errorf("socket = %q", opts.socket)
	}
	if opts.silenceMs != 900 || opts.locale != "en-US" || opts.engine != "whisper" || opts.model != "base.en" || !opts.onDevice {
		t.Errorf("options = %+v", opts)
	}
}

func TestParseSttArgvRejectsEverythingElse(t *testing.T) {
	for _, tc := range []struct {
		name string
		argv []string
	}{
		{"no arguments", nil},
		{"no subcommand", []string{"--socket", "/tmp/picrophone/stt-1-1.sock"}},
		{"other subcommand", []string{"tts", "--socket", "/tmp/x.sock"}},
		{"no socket", []string{"stt"}},
		{"unknown option", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--evil"}},
		{"an executable", []string{"stt", "/bin/sh", "--socket", "/tmp/picrophone/stt-1-1.sock"}},
		{"an app", []string{"stt", "--app", "/Applications/Picrophone.app", "--socket", "/tmp/picrophone/stt-1-1.sock"}},
		{"duplicate socket", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--socket", "/tmp/picrophone/stt-1-2.sock"}},
		{"missing value", []string{"stt", "--socket"}},
		{"silence below range", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--silence-ms", "0"}},
		{"silence above range", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--silence-ms", "60001"}},
		{"silence not a number", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--silence-ms", "1; rm -rf /"}},
		{"unknown engine", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--engine", "shell"}},
		{"locale with punctuation", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--locale", "en-US; id"}},
		{"model with a path", []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock", "--model", "../../etc/passwd"}},
		{"on-device with a value", []string{"stt", "--on-device", "yes", "--socket", "/tmp/picrophone/stt-1-1.sock"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := parseSttArgv(tc.argv); err == nil {
				t.Fatalf("parseSttArgv(%q) accepted an invalid command line", tc.argv)
			}
		})
	}
}

func TestParseSttArgvBoundsTheArgumentCount(t *testing.T) {
	argv := []string{"stt", "--socket", "/tmp/picrophone/stt-1-1.sock"}
	for i := 0; i < maxArgvArgs; i++ {
		argv = append(argv, "--locale", "en")
	}
	if _, err := parseSttArgv(argv); err == nil {
		t.Fatal("parseSttArgv accepted more arguments than maxArgvArgs")
	}
}

// The client can never hand this helper an executable: the only argv it
// accepts is picrophone's own stt command line, and open's argv is built here.
func TestOpenArgvPinsTheExecutableAndApp(t *testing.T) {
	if openBinary != "/usr/bin/open" {
		t.Fatalf("openBinary = %q, want the fixed /usr/bin/open", openBinary)
	}
	opts := sttOptions{socket: "/tmp/picrophone/stt-1-2.sock", silenceMs: 700, locale: "en-GB", onDevice: true, engine: "apple", model: "base"}
	argv := opts.openArgv("/nix/store/x/Picrophone.app", "/private/tmp/picrophone/stt-1-2.sock")
	want := []string{
		"-n", "/nix/store/x/Picrophone.app", "--args", "stt",
		"--socket", "/private/tmp/picrophone/stt-1-2.sock",
		"--silence-ms", "700", "--locale", "en-GB", "--on-device", "--engine", "apple", "--model", "base",
	}
	if len(argv) != len(want) {
		t.Fatalf("openArgv = %q, want %q", argv, want)
	}
	for i := range want {
		if argv[i] != want[i] {
			t.Fatalf("openArgv[%d] = %q, want %q (full: %q)", i, argv[i], want[i], argv)
		}
	}
}

func TestValidateAppBundlePinsTheStoreBundle(t *testing.T) {
	store := shortTempDir(t)
	app := filepath.Join(store, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin", appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	if err := os.Chmod(app, 0o555); err != nil {
		t.Fatalf("making the fixture bundle read-only: %v", err)
	}
	realStore, err := filepath.EvalSymlinks(store)
	if err != nil {
		t.Fatalf("resolving the fixture store: %v", err)
	}
	realApp := filepath.Join(realStore, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin", appBundleName)
	got, err := validateAppBundle(app, store)
	if err != nil {
		t.Fatalf("validateAppBundle(%q): %v", app, err)
	}
	if got != realApp {
		t.Errorf("validateAppBundle = %q, want the resolved %q", got, realApp)
	}

	for _, tc := range []struct {
		name string
		path string
	}{
		{"empty", ""},
		{"relative", appBundleName},
		{"outside the store", "/Applications/" + appBundleName},
		{"wrong bundle name", filepath.Join(filepath.Dir(app), "Other.app")},
		{"unclean", app + "/../" + appBundleName},
		{"missing", filepath.Join(filepath.Dir(app), "Missing.app")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := validateAppBundle(tc.path, store); err == nil {
				t.Fatalf("validateAppBundle(%q) accepted an unpinned app", tc.path)
			}
		})
	}
}

func TestValidateAppBundleRefusesAGroupWritableBundle(t *testing.T) {
	store := shortTempDir(t)
	app := filepath.Join(store, "bundle", appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	if err := os.Chmod(app, 0o777); err != nil {
		t.Fatalf("loosening the fixture bundle: %v", err)
	}
	if _, err := validateAppBundle(app, store); err == nil {
		t.Fatal("validateAppBundle accepted a bundle writable by group or other")
	}
}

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

func TestHandleLaunchesThePinnedApp(t *testing.T) {
	h := newHarness(t, "session-token")
	sockPath := h.sttSocket(t, "stt-77-1700000000.sock")
	request, err := json.Marshal(launchRequest{
		Token: "session-token",
		Argv:  []string{"stt", "--socket", sockPath, "--silence-ms", "800"},
	})
	if err != nil {
		t.Fatalf("encoding the request: %v", err)
	}
	resp, _ := h.do(t, string(request)+"\n")
	if !resp.OK || resp.Error != "" {
		t.Fatalf("response = %+v, want ok", resp)
	}
	if len(h.launched) < 3 || h.launched[1] != "/nix/store/x/Picrophone.app" || h.launched[2] != "--args" {
		t.Fatalf("launched argv = %q, want open's -n <pinned app> --args prefix", h.launched)
	}
}

func TestHandleRefusesABadTokenWithoutLaunching(t *testing.T) {
	h := newHarness(t, "session-token")
	request, err := json.Marshal(launchRequest{Token: "wrong", Argv: []string{"stt", "--socket", h.sttSocket(t, "stt-78-1700000000.sock")}})
	if err != nil {
		t.Fatalf("encoding the request: %v", err)
	}
	resp, raw := h.do(t, string(request)+"\n")
	if resp.OK || !strings.Contains(resp.Error, "invalid session token") {
		t.Fatalf("response = %+v, want an invalid-token refusal", resp)
	}
	if strings.Contains(raw, "session-token") {
		t.Fatalf("the refusal echoed the session token: %q", raw)
	}
	if h.launched != nil {
		t.Fatalf("a bad token still launched %q", h.launched)
	}
}

func TestHandleRefusesUnknownFieldsWrongSocketsAndOversizedRequests(t *testing.T) {
	for _, tc := range []struct {
		name    string
		request func(h *harness) string
		want    string
	}{
		{
			name: "unknown field",
			request: func(h *harness) string {
				return fmt.Sprintf(`{"token":"session-token","argv":["stt","--socket",%q],"exec":"/bin/sh"}`+"\n", h.sttSocket(t, "stt-79-1700000000.sock"))
			},
			want: "not valid JSON",
		},
		{
			name: "no newline",
			request: func(h *harness) string {
				return fmt.Sprintf(`{"token":"session-token","argv":["stt","--socket",%q]}`, h.sttSocket(t, "stt-79-1700000000.sock"))
			},
			want: "newline",
		},
		{
			name: "oversized",
			request: func(*harness) string {
				return strings.Repeat("a", maxRequestBytes+16) + "\n"
			},
			want: "larger than",
		},
		{
			name: "a socket outside the stt directory",
			request: func(*harness) string {
				return `{"token":"session-token","argv":["stt","--socket","/tmp/other/stt-1-1.sock"]}` + "\n"
			},
			want: "not directly inside",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t, "session-token")
			resp, _ := h.do(t, tc.request(h))
			if resp.OK || !strings.Contains(resp.Error, tc.want) {
				t.Fatalf("response = %+v, want a refusal mentioning %q", resp, tc.want)
			}
			if h.launched != nil {
				t.Fatalf("a rejected request still launched %q", h.launched)
			}
		})
	}
}

// Two concurrent sessions share nothing: neither token nor socket directory
// authenticates a request in the other.
func TestConcurrentSessionsShareNoTokenAndNoSocket(t *testing.T) {
	first := newHarness(t, "first-token")
	second := newHarness(t, "second-token")
	if first.sttDir == second.sttDir {
		t.Fatal("two sessions were given the same stt directory")
	}

	for _, tc := range []struct {
		name     string
		to       *harness
		token    string
		sockFrom *harness
		want     string
	}{
		{"the other session's token", second, "first-token", first, "invalid session token"},
		{"the other session's socket", first, "first-token", second, "not directly inside"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request, err := json.Marshal(launchRequest{Token: tc.token, Argv: []string{"stt", "--socket", tc.sockFrom.sttSocket(t, "stt-77-1700000000.sock")}})
			if err != nil {
				t.Fatalf("encoding the request: %v", err)
			}
			resp, _ := tc.to.do(t, string(request)+"\n")
			if resp.OK || !strings.Contains(resp.Error, tc.want) {
				t.Fatalf("response = %+v, want a refusal mentioning %q", resp, tc.want)
			}
			if tc.to.launched != nil {
				t.Fatalf("a cross-session request still launched %q", tc.to.launched)
			}
		})
	}

	// Each session still serves its own request.
	for name, h := range map[string]*harness{"first": first, "second": second} {
		token := name + "-token"
		request, err := json.Marshal(launchRequest{Token: token, Argv: []string{"stt", "--socket", h.sttSocket(t, "stt-77-1700000000.sock")}})
		if err != nil {
			t.Fatalf("encoding the request: %v", err)
		}
		if resp, _ := h.do(t, string(request)+"\n"); !resp.OK {
			t.Fatalf("%s session refused its own request: %+v", name, resp)
		}
	}
}

func TestHandleReportsAFailedLaunch(t *testing.T) {
	h := newHarness(t, "session-token")
	h.srv.runOpen = func(context.Context, []string) (string, error) {
		return "LSApplicationCheckIn() failed", errors.New("exit status 1")
	}
	request, err := json.Marshal(launchRequest{Token: "session-token", Argv: []string{"stt", "--socket", h.sttSocket(t, "stt-80-1700000000.sock")}})
	if err != nil {
		t.Fatalf("encoding the request: %v", err)
	}
	resp, _ := h.do(t, string(request)+"\n")
	if resp.OK {
		t.Fatal("a failed launch was reported as ok")
	}
	if !strings.Contains(resp.Error, "LSApplicationCheckIn() failed") {
		t.Fatalf("response = %+v, want open's bounded stderr tail", resp)
	}
	if len(resp.Error) > maxReasonLen+1 {
		t.Fatalf("the refusal is %d bytes, want it bounded to %d", len(resp.Error), maxReasonLen)
	}
}

func TestBoundedBufferKeepsTheTail(t *testing.T) {
	buf := &boundedBuffer{limit: 8}
	buf.Write([]byte("1234"))
	buf.Write([]byte("5678abcd"))
	if got := buf.excerpt(); !strings.HasPrefix(got, "…") || !strings.HasSuffix(got, "5678abcd") {
		t.Fatalf("excerpt = %q, want the tail of what was written behind a dropped indicator", got)
	}
	if empty := (&boundedBuffer{limit: 8}).excerpt(); empty != "" {
		t.Fatalf("an empty buffer excerpted as %q", empty)
	}
}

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

// A bad --app is refused before anything is bound, so a misconfigured launch
// leaves no listener behind.
func TestRunRefusesAnUnpinnedApp(t *testing.T) {
	var stdout, stderr strings.Builder
	err := run([]string{"--app", "/Applications/" + appBundleName, "--info-file", filepath.Join(shortTempDir(t), "info.json")}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), "--app") {
		t.Fatalf("run with an outside-store app returned %v", err)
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

// readRequestLine must not wait forever on a client that connects and says
// nothing.
func TestReadRequestLineTimesOut(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	start := time.Now()
	if _, err := readRequestLine(server); err == nil {
		t.Fatal("readRequestLine accepted a request that was never written")
	}
	if elapsed := time.Since(start); elapsed > requestReadTimeout+2*time.Second {
		t.Fatalf("readRequestLine waited %s, want it bounded by %s", elapsed, requestReadTimeout)
	}
}

// storeFixture builds a pinned-bundle shape inside a throwaway store root and
// points storeRootPrefix at it for the duration of the test.
func storeFixture(t *testing.T) string {
	t.Helper()
	store := shortTempDir(t)
	app := filepath.Join(store, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin", appBundleName)
	if err := os.MkdirAll(app, 0o755); err != nil {
		t.Fatalf("creating the fixture bundle: %v", err)
	}
	if err := os.Chmod(app, 0o555); err != nil {
		t.Fatalf("making the fixture bundle read-only: %v", err)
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

var _ io.Writer = (*boundedBuffer)(nil)
var _ net.Conn = (*fakeConn)(nil)
