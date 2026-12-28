package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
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

// harness serves one request through a server whose app launch and playback
// are stubbed, capturing the argv the helper would have handed to /usr/bin/open,
// the invocation a playback would have run, and everything the helper logged.
type harness struct {
	srv      *server
	ctx      context.Context
	stop     context.CancelFunc
	sttDir   string
	launched []string
	plays    []ttsInvocation
	logs     bytes.Buffer
}

func newHarness(t *testing.T, token string) *harness {
	t.Helper()
	sttDir := shortTempDir(t)
	socketFixture(t, sttDir, "stt-77-1700000000.sock")
	validator, err := newSocketValidator(sttDir, uint32(os.Getuid()))
	if err != nil {
		t.Fatalf("newSocketValidator: %v", err)
	}
	ctx, stop := context.WithCancel(context.Background())
	t.Cleanup(stop)
	h := &harness{ctx: ctx, stop: stop, sttDir: sttDir}
	h.srv = newServer(ctx, "/nix/store/x/Picrophone.app", "/nix/store/x/picrophone", validator, token, log.New(&h.logs, "", 0))
	h.srv.runOpen = func(_ context.Context, argv []string) (string, error) {
		h.launched = argv
		return "", nil
	}
	h.srv.play = func(_ context.Context, inv ttsInvocation) error {
		h.plays = append(h.plays, inv)
		return nil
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

// pipe is one request served over a real duplex socket pair: the client side
// stays open, and under the test's control, for as long as the helper is
// watching it for a hang-up.
type pipe struct {
	client net.Conn
	sent   chan struct{}
	done   chan struct{}
}

// servePipe starts one request on a pipe and returns its client side.
func (h *harness) servePipe(t *testing.T, request string) *pipe {
	t.Helper()
	client, server := net.Pipe()
	p := &pipe{client: client, sent: make(chan struct{}), done: make(chan struct{})}
	go func() {
		h.srv.handle(server)
		close(p.done)
	}()
	go func() {
		defer close(p.sent)
		_, _ = client.Write([]byte(request))
	}()
	t.Cleanup(func() { client.Close() })
	return p
}

// readResponse reads one decoded answer, on a deadline so a helper that never
// answers fails the test instead of hanging it.
func readResponse(t *testing.T, conn net.Conn) (launchResponse, string) {
	t.Helper()
	if err := conn.SetReadDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatalf("setting a read deadline: %v", err)
	}
	var raw strings.Builder
	buf := make([]byte, 256)
	for !strings.Contains(raw.String(), "\n") {
		n, err := conn.Read(buf)
		if n > 0 {
			raw.Write(buf[:n])
		}
		if err != nil && !strings.Contains(raw.String(), "\n") {
			t.Fatalf("reading the answer %q: %v", raw.String(), err)
		}
	}
	line := raw.String()[:strings.Index(raw.String(), "\n")]
	var resp launchResponse
	if err := json.Unmarshal([]byte(line), &resp); err != nil {
		t.Fatalf("decoding the answer %q: %v", line, err)
	}
	return resp, raw.String()
}

// ttsLine renders one playback request in the shape the extension sends it.
func ttsLine(t *testing.T, token string, req ttsRequest) string {
	t.Helper()
	data, err := json.Marshal(launchRequest{Token: token, TTS: &req})
	if err != nil {
		t.Fatalf("encoding the request: %v", err)
	}
	return string(data) + "\n"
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

// ttsRate returns a pointer to v, the shape ttsRequest.Rate takes.
func ttsRate(v float64) *float64 { return &v }

func TestParseTTSRequestAcceptsAllowListedOptions(t *testing.T) {
	for _, tc := range []struct {
		name string
		req  ttsRequest
		want []string
	}{
		{
			name: "the text alone",
			req:  ttsRequest{Text: "the deployment finished at noon"},
			want: []string{"tts"},
		},
		{
			name: "every option",
			req:  ttsRequest{Text: "the deployment finished at noon", Engine: "av", Voice: "com.apple.voice.compact.en-US.Samantha"},
			want: []string{"tts", "--engine", "av", "--voice", "com.apple.voice.compact.en-US.Samantha"},
		},
		{
			name: "auto as the engine",
			req:  ttsRequest{Text: "hello", Engine: "auto"},
			want: []string{"tts", "--engine", "auto"},
		},
		{
			name: "a configured voice and rate",
			req:  ttsRequest{Text: "hello", Engine: "av", Voice: "Samantha", Rate: ttsRate(1.3)},
			want: []string{"tts", "--engine", "av", "--voice", "Samantha", "--rate", "0.65"},
		},
		{
			name: "a factor at each end of the window",
			req:  ttsRequest{Text: "hello", Engine: "av", Rate: ttsRate(ttsRateMin)},
			want: []string{"tts", "--engine", "av", "--rate", "0.25"},
		},
		{
			name: "the engine's own baseline",
			req:  ttsRequest{Text: "hello", Engine: "av", Rate: ttsRate(1)},
			want: []string{"tts", "--engine", "av", "--rate", "0.5"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			opts, err := parseTTSRequest(&tc.req)
			if err != nil {
				t.Fatalf("parseTTSRequest: %v", err)
			}
			if opts.text != tc.req.Text {
				t.Errorf("text = %q, want the request's own text", opts.text)
			}
			if got := strings.Join(opts.argv(), " "); got != strings.Join(tc.want, " ") {
				t.Errorf("argv = %q, want %q", opts.argv(), tc.want)
			}
		})
	}
}

func TestParseTTSRequestRejectsEverythingElse(t *testing.T) {
	for _, tc := range []struct {
		name string
		req  *ttsRequest
	}{
		{"no request", nil},
		{"empty text", &ttsRequest{Text: ""}},
		{"blank text", &ttsRequest{Text: " \n\t "}},
		{"text past the bound", &ttsRequest{Text: strings.Repeat("a", maxTTSBytes+1)}},
		{"a NUL byte in the text", &ttsRequest{Text: "hello\x00world"}},
		{"invalid UTF-8", &ttsRequest{Text: "hello\xff"}},
		{"an engine outside the list", &ttsRequest{Text: "hi", Engine: "open"}},
		{"an engine that is a command line", &ttsRequest{Text: "hi", Engine: "say --volume 0"}},
		{"an engine with a path", &ttsRequest{Text: "hi", Engine: "/bin/sh"}},
		{"a voice that is a path", &ttsRequest{Text: "hi", Voice: "../../bin/sh"}},
		{"a voice with punctuation", &ttsRequest{Text: "hi", Voice: "Samantha; rm -rf /"}},
		{"a voice past the bound", &ttsRequest{Text: "hi", Voice: strings.Repeat("v", 65)}},
		{"a rate below the window", &ttsRequest{Text: "hi", Rate: ttsRate(ttsRateMin - 0.01)}},
		{"a rate past the window", &ttsRequest{Text: "hi", Rate: ttsRate(ttsRateMax + 0.01)}},
		{"a negative rate", &ttsRequest{Text: "hi", Rate: ttsRate(-1)}},
		{"a zero rate", &ttsRequest{Text: "hi", Rate: ttsRate(0)}},
		{"a rate that is not a number", &ttsRequest{Text: "hi", Rate: ttsRate(math.NaN())}},
		{"an infinite rate", &ttsRequest{Text: "hi", Rate: ttsRate(math.Inf(1))}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := parseTTSRequest(tc.req); err == nil {
				t.Fatalf("parseTTSRequest(%+v) accepted an invalid playback request", tc.req)
			}
		})
	}
}

// The text is spoken through stdin only: no request can put it in the argv the
// helper builds, and the helper never runs an executable a request named.
func TestTTSArgvPinsTheSubcommandAndKeepsTheTextOffIt(t *testing.T) {
	if ttsBinaryName != "picrophone" {
		t.Fatalf("ttsBinaryName = %q, want the fixed picrophone CLI", ttsBinaryName)
	}
	const spoken = "a spoken secret"
	opts := ttsOptions{text: spoken, engine: "av", voice: "Vivian", rate: 1.3}
	argv := opts.argv()
	if len(argv) == 0 || argv[0] != "tts" {
		t.Fatalf("argv = %q, want the fixed tts subcommand first", argv)
	}
	if !strings.Contains(strings.Join(argv, " "), "--rate 0.65") {
		t.Fatalf("argv = %q, want the validated rate in the engine's own units on it", argv)
	}
	for _, arg := range argv {
		if strings.Contains(arg, spoken) {
			t.Fatalf("argv = %q carries the spoken text", argv)
		}
		if strings.ContainsAny(arg, "/\n\x00") {
			t.Fatalf("argv = %q carries a path or a control byte", argv)
		}
	}
}

// The one rate a request names is a multiple of each engine's own default, and
// the engines do not share a scale: av takes an absolute AVSpeechUtterance rate
// (clamped to 0..1), say takes whole words per minute, and qwen takes neither.
func TestTTSArgvSpeaksEachEngineAtItsOwnRate(t *testing.T) {
	for _, tc := range []struct {
		name   string
		engine string
		factor float64
		want   string
	}{
		{"the av default is an absolute 0.5", "av", 1, "0.5"},
		{"1.3x the av default is 0.65", "av", 1.3, "0.65"},
		{"half the av default is 0.25", "av", ttsRateMin, "0.25"},
		{"double the av default is the 1.0 ceiling macOS clamps to", "av", ttsRateMax, "1"},
		{"the say default is 175 words per minute", "say", 1, "175"},
		{"1.3x the say default rounds to a whole 228", "say", 1.3, "228"},
		{"half the say default rounds to a whole 88", "say", ttsRateMin, "88"},
		{"double the say default is 350 words per minute", "say", ttsRateMax, "350"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := nativeRate(tc.engine, tc.factor)
			if !ok || got != tc.want {
				t.Fatalf("nativeRate(%q, %g) = %q, %v; want %q, true", tc.engine, tc.factor, got, ok, tc.want)
			}
			argv := ttsOptions{text: "hello", engine: tc.engine, rate: tc.factor}.argv()
			if got := strings.Join(argv, " "); got != "tts --engine "+tc.engine+" --rate "+tc.want {
				t.Fatalf("argv = %q, want the translated rate on it", got)
			}
		})
	}

	// No engine scale to translate into means no --rate at all, rather than a
	// number in units the engine never defined.
	for _, tc := range []struct {
		name   string
		engine string
	}{
		{"qwen has no rate control", "qwen"},
		{"auto may resolve to an engine with none", "auto"},
		{"an unpinned engine may resolve to one", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got, ok := nativeRate(tc.engine, 1.3); ok {
				t.Fatalf("nativeRate(%q, 1.3) = %q, true; want no rate", tc.engine, got)
			}
			argv := ttsOptions{text: "hello", engine: tc.engine, rate: 1.3}.argv()
			for _, arg := range argv {
				if arg == "--rate" {
					t.Fatalf("argv = %q carries a rate the engine has no scale for", argv)
				}
			}
		})
	}

	t.Run("no rate at all builds none", func(t *testing.T) {
		if got := strings.Join(ttsOptions{text: "hello", engine: "av"}.argv(), " "); got != "tts --engine av" {
			t.Fatalf("argv = %q, want no rate", got)
		}
	})
}

