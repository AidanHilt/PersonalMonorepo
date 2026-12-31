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
	ctx        context.Context
	app        string
	ttsBin     string
	validator  *socketValidator
	token      string
	logger     *log.Logger
	runOpen    func(ctx context.Context, argv []string) (string, error)
	play       func(ctx context.Context, inv ttsInvocation) error
	ttsTimeout func(textBytes int) time.Duration
	wg         sync.WaitGroup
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

	if err := conn.SetReadDeadline(time.Time{}); err != nil {
		s.logf("error clearing the read deadline: %v", err)
	}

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
