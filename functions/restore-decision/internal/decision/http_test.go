package decision

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// fakeAnswerer answers one scripted response and records the requests it saw.
type fakeAnswerer struct {
	response    Response
	deadline    time.Duration
	requests    []Request
	sawDeadline bool
}

// Deadline is the bound the handler has to apply.
func (f *fakeAnswerer) Deadline() time.Duration {
	return f.deadline
}

// Decide records the request and the context's bound, then answers the script.
func (f *fakeAnswerer) Decide(ctx context.Context, request Request) Response {
	f.requests = append(f.requests, request)
	_, f.sawDeadline = ctx.Deadline()
	return f.response
}

// post is one decision request against a handler.
func post(t *testing.T, handler http.Handler, body string) *httptest.ResponseRecorder {
	t.Helper()
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, DecisionPath, strings.NewReader(body)))
	return recorder
}

// decode is one answer read out of a recorder.
func decode(t *testing.T, recorder *httptest.ResponseRecorder) Response {
	t.Helper()
	var response Response
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatalf("decoding %q: %v", recorder.Body.String(), err)
	}
	return response
}

func TestHandlerAnswersADecision(t *testing.T) {
	answerer := &fakeAnswerer{
		response: Response{Action: ActionRestore, Namespace: testNamespace, Snapshot: "rs-data-0123456789"},
		deadline: 8 * time.Second,
	}
	handler := Handler(answerer, nil)

	recorder := post(t, handler, `{"namespace":"claims","claim":"data","storageClassName":"","storageClassSpecified":"false"}`)
	if recorder.Code != http.StatusOK {
		t.Fatalf("status = %d, want %d", recorder.Code, http.StatusOK)
	}
	if len(answerer.requests) != 1 {
		t.Fatalf("the handler ran %d decisions, want one", len(answerer.requests))
	}
	if got := answerer.requests[0]; got.Namespace != testNamespace || got.Claim != testClaim ||
		got.StorageClassSpecified || got.StorageClassName != "" {
		t.Fatalf("request = %+v, want the claim with no storage class of its own", got)
	}
	if !answerer.sawDeadline {
		t.Fatal("the handler ran a decision without applying its deadline")
	}
	response := decode(t, recorder)
	if response.Action != ActionRestore || response.Snapshot != "rs-data-0123456789" ||
		response.Namespace != testNamespace {
		t.Fatalf("answer = %+v, want the restore it was given", response)
	}
}

func TestHandlerKeepsTheDecisionAndDeliveryRoutesApart(t *testing.T) {
	answerer := &fakeAnswerer{response: Response{Action: ActionFresh}, deadline: time.Second}
	handler := Handler(answerer, nil)

	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodPost, DeliveryPath, strings.NewReader("{}")))
	if recorder.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want %d", recorder.Code, http.StatusNoContent)
	}
	if len(answerer.requests) != 0 {
		t.Fatalf("a scheduled delivery ran %d decisions, want none", len(answerer.requests))
	}
}

func TestHandlerRefusesARequestItCannotRead(t *testing.T) {
	for _, testCase := range []struct {
		name string
		body string
	}{
		{"not JSON", "namespace=claims"},
		{"an unknown field", `{"namespace":"claims","claim":"data","storageClassSpecified":"false","restore":true}`},
		{"two documents", `{"namespace":"claims","claim":"data","storageClassSpecified":"false"}{"namespace":"claims","claim":"data","storageClassSpecified":"false"}`},
		{"an oversized body", `{"namespace":"claims","claim":"data","storageClassSpecified":"false","pad":"` + strings.Repeat("x", maxRequestBytes) + `"}`},
	} {
		answerer := &fakeAnswerer{response: Response{Action: ActionFresh}, deadline: time.Second}
		recorder := post(t, Handler(answerer, nil), testCase.body)

		if recorder.Code != http.StatusBadRequest {
			t.Errorf("%s: status = %d, want %d", testCase.name, recorder.Code, http.StatusBadRequest)
		}
		if len(answerer.requests) != 0 {
			t.Errorf("%s: the handler ran a decision on an unreadable request", testCase.name)
		}
		if response := decode(t, recorder); response.Action != ActionDeny || response.Reason == "" {
			t.Errorf("%s: answer = %+v, want a refusal naming why", testCase.name, response)
		}
	}
}

func TestHandlerDecodesTheStorageClassSpecifiedStrings(t *testing.T) {
	for _, testCase := range []struct {
		name      string
		body      string
		class     string
		specified bool
	}{
		{
			name:      "the string true with a class of its own",
			body:      `{"namespace":"claims","claim":"data","storageClassName":"fast","storageClassSpecified":"true"}`,
			class:     "fast",
			specified: true,
		},
		{
			name:  "the string false with no class field at all",
			body:  `{"namespace":"claims","claim":"data","storageClassSpecified":"false"}`,
			class: "",
		},
		{
			name:      "the string true with an explicitly empty class",
			body:      `{"namespace":"claims","claim":"data","storageClassName":"","storageClassSpecified":"true"}`,
			class:     "",
			specified: true,
		},
	} {
		answerer := &fakeAnswerer{response: Response{Action: ActionFresh}, deadline: time.Second}
		recorder := post(t, Handler(answerer, nil), testCase.body)

		if recorder.Code != http.StatusOK {
			t.Errorf("%s: status = %d, want %d (%s)",
				testCase.name, recorder.Code, http.StatusOK, recorder.Body)
			continue
		}
		if len(answerer.requests) != 1 {
			t.Errorf("%s: the handler ran %d decisions, want one", testCase.name, len(answerer.requests))
			continue
		}
		if got := answerer.requests[0]; got.StorageClassSpecified != testCase.specified ||
			got.StorageClassName != testCase.class {
			t.Errorf("%s: request = %+v, want class %q specified %t",
				testCase.name, got, testCase.class, testCase.specified)
		}
	}
}

