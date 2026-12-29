package decision

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"time"
)

const (
	// DecisionPath is where one admission question is answered.
	DecisionPath = "/decide"
	// DeliveryPath is where a scheduled CloudEvent is delivered. It answers without
	// running a decision: the schedule is only the trigger the Function API
	// requires, and a delivery is not a question about a claim.
	DeliveryPath = "/"
	// HealthPath answers the process's own probes.
	HealthPath = "/healthz"

	// maxRequestBytes bounds one decision request body.
	maxRequestBytes = 4 << 10
)

// Answerer answers one decision. Decider implements it.
type Answerer interface {
	// Deadline is the end-to-end bound one answer gets.
	Deadline() time.Duration
	// Decide answers one question.
	Decide(ctx context.Context, request Request) Response
}

// Handler serves the Function's routes: a decision, a probe, and the schedule's
// own delivery. The delivery and the decision never share a route, so a
// scheduled CloudEvent can never be read as a question about a claim.
func Handler(answerer Answerer, logf func(format string, args ...any)) http.Handler {
	if logf == nil {
		logf = log.Printf
	}
	mux := http.NewServeMux()
	mux.HandleFunc(DecisionPath, func(w http.ResponseWriter, r *http.Request) {
		serveDecision(w, r, answerer, logf)
	})
	mux.HandleFunc(HealthPath, serveHealth)
	mux.HandleFunc(DeliveryPath, func(w http.ResponseWriter, r *http.Request) {
		serveDelivery(w, r, logf)
	})
	return mux
}

// serveDecision decodes one request, answers it, and renders the answer. A
// request that cannot be read is answered with a refusal of its own rather than
// with a mutation, so a malformed call can never be mistaken for a permission.
func serveDecision(
	w http.ResponseWriter, r *http.Request, answerer Answerer, logf func(string, ...any),
) {
	if r.Method != http.MethodPost {
		writeResponse(w, http.StatusMethodNotAllowed, Response{
			Action: ActionDeny,
			Reason: "restore decisions are answered on POST " + DecisionPath,
		})
		return
	}
	request, err := decodeRequest(w, r)
	if err != nil {
		logf("restore-decision: refusing a request it cannot read: %v", err)
		writeResponse(w, http.StatusBadRequest, Response{Action: ActionDeny, Reason: err.Error()})
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), answerer.Deadline())
	defer cancel()
	response := answerer.Decide(ctx, request)
	logf("restore-decision: %s/%s: %s", request.Namespace, request.Claim, render(response))
	writeResponse(w, http.StatusOK, response)
}

// serveDelivery answers one scheduled CloudEvent without running a decision.
func serveDelivery(w http.ResponseWriter, r *http.Request, logf func(string, ...any)) {
	if r.Method != http.MethodPost {
		http.Error(w, "scheduled deliveries are POSTed to "+DeliveryPath, http.StatusMethodNotAllowed)
		return
	}
	logf("restore-decision: scheduled delivery answered; it runs no decision")
	w.WriteHeader(http.StatusNoContent)
}

// serveHealth answers a probe. It reports the process, never the backup plane: a
// decision that cannot be answered is a refusal, not an unready pod.
func serveHealth(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "probes are GET", http.StatusMethodNotAllowed)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodHead {
		return
	}
	_, _ = io.WriteString(w, "ok\n")
}

// decodeRequest reads exactly one request object and rejects anything it does not
// fully account for: an unknown or repeated field, a field of the wrong JSON type,
// a second document or an oversized body. The accepted field set and types are
// Request's own; see its UnmarshalJSON.
func decodeRequest(w http.ResponseWriter, r *http.Request) (Request, error) {
	body := http.MaxBytesReader(w, r.Body, maxRequestBytes)
	decoder := json.NewDecoder(body)
	var request Request
	if err := decoder.Decode(&request); err != nil {
		return Request{}, errors.New("the request is not one readable decision request: " + err.Error())
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return Request{}, errors.New("the request carries content after its document")
	}
	return request, nil
}

// storageClassSpecifiedField is the request field that separates an absent storage
// class from an explicitly empty one.
const storageClassSpecifiedField = "storageClassSpecified"

// UnmarshalJSON decodes one request strictly: every field appears at most once, no
// field is unknown, and storageClassSpecified is required and is the JSON string
// "true" or "false".
//
// The policy's CEL payload is one homogeneous string map, so the claim's own
// storage-class field travels as that string; this is the only place it becomes the
// bool the decision reads. A JSON bool, a null, an absent field and any other word
// are all unreadable rather than a default, so a claim can never be answered about
// a storage class the caller did not state.
func (request *Request) UnmarshalJSON(data []byte) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	opening, err := decoder.Token()
	if err != nil {
		return err
	}
	if opening != json.Delim('{') {
		return errors.New("a decision request is one JSON object")
	}
	seen := make(map[string]bool, 4)
	for decoder.More() {
		token, err := decoder.Token()
		if err != nil {
			return err
		}
		field, ok := token.(string)
		if !ok {
			return errors.New("a decision request's field name is not a string")
		}
		if seen[field] {
			return fmt.Errorf("the request carries %q twice", field)
		}
		seen[field] = true
		switch field {
		case "namespace":
			err = decodeStringField(decoder, field, &request.Namespace)
		case "claim":
			err = decodeStringField(decoder, field, &request.Claim)
		case "storageClassName":
			err = decodeStringField(decoder, field, &request.StorageClassName)
		case storageClassSpecifiedField:
			err = decodeStorageClassSpecified(decoder, &request.StorageClassSpecified)
		default:
			return fmt.Errorf("the request carries an unknown field %q", field)
		}
		if err != nil {
			return err
		}
	}
	if _, err := decoder.Token(); err != nil {
		return err
	}
	if !seen[storageClassSpecifiedField] {
		return fmt.Errorf("the request omits %q", storageClassSpecifiedField)
	}
	return nil
}

// decodeStringField reads one field that has to be a JSON string.
func decodeStringField(decoder *json.Decoder, field string, target *string) error {
	var raw json.RawMessage
	if err := decoder.Decode(&raw); err != nil {
		return err
	}
	if len(raw) == 0 || raw[0] != '"' {
		return fmt.Errorf("the request's %q is not a JSON string", field)
	}
	return json.Unmarshal(raw, target)
}

// decodeStorageClassSpecified reads the one request field whose wire form is a
// string and whose domain form is a bool.
func decodeStorageClassSpecified(decoder *json.Decoder, target *bool) error {
	var value string
	if err := decodeStringField(decoder, storageClassSpecifiedField, &value); err != nil {
		return err
	}
	switch value {
	case "true":
		*target = true
	case "false":
		*target = false
	default:
		return fmt.Errorf(`the request's %q is %q, not "true" or "false"`,
			storageClassSpecifiedField, value)
	}
	return nil
}

// writeResponse renders one answer.
func writeResponse(w http.ResponseWriter, status int, response Response) {
	encoded, err := json.Marshal(response)
	if err != nil {
		http.Error(w, "the answer could not be rendered", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(append(encoded, '\n'))
}

// render is how one answer is logged.
func render(response Response) string {
	switch response.Action {
	case ActionRestore:
		return "restore from " + response.Namespace + "/" + response.Snapshot
	case ActionDeny:
		return "deny: " + response.Reason
	default:
		return "fresh"
	}
}
