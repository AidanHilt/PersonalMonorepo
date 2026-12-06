package controller

// This file is intentionally empty. It is safe to DELETE.
//
// The platform builder tests it was meant to hold (desiredKnativeServing,
// desiredKnativeEventing, applyKnativeServing/applyKnativeEventing, the
// operatorInstallCondition table, triggersNeedEventing and
// presentConditionTypes) live in gateway_test.go, between the
// "--- Platform (KnativeServing/KnativeEventing ownership) ---" banner and its
// matching "--- end Platform ---" line, because a newly created file is invisible
// to the operators flake's git source filter until it is committed and this
// dispatch could not run `git add`. Move that block back into this file
// unchanged — it needs testFunction from gateway_test.go — and delete this
// comment.
