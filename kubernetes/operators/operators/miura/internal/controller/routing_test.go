package controller

// This file is a retirement stub, kept only because this dispatch could not
// delete files. DELETE IT: `routing_test.go` pinned the shape of miura's own
// Istio VirtualService (populateVirtualService, functionServiceHost), which was
// retired on 2026-12-12 — see routing.go's stub comment and IMPLEMENTERS.md,
// "Knative platform ownership".
//
// Its coverage did not disappear with it:
//
//   - the host a Function is served under is still pinned, by
//     TestHTTPHost in gateway_test.go (the AuthorizationPolicy's host source);
//   - the route miura reports is now the Knative Service's own, pinned by the
//     platform/status tests in platform_test.go and serving_test.go.
