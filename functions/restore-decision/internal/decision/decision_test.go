package decision

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

func TestDecideIsFreshWithoutHistory(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment)
	})

	wantAction(t, f.ask(t), ActionFresh)
	if len(f.pairs.calls) != 0 || len(f.probes.asked) != 0 {
		t.Fatalf("a fresh answer consulted %v and %v, want neither", f.probes.asked, f.pairs.calls)
	}
	if f.store.puts != 0 {
		t.Fatalf("the decision wrote the index %d time(s)", f.store.puts)
	}
}

func TestDecideIsFreshForAnotherClaimsRecord(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		other := record(backup(testBackup, testNow))
		other.Claim = "something-else"
		f.indexDocument(t, testEnvironment, other)
	})

	wantAction(t, f.ask(t), ActionFresh)
	if len(f.pairs.calls) != 0 {
		t.Fatalf("the decision resolved a pair for another claim: %v", f.pairs.calls)
	}
}

func TestDecideTreatsAMissingIndexAsEmptyWithAWarning(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		// found stays false: the backup plane confirmed no index object exists.
	})

	wantAction(t, f.ask(t), ActionFresh)
	if !strings.Contains(f.logs.text(), "WARNING") {
		t.Fatalf("logs = %q, want the lost-index warning", f.logs.text())
	}
}

func TestDecideDeniesAnUnreadableIndex(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.store.getErr = errors.New("the backup plane is unreachable")
	})

	wantDenied(t, f.ask(t), "the backup plane is unreachable")
}

func TestDecideDeniesAMalformedIndex(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.store.object, f.store.found = []byte(`{"version":1,"environment":"staging-cluster","claims":{}}`), true
	})

	wantDenied(t, f.ask(t), "restore index")
}

func TestDecideDeniesAnIndexForAnotherEnvironment(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, "another-cluster", record(backup(testBackup, testNow)))
	})

	wantDenied(t, f.ask(t), "another-cluster")
}

func TestDecideDeniesHistoryWithNoCompletedBackup(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment, record())
	})

	wantDenied(t, f.ask(t), "no completed backup")
	if len(f.pairs.calls) != 0 {
		t.Fatalf("the decision resolved a pair for a claim with no backup: %v", f.pairs.calls)
	}
}

func TestDecideRestoresFromTheNewestPresentBackup(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment, record(
			backup(testBackup, testNow),
			backup(olderBackup, testEarlier),
		))
		f.probes.present(testVolume, testBackup)
		f.probes.present(testVolume, olderBackup)
	})

	response := f.ask(t)
	wantAction(t, response, ActionRestore)
	if response.Snapshot != f.pairs.snapshot || response.Namespace != testNamespace {
		t.Fatalf("response = %+v, want %s/%s", response, testNamespace, f.pairs.snapshot)
	}
	if len(f.pairs.calls) != 1 || !strings.HasSuffix(f.pairs.calls[0], "/"+testBackup) {
		t.Fatalf("pairs asked = %v, want the newest backup alone", f.pairs.calls)
	}
	if f.store.puts != 0 {
		t.Fatalf("the decision wrote the index %d time(s)", f.store.puts)
	}
}

func TestDecideFallsBackPastAConfirmedMissingBackup(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment, record(
			backup(testBackup, testNow),
			backup(olderBackup, testEarlier),
		))
		f.probes.missing(testVolume, testBackup)
		f.probes.present(testVolume, olderBackup)
	})

	wantAction(t, f.ask(t), ActionRestore)
	if len(f.pairs.calls) != 1 || !strings.HasSuffix(f.pairs.calls[0], "/"+olderBackup) {
		t.Fatalf("pairs asked = %v, want the older backup alone", f.pairs.calls)
	}
}

func TestDecideDeniesWhenPresenceCannotBeEstablished(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment, record(
			backup(testBackup, testNow),
			backup(olderBackup, testEarlier),
		))
		f.probes.unresolved(testVolume, testBackup)
		f.probes.present(testVolume, olderBackup)
	})

	wantDenied(t, f.ask(t), "the backup plane is unreachable")
	if len(f.pairs.calls) != 0 {
		t.Fatalf("the decision fell back to an older backup: %v", f.pairs.calls)
	}
}

