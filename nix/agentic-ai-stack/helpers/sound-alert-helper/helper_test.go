package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"net"
	"strings"
	"testing"
	"time"
)

type fakeAddr struct{}

func (fakeAddr) Network() string { return "fake" }
func (fakeAddr) String() string  { return "fake" }

type fakeConn struct {
	in     *bytes.Reader
	out    bytes.Buffer
	closed bool
}

func (c *fakeConn) Read(p []byte) (int, error)  { return c.in.Read(p) }
func (c *fakeConn) Write(p []byte) (int, error) { return c.out.Write(p) }
func (c *fakeConn) Close() error                { c.closed = true; return nil }
func (c *fakeConn) LocalAddr() net.Addr         { return fakeAddr{} }
func (c *fakeConn) RemoteAddr() net.Addr        { return fakeAddr{} }
func (c *fakeConn) SetDeadline(time.Time) error { return nil }
func (c *fakeConn) SetReadDeadline(time.Time) error {
	return nil
}
func (c *fakeConn) SetWriteDeadline(time.Time) error { return nil }

func (c *fakeConn) answer(t *testing.T) alertResponse {
	t.Helper()
	var body alertResponse
	line := strings.SplitN(c.out.String(), "\n", 2)[0]
	if err := json.Unmarshal([]byte(line), &body); err != nil {
		t.Fatalf("the helper answered %q, which is not one JSON line: %v", c.out.String(), err)
	}
	return body
}

func harness(line string) (*server, *fakeConn, *[]string) {
	played := make([]string, 0, 1)
	srv := newServer(context.Background(), "/fixed/binary", "/fixed/sound.aiff", "session-token", log.New(&bytes.Buffer{}, "", 0))
	srv.play = func(_ context.Context, binary, sound string) error {
		played = append(played, binary+"|"+sound)
		return nil
	}
	conn := &fakeConn{in: bytes.NewReader([]byte(line))}
	return srv, conn, &played
}

func TestDecodeRequestAcceptsOnlyTheFixedRequest(t *testing.T) {
	req, err := decodeRequest([]byte("{\"token\":\"session-token\"}\n"))
	if err != nil {
		t.Fatalf("the fixed request was rejected: %v", err)
	}
	if req.Token != "session-token" {
		t.Fatalf("the decoded token is %q", req.Token)
	}

	for name, line := range map[string]string{
		"a filename":   `{"token":"t","file":"Basic/bell.wav"}`,
		"a command":    `{"token":"t","argv":["afplay","x.aiff"]}`,
		"text":         `{"token":"t","text":"hi"}`,
		"no token":     `{}`,
		"not json":     `token`,
		"longer token": `{"token":"` + strings.Repeat("a", 129) + `"}`,
	} {
		if _, err := decodeRequest([]byte(line)); err == nil {
			t.Fatalf("%s was accepted, only the fixed alert request may be", name)
		}
	}
}

func TestHandleRejectsAMalformedOrUnauthorizedRequestWithoutPlaying(t *testing.T) {
	cases := map[string]string{
		"an invalid token":    `{"token":"wrong"}` + "\n",
		"an unknown field":    `{"token":"session-token","file":"x.wav"}` + "\n",
		"no trailing newline": `{"token":"session-token"}`,
	}
	for name, line := range cases {
		srv, conn, played := harness(line)
		srv.handle(conn)
		if len(*played) != 0 {
			t.Fatalf("%s played the fixed sound", name)
		}
		answer := conn.answer(t)
		if answer.OK || answer.Error == "" {
			t.Fatalf("%s was answered with %+v, which claims success", name, answer)
		}
		if strings.Contains(conn.out.String(), "wrong") {
			t.Fatalf("%s echoed the request token back", name)
		}
		if !conn.closed {
			t.Fatalf("%s left the connection open", name)
		}
	}
}

func TestHandlePlaysTheFixedSoundForTheSessionToken(t *testing.T) {
	srv, conn, played := harness(`{"token":"session-token"}` + "\n")
	srv.handle(conn)

	if len(*played) != 1 {
		t.Fatalf("the authorized request played %d times", len(*played))
	}
	if (*played)[0] != "/fixed/binary|/fixed/sound.aiff" {
		t.Fatalf("the authorized request played %q, not the helper's fixed pair", (*played)[0])
	}
	answer := conn.answer(t)
	if !answer.OK || answer.Error != "" {
		t.Fatalf("the authorized request was answered with %+v", answer)
	}
}

func TestHandleReportsAPlaybackFailure(t *testing.T) {
	srv, conn, _ := harness(`{"token":"session-token"}` + "\n")
	srv.play = func(_ context.Context, _, _ string) error {
		return errors.New("/usr/bin/afplay exited with status 1")
	}
	srv.handle(conn)

	answer := conn.answer(t)
	if answer.OK || !strings.Contains(answer.Error, "status 1") {
		t.Fatalf("the playback failure was answered with %+v", answer)
	}
}

func TestReadRequestLineBoundsTheRequest(t *testing.T) {
	conn := &fakeConn{in: bytes.NewReader(bytes.Repeat([]byte("x"), maxRequestBytes+2))}
	if _, err := readRequestLine(conn, maxRequestBytes); err == nil {
		t.Fatal("an oversized request was read to completion")
	} else if !strings.Contains(err.Error(), "larger than") {
		t.Fatalf("the oversized request was reported as %v", err)
	}
}

func TestPlayAlertRunsTheFixedSoundAndReportsFailure(t *testing.T) {
	real := runPlaybackCommand
	t.Cleanup(func() { runPlaybackCommand = real })

	var argv []string
	runPlaybackCommand = func(_ context.Context, binary string, got []string) (string, error) {
		argv = got
		return "", nil
	}

	if err := playAlert(context.Background(), "/fixed/binary", "/fixed/sound.aiff"); err != nil {
		t.Fatalf("playing the fixed alert failed: %v", err)
	}
	if len(argv) != 1 || argv[0] != "/fixed/sound.aiff" {
		t.Fatalf("the playback argv is %q, it must carry the fixed sound and nothing else", argv)
	}

	runPlaybackCommand = func(context.Context, string, []string) (string, error) {
		return "AudioQueueStart failed", errors.New("exit status 1")
	}
	err := playAlert(context.Background(), "/fixed/binary", "/fixed/sound.aiff")
	if err == nil || !strings.Contains(err.Error(), "could not run") {
		t.Fatalf("a failed playback was reported as %v", err)
	}
}

func TestDescribeExitNamesTheFailure(t *testing.T) {
	if got := describeExit(errors.New("boom")); !strings.Contains(got, "boom") {
		t.Fatalf("a spawn failure was described as %q", got)
	}
}
