// Command pvc-restore-audit audits a Longhorn-backed claim's restore
// provenance across cluster teardowns.
//
// serve watches the claim's volume for the next backup it can prove was
// created, persisting what it proves in an authoritative hash-chained witness
// journal on the host path, mirroring that journal onto the claim's own mount,
// and materializing a ledger beside the witness. verify reports, without writing
// anything, whether the claim's current data came from a backup the witness
// proved.
//
// See README.md for the configuration, the file names and the recovery
// procedure.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/config"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/ledger"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/restore"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/witness"
)

// Exit codes.
const (
	// ExitPass is a passing audit or a clean shutdown.
	ExitPass = 0
	// ExitFail is a proven contradiction: a stale restore or broken evidence.
	ExitFail = 1
	// ExitInconclusive is evidence that cannot prove either way.
	ExitInconclusive = 2
	// ExitUsage is an unusable command line.
	ExitUsage = 64
	// ExitConfig is an unusable runtime configuration.
	ExitConfig = 78
)

const usage = `pvc-restore-audit audits a Longhorn claim's restore provenance.

Usage:
  pvc-restore-audit serve    watch the claim's volume and persist what it proves
  pvc-restore-audit verify   report the current restore verification, writing nothing
  pvc-restore-audit version  print the audit id namespace and configuration

Configuration (environment):
  POD_NAMESPACE       namespace of the audited claim                     (required)
  PVC_NAME            name of the audited claim                        (required)
  LONGHORN_NAMESPACE  namespace of the Longhorn CRs                    (%s)
  RECURRING_JOB       recurring job whose backups are audited      (%s)
  DATA_DIR            claim mount holding the journal's mirror             (%s)
  AUDIT_DIR           host path holding the witness journal, ledger,
                      marker and archives                                  (%s)
  MAX_DATA_BYTES      cap on everything in DATA_DIR                        (%d)
  MAX_AUDIT_BYTES     cap on everything in AUDIT_DIR                       (%d)

Exit codes: %d pass, %d fail, %d inconclusive, %d usage, %d configuration.
`

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, os.Getenv))
}

func run(args []string, stdout, stderr io.Writer, getenv func(string) string) int {
	if len(args) == 0 {
		printUsage(stderr)
		return ExitUsage
	}
	switch args[0] {
	case "serve":
		if len(args) > 1 {
			fmt.Fprintf(stderr, "pvc-restore-audit: serve takes no arguments\n")
			return ExitUsage
		}
		return runServe(stdout, stderr, getenv)
	case "verify":
		if len(args) > 1 {
			fmt.Fprintf(stderr, "pvc-restore-audit: verify takes no arguments\n")
			return ExitUsage
		}
		return runVerify(stdout, stderr, getenv)
	case "version", "--version":
		fmt.Fprintln(stdout, "pvc-restore-audit "+version)
		return ExitPass
	case "-h", "--help", "help":
		printUsage(stdout)
		return ExitPass
	default:
		fmt.Fprintf(stderr, "pvc-restore-audit: unknown subcommand %q\n", args[0])
		printUsage(stderr)
		return ExitUsage
	}
}

// version is the image tag this binary ships in. The flake sets it with
// -X main.version while building the image, so the binary and the tag cannot
// disagree; a plain `go build` keeps the fallback.
var version = "dev"

func printUsage(w io.Writer) {
	fmt.Fprintf(w, usage,
		config.DefaultLonghornNamespace, config.DefaultRecurringJob,
		config.DefaultDataDir, config.DefaultAuditDir,
		int64(config.DefaultMaxDataBytes), int64(config.DefaultMaxAuditBytes),
		ExitPass, ExitFail, ExitInconclusive, ExitUsage, ExitConfig)
}

func runServe(stdout, stderr io.Writer, getenv func(string) string) int {
	runner, err := newRunner(stdout, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "pvc-restore-audit: %v\n", err)
		return ExitConfig
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	err = runner.Serve(ctx)
	if err == nil {
		return ExitPass
	}
	var finding *witness.Finding
	if errors.As(err, &finding) {
		printFinding(stdout, finding)
		return exitCodeFor(finding.Outcome)
	}
	var capacity *witness.CapacityStop
	if errors.As(err, &capacity) {
		printCapacity(stdout, capacity)
		return ExitFail
	}
	fmt.Fprintf(stderr, "pvc-restore-audit: %v\n", err)
	return ExitFail
}

