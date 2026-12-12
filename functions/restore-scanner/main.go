// Command main is the restore-scanner function: a miura funcrepo function that
// runs on a 5-minute schedule (see miura.yaml) and repopulates PVCs whose names
// were previously bound to a Longhorn volume that has since been deleted.
//
// One Knative PingSource delivery is one scan; the HTTP server exists only to
// receive those deliveries, exactly like the other schedule-triggered functions
// in this directory. A scan's memory lives entirely in the restore-mappings
// ConfigMap, so a cold start between ticks costs nothing and a restart loses
// nothing.
//
// Failures are logged and answered with a 5xx (which only asks Knative Eventing
// for its bounded delivery retry); the scan is idempotent, so the next tick
// picks up whatever a failed one left behind. Nothing here is fatal except a
// broken pod configuration.
package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/scanner"
)

// scanTimeout bounds one tick. It sits well under Knative's 300s request
// timeout, and well over the handful of API calls a tick makes.
const scanTimeout = 2 * time.Minute

func main() {
	restoreScanner, err := scanner.NewInCluster(scanner.DefaultConfig())
	if err != nil {
		log.Fatalf("restore-scanner: %v", err)
	}

	http.HandleFunc("/", handle(restoreScanner))

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	log.Printf("restore-scanner listening on :%s", port)
	if err := http.ListenAndServe(":"+port, nil); err != nil {
		log.Fatalf("restore-scanner: %v", err)
	}
}

// handle turns one PingSource delivery into one scan.
func handle(restoreScanner *scanner.Scanner) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), scanTimeout)
		defer cancel()

		report, err := restoreScanner.Run(ctx)
		if err != nil {
			log.Printf("restore-scanner: scan failed after %s: %v", report, err)
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		log.Printf("restore-scanner: scan complete: %s", report)
		w.WriteHeader(http.StatusNoContent)
	}
}
