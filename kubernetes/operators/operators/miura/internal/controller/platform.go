package controller

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/discovery"
	"k8s.io/client-go/rest"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

var (
	knativeServingGVK = schema.GroupVersionKind{
		Group:   "operator.knative.dev",
		Version: "v1beta1",
		Kind:    "KnativeServing",
	}
	knativeEventingGVK = schema.GroupVersionKind{
		Group:   "operator.knative.dev",
		Version: "v1beta1",
		Kind:    "KnativeEventing",
	}
)

const (
	knativeIngressGatewayName = "knative-ingress-gateway"

	knativeDomainTemplate = "{{ .Name }}.{{ .Domain }}"

	knativeEventingNamespace = "miura-eventing"
	knativeEventingName      = "miura-eventing"

	// sugarNamespaceSelectorKey is the config-sugar data key the eventing "sugar"
	// controllers read their namespace filter from. It is what turns the
	// eventing.knative.dev/injection label eventing.go writes into a Broker: with
	// no selector configured (the shipped config-sugar holds only an `_example`
	// block) the parsed selector is nil and matches *nothing* —
	// metav1.LabelSelectorAsSelector(nil) is labels.Nothing(), not
	// labels.Everything() — so every labelled namespace is skipped silently and no
	// Broker is ever created (live finding on staging, eventing 1.21.1,
	// 2026-12-08).
	sugarNamespaceSelectorKey = "namespace-selector"

	brDefaultConfigKey = "default-br-config"

	// brDefaultChannelConfigMapName is the ConfigMap the default Broker template
	// points at for its channel: eventing's InMemoryChannel (MTChannelBasedBroker)
	// template, which lives in the eventing instance's own namespace.
	brDefaultChannelConfigMapName = "config-br-default-channel"

	istioInjectionAnnotation    = "istio.io/injection-policy"
	istioInjectionDisabledValue = "disabled"

	// platformNotReadyRequeue is how soon a Function whose Knative instance is
	// not Ready yet is retried. The watch on the KnativeServing/KnativeEventing
	// CRs (SetupWithManager) already enqueues every Function when those statuses
	// move, so this timer only covers a status miura never sees move (a CR whose
	// install stalls before reporting any condition at all).
	platformNotReadyRequeue = 30 * time.Second
)

// +kubebuilder:rbac:groups=operator.knative.dev,resources=knativeservings,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups=operator.knative.dev,resources=knativeeventings,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups="",resources=namespaces,verbs=get;list;watch;create;update;patch

// platformBootstrapPollInterval is how often the bootstrap re-probes the API
// server while it waits for a CRD to be served. A serving install takes one to two
// minutes on a fresh cluster, so this is a cheap poll rather than a busy loop, and
// it is deliberately not a flag: the overall wait is what an install tunes
// (--platform-ready-timeout).
const platformBootstrapPollInterval = 2 * time.Second