func TestTTSTimeoutScalesWithTheTextAndStaysBounded(t *testing.T) {
	if got := ttsPlaybackTimeout(1); got != ttsPlaybackMin {
		t.Errorf("ttsPlaybackTimeout(1) = %s, want the floor %s", got, ttsPlaybackMin)
	}
	if got := ttsPlaybackTimeout(400); got != 100*time.Second {
		t.Errorf("ttsPlaybackTimeout(400) = %s, want 100s", got)
	}
	if got := ttsPlaybackTimeout(maxTTSBytes); got != ttsPlaybackMax {
		t.Errorf("ttsPlaybackTimeout(maxTTSBytes) = %s, want the ceiling %s", got, ttsPlaybackMax)
	}
}

func TestValidateTTSBinaryPinsTheStoreBinary(t *testing.T) {
	store := shortTempDir(t)
	binDir := filepath.Join(store, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatalf("creating the fixture bin directory: %v", err)
	}
	binary := filepath.Join(binDir, ttsBinaryName)
	if err := os.WriteFile(binary, []byte("#!/bin/sh\n"), 0o555); err != nil {
		t.Fatalf("creating the fixture binary: %v", err)
	}
	realStore, err := filepath.EvalSymlinks(store)
	if err != nil {
		t.Fatalf("resolving the fixture store: %v", err)
	}
	realBinary := filepath.Join(realStore, "abc-pi-extra-extensions", "node_modules", "picrophone-darwin", "bin", ttsBinaryName)
	got, err := validateTTSBinary(binary, store)
	if err != nil {
		t.Fatalf("validateTTSBinary(%q): %v", binary, err)
	}
	if got != realBinary {
		t.Errorf("validateTTSBinary = %q, want the resolved %q", got, realBinary)
	}

	// Each refusal names the binary, so each fixture sits in its own directory.
	fixture := func(t *testing.T, dir string, perm os.FileMode) string {
		t.Helper()
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("creating %s: %v", dir, err)
		}
		path := filepath.Join(dir, ttsBinaryName)
		if err := os.WriteFile(path, []byte("#!/bin/sh\n"), perm); err != nil {
			t.Fatalf("creating %s: %v", path, err)
		}
		// Explicit, because the process umask clears write bits on create.
		if err := os.Chmod(path, perm); err != nil {
			t.Fatalf("setting %s's mode: %v", path, err)
		}
		return path
	}

	// A directory where the binary should be is not the binary either.
	directoryCase := filepath.Join(binDir, "directory", ttsBinaryName)
	if err := os.MkdirAll(directoryCase, 0o755); err != nil {
		t.Fatalf("creating the directory fixture: %v", err)
	}
	outside := fixture(t, shortTempDir(t), 0o555)
	notExecutable := fixture(t, filepath.Join(binDir, "not-executable"), 0o644)
	groupWritable := fixture(t, filepath.Join(binDir, "group-writable"), 0o575)

	for _, tc := range []struct {
		name string
		path string
	}{
		{"empty", ""},
		{"relative", ttsBinaryName},
		{"outside the store", outside},
		{"a directory", directoryCase},
		{"absent", filepath.Join(binDir, "absent", ttsBinaryName)},
		{"not executable", notExecutable},
		{"group writable", groupWritable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := validateTTSBinary(tc.path, store); err == nil {
				t.Fatalf("validateTTSBinary(%q) accepted an unpinned binary", tc.path)
			}
		})
	}
}

