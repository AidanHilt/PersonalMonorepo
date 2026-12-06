package controller

// This file is a retirement stub, kept only because this dispatch could not
// delete files. DELETE IT: `routing.go` held miura's own Istio VirtualService
// plus the helpers (httpHost, gatewayRef, functionServiceHost) that fed it.
//
// Retired 2026-12-12, together with the Istio Gateway object miura used to
// manage (see IMPLEMENTERS.md, "Knative platform ownership"). The reason is the
// host collision that made the external path never work:
//
//   - net-istio generates an external VirtualService per Knative Service, bound
//     to the knative-serving/knative-ingress-gateway Gateway (which miura's
//     KnativeServing config now points at the edge workload) and routed straight
//     at the Function's revision Service;
//   - miura's own VirtualService claimed the same external host on the same
//     listener. Whichever of the two istiod accepted, the other was dropped (the
//     live symptom was istiod's "duplicate domain from service" dedupe metric and
//     an ingress whose visibility stayed ClusterLocal because config-domain was
//     empty).
//
// One owner for the host is the fix, and net-istio has to be that owner: it is
// what knows a Function's revision set and generates the revision routing. So
// miura publishes no route at all any more, and reports the route it gets
// (applyServingStatus in status.go) instead.
//
// What moved out of this file rather than away:
//
//   - httpHost and gatewayRef -> gateway.go (the edge ALLOW policy still needs a
//     Function's host and gateway reference);
//   - functionServiceHost -> deleted: its only other consumer was the
//     AuthorizationPolicy's cluster-local loopback entry, which went away with the
//     Host rewrite.
