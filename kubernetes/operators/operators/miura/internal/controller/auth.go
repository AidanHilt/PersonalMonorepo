package controller

import (
	"context"
	"fmt"
	"strings"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	miurav1alpha1 "miura/api/v1alpha1"
)

// The operator owns JWT authentication for its Functions: one
// RequestAuthentication (the validation rule) and one DENY AuthorizationPolicy
// (the enforcement rule) per `auth.mode: Jwt` Function, both in the edge gateway
// workloads' namespace next to the always-present miura-allow-* ALLOW policy from
// gateway.go. That namespace is the DEDICATED miura gateway's
// (--default-gateway-namespace, `miura-gateway` by default), not the shared edge
// the rest of the cluster ingresses through — see IMPLEMENTERS.md, "Dedicated
// function gateway", for why a workload-scoped RequestAuthentication forces a
// proxy of its own.
//
// They live in the gateway namespace, not the Function's, for the same reason the
// allow policy does: an Istio security object only attaches to workloads in its
// own namespace, and the workloads that terminate requests are the edge gateway's.
// A cross-namespace object cannot carry an owner reference, so the same label
// scheme and label sweep that gateway.go uses is what garbage-collects these (see
// setManagedLabels/sweepJWTAuth below and IMPLEMENTERS.md "Edge allow policies").
//
// Two objects, not one, and never folded into the ALLOW policy: Istio unions ALLOW
// policies, so another ALLOW on the same host would let a request past that miura's
// own ALLOW matched — a JWT requirement expressed as an ALLOW clause is only as
// strong as the weakest ALLOW policy on the workload. DENY wins over any ALLOW, and
// DENY rules union too (a request is denied when *any* rule matches), which is what
// makes the layered rule set below work.
var istioRequestAuthenticationGVK = schema.GroupVersionKind{
	Group:   "security.istio.io",
	Version: "v1",
	Kind:    "RequestAuthentication",
}

const (
	// Deterministic name prefixes for the two auth objects. Function names are
	// capped at 40 characters and namespaces at 63, so the longest of these
	// ("miura-jwt-deny-" + 40 + "-" + 63 = 119 characters) is comfortably inside
	// the 253-character object-name limit, exactly like ingressPolicyName. Deriving
	// the names rather than recording them is what lets ensure and delete address
	// the objects without a lookup (see IMPLEMENTERS.md "Deterministic names").
	jwtRequestAuthenticationPrefix = "miura-jwt-"
	jwtDenyPolicyPrefix            = "miura-jwt-deny-"

	// jwtGroupsClaim and jwtScopeClaim are the two token claims the Function API
	// reads, as Istio condition keys. Istio always treats the scope (and
	// permission) claim as space-delimited, so `request.auth.claims[scope]` matches
	// an individual scope out of the token's space-separated list rather than the
	// whole string.
	jwtGroupsClaim = "request.auth.claims[groups]"
	jwtScopeClaim  = "request.auth.claims[scope]"
)

