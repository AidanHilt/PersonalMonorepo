package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"sync"
	"time"
)

type server struct {
	ctx    context.Context
	binary string
	sounds []string
	token  string
	logger *log.Logger
	play   func(ctx context.Context, binary string, sounds []string) error
	wg     sync.WaitGroup
}

func newServer(ctx context.Context, binary string, sounds []string, token string, logger *log.Logger) *server {
	if ctx == nil {
		ctx = context.Background()
	}
	return &server{ctx: ctx, binary: binary, sounds: sounds, token: token, logger: logger}
}

func (s *server) handle(conn net.Conn) {
	defer conn.Close()

	line, err := readRequestLine(conn, maxRequestBytes)
	if err != nil {
		s.logf("rejected a request: %v", err)
		s.respond(conn, alertResponse{Error: err.Error()})
		return
	}
	req, err := decodeRequest(line)
	if err != nil {
		s.logf("rejected a malformed request: %v", err)
		s.respond(conn, alertResponse{Error: err.Error()})
		return
	}
	if subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.token)) != 1 {
		s.logf("rejected a request with an invalid session token")
		s.respond(conn, alertResponse{Error: "invalid session token"})
		return
	}

	if err := s.startPlayback(); err != nil {
		s.logf("playback failed: %s", truncate(err.Error()))
		s.respond(conn, alertResponse{Error: err.Error()})
		return
	}
	s.logf("played the fixed system alert")
	s.respond(conn, alertResponse{OK: true})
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

func (s *server) startPlayback() error {
	play := s.play
	if play == nil {
		play = playAlert
	}
	return play(s.ctx, s.binary, s.sounds)
}

func (s *server) respond(conn net.Conn, body alertResponse) {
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
		return nil, fmt.Errorf("the request is larger than %d bytes", limit)
	}
	if err != nil {
		if errors.Is(err, io.EOF) {
			return nil, errors.New("the request is not newline-terminated")
		}
		return nil, fmt.Errorf("reading the request: %w", err)
	}
	return line, nil
}
