package decision

import (
	"context"
	"time"
)

// Refusing answers every decision with one refusal, for a deployment that cannot
// answer: a half-configured function refuses rather than guessing, and the policy
// that calls it refuses the create on any refusal.
func Refusing(cause error) Answerer {
	return refuser{cause: cause}
}

// refuser is an Answerer that never decides.
type refuser struct {
	cause error
}

// Deadline is the bound every refusal is answered inside.
func (r refuser) Deadline() time.Duration {
	return DefaultDeadline
}

// Decide refuses the question and names why.
func (r refuser) Decide(context.Context, Request) Response {
	return Response{Action: ActionDeny, Reason: r.cause.Error()}
}