// reconcileJWTAuth reconciles the operator's JWT enforcement objects for fn:
// fn's RequestAuthentication + DENY AuthorizationPolicy (including deleting them
// when triggers.http is gone, the mode is not Jwt, or fn moved to another
// gateway), and the sweep of orphaned objects left by Functions that no longer
// exist or no longer ask for JWT.
//
// Everything here is gated on --ensure-function-gateway, the same flag that owns
// the ALLOW policies: one flag owns everything miura writes into the gateway
// namespace, so a deployment supplying its own edge objects opts out of all of
// them at once. With the flag off this performs no read or write there at all; a
// Jwt Function still reports AuthConfigured=False (with the flag named in the
// message) rather than Ready=True for an enforcement rule miura did not write.
//
// A Function whose effective issuer/JWKS pair is incomplete is a settled,
// user-visible failure rather than an error: no object is written (or left
// behind), AuthConfigured is set False with reason IssuerMissing, and Ready reads
// False through the condition AND. Requeueing would only repeat the same answer
// until the spec or the operator's flags change, and the next poll-triggered
// reconcile (or a spec edit) picks it up.
func (r *FunctionReconciler) reconcileJWTAuth(ctx context.Context, fn *miurav1alpha1.Function) error {
	if !r.Config.EnsureFunctionGateway {
		// The opt-out covers everything miura writes into the gateway namespace, these
		// two objects included, and touches no client at all (see
		// TestReconcileJWTAuthGatedOff's nil Client). A Function that still asks for Jwt
		// is not silently reported healthy, though: AuthConfigured is present in Ready's
		// AND for every Jwt spec, so it is set False here with an explanation rather than
		// left absent and misleadingly worded "has not been reconciled yet".
		if r.jwtAuthDesired(fn) {
			meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
				Type:               miurav1alpha1.ConditionAuthConfigured,
				Status:             metav1.ConditionFalse,
				Reason:             reasonAuthFailed,
				Message:            "--ensure-function-gateway=false: miura does not manage the edge objects, so this Function's JWT requirement is not enforced by miura",
				ObservedGeneration: fn.Generation,
			})
		}
		return nil
	}
	selector, err := r.Config.GatewaySelectorLabels()
	if err != nil {
		return err
	}

	host, hasHTTP := r.httpHost(fn)
	if !hasHTTP || !r.jwtAuthDesired(fn) {
		// No JWT requirement any more: miura must not leave an enforcement object
		// behind that the Function's spec no longer explains. Dropping mode back to
		// None (or removing triggers.http) has to remove the condition too, exactly
		// as applyServingStatus removes Routed when http goes away.
		meta.RemoveStatusCondition(&fn.Status.Conditions, miurav1alpha1.ConditionAuthConfigured)
		if err := r.deleteJWTAuth(ctx, fn); err != nil {
			return err
		}
		return r.sweepJWTAuth(ctx, fn)
	}

	issuer, jwksURI := r.effectiveJWTIssuer(fn)
	if issuer == "" || jwksURI == "" {
		// mode: Jwt with neither the Function's spec nor the operator-wide flags
		// supplying a complete issuer/jwksUri pair. Nothing can be validated against
		// half a pair, so write no object at all — and remove any object a previous
		// reconcile wrote, or a spec edit that unset the pair would silently keep
		// enforcing the old provider.
		if err := r.deleteJWTAuth(ctx, fn); err != nil {
			return err
		}
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:   miurav1alpha1.ConditionAuthConfigured,
			Status: metav1.ConditionFalse,
			Reason: reasonAuthIssuerMissing,
			Message: "triggers.http.auth.jwt.issuer and jwksUri are unset and the operator has no " +
				"--default-jwt-issuer/--default-jwt-jwks-uri configured; no RequestAuthentication was written",
			ObservedGeneration: fn.Generation,
		})
		return r.sweepJWTAuth(ctx, fn)
	}

	if err := r.ensureRequestAuthentication(ctx, fn, host, issuer, jwksURI, selector); err != nil {
		return err
	}
	if err := r.ensureJWTDenyPolicy(ctx, fn, host, selector); err != nil {
		return err
	}
	meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
		Type:   miurav1alpha1.ConditionAuthConfigured,
		Status: metav1.ConditionTrue,
		Reason: reasonAuthConfigured,
		Message: fmt.Sprintf("jwt authentication reconciled: requestauthentication/%s and authorizationpolicy/%s in %s",
			requestAuthenticationName(fn), jwtDenyPolicyName(fn), r.Config.DefaultGatewayNamespace),
		ObservedGeneration: fn.Generation,
	})
	return r.sweepJWTAuth(ctx, fn)
}

// jwtAuthDesired reports whether fn's spec asks miura to enforce JWT auth: an
// HTTP trigger with mode Jwt, on the gateway miura is configured for. A Function
// pointing at some other Gateway is left entirely to that Gateway's owner, the
// same rule usesManagedGateway applies to the ALLOW policy.
func (r *FunctionReconciler) jwtAuthDesired(fn *miurav1alpha1.Function) bool {
	http := fn.Spec.Triggers.HTTP
	if http == nil || http.Auth.Mode != miurav1alpha1.AuthModeJwt {
		return false
	}
	// mode: Jwt guarantees auth.jwt is set (CEL), but a hand-edited or
	// pre-validation object must not panic the reconciler.
	return http.Auth.JWT != nil && r.usesManagedGateway(fn)
}