// TestHandlerRefusesAnUnreadableStorageClassSpecified is the fail-closed half: the
// claim's own class statement is the one field with no default, so nothing but the
// two strings it accepts may reach a decision.
func TestHandlerRefusesAnUnreadableStorageClassSpecified(t *testing.T) {
	for _, testCase := range []struct {
		name string
		body string
	}{
		{"an absent field", `{"namespace":"claims","claim":"data"}`},
		{"a null", `{"namespace":"claims","claim":"data","storageClassSpecified":null}`},
		{"a JSON false", `{"namespace":"claims","claim":"data","storageClassSpecified":false}`},
		{"a JSON true", `{"namespace":"claims","claim":"data","storageClassSpecified":true}`},
		{"a number", `{"namespace":"claims","claim":"data","storageClassSpecified":1}`},
		{"the empty string", `{"namespace":"claims","claim":"data","storageClassSpecified":""}`},
		{"another word", `{"namespace":"claims","claim":"data","storageClassSpecified":"yes"}`},
		{"another case", `{"namespace":"claims","claim":"data","storageClassSpecified":"True"}`},
		{"a repeated field", `{"namespace":"claims","claim":"data","storageClassSpecified":"false","storageClassSpecified":"true"}`},
		{"a repeated namespace", `{"namespace":"claims","claim":"data","storageClassSpecified":"false","namespace":"other"}`},
	} {
		answerer := &fakeAnswerer{response: Response{Action: ActionFresh}, deadline: time.Second}
		recorder := post(t, Handler(answerer, nil), testCase.body)

		if recorder.Code != http.StatusBadRequest {
			t.Errorf("%s: status = %d, want %d", testCase.name, recorder.Code, http.StatusBadRequest)
		}
		if len(answerer.requests) != 0 {
			t.Errorf("%s: the handler ran a decision on a request it cannot read", testCase.name)
		}
		if response := decode(t, recorder); response.Action != ActionDeny || response.Reason == "" {
			t.Errorf("%s: answer = %+v, want a refusal naming why", testCase.name, response)
		}
	}
}

func TestHandlerRefusesTheWrongMethod(t *testing.T) {
	answerer := &fakeAnswerer{response: Response{Action: ActionFresh}, deadline: time.Second}
	recorder := httptest.NewRecorder()
	handler := Handler(answerer, nil)
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, DecisionPath, nil))

	if recorder.Code != http.StatusMethodNotAllowed {
		t.Fatalf("status = %d, want %d", recorder.Code, http.StatusMethodNotAllowed)
	}
	if len(answerer.requests) != 0 {
		t.Fatal("a GET ran a decision")
	}
}

func TestHandlerAnswersAProbe(t *testing.T) {
	handler := Handler(&fakeAnswerer{deadline: time.Second}, nil)
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, HealthPath, nil))

	if recorder.Code != http.StatusOK || !strings.Contains(recorder.Body.String(), "ok") {
		t.Fatalf("probe = %d %q, want a healthy answer", recorder.Code, recorder.Body.String())
	}
}

func TestResponseSchema(t *testing.T) {
	for _, testCase := range []struct {
		name     string
		response Response
		carries  []string
		misses   []string
	}{
		{
			name:     "fresh",
			response: Response{Action: ActionFresh},
			carries:  []string{`"action":"fresh"`},
			misses:   []string{"snapshot", "reason", "namespace"},
		},
		{
			name:     "restore",
			response: Response{Action: ActionRestore, Namespace: testNamespace, Snapshot: "rs-data"},
			carries:  []string{`"action":"restore"`, `"namespace":"claims"`, `"snapshot":"rs-data"`},
			misses:   []string{"reason"},
		},
		{
			name:     "deny",
			response: Response{Action: ActionDeny, Reason: "no pair was verified"},
			carries:  []string{`"action":"deny"`, `"reason":"no pair was verified"`},
			misses:   []string{"snapshot", "namespace"},
		},
	} {
		encoded, err := json.Marshal(testCase.response)
		if err != nil {
			t.Fatalf("%s: encoding: %v", testCase.name, err)
		}
		for _, wanted := range testCase.carries {
			if !strings.Contains(string(encoded), wanted) {
				t.Errorf("%s: %s does not carry %s", testCase.name, encoded, wanted)
			}
		}
		for _, unwanted := range testCase.misses {
			if strings.Contains(string(encoded), unwanted) {
				t.Errorf("%s: %s carries %s", testCase.name, encoded, unwanted)
			}
		}
	}
}