// gatePlay installs a playback that blocks until its context is cancelled, and
// reports the cause that cancelled it.
func (h *harness) gatePlay(t *testing.T) (<-chan struct{}, <-chan error) {
	t.Helper()
	started := make(chan struct{})
	causes := make(chan error, 1)
	var once sync.Once
	h.srv.play = func(ctx context.Context, _ ttsInvocation) error {
		once.Do(func() { close(started) })
		<-ctx.Done()
		causes <- context.Cause(ctx)
		return ctx.Err()
	}
	return started, causes
}

// waitFor returns the next value on ch, or fails the test.
func waitFor[T any](t *testing.T, ch <-chan T, what string) T {
	t.Helper()
	select {
	case value := <-ch:
		return value
	case <-time.After(10 * time.Second):
		t.Fatalf("timed out waiting for %s", what)
	}
	var zero T
	return zero
}

// One playback runs the pinned binary with the request's options, keeps the
// connection open until the audio has played, and answers only then.
func TestHandleTTSPlaysThroughThePinnedBinary(t *testing.T) {
	h := newHarness(t, "session-token")
	const spoken = "the deployment finished at noon"
	started := make(chan ttsInvocation, 1)
	release := make(chan struct{})
	h.srv.play = func(ctx context.Context, inv ttsInvocation) error {
		started <- inv
		select {
		case <-release:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}

	p := h.servePipe(t, ttsLine(t, "session-token", ttsRequest{Text: spoken, Engine: "av", Voice: "Samantha", Rate: ttsRate(1.3)}))
	inv := waitFor(t, started, "the playback to start")
	if inv.binary != h.srv.ttsBin {
		t.Fatalf("playback binary = %q, want the pinned %q", inv.binary, h.srv.ttsBin)
	}
	if got := strings.Join(inv.argv, " "); got != "tts --engine av --voice Samantha --rate 0.65" {
		t.Fatalf("playback argv = %q, want the fixed tts command line with the factor translated", got)
	}
	if inv.text != spoken {
		t.Fatalf("playback text = %q, want the request's text on stdin", inv.text)
	}

	// Nothing is answered while the audio is still playing.
	if err := p.client.SetReadDeadline(time.Now().Add(150 * time.Millisecond)); err != nil {
		t.Fatalf("setting a read deadline: %v", err)
	}
	if _, err := p.client.Read(make([]byte, 64)); err == nil {
		t.Fatal("the helper answered before the playback finished")
	}

	close(release)
	resp, raw := readResponse(t, p.client)
	if !resp.OK || resp.Error != "" {
		t.Fatalf("response = %+v, want the playback to have been accepted", resp)
	}
	if strings.Contains(raw, spoken) {
		t.Fatalf("the answer carries the spoken text: %q", raw)
	}
	if logs := h.logs.String(); strings.Contains(logs, spoken) {
		t.Fatalf("the log carries the spoken text: %q", logs)
	}
	waitFor(t, p.done, "the request to finish")
}

// A rate the named engine cannot take is dropped, and the log says so: a
// playback must never read as having used a rate it could not.
func TestHandleTTSDropsARateTheEngineHasNoScaleFor(t *testing.T) {
	for _, engine := range []string{"qwen", "auto", ""} {
		t.Run(engineName(engine), func(t *testing.T) {
			h := newHarness(t, "session-token")
			started := make(chan ttsInvocation, 1)
			h.srv.play = func(_ context.Context, inv ttsInvocation) error {
				started <- inv
				return nil
			}

			p := h.servePipe(t, ttsLine(t, "session-token", ttsRequest{Text: "hi", Engine: engine, Rate: ttsRate(1.3)}))
			inv := waitFor(t, started, "the playback to start")
			for _, arg := range inv.argv {
				if arg == "--rate" {
					t.Fatalf("playback argv = %q carries a rate the engine has no scale for", inv.argv)
				}
			}

			resp, _ := readResponse(t, p.client)
			if !resp.OK {
				t.Fatalf("response = %+v, want the playback to have been accepted", resp)
			}
			waitFor(t, p.done, "the request to finish")

			logs := h.logs.String()
			if !strings.Contains(logs, "the "+engineName(engine)+" engine has no speaking rate") {
				t.Fatalf("log = %q, want the dropped rate named", logs)
			}
		})
	}
}

func TestHandleTTSRefusesBadRequests(t *testing.T) {
	for _, tc := range []struct {
		name    string
		request func(h *harness) string
		want    string
	}{
		{
			name:    "a bad token",
			request: func(*harness) string { return ttsLine(t, "wrong", ttsRequest{Text: "hi"}) },
			want:    "invalid session token",
		},
		{
			name: "both a launch and a playback",
			request: func(h *harness) string {
				data, err := json.Marshal(launchRequest{
					Token: "session-token",
					Argv:  []string{"stt", "--socket", h.sttSocket(t, "stt-81-1700000000.sock")},
					TTS:   &ttsRequest{Text: "hi"},
				})
				if err != nil {
					t.Fatalf("encoding the request: %v", err)
				}
				return string(data) + "\n"
			},
			want: "both",
		},
		{
			name:    "neither a launch nor a playback",
			request: func(*harness) string { return `{"token":"session-token"}` + "\n" },
			want:    "neither",
		},
		{
			name: "an unknown field",
			request: func(*harness) string {
				return `{"token":"session-token","tts":{"text":"hi"},"exec":"/bin/sh"}` + "\n"
			},
			want: "not valid JSON",
		},
		{
			name:    "blank text",
			request: func(*harness) string { return ttsLine(t, "session-token", ttsRequest{Text: "  \n\t "}) },
			want:    "no text",
		},
		{
			name:    "an engine outside the list",
			request: func(*harness) string { return ttsLine(t, "session-token", ttsRequest{Text: "hi", Engine: "open"}) },
			want:    "not one of",
		},
		{
			name:    "a voice that is a path",
			request: func(*harness) string { return ttsLine(t, "session-token", ttsRequest{Text: "hi", Voice: "/bin/sh"}) },
			want:    "voice",
		},
		{
			name: "a rate outside the window",
			request: func(*harness) string {
				return ttsLine(t, "session-token", ttsRequest{Text: "hi", Rate: ttsRate(ttsRateMax + 0.5)})
			},
			want: "rate",
		},
		{
			name: "text past the bound",
			request: func(*harness) string {
				return ttsLine(t, "session-token", ttsRequest{Text: strings.Repeat("a", maxTTSBytes+1)})
			},
			want: "at most",
		},
		{
			name:    "a request line past the bound",
			request: func(*harness) string { return strings.Repeat("a", maxRequestBytes+16) + "\n" },
			want:    "larger than",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t, "session-token")
			resp, _ := h.do(t, tc.request(h))
			if resp.OK || !strings.Contains(resp.Error, tc.want) {
				t.Fatalf("response = %+v, want a refusal mentioning %q", resp, tc.want)
			}
			if len(h.plays) != 0 {
				t.Fatalf("a rejected playback still ran %+v", h.plays)
			}
			if h.launched != nil {
				t.Fatalf("a rejected playback still launched %q", h.launched)
			}
		})
	}
}