// effectiveJWTIssuer resolves the issuer/JWKS URI pair the Function's tokens are
// validated against: the per-Function override when set, else the operator-wide
// --default-jwt-issuer/--default-jwt-jwks-uri. The pair is resolved as a pair —
// the API makes the two spec fields both-or-neither — and either half coming back
// empty is what reconcileJWTAuth reports as IssuerMissing.
func (r *FunctionReconciler) effectiveJWTIssuer(fn *miurav1alpha1.Function) (issuer, jwksURI string) {
	if http := fn.Spec.Triggers.HTTP; http != nil && http.Auth.JWT != nil {
		issuer = http.Auth.JWT.Issuer
		jwksURI = http.Auth.JWT.JWKSURI
	}
	if issuer == "" {
		issuer = r.Config.DefaultJWTIssuer
	}
	if jwksURI == "" {
		jwksURI = r.Config.DefaultJWKSURI
	}
	return issuer, jwksURI
}

// requestAuthenticationName is the deterministic name of fn's
// RequestAuthentication: 10 + 40 + 1 + 63 = 114 characters at worst.
func requestAuthenticationName(fn *miurav1alpha1.Function) string {
	return fmt.Sprintf("%s%s-%s", jwtRequestAuthenticationPrefix, fn.Name, fn.Namespace)
}

// jwtDenyPolicyName is the deterministic name of fn's DENY AuthorizationPolicy:
// 15 + 40 + 1 + 63 = 119 characters at worst.
func jwtDenyPolicyName(fn *miurav1alpha1.Function) string {
	return fmt.Sprintf("%s%s-%s", jwtDenyPolicyPrefix, fn.Name, fn.Namespace)
}

// ensureRequestAuthentication creates or updates fn's RequestAuthentication: the
// rule that tells the edge which issuers/audiences to validate a JWT against, and
// where to fetch the signing keys. Validation is all it does — a request without a
// token is still let through by this object, which is why the DENY policy below
// exists.
func (r *FunctionReconciler) ensureRequestAuthentication(ctx context.Context, fn *miurav1alpha1.Function, host, issuer, jwksURI string, selector map[string]string) error {
	ra := &unstructured.Unstructured{}
	ra.SetGroupVersionKind(istioRequestAuthenticationGVK)
	ra.SetName(requestAuthenticationName(fn))
	ra.SetNamespace(r.Config.DefaultGatewayNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, ra, func() error {
		return populateRequestAuthentication(ra, fn, host, issuer, jwksURI, selector)
	})
	if err != nil {
		return fmt.Errorf("reconcile request authentication %s/%s: %w", ra.GetNamespace(), ra.GetName(), err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled function request authentication",
			"requestauthentication", ra.GetName(), "namespace", ra.GetNamespace(),
			"function", fn.Namespace+"/"+fn.Name, "issuer", issuer, "operation", op)
	}
	return nil
}

// populateRequestAuthentication fills ra with a RequestAuthentication whose single
// jwtRule validates tokens for fn: the resolved issuer and JWKS URI, plus the
// Function's audiences. The rule deliberately leaves the token location at Istio's
// default, the standard `Authorization: Bearer <token>` header, so the client
// contract is the ordinary one.
//
// That is only safe because this object attaches to the DEDICATED miura gateway
// (--default-gateway-selector/-namespace), whose envoy serves nothing but function
// hosts: a RequestAuthentication is workload-scoped — istio has no host or
// listener scoping for it, and the Gateway API targetRef variant needs CRDs this
// cluster does not install — so on shared pods it would parse every request's
// standard header, and reject the bearer tokens of the hosts it knows nothing
// about. That is exactly what happened on staging on 2026-12-06 (vault and the IdP
// became unreachable), and it is why the stack installs a second gateway instead of
// moving the token to a custom header: see IMPLEMENTERS.md, "Dedicated function
// gateway".
//
// Audiences belong in the jwtRule rather than in a DENY clause because Istio
// enforces them during authentication ("a JWT containing any of these audiences
// will be accepted") — a wrong-audience token is simply not a valid token, so it
// yields no principal and is caught by the DENY policy's unauthenticated rule. The
// same is true of signature and issuer checks. Everything the API models as an
// any-of/all-of over *claims* has no jwtRule equivalent and therefore lives in the
// DENY policy.
func populateRequestAuthentication(ra *unstructured.Unstructured, fn *miurav1alpha1.Function, host, issuer, jwksURI string, selector map[string]string) error {
	setManagedLabels(ra, map[string]string{
		labelFunction:          fn.Name,
		labelFunctionNamespace: fn.Namespace,
		labelFunctionHost:      host,
	})
	jwtRule := map[string]interface{}{
		"issuer":  issuer,
		"jwksUri": jwksURI,
	}
	if http := fn.Spec.Triggers.HTTP; http != nil && http.Auth.JWT != nil {
		jwtRule["audiences"] = stringValues(http.Auth.JWT.Audiences)
	}
	return unstructured.SetNestedMap(ra.Object, map[string]interface{}{
		"selector": map[string]interface{}{
			"matchLabels": matchLabelsValue(selector),
		},
		"jwtRules": []interface{}{jwtRule},
	}, "spec")
}

