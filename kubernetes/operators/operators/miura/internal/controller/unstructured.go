package controller

import (
	"encoding/json"
	"fmt"
	"sort"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

// This file holds the helpers miura uses to read and write
// unstructured.Unstructured object trees, without taking on a knative/istio
// client dependency (see IMPLEMENTERS.md's style guide: "No typed
// knative/istio client imports").

// statusCondition returns obj's status.conditions entry of type condType, read
// out of the unstructured tree. It exists because miura has no typed client for
// the objects whose status it reads (the Knative Service in serving.go, the
// knative-operator CRs in platform.go), so the standard condition list has to be
// walked by hand; "the condition is absent" is reported as found == false rather
// than as an error, since every one of those readers treats absence as its own
// state (still installing, not routed yet).
func statusCondition(obj *unstructured.Unstructured, condType string) (metav1.Condition, bool) {
	conditions, found, err := unstructured.NestedSlice(obj.Object, "status", "conditions")
	if err != nil || !found {
		return metav1.Condition{}, false
	}
	for _, entry := range conditions {
		raw, ok := entry.(map[string]interface{})
		if !ok {
			continue
		}
		foundType, _, _ := unstructured.NestedString(raw, "type")
		if foundType != condType {
			continue
		}
		status, _, _ := unstructured.NestedString(raw, "status")
		reason, _, _ := unstructured.NestedString(raw, "reason")
		message, _, _ := unstructured.NestedString(raw, "message")
		return metav1.Condition{
			Type:    foundType,
			Status:  metav1.ConditionStatus(status),
			Reason:  reason,
			Message: message,
		}, true
	}
	return metav1.Condition{}, false
}

// statusString returns obj's string field at status.<field>, or "" when it is
// unset. Used for the Knative Service's status.url.
func statusString(obj *unstructured.Unstructured, field string) string {
	value, _, _ := unstructured.NestedString(obj.Object, "status", field)
	return value
}

// toJSONValue round-trips v through JSON to produce a plain
// map[string]interface{}/[]interface{}/scalar tree suitable for
// embedding directly into an unstructured.Unstructured object's Object
// map. This is how serving.go embeds typed corev1 fields (env, envFrom,
// resources, probes) into the unstructured Knative Service this operator
// manages.
func toJSONValue(v interface{}) (interface{}, error) {
	b, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	var out interface{}
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

// The Knative Service's spec.template is the only part of that object which
// creates Revisions: every distinct template becomes a new Configuration
// generation and a new Revision. miura rebuilds that template from scratch on
// every reconcile (serving.go) rather than patching it, which is harmless as
// long as the result is identical to what is live, and is revision churn as
// soon as it is not.
//
// templateDrift exists for that diagnosis first: reconcileServing compares the
// desired template with the live one and only writes when they actually
// differ, logging the paths that differ ("ksvc template drift"). A reconcile
// loop that keeps naming the same paths is miura fighting another writer of the
// template instead of converging — e.g. a webhook defaulting a field that the
// wholesale template replace strips, which the webhook then puts back. See
// IMPLEMENTERS.md "Knative Service template drift guard".

// templateDrift lists the paths at which the desired Knative Service
// template differs from the live one, each suffixed with what kind of
// difference it is: "(added)" (present in the desired template only),
// "(removed)" (present in the live template only) or "(changed)". The list is
// sorted so the same drift logs identically on every reconcile, and an empty
// result means the live template is already what miura would write.
func templateDrift(desired, live map[string]interface{}) []string {
	var changed []string
	diffValues(desired, live, "spec.template", &changed)
	sort.Strings(changed)
	return changed
}

// diffValues appends to out the paths at which desired differs from live.
// Both sides are plain map[string]interface{}/[]interface{}/scalar trees as
// produced by unstructured.Unstructured and toJSONValue, so this needs no
// typed clients and no reflection.
func diffValues(desired, live interface{}, path string, out *[]string) {
	desiredMap, desiredIsMap := desired.(map[string]interface{})
	liveMap, liveIsMap := live.(map[string]interface{})
	desiredSlice, desiredIsSlice := desired.([]interface{})
	liveSlice, liveIsSlice := live.([]interface{})

	switch {
	case desiredIsMap && liveIsMap:
		for key, desiredValue := range desiredMap {
			liveValue, ok := liveMap[key]
			if !ok {
				*out = append(*out, path+"."+key+" (added)")
				continue
			}
			diffValues(desiredValue, liveValue, path+"."+key, out)
		}
		for key := range liveMap {
			if _, ok := desiredMap[key]; !ok {
				*out = append(*out, path+"."+key+" (removed)")
			}
		}

	case desiredIsSlice && liveIsSlice:
		if len(desiredSlice) != len(liveSlice) {
			*out = append(*out, fmt.Sprintf("%s (changed: %d != %d entries)", path, len(desiredSlice), len(liveSlice)))
			return
		}
		for i := range desiredSlice {
			diffValues(desiredSlice[i], liveSlice[i], fmt.Sprintf("%s[%d]", path, i), out)
		}

	case desiredIsMap || liveIsMap || desiredIsSlice || liveIsSlice:
		// A container where the other side has a scalar (or nothing at all).
		*out = append(*out, path+" (changed)")

	default:
		if !scalarEqual(desired, live) {
			*out = append(*out, path+" (changed)")
		}
	}
}

// scalarEqual compares two leaves of an unstructured tree. Numbers are
// compared numerically, because the same field reads back as int64 from the
// API server but as float64 after toJSONValue's JSON round trip (and the
// Knative webhook round-trips the object again); comparing them by type would
// report drift for a template that is in fact unchanged, and the guard would
// then rewrite the template — the churn it exists to prevent.
func scalarEqual(desired, live interface{}) bool {
	if desired == nil || live == nil {
		return desired == nil && live == nil
	}
	if desiredNumber, ok := asFloat(desired); ok {
		liveNumber, ok := asFloat(live)
		return ok && desiredNumber == liveNumber
	}
	return desired == live
}

// asFloat reports v as a float64 when it is a numeric leaf. Only the kinds
// that actually appear in these trees are handled — int64 from the API
// server, float64 from JSON — plus their narrower cousins for safety. The
// values involved (ports, timeouts, replica counts) are far inside float64's
// exact-integer range, so the conversion loses nothing in practice.
func asFloat(v interface{}) (float64, bool) {
	switch n := v.(type) {
	case int:
		return float64(n), true
	case int32:
		return float64(n), true
	case int64:
		return float64(n), true
	case float32:
		return float64(n), true
	case float64:
		return n, true
	}
	return 0, false
}

// Knative's Serving defaulting webhook writes a number of spec.template fields
// into the stored object that miura never renders, because miura renders only
// what a Function's spec sets. A live template read back from the API server is
// therefore a superset of the desired one for exactly those fields:
// templateDrift (above) names them "(removed)", the guard rewrites the template
// without them, the webhook puts them back, and the next reconcile names the
// same paths again — the churn the guard exists to prevent, caused by the guard
// itself. Observed live on 2026-12-06: 154+ "ksvc template drift" log lines and
// 15 Revisions minted in about five minutes, every line naming the same six
// removed paths.
//
// knativeWebhookDefaults is that defaulting surface, named once and applied as
// data (stripWebhookDefaults) rather than as scattered special cases inside
// templateDrift. Paths are relative to spec.template, the tree templateDrift
// compares; "*" matches any element of a list (containers[], ports[]).
var knativeWebhookDefaults = []webhookDefault{
	// 0 means "unset/unlimited"; populateKnativeService renders the field only
	// when spec.runtime.concurrency is set.
	{path: []string{"spec", "containerConcurrency"}, value: int64(0)},

	// Knative's own default timeout, rendered only when spec.runtime.timeout is
	// set.
	{path: []string{"spec", "timeoutSeconds"}, value: int64(300)},

	// The webhook sets enableServiceLinks false, keeping every Service in the
	// namespace out of the Pods' environment. miura never renders it, and it is
	// the one field this table's original six left uncovered: post-fix, the drift
	// log named only this path, once per Function, and every Function minted a
	// second Revision (the initial template, then this drift rewrite) at each
	// controller deploy (2026-12-06 19:48Z). Only false is the webhook's value —
	// a live true is somebody's configuration, and the removal still has to be
	// written.
	{path: []string{"spec", "enableServiceLinks"}, value: false},

	// The webhook names the single user container "user-container". miura
	// leaves the name to Knative on purpose: it is part of the Serving
	// contract, not of the Function API.
	{path: []string{"spec", "containers", "*", "name"}, value: "user-container"},

	// The webhook fills in the protocol for the one containerPort miura
	// renders (populateKnativeService sets the port number and nothing else).
	{path: []string{"spec", "containers", "*", "ports", "*", "protocol"}, value: "TCP"},

	// An empty ResourceRequirements, injected even though miura omits the
	// field entirely when spec.runtime.resources is unset (resourcesSet in
	// serving.go).
	{path: []string{"spec", "containers", "*", "resources"}, value: map[string]interface{}{}},

	// The webhook's "no probe configured" probe: a tcpSocket on port 0 with
	// successThreshold 1. This shape MUST NOT be rendered by
	// populateKnativeService — an explicitly-set probe on port 0 fails API
	// validation and is only legal because the webhook injects it *after*
	// validation — which is why this entry exists on the comparison side
	// instead of the rendering side.
	{path: []string{"spec", "containers", "*", "readinessProbe"}, value: map[string]interface{}{
		"successThreshold": int64(1),
		"tcpSocket":        map[string]interface{}{"port": int64(0)},
	}},
}

// webhookDefault is one field Knative's Serving webhook defaults into
// spec.template: at path (relative to spec.template, "*" matching any list
// index), with exactly value.
type webhookDefault struct {
	path  []string
	value interface{}
}

// stripWebhookDefaults removes Knative's webhook-defaulted fields from live —
// the copy of the live template about to be compared — where all of the
// following hold: the field's path is in knativeWebhookDefaults, the value
// found there is *exactly* the defaulted value, and the desired template has no
// counterpart for it at all.
//
// Value equality is the load-bearing part. A field whose live value is not the
// webhook's default was written by something with an opinion — most tellingly
// the user, e.g. spec.runtime.timeout removed now but 600s live from an earlier
// spec — and hiding it from the comparison would hide a removal miura must
// write. Only what the webhook defaulted into a template miura would otherwise
// leave alone is invisible.
//
// live is pruned in place. serving.go passes the map it read with
// unstructured.NestedMap, which returns a deep copy, so the live object itself
// is untouched.
func stripWebhookDefaults(desired, live map[string]interface{}) {
	stripDefaultedFields(nil, desired, live)
}

// stripDefaultedFields walks live alongside desired, deleting every live entry
// stripWebhookDefaults may drop and recursing into everything else: maps by
// key, lists pairwise with a wildcard path segment (a missing desired element
// is nil, so a live list longer than the desired one still has its extras
// examined).
func stripDefaultedFields(path []string, desired, live interface{}) {
	if liveMap, ok := live.(map[string]interface{}); ok {
		desiredMap, _ := desired.(map[string]interface{})
		for key, liveValue := range liveMap {
			childPath := appendPath(path, key)
			desiredValue, inDesired := desiredMap[key]
			if def, isDefaultable := webhookDefaultAt(childPath); isDefaultable && !inDesired && webhookValueMatches(def.value, liveValue) {
				delete(liveMap, key)
				continue
			}
			stripDefaultedFields(childPath, desiredValue, liveValue)
		}
		return
	}
	if liveSlice, ok := live.([]interface{}); ok {
		desiredSlice, _ := desired.([]interface{})
		for i, liveItem := range liveSlice {
			var desiredItem interface{}
			if i < len(desiredSlice) {
				desiredItem = desiredSlice[i]
			}
			stripDefaultedFields(appendPath(path, wildcardPathSegment), desiredItem, liveItem)
		}
	}
}

// wildcardPathSegment is the path segment in knativeWebhookDefaults that
// matches any element of a list.
const wildcardPathSegment = "*"

// appendPath returns path with segment appended, without aliasing path's
// backing array across the siblings of a recursive walk.
func appendPath(path []string, segment string) []string {
	out := make([]string, len(path)+1)
	copy(out, path)
	out[len(path)] = segment
	return out
}

// webhookDefaultAt returns knativeWebhookDefaults' entry for path, if any.
func webhookDefaultAt(path []string) (webhookDefault, bool) {
	for _, def := range knativeWebhookDefaults {
		if pathMatches(def.path, path) {
			return def, true
		}
	}
	return webhookDefault{}, false
}

// pathMatches reports whether path matches pattern, where "*" in pattern
// matches any single segment.
func pathMatches(pattern, path []string) bool {
	if len(pattern) != len(path) {
		return false
	}
	for i := range pattern {
		if pattern[i] != wildcardPathSegment && pattern[i] != path[i] {
			return false
		}
	}
	return true
}

// webhookValueMatches reports whether live is exactly the defaulted value want:
// the same keys in every map, lists of the same length, and numbers compared
// numerically through scalarEqual (the API server hands integers back as
// int64, never as the float64 a JSON round trip produces). "Exactly" is
// deliberate: a probe, resources block or port protocol that carries anything
// beyond the default is somebody's configuration, not the webhook's filler.
func webhookValueMatches(want, live interface{}) bool {
	wantMap, wantIsMap := want.(map[string]interface{})
	liveMap, liveIsMap := live.(map[string]interface{})
	if wantIsMap || liveIsMap {
		if !wantIsMap || !liveIsMap || len(wantMap) != len(liveMap) {
			return false
		}
		for key, wantValue := range wantMap {
			liveValue, ok := liveMap[key]
			if !ok || !webhookValueMatches(wantValue, liveValue) {
				return false
			}
		}
		return true
	}

	wantSlice, wantIsSlice := want.([]interface{})
	liveSlice, liveIsSlice := live.([]interface{})
	if wantIsSlice || liveIsSlice {
		if !wantIsSlice || !liveIsSlice || len(wantSlice) != len(liveSlice) {
			return false
		}
		for i := range wantSlice {
			if !webhookValueMatches(wantSlice[i], liveSlice[i]) {
				return false
			}
		}
		return true
	}

	return scalarEqual(want, live)
}
