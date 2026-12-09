package main

import (
	"flag"
	"os"

	"k8s.io/apimachinery/pkg/runtime"
	utilruntime "k8s.io/apimachinery/pkg/util/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
	"miura/internal/controller"
)

var (
	scheme   = runtime.NewScheme()
	setupLog = ctrl.Log.WithName("setup")
)

func init() {
	utilruntime.Must(clientgoscheme.AddToScheme(scheme))
	utilruntime.Must(miurav1alpha1.AddToScheme(scheme))
}

func main() {
	ctrl.SetLogger(zap.New())

	cfg := config.ParseFlags(flag.CommandLine)
	flag.Parse()

	restConfig := ctrl.GetConfigOrDie()
	ctx := ctrl.SetupSignalHandler()

	// The platform comes up before the manager does, synchronously. The Function
	// reconciler watches Knative Services, and controller-runtime starts no
	// controller until all of its sources have started — so the CRDs that watch
	// needs must exist before Start, and the only thing that creates them is the
	// KnativeServing CR written here. BootstrapPlatform also bounds the wait and
	// names the knative-operator when it times out, which is what makes a broken
	// install's CrashLoopBackOff readable. See IMPLEMENTERS.md, "Startup order".
	// (The FunctionRepository reconciler, registered below, watches only served
	// kinds and adds no constraint of its own.)
	if err := controller.BootstrapPlatform(ctx, restConfig, scheme, cfg); err != nil {
		if ctx.Err() != nil {
			setupLog.Info("shutting down before the platform bootstrap finished")
			return
		}
		setupLog.Error(err, "unable to bootstrap the knative platform")
		os.Exit(1)
	}

	mgr, err := ctrl.NewManager(restConfig, ctrl.Options{
		Scheme: scheme,
	})
	if err != nil {
		setupLog.Error(err, "unable to start manager")
		os.Exit(1)
	}

	if err = (&controller.FunctionReconciler{
		Client: mgr.GetClient(),
		Scheme: mgr.GetScheme(),
		Config: cfg,
	}).SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create controller", "controller", "Function")
		os.Exit(1)
	}

	// Second reconciler, same shape: a FunctionRepository generates the
	// Function objects the reconciler above reconciles end-to-end (see
	// docs/funcrepo.md). Its SetupWithManager watches only served kinds
	// (miura.io Functions and batch Jobs), so it needs no part of the
	// platform bootstrap below — but it is registered after the Function
	// reconciler all the same, since every generated child flows through
	// that one.
	if err = (&controller.FunctionRepositoryReconciler{
		Client: mgr.GetClient(),
		Scheme: mgr.GetScheme(),
		Config: cfg,
	}).SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create controller", "controller", "FunctionRepository")
		os.Exit(1)
	}

	setupLog.Info("starting manager")
	if err := mgr.Start(ctx); err != nil {
		setupLog.Error(err, "problem running manager")
		os.Exit(1)
	}
}
