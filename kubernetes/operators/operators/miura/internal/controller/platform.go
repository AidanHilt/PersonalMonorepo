package controller

// This file is intentionally empty. It is safe to DELETE.
//
// The Knative platform reconciler it was meant to hold (KnativeServing /
// KnativeEventing ownership: desired/apply builders, ensure* functions, the
// lazy eventing install and the PlatformReady/EventingReady derivation) lives in
// function_controller.go, between the
// "--- Platform (KnativeServing/KnativeEventing ownership) ---" banner and its
// matching "--- end Platform ---" line, because a newly created file is invisible
// to the operators flake's git source filter until it is committed and this
// dispatch could not run `git add`. Move that block back into this file
// unchanged — it is self-contained — and delete this comment.
