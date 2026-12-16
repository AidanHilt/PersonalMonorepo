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