// BootstrapPlatform brings miura's Knative control plane up synchronously, before
// the manager starts, and returns only once serving.knative.dev/v1 is served.
//
// Why it cannot be left to the reconciler: the Function reconciler watches Knative
// Services (SetupWithManager), and controller-runtime starts no controller until
// *all* of its sources have started. On a fresh cluster that source cannot start —
// the serving CRDs do not exist, and the only writer that asks the knative-operator
// to create them is this platform reconciler. So the controller never ran a single
// reconcile: no namespace, no KnativeServing CR, no CRDs, forever (diagnosed live
// 2026-12-06, crash-looping on "if kind is a CRD, it should be installed before
// calling Start"). Writing the CR before Start breaks that cycle, and waiting for
// the CRDs it produces is what makes the watches startable.
//
// Order, and it is not negotiable:
//
//	(a) the knative-operator's own CRD (operator.knative.dev/v1beta1) is served.
//	    miura creates the KnativeServing CR, so the operator has to be installed
//	    already; miura consumes it and never installs it.
//	(b) the namespace and the KnativeServing CR are written — the only thing in the
//	    cluster that asks the operator to install Knative Serving.
//	(c) serving.knative.dev/v1 is served, which happens only once the operator has
//	    acted on that CR.
//
// Every step is a no-op GET (plus discovery) on a cluster that is already settled,
// so a steady-state restart pays a round trip or two, not a wait.
func BootstrapPlatform(ctx context.Context, restConfig *rest.Config, scheme *runtime.Scheme, cfg *config.Config) error {
	// The manager's cache is not running yet, so nothing here may be read through it
	// (a cached read before Start fails with "cache is not started, can not read
	// objects"). One uncached client, driven through the same reconciler methods the
	// in-loop platform reconciler calls, keeps this a single code path: the CR the
	// bootstrap writes and the CR every later reconcile re-asserts cannot disagree.
	direct, err := client.New(restConfig, client.Options{Scheme: scheme})
	if err != nil {
		return fmt.Errorf("build a direct client for the platform bootstrap: %w", err)
	}
	disco, err := discovery.NewDiscoveryClientForConfig(restConfig)
	if err != nil {
		return fmt.Errorf("build a discovery client for the platform bootstrap: %w", err)
	}

	logger := log.FromContext(ctx)
	logger.Info("bootstrapping platform",
		"knativeserving", cfg.KnativeServingNamespace+"/"+cfg.KnativeServingName,
		"version", cfg.KnativeServingVersion,
		"readyTimeout", cfg.PlatformReadyTimeout.String())

	waitCtx, cancel := context.WithTimeout(ctx, cfg.PlatformReadyTimeout)
	defer cancel()

	// (a)
	if err := waitForAPIType(waitCtx, disco, knativeServingGVK); err != nil {
		return fmt.Errorf("the knative-operator's %s CRD never appeared (is the knative-operator installed and "+
			"running?): %w", knativeServingGVK.GroupVersion().String(), err)
	}

	// (b)
	bootstrapper := &FunctionReconciler{Client: direct, Scheme: scheme, Config: cfg}
	cr, err := bootstrapper.ensureKnativeServing(ctx)
	if err != nil {
		return fmt.Errorf("ensure the knative serving instance: %w", err)
	}
	// The operator's verdict on the CR just written, for the log only: generation 0
	// because nothing is recorded here (the reconciler records it on the Function).
	install := operatorInstallCondition(cr, miurav1alpha1.ConditionPlatformReady, 0)
	logger.Info("wrote knative serving instance",
		"knativeserving", cr.GetNamespace()+"/"+cr.GetName(),
		"reason", install.Reason, "detail", install.Message)

	// (c)
	if err := waitForAPIType(waitCtx, disco, knativeServiceGVK); err != nil {
		return fmt.Errorf("serving.knative.dev CRDs never appeared: is the knative-operator installed and "+
			"running? check the status of KnativeServing %s/%s (raise --platform-ready-timeout if the "+
			"install is just slow): %w", cfg.KnativeServingNamespace, cfg.KnativeServingName, err)
	}

	logger.Info("platform is ready; starting manager")
	return nil
}

// waitForAPIType polls discovery until gvk is served, or until ctx is done.
//
// Discovery, not the client's RESTMapper: the mapper caches what it discovered, so
// a CRD installed while the process is running has to be observed by asking the API
// server again, not read back out of the mapper's cache.
func waitForAPIType(ctx context.Context, disco discovery.DiscoveryInterface, gvk schema.GroupVersionKind) error {
	logger := log.FromContext(ctx).WithValues("apiVersion", gvk.GroupVersion().String(), "kind", gvk.Kind)

	ticker := time.NewTicker(platformBootstrapPollInterval)
	defer ticker.Stop()

	start := time.Now()
	for attempt := 1; ; attempt++ {
		served, err := apiTypeServed(disco, gvk)
		if served {
			logger.Info("api type is served", "waited", time.Since(start).Round(time.Second).String())
			return nil
		}

		select {
		case <-ctx.Done():
			if err != nil {
				return fmt.Errorf("%w (last probe: %v)", ctx.Err(), err)
			}
			return ctx.Err()
		case <-ticker.C:
		}

		if attempt%15 == 0 {
			logger.Info("still waiting for api type", "elapsed", time.Since(start).Round(time.Second).String())
		}
	}
}

// apiTypeServed reports whether the API server currently serves a resource of
// gvk's kind. A CRD *object* existing is not enough — the API server takes a moment
// to start serving it, and it is serving (not merely created) that a watch needs.
func apiTypeServed(disco discovery.DiscoveryInterface, gvk schema.GroupVersionKind) (bool, error) {
	resources, err := disco.ServerResourcesForGroupVersion(gvk.GroupVersion().String())
	if err != nil {
		return false, err
	}
	for i := range resources.APIResources {
		if resources.APIResources[i].Kind == gvk.Kind {
			return true, nil
		}
	}
	return false, nil
}

