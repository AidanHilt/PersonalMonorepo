package controller

import (
	"context"
	"fmt"
	"reflect"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// These are builder-level unit tests for the JWT half of the edge objects:
// shapes of the RequestAuthentication and the DENY AuthorizationPolicy, the
// issuer/JWKS precedence between spec and the operator-wide flags, the gating on
// --ensure-function-gateway, and the sweep's staleness predicate. They are
// builder-level for the same reason gateway_test.go is (see the comment there):
// the repo has no fake-client harness, and everything interesting here is pure
// data shaping. The gate test is the load-bearing one — it runs reconcileJWTAuth
// with a nil Client, so any API access on the --ensure-function-gateway=false path
// panics rather than silently reaching the cluster.

// jwtTestConfig is the operator configuration the auth builders read: the
// gateway namespace they write into, the selector they attach to, and the
// operator-wide issuer pair. The namespace/selector are the dedicated miura
// gateway's defaults, not the shared edge's (see IMPLEMENTERS.md, "Dedicated
// function gateway").
func jwtTestConfig() *config.Config {
	return &config.Config{
		EnsureFunctionGateway:   true,
		DefaultGatewayName:      "knative-ingress-gateway",
		DefaultGatewayNamespace: "miura-gateway",
		DefaultGatewaySelector:  "app=miura-gateway",
		DefaultDomain:           "apps.example.internal",
		DefaultJWTIssuer:        "https://authentik.example.internal/application/o/miura/",
		DefaultJWKSURI:          "https://authentik.example.internal/application/o/miura/jwks/",
	}
}

// jwtFunction is an HTTP Function on the managed gateway asking for JWT auth,
// with the given audience/groups/scopes and no spec-level issuer override.
func jwtFunction(audiences, groups, scopes []string) *miurav1alpha1.Function {
	fn := testFunction("hello", "team-a")
	fn.Spec.Triggers.HTTP = &miurav1alpha1.HTTPTrigger{
		Auth: miurav1alpha1.AuthSpec{
			Mode: miurav1alpha1.AuthModeJwt,
			JWT: &miurav1alpha1.JWTAuthSpec{
				Audiences:      audiences,
				RequiredGroups: groups,
				RequiredScopes: scopes,
			},
		},
	}
	return fn
}

// TestJWTAuthObjectNames pins the deterministic names and the name-length bound:
// Function names are capped at 40 characters and namespaces at 63, so the worst
// case is 119 characters — well inside the 253-character object-name limit. The
// two names must also stay distinct from each other and from the ALLOW policy's,
// or ensure/delete would address the wrong object without a lookup.
func TestJWTAuthObjectNames(t *testing.T) {
	fn := testFunction("hello", "team-a")
	if got, want := requestAuthenticationName(fn), "miura-jwt-hello-team-a"; got != want {
		t.Errorf("requestAuthenticationName() = %q, want %q", got, want)
	}
	if got, want := jwtDenyPolicyName(fn), "miura-jwt-deny-hello-team-a"; got != want {
		t.Errorf("jwtDenyPolicyName() = %q, want %q", got, want)
	}

	longest := testFunction(strings.Repeat("f", 40), strings.Repeat("n", 63))
	names := []struct{ kind, name string }{
		{"request authentication", requestAuthenticationName(longest)},
		{"deny policy", jwtDenyPolicyName(longest)},
		{"allow policy", ingressPolicyName(longest)},
	}
	seen := map[string]string{}
	for _, derived := range names {
		kind, name := derived.kind, derived.name
		if len(name) > 253 {
			t.Errorf("%s name %q is %d characters, want <= 253", kind, name, len(name))
		}
		if other, clash := seen[name]; clash {
			t.Errorf("%s and %s derive the same object name %q", kind, other, name)
		}
		seen[name] = kind
	}
	// The AuthorizationPolicy sweep distinguishes the DENY policy from the ALLOW
	// policy by this prefix alone, so it has to keep matching the derived name.
	if !strings.HasPrefix(jwtDenyPolicyName(longest), jwtDenyPolicyPrefix) {
		t.Errorf("jwtDenyPolicyName() = %q, want prefix %q", jwtDenyPolicyName(longest), jwtDenyPolicyPrefix)
	}
	if strings.HasPrefix(ingressPolicyName(longest), jwtDenyPolicyPrefix) {
		t.Errorf("ingressPolicyName() = %q must not carry the JWT deny prefix", ingressPolicyName(longest))
	}
}

func TestPopulateRequestAuthentication(t *testing.T) {
	fn := jwtFunction([]string{"http-jwt-fixture", "second-audience"}, nil, nil)
	selector := map[string]string{"app": "istio-gateway", "istio": "ingressgateway"}
	ra := &unstructured.Unstructured{}
	ra.SetGroupVersionKind(istioRequestAuthenticationGVK)

	if err := populateRequestAuthentication(ra, fn, "hello.apps.example.internal",
		"https://issuer.example.internal/", "https://issuer.example.internal/jwks/", selector); err != nil {
		t.Fatalf("populateRequestAuthentication: %v", err)
	}

	wantLabels := map[string]string{
		labelManaged:           labelManagedValue,
		labelFunction:          "hello",
		labelFunctionNamespace: "team-a",
		labelFunctionHost:      "hello.apps.example.internal",
	}
	for key, want := range wantLabels {
		if got := ra.GetLabels()[key]; got != want {
			t.Errorf("request authentication label %s = %q, want %q", key, got, want)
		}
	}

	gotSelector, found, err := unstructured.NestedStringMap(ra.Object, "spec", "selector", "matchLabels")
	if err != nil || !found {
		t.Fatalf("read spec.selector.matchLabels: found=%v err=%v", found, err)
	}
	if !reflect.DeepEqual(gotSelector, selector) {
		t.Errorf("spec.selector.matchLabels = %v, want %v", gotSelector, selector)
	}

	rules, err := jwtRules(ra)
	if err != nil {
		t.Fatalf("read spec.jwtRules: %v", err)
	}
	if len(rules) != 1 {
		t.Fatalf("spec.jwtRules has %d entries, want 1", len(rules))
	}
	rule := rules[0]
	if got := rule["issuer"]; got != "https://issuer.example.internal/" {
		t.Errorf("jwtRules[0].issuer = %v, want the resolved issuer", got)
	}
	if got := rule["jwksUri"]; got != "https://issuer.example.internal/jwks/" {
		t.Errorf("jwtRules[0].jwksUri = %v, want the resolved JWKS URI", got)
	}
	// Audiences belong in the jwtRule: Istio enforces them during authentication,
	// so a wrong-audience token simply has no principal and is caught by the DENY
	// policy's unauthenticated rule (see populateRequestAuthentication).
	audiences, found, err := unstructured.NestedStringSlice(rule, "audiences")
	if err != nil || !found {
		t.Fatalf("read spec.jwtRules[0].audiences: found=%v err=%v", found, err)
	}
	if want := []string{"http-jwt-fixture", "second-audience"}; !reflect.DeepEqual(audiences, want) {
		t.Errorf("jwtRules[0].audiences = %v, want %v", audiences, want)
	}

	// No token-location override: the rule leaves the token in Istio's default
	// location, the standard `Authorization: Bearer <token>` header. A fromHeaders/
	// fromParams key here would mean the custom-header client contract came back —
	// that workaround only existed while these objects attached to the shared edge,
	// and the dedicated miura gateway (which is why they can be workload-scoped)
	// removed the reason for it.
	for _, key := range []string{"fromHeaders", "fromParams"} {
		if _, found, err := unstructured.NestedFieldNoCopy(rule, key); err != nil || found {
			t.Errorf("jwtRules[0].%s = %v (found=%v err=%v), want it omitted: the rule must use Istio's "+
				"default Authorization bearer header", key, rule[key], found, err)
		}
	}
}

func TestPopulateJWTDenyPolicy(t *testing.T) {
	selector := map[string]string{"app": "istio-gateway"}

	cases := []struct {
		name   string
		groups []string
		scopes []string
		// wantWhen lists the spec.rules[1:] when-clauses in order, each as
		// {key, values}.
		wantWhen []map[string]interface{}
	}{
		{
			// Audiences need no deny clause: a wrong-audience token is rejected by
			// the jwtRule, which yields no principal, which the first rule denies.
			name:     "audiences only, no claim clauses",
			wantWhen: nil,
		},
		{
			// groups is any-of, so one clause listing every acceptable group: the
			// rule matches (and denies) when the token's groups claim carries none of
			// them.
			name:   "requiredGroups is one any-of clause",
			groups: []string{"fixture-admins", "fixture-users"},
			wantWhen: []map[string]interface{}{
				{"key": jwtGroupsClaim, "values": []string{"fixture-admins", "fixture-users"}},
			},
		},
		{
			// requiredScopes is all-of, so one rule per scope: the clauses cannot share
			// a rule, because clauses within a rule are ANDed (that would deny only a
			// token missing *every* scope), while rules themselves union.
			name:   "requiredScopes is one rule per scope",
			scopes: []string{"fixture:read", "fixture:write"},
			wantWhen: []map[string]interface{}{
				{"key": jwtScopeClaim, "values": []string{"fixture:read"}},
				{"key": jwtScopeClaim, "values": []string{"fixture:write"}},
			},
		},
		{
			name:   "groups and scopes together",
			groups: []string{"fixture-admins"},
			scopes: []string{"fixture:read"},
			wantWhen: []map[string]interface{}{
				{"key": jwtGroupsClaim, "values": []string{"fixture-admins"}},
				{"key": jwtScopeClaim, "values": []string{"fixture:read"}},
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fn := jwtFunction([]string{"http-jwt-fixture"}, tc.groups, tc.scopes)
			ap := &unstructured.Unstructured{}
			ap.SetGroupVersionKind(istioAuthorizationPolicyGVK)
			if err := populateJWTDenyPolicy(ap, fn, "hello.apps.example.internal", selector); err != nil {
				t.Fatalf("populateJWTDenyPolicy: %v", err)
			}

			if got := ap.GetLabels()[labelManaged]; got != labelManagedValue {
				t.Errorf("policy label %s = %q, want %q", labelManaged, got, labelManagedValue)
			}
			if got := ap.GetLabels()[labelFunctionHost]; got != "hello.apps.example.internal" {
				t.Errorf("policy label %s = %q, want the function host", labelFunctionHost, got)
			}
			action, _, _ := unstructured.NestedString(ap.Object, "spec", "action")
			if action != "DENY" {
				t.Errorf("spec.action = %q, want DENY", action)
			}
			gotSelector, found, err := unstructured.NestedStringMap(ap.Object, "spec", "selector", "matchLabels")
			if err != nil || !found {
				t.Fatalf("read spec.selector.matchLabels: found=%v err=%v", found, err)
			}
			if !reflect.DeepEqual(gotSelector, selector) {
				t.Errorf("spec.selector.matchLabels = %v, want %v", gotSelector, selector)
			}

			rules, err := jwtRules(ap)
			if err != nil {
				t.Fatalf("read spec.rules: %v", err)
			}
			if len(rules) != 1+len(tc.wantWhen) {
				t.Fatalf("spec.rules has %d entries, want %d", len(rules), 1+len(tc.wantWhen))
			}

			// Every rule carries the same host scope, the unauthenticated rule
			// included. The policy selects onto the dedicated miura gateway, which serves
			// only function hosts — but a rule without to matches (and with action: DENY,
			// denies) every host on whatever workload the selector lands on, so the clause
			// is what keeps this correct if the flags are ever pointed at a shared edge.
			// That was the regression that took out the neighbouring hosts on the edge
			// (2026-12-06).
			for i, rule := range rules {
				to, found, err := unstructured.NestedSlice(rule, "to")
				if err != nil || !found || len(to) != 1 {
					t.Fatalf("read spec.rules[%d].to: to=%v found=%v err=%v", i, to, found, err)
				}
				toEntry, ok := to[0].(map[string]interface{})
				if !ok {
					t.Fatalf("spec.rules[%d].to[0] is %T, want map[string]interface{}", i, to[0])
				}
				operation, ok := toEntry["operation"].(map[string]interface{})
				if !ok {
					t.Fatalf("spec.rules[%d].to[0].operation is %T, want map[string]interface{}", i, toEntry["operation"])
				}
				hosts, found, err := unstructured.NestedStringSlice(operation, "hosts")
				if err != nil || !found {
					t.Fatalf("read spec.rules[%d].to[0].operation.hosts: found=%v err=%v", i, found, err)
				}
				if want := []string{"hello.apps.example.internal"}; !reflect.DeepEqual(hosts, want) {
					t.Errorf("spec.rules[%d].to[0].operation.hosts = %v, want %v", i, hosts, want)
				}
			}

			// Rule 1 is always the require-a-token rule: deny anything without a valid
			// principal. Without it the RequestAuthentication above would validate tokens
			// but never require one.
			if _, hasWhen := rules[0]["when"]; hasWhen {
				t.Error("spec.rules[0] (the unauthenticated rule) carries a when clause; it must be principal-only")
			}
			from, found, err := unstructured.NestedSlice(rules[0], "from")
			if err != nil || !found || len(from) != 1 {
				t.Fatalf("read spec.rules[0].from: from=%v found=%v err=%v", from, found, err)
			}
			source, ok := from[0].(map[string]interface{})["source"].(map[string]interface{})
			if !ok {
				t.Fatalf("spec.rules[0].from[0].source is %T, want map[string]interface{}", from[0])
			}
			notPrincipals, found, err := unstructured.NestedStringSlice(source, "notRequestPrincipals")
			if err != nil || !found {
				t.Fatalf("read spec.rules[0].from[0].source.notRequestPrincipals: found=%v err=%v", found, err)
			}
			if want := []string{"*"}; !reflect.DeepEqual(notPrincipals, want) {
				t.Errorf("notRequestPrincipals = %v, want %v", notPrincipals, want)
			}

			for i, want := range tc.wantWhen {
				when, found, err := unstructured.NestedSlice(rules[i+1], "when")
				if err != nil || !found || len(when) != 1 {
					t.Fatalf("read spec.rules[%d].when: when=%v found=%v err=%v", i+1, when, found, err)
				}
				clause, ok := when[0].(map[string]interface{})
				if !ok {
					t.Fatalf("spec.rules[%d].when[0] is %T, want map[string]interface{}", i+1, when[0])
				}
				if got := clause["key"]; got != want["key"] {
					t.Errorf("spec.rules[%d].when[0].key = %v, want %v", i+1, got, want["key"])
				}
				notValues, found, err := unstructured.NestedStringSlice(clause, "notValues")
				if err != nil || !found {
					t.Fatalf("read spec.rules[%d].when[0].notValues: found=%v err=%v", i+1, found, err)
				}
				if wantValues, ok := want["values"].([]string); ok && !reflect.DeepEqual(notValues, wantValues) {
					t.Errorf("spec.rules[%d].when[0].notValues = %v, want %v", i+1, notValues, wantValues)
				}
				if _, hasValues := clause["values"]; hasValues {
					t.Errorf("spec.rules[%d].when[0] has a values clause; a DENY rule must match when the claim lacks the value", i+1)
				}
			}
		})
	}
}

// jwtRules reads spec.rules out of an AuthorizationPolicy as a list of maps.
func jwtRules(obj *unstructured.Unstructured) ([]map[string]interface{}, error) {
	rules, _, err := unstructured.NestedSlice(obj.Object, "spec", "rules")
	if err != nil {
		return nil, err
	}
	out := make([]map[string]interface{}, 0, len(rules))
	for _, rule := range rules {
		typed, ok := rule.(map[string]interface{})
		if !ok {
			return nil, fmt.Errorf("spec.rules entry is %T, want map[string]interface{}", rule)
		}
		out = append(out, typed)
	}
	return out, nil
}

// TestEffectiveJWTIssuer pins the precedence the DENY policy and
// RequestAuthentication are built from: a Function's own pair wins as a pair, else
// the operator-wide flags, and a pair with either half empty comes back empty so
// reconcileJWTAuth settles at IssuerMissing instead of writing against half a
// provider configuration.
func TestEffectiveJWTIssuer(t *testing.T) {
	cases := []struct {
		name       string
		opIssuer   string
		opJWKS     string
		specIssuer string
		specJWKS   string
		wantIssuer string
		wantJWKS   string
	}{
		{
			name:       "operator defaults are used when the spec is silent",
			opIssuer:   "https://op-issuer.example.internal/",
			opJWKS:     "https://op-issuer.example.internal/jwks/",
			wantIssuer: "https://op-issuer.example.internal/",
			wantJWKS:   "https://op-issuer.example.internal/jwks/",
		},
		{
			name:       "a spec pair overrides both halves",
			opIssuer:   "https://op-issuer.example.internal/",
			opJWKS:     "https://op-issuer.example.internal/jwks/",
			specIssuer: "https://spec-issuer.example.internal/",
			specJWKS:   "https://spec-issuer.example.internal/jwks/",
			wantIssuer: "https://spec-issuer.example.internal/",
			wantJWKS:   "https://spec-issuer.example.internal/jwks/",
		},
		{
			name:       "no spec pair and no operator pair is nothing to validate against",
			wantIssuer: "",
			wantJWKS:   "",
		},
		{
			name:       "half an operator pair is still nothing to validate against",
			opIssuer:   "https://op-issuer.example.internal/",
			wantIssuer: "https://op-issuer.example.internal/",
			wantJWKS:   "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := &FunctionReconciler{Config: &config.Config{
				DefaultJWTIssuer: tc.opIssuer,
				DefaultJWKSURI:   tc.opJWKS,
			}}
			fn := jwtFunction([]string{"aud"}, nil, nil)
			fn.Spec.Triggers.HTTP.Auth.JWT.Issuer = tc.specIssuer
			fn.Spec.Triggers.HTTP.Auth.JWT.JWKSURI = tc.specJWKS

			issuer, jwksURI := r.effectiveJWTIssuer(fn)
			if issuer != tc.wantIssuer || jwksURI != tc.wantJWKS {
				t.Errorf("effectiveJWTIssuer() = %q, %q, want %q, %q", issuer, jwksURI, tc.wantIssuer, tc.wantJWKS)
			}
		})
	}
}