// ensureJWTDenyPolicy creates or updates fn's DENY AuthorizationPolicy, the object
// that actually requires a token.
func (r *FunctionReconciler) ensureJWTDenyPolicy(ctx context.Context, fn *miurav1alpha1.Function, host string, selector map[string]string) error {
	ap := &unstructured.Unstructured{}
	ap.SetGroupVersionKind(istioAuthorizationPolicyGVK)
	ap.SetName(jwtDenyPolicyName(fn))
	ap.SetNamespace(r.Config.DefaultGatewayNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, ap, func() error {
		return populateJWTDenyPolicy(ap, fn, host, selector)
	})
	if err != nil {
		return fmt.Errorf("reconcile jwt authorization policy %s/%s: %w", ap.GetNamespace(), ap.GetName(), err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled function jwt deny policy",
			"authorizationpolicy", ap.GetName(), "namespace", ap.GetNamespace(),
			"function", fn.Namespace+"/"+fn.Name, "host", host, "operation", op)
	}
	return nil
}

// populateJWTDenyPolicy fills ap with an action: DENY policy, host-scoped to fn's
// single external host, that rejects anything the RequestAuthentication above did
// not authenticate and anything whose claims miss the Function's requirements.
//
// The rules union (Istio denies when any rule matches), which is what lets each
// requirement be one independent rule:
//
//   - no principal at all (a request with no token, an invalid one, or one whose
//     issuer/audience/signature/jwks lookup failed — RequestAuthentication turns
//     all of those into "no principal" rather than a rejection of its own);
//   - requiredGroups: the token's groups claim carries none of the listed groups
//     (any-of, i.e. one notValues clause listing them all);
//   - requiredScopes: one rule per scope, because requiredScopes is all-of — every
//     scope must be present, so a missing one is enough to deny, and folding them
//     into one rule would need *all* of them to be missing (clauses within a rule
//     are ANDed).
//
// The notValues clauses are the intended reading of Istio's negative match: a
// claim whose value is not in the list fails the rule, and an absent claim reads
// as "not in the list" and is denied too. That second half is the case no claim
// clause can otherwise cover: an authenticated token that simply omits the
// groups/scope claim has a principal, so the unauthenticated rule above lets it
// through, and only the notValues clause can reject it. The two layers therefore
// split cleanly — notRequestPrincipals catches "no valid token", the notValues
// clauses catch "valid token, insufficient claims" — and together they deny every
// request that fails either. Istio's conditions reference is the authority for the
// absent-attribute case; it is recorded here so a future change has to re-read it
// rather than infer the semantics from the object shape.
//
// Path prefix plays no part: net-istio routes a Function's whole host to its
// Knative Service (see IMPLEMENTERS.md "Routing: why miura publishes none"), so a
// host-scoped rule covers every path the Function can answer on.
//
// Host scoping is per-rule and load-bearing, not policy-level: every rule below
// carries to[].operation.hosts = [host]. These policies attach to the dedicated
// miura gateway's pods (--default-gateway-selector), which serve function hosts
// only — but the host clause is what keeps the rule correct rather than merely
// convenient: any Istio rule without to matches all of that proxy's traffic, and a
// hostless DENY would deny the Function's neighbours (observed live on the shared
// edge on 2026-12-06: vault and the IdP on staging), not just this Function's host.
// Pointing the flags back at a shared edge makes that difference the difference
// between working and not, which is why the clause survives the dedicated gateway.
// The ALLOW policy in gateway.go has always carried the same clause for the same
// reason.
func populateJWTDenyPolicy(ap *unstructured.Unstructured, fn *miurav1alpha1.Function, host string, selector map[string]string) error {
	setManagedLabels(ap, map[string]string{
		labelFunction:          fn.Name,
		labelFunctionNamespace: fn.Namespace,
		labelFunctionHost:      host,
	})
	return unstructured.SetNestedMap(ap.Object, map[string]interface{}{
		"action": "DENY",
		"selector": map[string]interface{}{
			"matchLabels": matchLabelsValue(selector),
		},
		"rules": jwtDenyRules(fn, host),
	}, "spec")
}