func desiredKnativeServing(cfg *config.Config) (*unstructured.Unstructured, error) {
	specConfig, err := knativeServingConfig(cfg)
	if err != nil {
		return nil, err
	}

	cr := &unstructured.Unstructured{Object: map[string]interface{}{}}
	cr.SetGroupVersionKind(knativeServingGVK)
	cr.SetName(cfg.KnativeServingName)
	cr.SetNamespace(cfg.KnativeServingNamespace)
	if err := unstructured.SetNestedField(cr.Object, cfg.KnativeServingVersion, "spec", "version"); err != nil {
		return nil, err
	}
	if err := unstructured.SetNestedMap(cr.Object, specConfig, "spec", "config"); err != nil {
		return nil, err
	}
	return cr, nil
}

func knativeServingConfig(cfg *config.Config) (map[string]interface{}, error) {
	if _, err := cfg.GatewaySelectorLabels(); err != nil {
		return nil, err
	}
	externalGateways, err := istioExternalGateways(cfg)
	if err != nil {
		return nil, err
	}

	specConfig := map[string]interface{}{
		"network": map[string]interface{}{
			"domainTemplate": knativeDomainTemplate,
		},
		"istio": map[string]interface{}{
			"external-gateways": externalGateways,
		},
	}

	if cfg.DefaultDomain != "" {
		specConfig["domain"] = map[string]interface{}{cfg.DefaultDomain: ""}
	}
	return specConfig, nil
}

type istioGatewayConfig struct {
	Name      string `json:"name"`
	Namespace string `json:"namespace"`
	Service   string `json:"service"`
}

func istioExternalGateways(cfg *config.Config) (string, error) {
	rendered, err := json.Marshal([]istioGatewayConfig{{
		Name:      knativeIngressGatewayName,
		Namespace: cfg.KnativeServingNamespace,
		Service:   cfg.EdgeGatewayService,
	}})
	if err != nil {
		return "", fmt.Errorf("render config-istio external-gateways: %w", err)
	}
	return string(rendered), nil
}

// desiredKnativeEventing builds the KnativeEventing instance miura installs on
// demand: spec.version, plus the two config entries without which the eventing
// delivery stage cannot work (see knativeEventingConfig). It is spec-shaped like
// its serving counterpart for the same reason — this is the object every later
// reconcile re-asserts its half of (applyKnativeEventing).
func desiredKnativeEventing(cfg *config.Config) (*unstructured.Unstructured, error) {
	specConfig, err := knativeEventingConfig()
	if err != nil {
		return nil, err
	}

	cr := &unstructured.Unstructured{Object: map[string]interface{}{}}
	cr.SetGroupVersionKind(knativeEventingGVK)
	cr.SetName(knativeEventingName)
	cr.SetNamespace(knativeEventingNamespace)
	if err := unstructured.SetNestedField(cr.Object, cfg.KnativeServingVersion, "spec", "version"); err != nil {
		return nil, err
	}
	if err := unstructured.SetNestedMap(cr.Object, specConfig, "spec", "config"); err != nil {
		return nil, err
	}
	return cr, nil
}

// knativeEventingConfig assembles the eventing instance's spec.config: the two
// Knative ConfigMaps miura is the single writer of (config-sugar and
// config-br-defaults), in the shape the knative-operator applies them.
//
// The map keys are ConfigMap names, not ConfigMap data keys: the operator writes
// spec.config[key] as the data of the ConfigMap named "config-<key>", so the key
// for config-br-defaults is "br-defaults", and "br" — which looked for a
// config-br no manifest ships — silently did nothing (live failure on staging,
// 2026-12-08: config-br-defaults kept the operator's own wrong data and every
// Broker failed ChannelTemplateFailed).
//
// Why every leaf here is a string: exactly as on the serving instance, the
// operator writes each key's value verbatim as the *data* of the ConfigMap named
// "config-<key>", and ConfigMap data is map[string]string — see the long comment
// on knativeServingConfig. A nested map under spec.config is rejected by the CRD
// schema.
//
// Only these two keys are asserted. The operator's other eventing ConfigMaps
// (config-features, config-br-default-channel itself, ...) stay operator-managed.
//
// Unlike the serving instance's config, none of this is derived from a flag: the
// eventing namespace is a constant of the install (knativeEventingNamespace), and
// both values are fixed statements about how miura asks for brokers.
func knativeEventingConfig() (map[string]interface{}, error) {
	namespaceSelector, err := sugarNamespaceSelector()
	if err != nil {
		return nil, err
	}
	return map[string]interface{}{
		"sugar": map[string]interface{}{
			sugarNamespaceSelectorKey: namespaceSelector,
		},
		// config-br-defaults: what a Broker with no template of its own gets.
		//
		// The key is the ConfigMap's own name minus the "config-" prefix, because
		// that is the operator's rule: spec.config[key] is written as the data of
		// the ConfigMap named "config-<key>". Anything else is silently
		// swallowed — with "br" the operator looked for a config-br no manifest
		// ships, left config-br-defaults at the operator's own wrong default, and
		// every Broker created since failed Ready=False with
		// ChannelTemplateFailed (live on staging, 2026-12-08). The sugar entry
		// above works for precisely this reason: "sugar" -> config-sugar.
		//
		// Under it, brDefaultConfigKey is the *data* key inside that ConfigMap,
		// which is a different string by the operator's design.
		"br-defaults": map[string]interface{}{
			brDefaultConfigKey: brDefaultConfig(),
		},
	}, nil
}