// A client that hangs up is barge-in: the host process behind the playback is
// cancelled with it.
func TestHandleTTSCancelsOnClientDisconnect(t *testing.T) {
	h := newHarness(t, "session-token")
	const spoken = "a spoken secret"
	started, causes := h.gatePlay(t)
	p := h.servePipe(t, ttsLine(t, "session-token", ttsRequest{Text: spoken}))
	waitFor(t, started, "the playback to start")
	if err := p.client.Close(); err != nil {
		t.Fatalf("closing the client side: %v", err)
	}
	if cause := waitFor(t, causes, "the playback to be cancelled"); !errors.Is(cause, errClientGone) {
		t.Fatalf("cause = %v, want the client-gone cause", cause)
	}
	waitFor(t, p.done, "the request to finish")
	if logs := h.logs.String(); strings.Contains(logs, spoken) {
		t.Fatalf("the log carries the spoken text: %q", logs)
	}
}

func TestHandleTTSTimesOut(t *testing.T) {
	h := newHarness(t, "session-token")
	h.srv.ttsTimeout = func(int) time.Duration { return 30 * time.Millisecond }
	_, causes := h.gatePlay(t)
	p := h.servePipe(t, ttsLine(t, "session-token", ttsRequest{Text: "hi"}))
	if cause := waitFor(t, causes, "the playback to time out"); !errors.Is(cause, errPlaybackTimeout) {
		t.Fatalf("cause = %v, want the timeout cause", cause)
	}
	resp, _ := readResponse(t, p.client)
	if resp.OK || !strings.Contains(resp.Error, "did not finish") {
		t.Fatalf("response = %+v, want a timeout refusal", resp)
	}
}

