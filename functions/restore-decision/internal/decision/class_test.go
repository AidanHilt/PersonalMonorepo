package decision

import (
	"context"
	"errors"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/runtime"
)

func TestDecideIsFreshOutsideLonghorn(t *testing.T) {
	for _, testCase := range []struct {
		name    string
		classes []runtime.Object
		request Request
	}{
		{
			name:    "an explicit class another provisioner owns",
			classes: []runtime.Object{otherClass("fast")},
			request: Request{
				Namespace: testNamespace, Claim: testClaim,
				StorageClassName: "fast", StorageClassSpecified: true,
			},
		},
		{
			name:    "an explicit empty class",
			classes: []runtime.Object{longhornClass("longhorn", true)},
			request: Request{
				Namespace: testNamespace, Claim: testClaim, StorageClassSpecified: true,
			},
		},
		{
			name:    "an explicit empty class with no default class at all",
			classes: []runtime.Object{longhornClass("longhorn", false)},
			request: Request{
				Namespace: testNamespace, Claim: testClaim, StorageClassSpecified: true,
			},
		},
		{
			name:    "a default class another provisioner owns",
			classes: []runtime.Object{otherDefaultClass("fast")},
			request: Request{Namespace: testNamespace, Claim: testClaim},
		},
	} {
		classes := testCase.classes
		f := newFixture(t, func(f *fixture) {
			f.classes = classes
			// A record with a restorable backup exists: leaving the claim alone must
			// not depend on what the index holds.
			f.indexDocument(t, testEnvironment, record(backup(testBackup, testNow)))
			f.probes.present(testVolume, testBackup)
		})

		wantAction(t, f.decider.Decide(context.Background(), testCase.request), ActionFresh)
		if f.store.gets != 0 {
			t.Errorf("%s: the decision read the index for a claim it does not restore", testCase.name)
		}
	}
}

func TestDecideRestoresThroughAnExplicitLonghornClass(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.classes = []runtime.Object{longhornClass("longhorn", true), longhornClass("fast", false)}
		f.indexDocument(t, testEnvironment, record(backup(testBackup, testNow)))
		f.probes.present(testVolume, testBackup)
	})

	response := f.decider.Decide(context.Background(), Request{
		Namespace: testNamespace, Claim: testClaim,
		StorageClassName: "fast", StorageClassSpecified: true,
	})
	wantAction(t, response, ActionRestore)
}

func TestDecideDeniesAClassItCannotResolve(t *testing.T) {
	for _, testCase := range []struct {
		name    string
		classes []runtime.Object
		request Request
		reason  string
	}{
		{
			name:    "an explicit class that does not exist",
			classes: []runtime.Object{longhornClass("longhorn", true)},
			request: Request{
				Namespace: testNamespace, Claim: testClaim,
				StorageClassName: "gone", StorageClassSpecified: true,
			},
			reason: "storageclass gone",
		},
		{
			name:    "two default classes",
			classes: []runtime.Object{longhornClass("longhorn", true), longhornClass("fast", true)},
			request: Request{Namespace: testNamespace, Claim: testClaim},
			reason:  "marked default",
		},
		{
			// A class marked default later would provision this claim then, so an
			// absent class with no default is not certainly non-Longhorn.
			name:    "no default class at all",
			classes: []runtime.Object{longhornClass("longhorn", false)},
			request: Request{Namespace: testNamespace, Claim: testClaim},
			reason:  "no StorageClass is marked default",
		},
		{
			name:    "a default class that names no provisioner",
			classes: []runtime.Object{&storageClassWithoutProvisioner},
			request: Request{Namespace: testNamespace, Claim: testClaim},
			reason:  "names no provisioner",
		},
	} {
		classes := testCase.classes
		f := newFixture(t, func(f *fixture) {
			f.classes = classes
		})

		response := f.decider.Decide(context.Background(), testCase.request)
		wantAction(t, response, ActionDeny)
		if !strings.Contains(response.Reason, testCase.reason) {
			t.Errorf("%s: reason = %q, want it to name %q", testCase.name, response.Reason, testCase.reason)
		}
	}
}

func TestDecideDeniesAnUnreadableClassList(t *testing.T) {
	f := newFixture(t, func(f *fixture) {
		f.reader = failingClasses{err: errors.New("storageclasses are not readable")}
	})

	response := f.decider.Decide(context.Background(), Request{Namespace: testNamespace, Claim: testClaim})
	wantDenied(t, response, "storageclasses are not readable")
}
