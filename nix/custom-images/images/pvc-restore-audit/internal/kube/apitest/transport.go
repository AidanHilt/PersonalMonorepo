package apitest

import (
	"context"
	"io"
	"net/http"
	"sync"
	"testing"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
)

// Client builds a kube.Client that talks to the cluster in memory.
//
// The transport is a handler invocation rather than a socket: the audit only
// ever issues HTTP GETs against one client, and a loopback or unix-socket
// server is not available everywhere the test suite runs. Streaming still works
// because the response body is a pipe the handler writes into.
func (c *Cluster) Client(t *testing.T) *kube.Client {
	t.Helper()
	client, err := kube.New(kube.Config{
		BaseURL:    "http://api.test",
		HTTPClient: &http.Client{Transport: &roundTripper{handler: c}},
	})
	if err != nil {
		t.Fatalf("build client: %v", err)
	}
	return client
}

// roundTripper serves requests against an http.Handler without a network.
type roundTripper struct {
	handler http.Handler
}

func (rt *roundTripper) RoundTrip(request *http.Request) (*http.Response, error) {
	reader, writer := io.Pipe()
	writerResponse := &pipeResponseWriter{pipe: writer, header: http.Header{}, ready: make(chan struct{})}

	go func() {
		defer func() { _ = writer.Close() }()
		rt.handler.ServeHTTP(writerResponse, request)
	}()

	select {
	case <-writerResponse.ready:
	case <-request.Context().Done():
		_ = writer.Close()
		return nil, request.Context().Err()
	}

	return &http.Response{
		Status:        http.StatusText(writerResponse.status),
		StatusCode:    writerResponse.status,
		Proto:         "HTTP/1.1",
		ProtoMajor:    1,
		ProtoMinor:    1,
		Header:        writerResponse.header,
		Body:          reader,
		ContentLength: -1,
		Request:       request,
	}, nil
}

// pipeResponseWriter streams a handler's output into a pipe, signalling the
// status as soon as the handler sets it so RoundTrip can return a response the
// caller can read incrementally.
type pipeResponseWriter struct {
	pipe   *io.PipeWriter
	header http.Header

	once   sync.Once
	ready  chan struct{}
	status int
}

func (w *pipeResponseWriter) Header() http.Header { return w.header }

func (w *pipeResponseWriter) WriteHeader(status int) {
	w.once.Do(func() {
		w.status = status
		close(w.ready)
	})
}

func (w *pipeResponseWriter) Write(body []byte) (int, error) {
	w.WriteHeader(http.StatusOK)
	return w.pipe.Write(body)
}

func (w *pipeResponseWriter) Flush() {}

var _ context.Context = context.Background()