// sugarLabelSelector is the config-sugar namespace-selector miura writes, in
// metav1.LabelSelector's wire shape — the shape eventing's sugar config parses
// it into (a *metav1.LabelSelector, then LabelSelectorAsSelector). It is a
// struct rather than a hand-written JSON literal so the text stays valid if it
// ever grows an entry.
type sugarLabelSelector struct {
	MatchExpressions []sugarLabelSelectorRequirement `json:"matchExpressions"`
}

// sugarLabelSelectorRequirement is one matchExpression: Key/Operator/Values in
// the same wire spelling as metav1.LabelSelectorRequirement.
type sugarLabelSelectorRequirement struct {
	Key      string   `json:"key"`
	Operator string   `json:"operator"`
	Values   []string `json:"values"`
}

func sugarNamespaceSelector() (string, error) {
	rendered, err := json.Marshal(sugarLabelSelector{
		MatchExpressions: []sugarLabelSelectorRequirement{{
			Key:      knativeBrokerInjectionLabel,
			Operator: "In",
			Values:   []string{knativeBrokerInjectionEnabled},
		}},
	})
	if err != nil {
		return "", fmt.Errorf("render config-sugar namespace-selector: %w", err)
	}
	return string(rendered), nil
}

func brDefaultConfig() string {
	return fmt.Sprintf(`clusterDefault:
  apiVersion: v1
  brokerClass: MTChannelBasedBroker
  kind: ConfigMap
  name: %s
  namespace: %s
`, brDefaultChannelConfigMapName, knativeEventingNamespace)
}

// reconcilePlatform ensures miura's Knative Serving instance exists and is
// configured the way miura needs it, records the result on fn's PlatformReady
// condition, installs Knative Eventing when (and only when) fn needs it, and
// reports whether the serving pipeline may run.
//
// A false return is not an error: the platform simply is not Ready yet, and the
// caller must not apply a Knative Service (builds keep running). The one
// returned error is miura's own failure to write the namespace or the CR, which
// is a real reconcile error.
func (r *FunctionReconciler) reconcilePlatform(ctx context.Context, fn *miurav1alpha1.Function) (bool, error) {
	cr, err := r.ensureKnativeServing(ctx)
	if err != nil {
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionPlatformReady,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformReconcileFailed,
			Message:            fmt.Sprintf("miura could not reconcile the Knative platform: %v", err),
			ObservedGeneration: fn.Generation,
		})
		return false, err
	}

	platformReady := operatorInstallCondition(cr, miurav1alpha1.ConditionPlatformReady, fn.Generation)
	meta.SetStatusCondition(&fn.Status.Conditions, platformReady)

	if triggersNeedEventing(fn) {
		r.reconcileEventing(ctx, fn)
	} else {
		// Eventing is only installed on demand, so it is only *reported* on
		// demand too: a Function that stopped asking for events must not keep
		// a stale EventingReady in its Ready AND.
		meta.RemoveStatusCondition(&fn.Status.Conditions, miurav1alpha1.ConditionEventingReady)
	}

	return platformReady.Status == metav1.ConditionTrue, nil
}