// jwtDenyRules builds the DENY rule list described above. Every rule it returns is
// host-scoped: rules without a to clause match every host the edge gateway pods
// serve, which is the whole edge, not this Function's host.
func jwtDenyRules(fn *miurav1alpha1.Function, host string) []interface{} {
	rules := []interface{}{
		map[string]interface{}{
			"from": []interface{}{
				map[string]interface{}{
					"source": map[string]interface{}{
						"notRequestPrincipals": []interface{}{"*"},
					},
				},
			},
			"to": jwtHostScope(host),
		},
	}

	http := fn.Spec.Triggers.HTTP
	if http == nil || http.Auth.JWT == nil {
		return rules
	}
	if groups := http.Auth.JWT.RequiredGroups; len(groups) > 0 {
		rules = append(rules, jwtClaimDenyRule(jwtGroupsClaim, groups, host))
	}
	for _, scope := range http.Auth.JWT.RequiredScopes {
		rules = append(rules, jwtClaimDenyRule(jwtScopeClaim, []string{scope}, host))
	}
	return rules
}

// jwtClaimDenyRule is one DENY rule that matches when the token's claim does not
// carry any of values, scoped to host for the reason jwtDenyRules records.
func jwtClaimDenyRule(claim string, values []string, host string) map[string]interface{} {
	return map[string]interface{}{
		"when": []interface{}{
			map[string]interface{}{
				"key":       claim,
				"notValues": stringValues(values),
			},
		},
		"to": jwtHostScope(host),
	}
}

// jwtHostScope is the to clause every DENY rule carries: the Function's single
// external host, in the same shape populateAuthorizationPolicy uses for its ALLOW
// rule. It exists as one function so "a rule must be host-scoped" has exactly one
// expression to keep true.
func jwtHostScope(host string) []interface{} {
	return []interface{}{
		map[string]interface{}{
			"operation": map[string]interface{}{
				"hosts": []interface{}{host},
			},
		},
	}
}

// matchLabelsValue renders the configured selector into the JSON shape an
// unstructured spec.selector.matchLabels needs.
func matchLabelsValue(selector map[string]string) map[string]interface{} {
	matchLabels := map[string]interface{}{}
	for key, value := range selector {
		matchLabels[key] = value
	}
	return matchLabels
}

// stringValues renders a []string as the []interface{} an unstructured object
// needs.
func stringValues(values []string) []interface{} {
	out := make([]interface{}, 0, len(values))
	for _, value := range values {
		out = append(out, value)
	}
	return out
}

// deleteJWTAuth removes fn's RequestAuthentication and DENY policy, if any. No
// owner reference means Kubernetes will not do it when triggers.http goes away or
// the mode changes, so the reconcile that notices does.
func (r *FunctionReconciler) deleteJWTAuth(ctx context.Context, fn *miurav1alpha1.Function) error {
	ra := &unstructured.Unstructured{}
	ra.SetGroupVersionKind(istioRequestAuthenticationGVK)
	ra.SetName(requestAuthenticationName(fn))
	ra.SetNamespace(r.Config.DefaultGatewayNamespace)
	if err := r.deleteJWTManagedObject(ctx, ra, "request authentication"); err != nil {
		return err
	}

	ap := &unstructured.Unstructured{}
	ap.SetGroupVersionKind(istioAuthorizationPolicyGVK)
	ap.SetName(jwtDenyPolicyName(fn))
	ap.SetNamespace(r.Config.DefaultGatewayNamespace)
	return r.deleteJWTManagedObject(ctx, ap, "jwt authorization policy")
}

