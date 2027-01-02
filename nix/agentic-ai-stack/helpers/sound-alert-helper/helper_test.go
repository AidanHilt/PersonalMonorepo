package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"net"
	"slices"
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
	played := make([]string, 0, len(alertSounds))
	srv := newServer(context.Background(), "/fixed/binary", alertSounds, "session-token", log.New(&bytes.Buffer{}, "", 0))
	srv.play = func(_ context.Context, binary string, sounds []string) error {
		for _, sound := range sounds {
			played = append(played, binary+"|"+sound)
		}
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

func TestHandlePlaysTheFixedSequenceForTheSessionToken(t *testing.T) {
	srv, conn, played := harness(`{"token":"session-token"}` + "\n")
	srv.handle(conn)

	wanted := []string{
		"/fixed/binary|/System/Library/Sounds/Ping.aiff",
		"/fixed/binary|/System/Library/Sounds/Submarine.aiff",
		"/fixed/binary|/System/Library/Sounds/Submarine.aiff",
	}
	if !slices.Equal(*played, wanted) {
		t.Fatalf("the authorized request played %q, not the helper's fixed sequence %q", *played, wanted)
	}
	answer := conn.answer(t)
	if !answer.OK || answer.Error != "" {
		t.Fatalf("the authorized request was answered with %+v", answer)
	}
}

func TestHandleReportsAPlaybackFailure(t *testing.T) {
	srv, conn, played := harness(`{"token":"session-token"}` + "\n")
	calls := 0
	srv.play = func(_ context.Context, _ string, _ []string) error {
		calls++
		return errors.New("/usr/bin/afplay /System/Library/Sounds/Ping.aiff exited with status 1")
	}
	srv.handle(conn)

	answer := conn.answer(t)
	if answer.OK || !strings.Contains(answer.Error, "status 1") {
		t.Fatalf("the playback failure was answered with %+v", answer)
	}
	if calls != 1 {
		t.Fatalf("a failed playback was attempted %d times", calls)
	}
	if len(*played) != 0 {
		t.Fatalf("a failed playback still reached the fixed sequence")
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

func TestPlayAlertRunsTheFixedSequenceInOrder(t *testing.T) {
	real := runPlaybackCommand
	t.Cleanup(func() { runPlaybackCommand = real })

	var ran [][]string
	runPlaybackCommand = func(_ context.Context, binary string, got []string) (string, error) {
		if binary != "/fixed/binary" {
			t.Fatalf("the playback ran %q, the binary is fixed", binary)
		}
		ran = append(ran, got)
		return "", nil
	}

	if err := playAlert(context.Background(), "/fixed/binary", alertSounds); err != nil {
		t.Fatalf("playing the fixed alert failed: %v", err)
	}
	if len(ran) != len(alertSounds) {
		t.Fatalf("the playback ran %d times, the fixed sequence carries %d sounds", len(ran), len(alertSounds))
	}
	for i, got := range ran {
		if len(got) != 1 || got[0] != alertSounds[i] {
			t.Fatalf("playback %d is %q, it must carry %q and nothing else", i, got, alertSounds[i])
		}
	}
}

func TestPlayAlertStopsAtTheFirstFailedSound(t *testing.T) {
	real := runPlaybackCommand
	t.Cleanup(func() { runPlaybackCommand = real })

	for failAt := 0; failAt < 2; failAt++ {
		failed := alertSounds[failAt]
		attempted := 0
		runPlaybackCommand = func(_ context.Context, _ string, got []string) (string, error) {
			attempted++
			if got[0] == failed {
				return "AudioQueueStart failed", errors.New("exit status 1")
			}
			return "", nil
		}

		err := playAlert(context.Background(), "/fixed/binary", alertSounds)
		runPlaybackCommand = real
		if err == nil {
			t.Fatalf("a failure on sound %d was reported as success", failAt)
		}
		if !strings.Contains(err.Error(), failed) {
			t.Fatalf("a failure on sound %d was reported as %q, which does not name it", failAt, err)
		}
		if attempted != failAt+1 {
			t.Fatalf("a failure on sound %d ran %d playbacks, the sequence must stop there", failAt, attempted)
		}
	}
}

func TestPlayAlertReportsASpawnFailure(t *testing.T) {
	real := runPlaybackCommand
	t.Cleanup(func() { runPlaybackCommand = real })

	runPlaybackCommand = func(context.Context, string, []string) (string, error) {
		return "AudioQueueStart failed", errors.New("exit status 1")
	}
	if err := playAlert(context.Background(), "/fixed/binary", alertSounds); err == nil || !strings.Contains(err.Error(), "could not run") {
		t.Fatalf("a failed playback was reported as %v", err)
	}
}

func TestDescribeExitNamesTheFailure(t *testing.T) {
	if got := describeExit(errors.New("boom")); !strings.Contains(got, "boom") {
		t.Fatalf("a spawn failure was described as %q", got)
	}
}