func TestReconcileJWTAuthGatedOff(t *testing.T) {
	// A nil Client proves the opt-out path performs no API access at all: any
	// Get/List/Create would panic here. The Function is a fully configured Jwt
	// Function with an operator-wide issuer pair, so only the gate keeps this path
	// away from the client.
	cfg := jwtTestConfig()
	cfg.EnsureFunctionGateway = false
	r := &FunctionReconciler{Config: cfg}
	fn := jwtFunction([]string{"http-jwt-fixture"}, []string{"fixture-admins"}, []string{"fixture:read"})

	if err := r.reconcileJWTAuth(context.Background(), fn); err != nil {
		t.Fatalf("reconcileJWTAuth with --ensure-function-gateway=false: %v", err)
	}

	// The opt-out must not make a Jwt Function look healthy: AuthConfigured is in
	// Ready's AND for this spec, so it is set False with an explanation instead of
	// being left absent.
	cond := findCondition(t, fn, miurav1alpha1.ConditionAuthConfigured)
	if cond.Status != metav1.ConditionFalse || cond.Reason != reasonAuthFailed {
		t.Errorf("AuthConfigured = %s/%s, want False/%s", cond.Status, cond.Reason, reasonAuthFailed)
	}
}

// TestJWTAuthSweepStaleness pins the predicate the label sweep uses to decide
// whether a managed JWT object still describes a live requirement. It has to agree
// with reconcileJWTAuth: anything jwtAuthDesired rejects is deleted on the next
// reconcile of any Function, and anything it accepts is kept. Attribution is tested
// alongside it because an object without the function labels is not miura's to
// delete.
func TestJWTAuthSweepStaleness(t *testing.T) {
	r := &FunctionReconciler{Config: jwtTestConfig()}

	cases := []struct {
		name string
		spec func(fn *miurav1alpha1.Function)
		want bool
	}{
		{
			name: "jwt on the managed gateway is kept",
			spec: func(fn *miurav1alpha1.Function) {},
			want: true,
		},
		{
			name: "no http trigger is stale",
			spec: func(fn *miurav1alpha1.Function) {
				fn.Spec.Triggers.HTTP = nil
				fn.Spec.Triggers.Schedules = []miurav1alpha1.ScheduleTrigger{{Cron: "0 2 * * *"}}
			},
			want: false,
		},
		{
			name: "mode None is stale",
			spec: func(fn *miurav1alpha1.Function) {
				fn.Spec.Triggers.HTTP.Auth = miurav1alpha1.AuthSpec{Mode: miurav1alpha1.AuthModeNone}
			},
			want: false,
		},
		{
			name: "another gateway is stale: its owner decides its auth",
			spec: func(fn *miurav1alpha1.Function) {
				fn.Spec.Triggers.HTTP.Gateway = &miurav1alpha1.GatewayRef{Name: "other-gateway"}
			},
			want: false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			fn := jwtFunction([]string{"http-jwt-fixture"}, nil, nil)
			tc.spec(fn)
			if got := r.jwtAuthDesired(fn); got != tc.want {
				t.Errorf("jwtAuthDesired() = %v, want %v", got, tc.want)
			}
		})
	}

	fn := jwtFunction([]string{"http-jwt-fixture"}, nil, nil)
	obj := &unstructured.Unstructured{}
	setManagedLabels(obj, map[string]string{
		labelFunction: fn.Name, labelFunctionNamespace: fn.Namespace,
	})
	if name, namespace, ok := managedJWTFunction(obj); !ok || name != fn.Name || namespace != fn.Namespace {
		t.Errorf("managedJWTFunction() = %q, %q, %v, want %q, %q, true", name, namespace, ok, fn.Name, fn.Namespace)
	}

	unattributed := &unstructured.Unstructured{}
	setManagedLabels(unattributed, nil)
	if _, _, ok := managedJWTFunction(unattributed); ok {
		t.Error("managedJWTFunction() attributed an object with no function labels; miura must not delete objects it cannot attribute")
	}
}
