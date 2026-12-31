package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"sync"
	"time"
)

const (
	// defaultPromptTimeout stays below the profiles' dialog timeout_secs
	// (60s), so the helper always logs a reason before nono gives up.
	defaultPromptTimeout = 55 * time.Second
	defaultDenyCacheTTL  = 30 * time.Second
)

// inflightPrompt lets concurrent requests for the same host:port share one
// prompt.
type inflightPrompt struct {
	done   chan struct{}
	result decision
}

type approvalServer struct {
	token         string
	prompter      prompter
	promptTimeout time.Duration
	denyCacheTTL  time.Duration
	now           func() time.Time
	logger        *log.Logger

	mu            sync.Mutex
	inFlight      map[string]*inflightPrompt
	denyCache     map[string]decision
	denyExpiry    map[string]time.Time
	sessionGrants map[string]bool

	// onJoinInFlight is a test-only hook run when a caller joins an in-flight
	// prompt instead of starting its own.
	onJoinInFlight func()
}

func newApprovalServer(token string, p prompter, logger *log.Logger) *approvalServer {
	return &approvalServer{
		token:         token,
		prompter:      p,
		promptTimeout: defaultPromptTimeout,
		denyCacheTTL:  defaultDenyCacheTTL,
		now:           time.Now,
		logger:        logger,
		inFlight:      make(map[string]*inflightPrompt),
		denyCache:     make(map[string]decision),
		denyExpiry:    make(map[string]time.Time),
		sessionGrants: make(map[string]bool),
	}
}

func (s *approvalServer) expectedPath() string {
	return "/" + s.token
}

func (s *approvalServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// A 404 logs nothing: this path segment IS the bearer token.
	if r.URL.Path != s.expectedPath() {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	var body webhookRequest
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "bad request body", http.StatusBadRequest)
		return
	}

	d := s.decide(r.Context(), body.Request)
	s.logf(
		"capability_type=%s host=%s port=%d protocol=%s decision=%s",
		body.Request.CapabilityType, body.Request.Host, body.Request.Port, body.Request.Protocol, d.Type,
	)

	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(webhookResponse{Decision: d.Type, Reason: d.Reason}); err != nil {
		s.logf("error writing response: %v", err)
	}
}

func (s *approvalServer) logf(format string, args ...any) {
	if s.logger != nil {
		s.logger.Printf(format, args...)
	}
}

func hostPortKey(host string, port int) string {
	return fmt.Sprintf("%s:%d", host, port)
}

func (s *approvalServer) decide(ctx context.Context, info capabilityInfo) decision {
	key := hostPortKey(info.Host, info.Port)

	s.mu.Lock()
	if s.sessionGrants[info.Host] {
		s.mu.Unlock()
		return decision{Type: "granted_session"}
	}
	if d, ok := s.denyCache[key]; ok {
		if s.now().Before(s.denyExpiry[key]) {
			s.mu.Unlock()
			return d
		}
		delete(s.denyCache, key)
		delete(s.denyExpiry, key)
	}
	if existing, ok := s.inFlight[key]; ok {
		s.mu.Unlock()
		if s.onJoinInFlight != nil {
			s.onJoinInFlight()
		}
		<-existing.done
		return existing.result
	}
	mine := &inflightPrompt{done: make(chan struct{})}
	s.inFlight[key] = mine
	s.mu.Unlock()

	result := s.promptAndResolve(ctx, info)

	s.mu.Lock()
	delete(s.inFlight, key)
	switch result.Type {
	case "denied":
		s.denyCache[key] = result
		s.denyExpiry[key] = s.now().Add(s.denyCacheTTL)
	case "granted_session":
		s.sessionGrants[info.Host] = true
	}
	s.mu.Unlock()

	mine.result = result
	close(mine.done)
	return result
}

func (s *approvalServer) promptAndResolve(parentCtx context.Context, info capabilityInfo) decision {
	ctx, cancel := context.WithTimeout(parentCtx, s.promptTimeout)
	defer cancel()

	choice, err := s.prompter.Prompt(ctx, info)
	if err != nil {
		// Fail closed. Nothing logged here carries the token: it lives only
		// in the URL path, which never reaches this method.
		reason := "approval UI error"
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			reason = "approval UI timed out"
		}
		s.logf("prompt failed for %s: %v (%s)", hostPortKey(info.Host, info.Port), err, reason)
		return decision{Type: "denied", Reason: "approval UI error or timeout"}
	}
	switch choice {
	case choiceAllowOnce:
		return decision{Type: "granted"}
	case choiceAllowSession:
		return decision{Type: "granted_session"}
	default:
		return decision{Type: "denied", Reason: "denied by user"}
	}
}