// ensureKnativeServing creates the KnativeServing instance's namespace if it is
// missing and then creates or updates the CR, returning the live object (whose
// status the caller reads). A steady-state reconcile is one GET per object.
func (r *FunctionReconciler) ensureKnativeServing(ctx context.Context) (*unstructured.Unstructured, error) {
	cfg := r.Config
	desired, err := desiredKnativeServing(cfg)
	if err != nil {
		return nil, err
	}
	if err := r.ensureNamespace(ctx, cfg.KnativeServingNamespace); err != nil {
		return nil, err
	}

	cr := &unstructured.Unstructured{}
	cr.SetGroupVersionKind(knativeServingGVK)
	cr.SetName(cfg.KnativeServingName)
	cr.SetNamespace(cfg.KnativeServingNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, cr, func() error {
		return applyKnativeServing(cr, desired)
	})
	if err != nil {
		return nil, fmt.Errorf("reconcile knativeserving %s/%s: %w", cfg.KnativeServingNamespace, cfg.KnativeServingName, err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled knative serving",
			"knativeserving", cr.GetName(), "namespace", cr.GetNamespace(), "operation", op)
	}
	return cr, nil
}

func applyKnativeServing(cr, desired *unstructured.Unstructured) error {
	if cr.GetResourceVersion() == "" {
		spec, found, err := unstructured.NestedMap(desired.Object, "spec")
		if err != nil {
			return err
		}
		if !found {
			return fmt.Errorf("desired knativeserving has no spec")
		}
		return unstructured.SetNestedMap(cr.Object, spec, "spec")
	}

	version, _, err := unstructured.NestedString(desired.Object, "spec", "version")
	if err != nil {
		return err
	}
	if err := unstructured.SetNestedField(cr.Object, version, "spec", "version"); err != nil {
		return err
	}
	specConfig, found, err := unstructured.NestedMap(desired.Object, "spec", "config")
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("desired knativeserving has no spec.config")
	}
	return unstructured.SetNestedMap(cr.Object, specConfig, "spec", "config")
}

// ensureKnativeEventing creates the eventing namespace and CR if they are
// missing, and otherwise updates only the fields miura owns — the same
// single-writer rule as ensureKnativeServing.
func (r *FunctionReconciler) ensureKnativeEventing(ctx context.Context) (*unstructured.Unstructured, error) {
	desired, err := desiredKnativeEventing(r.Config)
	if err != nil {
		return nil, err
	}
	if err := r.ensureNamespace(ctx, knativeEventingNamespace); err != nil {
		return nil, err
	}

	cr := &unstructured.Unstructured{}
	cr.SetGroupVersionKind(knativeEventingGVK)
	cr.SetName(knativeEventingName)
	cr.SetNamespace(knativeEventingNamespace)

	op, err := controllerutil.CreateOrUpdate(ctx, r.Client, cr, func() error {
		return applyKnativeEventing(cr, desired)
	})
	if err != nil {
		return nil, fmt.Errorf("reconcile knativeeventing %s/%s: %w", knativeEventingNamespace, knativeEventingName, err)
	}
	if op != controllerutil.OperationResultNone {
		log.FromContext(ctx).Info("reconciled knative eventing",
			"knativeeventing", cr.GetName(), "namespace", cr.GetNamespace(), "operation", op)
	}
	return cr, nil
}

func applyKnativeEventing(cr, desired *unstructured.Unstructured) error {
	if cr.GetResourceVersion() == "" {
		spec, found, err := unstructured.NestedMap(desired.Object, "spec")
		if err != nil {
			return err
		}
		if !found {
			return fmt.Errorf("desired knativeeventing has no spec")
		}
		return unstructured.SetNestedMap(cr.Object, spec, "spec")
	}

	version, _, err := unstructured.NestedString(desired.Object, "spec", "version")
	if err != nil {
		return err
	}
	if err := unstructured.SetNestedField(cr.Object, version, "spec", "version"); err != nil {
		return err
	}
	specConfig, found, err := unstructured.NestedMap(desired.Object, "spec", "config")
	if err != nil {
		return err
	}
	if !found {
		return fmt.Errorf("desired knativeeventing has no spec.config")
	}
	return unstructured.SetNestedMap(cr.Object, specConfig, "spec", "config")
}

