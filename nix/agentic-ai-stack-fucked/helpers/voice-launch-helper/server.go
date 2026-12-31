package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os/exec"
	"strings"
	"sync"
	"time"
)

const (
	requestReadTimeout   = 5 * time.Second
	responseWriteTimeout = 5 * time.Second
	openTimeout          = 20 * time.Second
	stderrTailLimit      = 2048
)

type server struct {
	// ctx is the helper's own lifetime: a shutdown cancels every playback.
	ctx       context.Context
	app       string
	ttsBin    string
	validator *socketValidator
	token     string
	logger    *log.Logger
	// runOpen is the test seam for launching the app.
	runOpen func(ctx context.Context, argv []string) (string, error)
	// play is the test seam for a playback.
	play func(ctx context.Context, inv ttsInvocation) error
	// ttsTimeout is the test seam for a playback's bound.
	ttsTimeout func(textBytes int) time.Duration
	// wg tracks the requests in flight, so a shutdown can wait for them.
	wg sync.WaitGroup
}

func newServer(ctx context.Context, app, ttsBin string, validator *socketValidator, token string, logger *log.Logger) *server {
	if ctx == nil {
		ctx = context.Background()
	}
	return &server{ctx: ctx, app: app, ttsBin: ttsBin, validator: validator, token: token, logger: logger}
}

func (s *server) handle(conn net.Conn) {
	defer conn.Close()

	line, err := readRequestLine(conn, maxRequestBytes)
	if err != nil {
		s.logf("rejected a request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}
	var req launchRequest
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&req); err != nil {
		s.logf("rejected a malformed request: %v", err)
		s.respond(conn, launchResponse{Error: "the request is not valid JSON: " + err.Error()})
		return
	}
	// Never log the request's token, and never let a mismatch reveal how much
	// of it matched.
	if subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.token)) != 1 {
		s.logf("rejected a request with an invalid session token")
		s.respond(conn, launchResponse{Error: "invalid session token"})
		return
	}

	switch {
	case req.TTS != nil && req.Argv != nil:
		s.logf("rejected a request that asks for both a launch and a playback")
		s.respond(conn, launchResponse{Error: "the request carries both a launch and a tts playback"})
	case req.TTS != nil:
		s.handleTTS(conn, req.TTS)
	case req.Argv != nil:
		s.handleStt(conn, line, req.Argv)
	default:
		s.logf("rejected a request that asks for neither a launch nor a playback")
		s.respond(conn, launchResponse{Error: "the request carries neither a launch nor a tts playback"})
	}
}

