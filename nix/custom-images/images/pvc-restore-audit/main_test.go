package main

import (
	"bytes"
	"strings"
	"testing"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/witness"
)

func env(values map[string]string) func(string) string {
	return func(key string) string { return values[key] }
}

func TestUsageNamesBothMounts(t *testing.T) {
	var stdout bytes.Buffer
	printUsage(&stdout)
	usage := stdout.String()
	for _, want := range []string{"DATA_DIR", "AUDIT_DIR", "MAX_DATA_BYTES", "MAX_AUDIT_BYTES"} {
		if !strings.Contains(usage, want) {
			t.Fatalf("usage does not mention %s", want)
		}
	}
}

func TestCapacityReportNamesTheCapAndTheOptions(t *testing.T) {
	var stdout bytes.Buffer
	printCapacity(&stdout, &witness.CapacityStop{
		Cap:     "MAX_DATA_BYTES",
		Dir:     "/data",
		Budget:  100,
		Used:    90,
		Need:    20,
		What:    "the checkpoint record",
		Options: []string{"raise MAX_DATA_BYTES in the workload's values and restart"},
	})
	report := stdout.String()
	for _, want := range []string{
		"MAX_DATA_BYTES", "/data", "the checkpoint record", "option:", "nothing was written",
	} {
		if !strings.Contains(report, want) {
			t.Fatalf("capacity report %q does not mention %q", report, want)
		}
	}
}

func TestFreshStartFindingPrintsAdviceInsteadOfARename(t *testing.T) {
	var stdout bytes.Buffer
	printFinding(&stdout, &witness.Finding{
		AuditID: "abc123abc123",
		Outcome: "FAIL",
		Reason:  "the witness journal holds no record",
		Advice:  []string{"start fresh: move /audit aside by hand"},
	})
	report := stdout.String()
	for _, want := range []string{"audit id: abc123abc123", "outcome:  FAIL", "advice:", "start fresh"} {
		if !strings.Contains(report, want) {
			t.Fatalf("report %q does not mention %q", report, want)
		}
	}
	if strings.Contains(report, "recovery:") {
		t.Fatalf("report %q offers a rename that would not move the audit forward", report)
	}
}

func TestUsageWithoutArguments(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run(nil, &stdout, &stderr, env(nil))
	if code != ExitUsage {
		t.Fatalf("exit code %d; want %d", code, ExitUsage)
	}
	if !strings.Contains(stderr.String(), "Usage:") {
		t.Fatalf("stderr %q does not hold the usage", stderr.String())
	}
}

func TestUnknownSubcommand(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"reconcile"}, &stdout, &stderr, env(nil))
	if code != ExitUsage {
		t.Fatalf("exit code %d; want %d", code, ExitUsage)
	}
	if !strings.Contains(stderr.String(), `unknown subcommand "reconcile"`) {
		t.Fatalf("stderr %q does not name the subcommand", stderr.String())
	}
}

func TestVersionAndHelp(t *testing.T) {
	for _, args := range [][]string{{"version"}, {"--version"}, {"help"}, {"--help"}} {
		var stdout, stderr bytes.Buffer
		if code := run(args, &stdout, &stderr, env(nil)); code != ExitPass {
			t.Fatalf("%v exited %d; want %d", args, code, ExitPass)
		}
		if stdout.Len() == 0 {
			t.Fatalf("%v printed nothing on stdout", args)
		}
	}
}

func TestSubcommandsRejectArguments(t *testing.T) {
	for _, subcommand := range []string{"serve", "verify"} {
		var stdout, stderr bytes.Buffer
		code := run([]string{subcommand, "extra"}, &stdout, &stderr, env(nil))
		if code != ExitUsage {
			t.Fatalf("%s with an argument exited %d; want %d", subcommand, code, ExitUsage)
		}
	}
}

func TestMissingRequiredConfiguration(t *testing.T) {
	tests := []struct {
		name string
		args []string
		env  map[string]string
	}{
		{name: "no namespace", args: []string{"serve"}, env: map[string]string{"PVC_NAME": "data"}},
		{name: "no claim", args: []string{"verify"}, env: map[string]string{"POD_NAMESPACE": "staging"}},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			code := run(test.args, &stdout, &stderr, env(test.env))
			if code != ExitConfig {
				t.Fatalf("exit code %d; want %d (%s)", code, ExitConfig, stderr.String())
			}
		})
	}
}

func TestUnusableByteCaps(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"serve"}, &stdout, &stderr, env(map[string]string{
		"POD_NAMESPACE":  "staging",
		"PVC_NAME":       "data",
		"MAX_DATA_BYTES": "many",
	}))
	if code != ExitConfig {
		t.Fatalf("exit code %d; want %d", code, ExitConfig)
	}
}

func TestSameDirectoriesAreRejected(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"serve"}, &stdout, &stderr, env(map[string]string{
		"POD_NAMESPACE": "staging",
		"PVC_NAME":      "data",
		"DATA_DIR":      "/state",
		"AUDIT_DIR":     "/state",
	}))
	if code != ExitConfig {
		t.Fatalf("exit code %d; want %d", code, ExitConfig)
	}
}

func TestNoClusterCredentialsIsAConfigurationError(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"verify"}, &stdout, &stderr, env(map[string]string{
		"POD_NAMESPACE": "staging",
		"PVC_NAME":      "data",
	}))
	if code != ExitConfig {
		t.Fatalf("exit code %d; want %d", code, ExitConfig)
	}
	if !strings.Contains(stderr.String(), "KUBERNETES_SERVICE_HOST") {
		t.Fatalf("stderr %q does not explain the missing credentials", stderr.String())
	}
}