// reconcileEventing installs Knative Eventing because fn asks for it, and
// records the outcome on EventingReady. It deliberately returns no error and its
// caller ignores it: a Function whose events/schedules cannot be delivered yet
// has a condition saying so, but its build and its HTTP serving must keep
// working — an eventing install failure (knative 1.21.1's missing manifests, for
// one) is not a reason to fail every Function reconcile.
func (r *FunctionReconciler) reconcileEventing(ctx context.Context, fn *miurav1alpha1.Function) {
	logger := log.FromContext(ctx)

	cr, err := r.ensureKnativeEventing(ctx)
	if err != nil {
		logger.Error(err, "knative eventing install failed",
			"function", fn.Namespace+"/"+fn.Name)
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionEventingReady,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformReconcileFailed,
			Message:            fmt.Sprintf("miura could not reconcile the Knative platform: %v; events are not delivered until it is fixed", err),
			ObservedGeneration: fn.Generation,
		})
		return
	}

	cond := operatorInstallCondition(cr, miurav1alpha1.ConditionEventingReady, fn.Generation)
	meta.SetStatusCondition(&fn.Status.Conditions, cond)
	if cond.Status != metav1.ConditionTrue {
		logger.Info("knative eventing is not ready; events are not delivered yet",
			"function", fn.Namespace+"/"+fn.Name, "reason", cond.Reason, "message", cond.Message)
	}
}

// ensureNamespace creates one of miura's own control-plane namespaces if it does
// not exist. An existing namespace is left exactly as it is (no label or
// annotation reconciliation): it may predate miura, and rewriting its metadata
// could strip something its owner put there.
func (r *FunctionReconciler) ensureNamespace(ctx context.Context, name string) error {
	if name == "" {
		return fmt.Errorf("no namespace configured for the knative platform")
	}
	ns := &corev1.Namespace{}
	if err := r.Get(ctx, client.ObjectKey{Name: name}, ns); err != nil {
		if !apierrors.IsNotFound(err) {
			return fmt.Errorf("get namespace %s: %w", name, err)
		}
		ns = &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{
			Name: name,
			Annotations: map[string]string{
				// See istioInjectionAnnotation: a Knative control plane's
				// webhooks break behind a sidecar.
				istioInjectionAnnotation: istioInjectionDisabledValue,
			},
		}}
		if err := r.Create(ctx, ns); err != nil {
			return fmt.Errorf("create namespace %s: %w", name, err)
		}
		log.FromContext(ctx).Info("created knative platform namespace", "namespace", name)
	}
	return nil
}

// triggersNeedEventing reports whether fn asks for anything that only Knative
// Eventing can deliver. It is the gate for the lazy eventing install and for
// EventingReady's presence.
func triggersNeedEventing(fn *miurav1alpha1.Function) bool {
	return len(fn.Spec.Triggers.Events) > 0 || len(fn.Spec.Triggers.Schedules) > 0
}

func operatorInstallCondition(cr *unstructured.Unstructured, condType string, generation int64) metav1.Condition {
	subject := fmt.Sprintf("%s %s/%s", cr.GetKind(), cr.GetNamespace(), cr.GetName())

	if ready, found := statusCondition(cr, "Ready"); found && ready.Status == metav1.ConditionTrue {
		return metav1.Condition{
			Type:               condType,
			Status:             metav1.ConditionTrue,
			Reason:             miurav1alpha1.ReasonPlatformReady,
			Message:            subject + " is ready",
			ObservedGeneration: generation,
		}
	}
	if installed, found := statusCondition(cr, "InstallSucceeded"); found && installed.Status == metav1.ConditionFalse {
		return metav1.Condition{
			Type:               condType,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformInstallFailed,
			Message:            conditionDetail(subject+" install failed", installed),
			ObservedGeneration: generation,
		}
	}
	if deps, found := statusCondition(cr, "DependenciesInstalled"); found && deps.Status == metav1.ConditionFalse {
		return metav1.Condition{
			Type:               condType,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonPlatformDependenciesNotInstalled,
			Message:            conditionDetail(subject+" dependencies are not installed", deps),
			ObservedGeneration: generation,
		}
	}

	message := subject + " is installing"
	if ready, found := statusCondition(cr, "Ready"); found {
		message = conditionDetail(subject+" is not ready yet", ready)
	}
	return metav1.Condition{
		Type:               condType,
		Status:             metav1.ConditionFalse,
		Reason:             miurav1alpha1.ReasonPlatformInstalling,
		Message:            message,
		ObservedGeneration: generation,
	}
}

// conditionDetail renders a status condition as "<fallback>: <reason>: <message>",
// dropping the parts the operator left empty, so an install failure reads as the
// operator described it rather than as a bare boolean.
func conditionDetail(fallback string, cond metav1.Condition) string {
	detail := fallback
	if cond.Reason != "" {
		detail += ": " + cond.Reason
	}
	if cond.Message != "" {
		detail += ": " + cond.Message
	}
	return detail
}