func runVerify(stdout, stderr io.Writer, getenv func(string) string) int {
	runner, err := newRunner(stdout, getenv)
	if err != nil {
		fmt.Fprintf(stderr, "pvc-restore-audit: %v\n", err)
		return ExitConfig
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	result, err := runner.VerifyOnce(ctx)
	if err != nil {
		var capacity *witness.CapacityStop
		if errors.As(err, &capacity) {
			printCapacity(stdout, capacity)
			return ExitFail
		}
		fmt.Fprintf(stderr, "pvc-restore-audit: %v\n", err)
		return ExitFail
	}
	printVerification(stdout, result)
	return exitCodeFor(result.Outcome)
}

func newRunner(stdout io.Writer, getenv func(string) string) (*witness.Runner, error) {
	cfg, err := config.FromEnv(getenv)
	if err != nil {
		return nil, err
	}
	apiConfig, err := kube.InCluster()
	if err != nil {
		return nil, err
	}
	client, err := kube.New(apiConfig)
	if err != nil {
		return nil, err
	}
	logger := slog.New(slog.NewTextHandler(stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	return witness.New(witness.Options{Config: cfg, API: client, Logger: logger}), nil
}

// printVerification writes the human-readable verification report.
func printVerification(w io.Writer, result restore.Result) {
	fmt.Fprintf(w, "outcome:  %s\n", result.Outcome)
	fmt.Fprintf(w, "reason:   %s\n", result.Reason)
	for _, detail := range result.Details {
		if strings.HasPrefix(detail, "audit id:") || strings.HasPrefix(detail, "blocked audit id:") {
			fmt.Fprintf(w, "%s\n", detail)
			continue
		}
		fmt.Fprintf(w, "detail:   %s\n", detail)
	}
}

// printFinding writes the blocking report, including the exact host rename that
// authorizes recovery. That command is the whole recovery interface: nothing
// else moves the audit forward, and evidence this build cannot continue from is
// reported with advice instead of a rename that would not help.
func printFinding(w io.Writer, finding *witness.Finding) {
	fmt.Fprintf(w, "audit id: %s\n", finding.AuditID)
	fmt.Fprintf(w, "outcome:  %s\n", finding.Outcome)
	fmt.Fprintf(w, "reason:   %s\n", finding.Reason)
	for _, detail := range finding.Details {
		fmt.Fprintf(w, "detail:   %s\n", detail)
	}
	if rename := finding.Rename(finding.ArchiveDir); rename != "" {
		fmt.Fprintf(w, "recovery: %s\n", rename)
		return
	}
	if len(finding.Advice) > 0 {
		for _, advice := range finding.Advice {
			fmt.Fprintf(w, "advice:   %s\n", advice)
		}
		return
	}
	fmt.Fprintf(w, "recovery: no ledger exists yet, so there is nothing to archive; "+
		"restart once the cause above is resolved\n")
}

// printCapacity writes the capacity report: the cap, the footprint, the write
// the audit refused, and the deliberate ways an operator makes room. Nothing
// was written, so there is no audit id to act on.
func printCapacity(w io.Writer, stop *witness.CapacityStop) {
	fmt.Fprintf(w, "outcome:  %s\n", ledger.OutcomeFail)
	fmt.Fprintf(w, "capacity: %s\n", stop.Error())
	fmt.Fprintf(w, "note:     nothing was written: every piece of evidence is still in place\n")
	for _, option := range stop.Options {
		fmt.Fprintf(w, "option:   %s\n", option)
	}
}

func exitCodeFor(outcome string) int {
	switch outcome {
	case ledger.OutcomePass:
		return ExitPass
	case ledger.OutcomeFail:
		return ExitFail
	default:
		return ExitInconclusive
	}
}