// handleStt serves the launch half: one validated Picrophone.app launch, whose
// answer reports whether the app was handed to Launch Services.
func (s *server) handleStt(conn net.Conn, line []byte, args []string) {
	if len(line) > maxSttRequestBytes {
		s.logf("rejected a launch request: larger than %d bytes", maxSttRequestBytes)
		s.respond(conn, launchResponse{Error: fmt.Sprintf("the launch request is larger than %d bytes", maxSttRequestBytes)})
		return
	}
	opts, err := parseSttArgv(args)
	if err != nil {
		s.logf("rejected a launch request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}
	socketPath, err := s.validator.validate(opts.socket)
	if err != nil {
		s.logf("rejected a launch request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}

	argv := opts.openArgv(s.app, socketPath)
	tail, err := s.launch(context.Background(), argv)
	if err != nil {
		reason := "could not run " + openBinary + ": " + err.Error()
		if tail != "" {
			reason += ": " + tail
		}
		s.logf("launching Picrophone.app for %s failed: %s", socketPath, truncate(reason))
		s.respond(conn, launchResponse{Error: reason})
		return
	}
	s.logf("launched Picrophone.app for %s", socketPath)
	s.respond(conn, launchResponse{OK: true})
}

// handleTTS serves the playback half: one authenticated, bounded request whose
// connection stays open until the audio has played, so its answer carries the
// real outcome. A client that hangs up, the request's own bound and a helper
// shutdown each cancel the playback and the process group behind it.
func (s *server) handleTTS(conn net.Conn, req *ttsRequest) {
	opts, err := parseTTSRequest(req)
	if err != nil {
		s.logf("rejected a tts request: %v", err)
		s.respond(conn, launchResponse{Error: err.Error()})
		return
	}

	ctx, cancel := context.WithCancelCause(s.ctx)
	defer cancel(errPlaybackSettled)
	expire := time.AfterFunc(s.ttsBound(len(opts.text)), func() { cancel(errPlaybackTimeout) })
	defer expire.Stop()

	// The request's own read deadline has to go: a read that expires during the
	// watch below would look like a client hang-up. The watch lasts as long as
	// the audio does.
	if err := conn.SetReadDeadline(time.Time{}); err != nil {
		s.logf("error clearing the read deadline: %v", err)
	}

	// Nothing may follow the request line, so any read result at all is the
	// client's side closing: a barge-in, an explicit stop or a dead client.
	go func() {
		buf := make([]byte, 1)
		for {
			if _, err := conn.Read(buf); err != nil {
				cancel(errClientGone)
				return
			}
		}
	}()

	s.logf("playing %d bytes of speech through the pinned %s binary", len(opts.text), ttsBinaryName)
	if opts.rate > 0 {
		if _, ok := nativeRate(opts.engine, opts.rate); !ok {
			// The rate has nowhere to go, and saying so is what keeps this from
			// reading as a rate the playback actually used.
			s.logf("the %s engine has no speaking rate; leaving it at its own default", engineName(opts.engine))
		}
	}
	if err := s.startPlayback(ctx, opts); err != nil {
		reason := ttsFailureReason(context.Cause(ctx), err)
		s.logf("playback failed: %s", truncate(reason))
		s.respond(conn, launchResponse{Error: reason})
		return
	}
	s.logf("playback finished")
	s.respond(conn, launchResponse{OK: true})
}

// wait blocks until every accepted request has finished, or the bound expires.
func (s *server) wait(bound time.Duration) {
	done := make(chan struct{})
	go func() {
		s.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(bound):
	}
}

func (s *server) launch(ctx context.Context, argv []string) (string, error) {
	if s.runOpen != nil {
		return s.runOpen(ctx, argv)
	}
	return runOpen(ctx, argv)
}

func (s *server) respond(conn net.Conn, body launchResponse) {
	body.Error = truncate(body.Error)
	if err := conn.SetWriteDeadline(time.Now().Add(responseWriteTimeout)); err != nil {
		s.logf("error setting a write deadline: %v", err)
		return
	}
	if err := json.NewEncoder(conn).Encode(body); err != nil {
		s.logf("error writing the response: %v", err)
	}
}

func (s *server) logf(format string, args ...any) {
	if s.logger != nil {
		s.logger.Printf(format, args...)
	}
}

// readRequestLine reads one newline-terminated request, bounded by limit, and
// nothing after it.
func readRequestLine(conn net.Conn, limit int) ([]byte, error) {
	if err := conn.SetReadDeadline(time.Now().Add(requestReadTimeout)); err != nil {
		return nil, fmt.Errorf("setting a read deadline: %w", err)
	}
	reader := bufio.NewReaderSize(io.LimitReader(conn, int64(limit)+1), limit+1)
	line, err := reader.ReadBytes('\n')
	if len(line) > limit {
		return nil, fmt.Errorf("the launch request is larger than %d bytes", limit)
	}
	if err != nil {
		if errors.Is(err, io.EOF) {
			return nil, errors.New("the launch request is not newline-terminated")
		}
		return nil, fmt.Errorf("reading the launch request: %w", err)
	}
	return line, nil
}

// runOpen runs the fixed open(1) with an argv this helper built, and returns
// a bounded tail of its stderr, where Launch Services states its reason.
func runOpen(ctx context.Context, argv []string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, openTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, openBinary, argv...)
	stderr := &boundedBuffer{limit: stderrTailLimit}
	cmd.Stderr = stderr
	err := cmd.Run()
	return stderr.excerpt(), err
}

type boundedBuffer struct {
	kept    []byte
	dropped bool
	limit   int
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	b.kept = append(b.kept, p...)
	if over := len(b.kept) - b.limit; over > 0 {
		b.kept = b.kept[over:]
		b.dropped = true
	}
	return len(p), nil
}

func (b *boundedBuffer) excerpt() string {
	flat := strings.Join(strings.Fields(string(b.kept)), " ")
	if flat == "" {
		return ""
	}
	if len(flat) > maxReasonLen {
		flat = flat[len(flat)-maxReasonLen:]
	}
	if b.dropped {
		return "…" + flat
	}
	return flat
}
