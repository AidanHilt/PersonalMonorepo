package controller

import (
	"encoding/json"
	"fmt"
	"sort"
)

// This file holds the helpers miura uses to read and write
// unstructured.Unstructured object trees, without taking on a knative/istio
// client dependency (see IMPLEMENTERS.md's style guide: "No typed
// knative/istio client imports").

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