// deleteJWTManagedObject is deleteJWTAuth's per-kind half: Get, then Delete,
// ignoring NotFound on both sides.
func (r *FunctionReconciler) deleteJWTManagedObject(ctx context.Context, obj *unstructured.Unstructured, kind string) error {
	if err := r.Get(ctx, client.ObjectKeyFromObject(obj), obj); err != nil {
		if apierrors.IsNotFound(err) {
			return nil
		}
		return fmt.Errorf("get %s for deletion: %w", kind, err)
	}
	if err := r.Delete(ctx, obj); err != nil && !apierrors.IsNotFound(err) {
		return fmt.Errorf("delete %s: %w", kind, err)
	}
	return nil
}

// sweepJWTAuth deletes managed JWT objects that no longer describe a live,
// Jwt-authenticated Function on the managed gateway — the same eventual-cleanup
// contract as sweepFunctionIngressPolicies, for the same reason (no owner reference
// across namespaces, and no finalizer on Function).
//
// Two kinds are swept separately because the two object kinds are named apart:
// RequestAuthentication objects all start with jwtRequestAuthenticationPrefix,
// while the gateway namespace also holds the ALLOW policies from gateway.go, so
// the AuthorizationPolicy sweep must only look at names starting with
// jwtDenyPolicyPrefix — the allow policies carry the identical miura.io/* labels
// and must not be judged by a Jwt-only predicate.
func (r *FunctionReconciler) sweepJWTAuth(ctx context.Context, current *miurav1alpha1.Function) error {
	if err := r.sweepJWTAuthKind(ctx, current, istioRequestAuthenticationGVK, jwtRequestAuthenticationPrefix, requestAuthenticationName); err != nil {
		return err
	}
	return r.sweepJWTAuthKind(ctx, current, istioAuthorizationPolicyGVK, jwtDenyPolicyPrefix, jwtDenyPolicyName)
}

// sweepJWTAuthKind is sweepJWTAuth for one object kind: nameFor derives an object's
// name from a Function, and prefix is how objects of that kind are told apart from
// anything else miura manages in the same namespace.
func (r *FunctionReconciler) sweepJWTAuthKind(ctx context.Context, current *miurav1alpha1.Function, gvk schema.GroupVersionKind, prefix string, nameFor func(*miurav1alpha1.Function) string) error {
	namespace := r.Config.DefaultGatewayNamespace
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(gvk.GroupVersion().WithKind(gvk.Kind + "List"))
	if err := r.List(ctx, list,
		client.InNamespace(namespace),
		client.MatchingLabels{labelManaged: labelManagedValue},
	); err != nil {
		return fmt.Errorf("list managed %s objects in %s: %w", gvk.Kind, namespace, err)
	}

	logger := log.FromContext(ctx)
	for i := range list.Items {
		obj := &list.Items[i]
		if !strings.HasPrefix(obj.GetName(), prefix) {
			continue
		}
		if obj.GetName() == nameFor(current) {
			// Just reconciled above; the cache may not reflect that write yet.
			continue
		}
		functionName, functionNamespace, attributable := managedJWTFunction(obj)
		if !attributable {
			continue
		}

		var target miurav1alpha1.Function
		err := r.Get(ctx, client.ObjectKey{Namespace: functionNamespace, Name: functionName}, &target)
		if err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("get function %s/%s while sweeping %s: %w", functionNamespace, functionName, obj.GetName(), err)
		}
		if err == nil && r.jwtAuthDesired(&target) {
			continue
		}

		if err := r.Delete(ctx, obj); err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete stale %s %s: %w", gvk.Kind, obj.GetName(), err)
		}
		logger.Info("deleted stale managed jwt auth object",
			"kind", gvk.Kind, "name", obj.GetName(), "namespace", namespace,
			"function", functionNamespace+"/"+functionName)
	}
	return nil
}

// managedJWTFunction reads the Function a managed JWT object attributes itself to.
// Objects without the function labels are not attributable and are left alone — a
// version of miura that did not write them must not delete them.
func managedJWTFunction(obj *unstructured.Unstructured) (name, namespace string, ok bool) {
	labels := obj.GetLabels()
	name = labels[labelFunction]
	namespace = labels[labelFunctionNamespace]
	return name, namespace, name != "" && namespace != ""
}
