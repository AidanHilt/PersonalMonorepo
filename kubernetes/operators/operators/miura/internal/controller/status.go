package controller

import (
	"fmt"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	miurav1alpha1 "miura/api/v1alpha1"
)

const (
	reasonReady    = "Ready"
	reasonNotReady = "ComponentNotReady"

	// Routed's reasons. Since 2026-12-12 Routed simply reports the generated
	// Knative Service's own routing state (see applyServingStatus), so these name
	// the three states that state can be in rather than anything miura decides.
	reasonRoutedConfigured = "Configured"
	reasonRoutedFailed     = "Failed"
	reasonRoutedNotReady   = "NotReady"

	// AuthConfigured's reasons. Configured and Failed are the reconciled / failed
	// halves of the JWT objects auth.go writes; IssuerMissing is a settled outcome
	// rather than an error — the Function asked for Jwt but neither its spec nor
	// the operator-wide --default-jwt-issuer/--default-jwt-jwks-uri supplies a
	// complete issuer/jwksUri pair, so there is nothing to validate against and no
	// object was written.
	reasonAuthConfigured    = "Configured"
	reasonAuthFailed        = "Failed"
	reasonAuthIssuerMissing = "IssuerMissing"
)

// presentConditionTypes returns the condition types expected for fn's
// current spec. SourceResolved, Built and PlatformReady are always present
// once reconciliation has run past the paused check (PlatformReady gates the
// serving pipeline, see platform.go); Routed is only present when
// triggers.http is set, AuthConfigured only when
// triggers.http.auth.mode is Jwt, and EventingReady only when triggers has
// events or schedules. AuthConfigured is included for exactly the specs that
// make auth.go set it: a mode it never reconciles for would wedge Ready at
// False forever.
func presentConditionTypes(fn *miurav1alpha1.Function) []string {
	types := []string{
		miurav1alpha1.ConditionSourceResolved,
		miurav1alpha1.ConditionBuilt,
		miurav1alpha1.ConditionPlatformReady,
	}
	if fn.Spec.Triggers.HTTP != nil {
		types = append(types, miurav1alpha1.ConditionRouted)
		if fn.Spec.Triggers.HTTP.Auth.Mode == miurav1alpha1.AuthModeJwt {
			types = append(types, miurav1alpha1.ConditionAuthConfigured)
		}
	}
	if triggersNeedEventing(fn) {
		types = append(types, miurav1alpha1.ConditionEventingReady)
	}
	return types
}

// computeReady sets the Ready condition to the logical AND of whichever
// of presentConditionTypes(fn) are currently True, taking the reason and
// message of the first non-True condition found when it isn't.
func computeReady(fn *miurav1alpha1.Function) {
	status := metav1.ConditionTrue
	reason := reasonReady
	message := "all components ready"

	for _, t := range presentConditionTypes(fn) {
		c := meta.FindStatusCondition(fn.Status.Conditions, t)
		if c != nil && c.Status == metav1.ConditionTrue {
			continue
		}
		status = metav1.ConditionFalse
		if c != nil {
			reason = c.Reason
			message = c.Message
		} else {
			reason = reasonNotReady
			message = t + " has not been reconciled yet"
		}
		break
	}

	meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionReady,
		Status:             status,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: fn.Generation,
	})
}

// setPaused sets Ready=False/Paused and leaves every other condition
// (and any existing Knative Service) untouched, per spec.paused's
// documented behavior in docs/function.md.
func setPaused(fn *miurav1alpha1.Function) {
	meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionReady,
		Status:             metav1.ConditionFalse,
		Reason:             miurav1alpha1.ReasonReadyPaused,
		Message:            "spec.paused is true; polling and new builds are stopped",
		ObservedGeneration: fn.Generation,
	})
}

