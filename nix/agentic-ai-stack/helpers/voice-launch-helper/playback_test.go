package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync"
	"testing"
	"time"
)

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

// One playback keeps the connection open until the audio has played.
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

// A rate the named engine cannot take is dropped and logged.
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

// A client hang-up is barge-in: the playback is cancelled with it.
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

// A shutdown takes the playback with it instead of leaving a synth running.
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

var _ io.Writer = (*boundedBuffer)(nil)
