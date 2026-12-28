// Command main is the restore-decision function: the admission-time half of the
// CSI restore path.
//
// One request is one question about one claim create — would this claim, under the
// storage class it names or inherits, be provisioned by Longhorn, and does the
// restore index have a completed backup of its previous volume that a prepared
// snapshot pair can restore from? The answer is fresh, restore (naming the
// snapshot) or deny, and the mutating policy that calls this function turns it
// into a patch or a refusal. Every answer is computed per request from the index
// object and the live cluster; nothing here is cached, and nothing here writes to
// the backup plane or the cluster.
//
// The Function is cluster-local: `triggers.http` is absent in miura.yaml, so no
// host and no edge policy is created for it, and its only caller is the Kyverno
// policy in the same cluster. The scheduled trigger is artificial — the Function
// API requires at least one trigger — and a delivery runs no decision: the
// decision route and the delivery route are separate, and only `/decide` answers
// a question.
package main

import (
	"log"
	"net/http"
	"os"
	"time"

	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restoreindex"
	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/pkg/restorestore"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-decision/internal/decision"
)

func main() {
	answerer := newAnswerer()

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	server := &http.Server{
		Addr:              ":" + port,
		Handler:           decision.Handler(answerer, log.Printf),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       answerer.Deadline(),
		WriteTimeout:      answerer.Deadline() + time.Second,
		IdleTimeout:       60 * time.Second,
	}
	log.Printf("restore-decision: listening on :%s", port)
	if err := server.ListenAndServe(); err != nil {
		log.Fatalf("restore-decision: %v", err)
	}
}

// newAnswerer builds the function's answerer, or one that refuses every decision
// with the reason it cannot answer.
//
// A deployment without the restore-csi configuration is not an outage to hide: the
// process still starts, so the route a scheduled delivery uses keeps working and a
// probe reports the process, while every decision it is asked is refused with the
// cause in this log. The policy that calls it refuses the create either way.
func newAnswerer() decision.Answerer {
	cfg, err := decision.ConfigFromEnv(os.Getenv)
	if err != nil {
		log.Printf("restore-decision: refusing every decision: %v", err)
		return decision.Refusing(err)
	}
	log.Printf("restore-decision: %s", cfg)

	answerer, err := newDecider(cfg)
	if err != nil {
		log.Printf("restore-decision: refusing every decision: %v", err)
		return decision.Refusing(err)
	}
	return answerer
}

// newDecider builds the decider over the pod's own service account and the backup
// target its environment names.
func newDecider(cfg decision.Config) (*decision.Decider, error) {
	restConfig, err := rest.InClusterConfig()
	if err != nil {
		return nil, err
	}
	client, err := kubernetes.NewForConfig(restConfig)
	if err != nil {
		return nil, err
	}
	dynamicClient, err := dynamic.NewForConfig(restConfig)
	if err != nil {
		return nil, err
	}
	backend, err := restorestore.New(cfg.Target)
	if err != nil {
		return nil, err
	}
	// The repository is what reads the index. Its writes are never reached here:
	// this function reads history, and the reconciler is what records it.
	repository, err := restoreindex.New(backend, cfg.Environment, cfg.Logf)
	if err != nil {
		return nil, err
	}
	return decision.New(cfg, decision.Deps{
		Classes:  client.StorageV1().StorageClasses(),
		Indexes:  repository,
		Presence: backend,
		Pairs: decision.NewLivePairs(
			dynamicClient, cfg.Environment, cfg.SnapshotClassName, cfg.RequestTimeout,
		),
	})
}