// A helper shutting down takes the playback with it instead of leaving a synth
// running on the host.
func TestHandleTTSCancelsOnSessionShutdown(t *testing.T) {
	h := newHarness(t, "session-token")
	started, causes := h.gatePlay(t)
	p := h.servePipe(t, ttsLine(t, "session-token", ttsRequest{Text: "hi"}))
	waitFor(t, started, "the playback to start")
	h.stop()
	if cause := waitFor(t, causes, "the playback to be cancelled"); !errors.Is(cause, context.Canceled) {
		t.Fatalf("cause = %v, want the session's own cancellation", cause)
	}
	resp, _ := readResponse(t, p.client)
	if resp.OK || !strings.Contains(resp.Error, "shutting down") {
		t.Fatalf("response = %+v, want a shutdown refusal", resp)
	}
}

func TestHandleTTSReportsAFailedPlayback(t *testing.T) {
	h := newHarness(t, "session-token")
	const spoken = "the deployment finished at noon"
	h.srv.play = func(context.Context, ttsInvocation) error { return errors.New("exit status 3") }
	p := h.servePipe(t, ttsLine(t, "session-token", ttsRequest{Text: spoken}))
	resp, raw := readResponse(t, p.client)
	if resp.OK || !strings.Contains(resp.Error, "exit status 3") {
		t.Fatalf("response = %+v, want the fixed binary's own status", resp)
	}
	if strings.Contains(raw, spoken) || strings.Contains(h.logs.String(), spoken) {
		t.Fatalf("the failure carries the spoken text: %q / %q", raw, h.logs.String())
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

// A pinned app without its sibling picrophone CLI stops startup: the playback
// binary is never taken from anywhere else, and never from a request.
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

// readRequestLine must not wait forever on a client that connects and says
// nothing.
func TestReadRequestLineTimesOut(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	start := time.Now()
	if _, err := readRequestLine(server, maxRequestBytes); err == nil {
		t.Fatal("readRequestLine accepted a request that was never written")
	}
	if elapsed := time.Since(start); elapsed > requestReadTimeout+2*time.Second {
		t.Fatalf("readRequestLine waited %s, want it bounded by %s", elapsed, requestReadTimeout)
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

var _ io.Writer = (*boundedBuffer)(nil)
var _ net.Conn = (*fakeConn)(nil)
