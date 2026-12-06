package controller

// Retired 2026-12-12 with miura's own Istio VirtualService (populateVirtualService,
// functionServiceHost); see `git log -- routing_test.go` and IMPLEMENTERS.md
// "Knative platform ownership". The host it pinned is still covered by TestHTTPHost
// in gateway_test.go. Safe to DELETE.
