package main

import (
	"bytes"
	"context"
	"encoding/json"
	"log"
	"net"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// shortTempDir keeps a temporary directory's path short enough for a Unix
// socket address.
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

// fakeConn is one request/response exchange with no socket behind it, so
// handle() tests need no accept loop or connect(2).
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

// harness serves one request through a server with app launch and playback
// stubbed, capturing the argv, the invocation and the logs.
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

// pipe is one request served over a real duplex socket pair, so the client side
// stays open under the test's control while the helper watches it for a hang-up.
type pipe struct {
	client net.Conn
	sent   chan struct{}
	done   chan struct{}
}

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

var _ net.Conn = (*fakeConn)(nil)
