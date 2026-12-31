package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
)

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