func TestDecideDeniesAnUnanswerablePresence(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment, record(backup(testBackup, testNow)))
	})
	f.probes.answers[testVolume+"/"+testBackup] = presenceAnswer{
		presence: 99,
	}

	wantDenied(t, f.ask(t), "did not answer unambiguously")
}

func TestDecideDeniesWhenEveryBackupIsMissing(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment, record(
			backup(testBackup, testNow),
			backup(olderBackup, testEarlier),
		))
		f.probes.missing(testVolume, testBackup)
		f.probes.missing(testVolume, olderBackup)
	})

	wantDenied(t, f.ask(t), "no metadata for any backup")
}

func TestDecideDeniesAnUnusablePair(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment, record(backup(testBackup, testNow)))
		f.probes.present(testVolume, testBackup)
		f.pairs.err = errors.New("the prepared pair is not ready to restore from")
	})

	wantDenied(t, f.ask(t), "not ready to restore from")
}

func TestDecideBindsEachRequestWithItsOwnTimeout(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.cfg.RequestTimeout = 5 * time.Millisecond
		f.cfg.Deadline = time.Second
		f.presence = blockingPresence{}
		f.indexDocument(t, testEnvironment, record(backup(testBackup, testNow)))
	})

	started := time.Now()
	response := f.ask(t)
	if elapsed := time.Since(started); elapsed > time.Second {
		t.Fatalf("the decision took %s, want it bounded by its request timeout", elapsed)
	}
	wantDenied(t, response, "deadline exceeded")
}

func TestDecideReadsTheIndexOnEveryRequest(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment)
	})

	for range 3 {
		wantAction(t, f.ask(t), ActionFresh)
	}
	if f.store.gets != 3 {
		t.Fatalf("index reads = %d, want one per decision", f.store.gets)
	}
}

func TestDecideAcceptsAClaimNameThatIsASubdomain(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.indexDocument(t, testEnvironment)
	})

	response := f.decider.Decide(context.Background(), Request{
		Namespace: testNamespace, Claim: "archive.data.example.com",
	})
	wantAction(t, response, ActionFresh)
	if f.store.gets != 1 {
		t.Fatalf("index reads = %d, want the subdomain claim name to be decided", f.store.gets)
	}
}

func TestDecideRefusesARequestItCannotTrust(t *testing.T) {
	for _, testCase := range []struct {
		name    string
		request Request
		reason  string
	}{
		{
			name:    "no namespace",
			request: Request{Claim: testClaim},
			reason:  "namespace",
		},
		{
			name:    "no claim",
			request: Request{Namespace: testNamespace},
			reason:  "claim",
		},
		{
			name:    "a claim name that is not one",
			request: Request{Namespace: testNamespace, Claim: "Data/../etc"},
			reason:  "claim",
		},
		{
			name: "a storage class that is not one",
			request: Request{
				Namespace: testNamespace, Claim: testClaim,
				StorageClassName: "longhorn/../etc", StorageClassSpecified: true,
			},
			reason: "storage class",
		},
		{
			name: "a class it says the claim does not set",
			request: Request{
				Namespace: testNamespace, Claim: testClaim, StorageClassName: "longhorn",
			},
			reason: "says the claim does not set",
		},
	} {
		f := newFixture(t, nil)
		response := f.decider.Decide(context.Background(), testCase.request)
		if response.Action != ActionDeny {
			t.Errorf("%s: action = %q, want a refusal", testCase.name, response.Action)
			continue
		}
		if !strings.Contains(response.Reason, testCase.reason) {
			t.Errorf("%s: reason = %q, want it to name %q", testCase.name, response.Reason, testCase.reason)
		}
		if f.store.gets != 0 {
			t.Errorf("%s: the decision read the index for an unusable request", testCase.name)
		}
	}
}