// applyServingStatus copies the generated Knative Service's own routing state
// onto fn: the Routed condition from the Service's RoutesReady condition, and
// status.url from the Service's status.url.
//
// Miura stopped authoring the external route on 2026-12-12 (net-istio does it
// from the Knative Serving instance's configuration — see IMPLEMENTERS.md,
// "Knative platform ownership"), so reporting the Knative Service's status is
// both the only honest answer and the one that cannot drift from what is
// actually routable. status.url therefore mirrors the Service's URL exactly: no
// path suffix, because the Function's pathPrefix is no longer part of any route.
//
// This is the base layer of the routing picture, not the whole of it: when
// reconcileDomainMappings (domainmapping.go) reconciles a DomainMapping for a
// custom host, applyDomainMappingStatus below folds the mapping's own state
// into what this wrote. With no mapping needed this answer is the whole truth.
//
// With no triggers.http the Service is cluster-local, so it has no external URL
// and no Routed condition, exactly as before.
func applyServingStatus(fn *miurav1alpha1.Function, svc *unstructured.Unstructured) {
	if fn.Spec.Triggers.HTTP == nil {
		fn.Status.URL = ""
		meta.RemoveStatusCondition(&fn.Status.Conditions, miurav1alpha1.ConditionRouted)
		return
	}

	fn.Status.URL = statusString(svc, "url")

	status := metav1.ConditionFalse
	reason := reasonRoutedNotReady
	message := fmt.Sprintf("%s %s/%s has not reported RoutesReady yet", svc.GetKind(), svc.GetNamespace(), svc.GetName())
	if routes, found := statusCondition(svc, "RoutesReady"); found {
		if routes.Status == metav1.ConditionTrue {
			status = metav1.ConditionTrue
			reason = reasonRoutedConfigured
			message = fmt.Sprintf("knative service routes ready: %s", fn.Status.URL)
		} else {
			reason = reasonRoutedFailed
			message = conditionDetail("knative service routes are not ready", routes)
		}
	}
	meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionRouted,
		Status:             status,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: fn.Generation,
	})
}

// applyDomainMappingStatus folds fn's DomainMapping's own Ready state into the
// routing picture applyServingStatus wrote from the Knative Service: with a
// mapping, Routed requires BOTH the Service's RoutesReady and the mapping's
// Ready, and status.url moves to the effective external host once the mapping
// is Ready — the Service's URL no longer describes where the Function is
// actually reachable. No new condition type and no new reasons: the mapping's
// state rides the existing Routed condition with the existing vocabulary,
// exactly the way RoutesReady itself is folded.
//
// Called only for a mapping that exists (see reconcileDomainMappings in
// domainmapping.go); with no mapping there is nothing to fold in and
// applyServingStatus's answer stands unchanged. The two outcomes:
//
//   - no Ready condition on the mapping (net-istio has not picked it up yet):
//     Routed=False/NotReady, with a message naming the mapping — a wait, like
//     the Service's own not-yet-reported case above;
//   - a Ready condition that is not True (False or Unknown):
//     Routed=False/Failed, with the mapping's own detail as the message, the
//     same shape the RoutesReady failure half uses.
//
// A Ready mapping changes url only: Routed stays whatever RoutesReady earned
// (a mapping ready onto a Service whose RoutesReady failed is still not
// routed, and Failed is the honest reason), while status.url switches to
// http://<mapping name> — a DomainMapping's name IS the fqdn it serves, so
// the effective host is its name verbatim.
func applyDomainMappingStatus(fn *miurav1alpha1.Function, dm *unstructured.Unstructured) {
	cond, found := statusCondition(dm, "Ready")
	if found && cond.Status == metav1.ConditionTrue {
		fn.Status.URL = fmt.Sprintf("http://%s", dm.GetName())
		return
	}

	status := metav1.ConditionFalse
	reason := reasonRoutedNotReady
	message := fmt.Sprintf("domainmapping %s/%s has not reported Ready yet", dm.GetNamespace(), dm.GetName())
	if found {
		reason = reasonRoutedFailed
		message = conditionDetail("domainmapping is not ready", cond)
	}
	meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionRouted,
		Status:             status,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: fn.Generation,
	})
}
