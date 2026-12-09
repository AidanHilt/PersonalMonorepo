package controller

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"path"
	"sort"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/log"

	miurav1alpha1 "miura/api/v1alpha1"
)

const (
	buildJobTTLSeconds   int32 = 600
	buildJobBackoffLimit int32 = 1

	cloneContainerName  = "clone"
	buildContainerName  = "build"
	recordContainerName = "record"

	// buildResultFile is where the build container writes the image reference
	// `ko build` printed, inside the shared workspace volume, and where the
	// record container picks it up. It is the shared emptyDir rather than the
	// build container's /dev/termination-log on purpose: a terminated
	// container's message is Pod state, and Pod state is not a source of truth
	// here — a cluster-side sweeper that deletes finished Pods (observed live
	// 2026-12-08) leaves nothing to read, while a Job's own status plus a
	// persisted ConfigMap survives it. See IMPLEMENTERS.md, "Build Job design".
	buildResultFile = workspaceMountPath + "/image"

	// buildResultConfigMapDataKey is the ConfigMap key the image reference is
	// recorded under. The ConfigMap is named after the Job that produced it, so
	// the Job's own status is enough to find the digest (buildResultImage).
	buildResultConfigMapDataKey = "image"

	// buildServiceAccountName is the name of the ServiceAccount the build Pod
	// runs as, and of the Role and RoleBinding granting it the one write it
	// needs (creating that result ConfigMap). One shared set per namespace is
	// enough: the Pod carries no secret beyond the image digest, so there is
	// nothing to isolate between Functions. See ensureBuildResultWriter.
	buildServiceAccountName = "miura-build"

	workspaceVolumeName  = "workspace"
	workspaceMountPath   = "/workspace"
	checkoutDir          = workspaceMountPath + "/checkout"
	pushSecretVolumeName = "push-secret"
	dockerConfigMountDir = "/docker-config"

	// dockerConfigKey is the push Secret key projected to config.json
	// under $DOCKER_CONFIG; it is also the key the reconciler requires
	// to exist before it starts a build Job.
	dockerConfigKey = ".dockerconfigjson"

	buildResultBuilding  = "Building"
	buildResultSucceeded = "Succeeded"
	buildResultFailed    = "Failed"

	// requeueBuildPoll is how often an in-progress build Job's status is
	// re-checked.
	requeueBuildPoll = 5 * time.Second

	// pushSecretRetryInitial is the first delay before a build blocked on
	// a missing or unusable registry push Secret is re-checked. The
	// delay doubles from there (see blockBuildOnPushSecret), so a Secret
	// created shortly after the block is noticed quickly, while a typo
	// left unfixed for a long time doesn't produce a 5s-interval log
	// storm forever.
	pushSecretRetryInitial = 30 * time.Second
	// pushSecretRetryMax caps that backoff. The controller does not watch
	// Secrets, so this timer is the only thing that notices a Secret
	// appearing or gaining its .dockerconfigjson key.
	pushSecretRetryMax = 5 * time.Minute

	// buildResultRetryInitial and buildResultRetryMax bound the backoff a
	// successful build Job whose image reference is not recorded yet is
	// re-checked on. They are the same 30s..5m ladder as the push-secret block,
	// for the same reason: the delay is derived from the condition's own
	// timestamp so a restart continues it, and a missing record is usually a
	// moment's lag rather than something to poll every 5s about.
	buildResultRetryInitial = 30 * time.Second
	buildResultRetryMax     = 5 * time.Minute

	// recordWaitTimeout bounds how long the record container waits for the build
	// container's result file before failing. A failing `ko build` exits the
	// build container nonzero and fails the Pod regardless, so this only guards
	// the record side (an API server it cannot reach); it exists so that case
	// fails the Job fast instead of hanging it forever. A record container that
	// exits nonzero fails the Job through backoffLimit (1), which feeds the
	// existing Failed path — the Function never sits at Building forever.
	recordWaitTimeout = 5 * time.Minute
	// recordPollInterval is how often the record container looks for that file.
	recordPollInterval = 2 * time.Second
)

// effectivePushSecret returns the name of the Secret the build Job
// projects into $DOCKER_CONFIG: spec.build.pushSecretRef.name when set,
// otherwise the operator-wide --default-push-secret, otherwise "" (no
// push Secret configured at all). Both the push-secret preflight below
// and desiredBuildJob call it, so the Secret that is checked and the
// Secret that is mounted can't drift apart. serving.go calls it too, to
// attach the same Secret as the Knative Service's imagePullSecrets — the
// credential that can push can pull, and a private registry package is
// otherwise unpullable by the runtime Pods even though the build Job
// pushed it successfully.
func (r *FunctionReconciler) effectivePushSecret(fn *miurav1alpha1.Function) string {
	if fn.Spec.Build.PushSecretRef != nil && fn.Spec.Build.PushSecretRef.Name != "" {
		return fn.Spec.Build.PushSecretRef.Name
	}
	return r.Config.DefaultPushSecret
}

// pushSecretBlocker checks whether fn's effective push Secret can
// actually be mounted by a build Job. It returns a Built condition
// reason and message when the build must be blocked ("" when the Secret
// is usable), and an error only for a transient API failure, which is
// reported the same way as every other API error in the reconciler.
//
// Without this preflight the Job would be created regardless: a missing
// push Secret (or a missing key) leaves the projected volume unresolved,
// so the Pod never leaves ContainerCreating, Built stays Building, and
// the reconciler polls forever — or, if the volume does resolve but
// holds no credentials, ko pushes unauthenticated and fails opaquely.
func (r *FunctionReconciler) pushSecretBlocker(ctx context.Context, fn *miurav1alpha1.Function) (reason, message string, err error) {
	name := r.effectivePushSecret(fn)
	if name == "" {
		return miurav1alpha1.ReasonPushSecretNotFound,
			"no registry push secret is configured (spec.build.pushSecretRef is unset and the operator has no default push secret); no build job was started",
			nil
	}

	var secret corev1.Secret
	if err := r.Get(ctx, client.ObjectKey{Namespace: fn.Namespace, Name: name}, &secret); err != nil {
		if apierrors.IsNotFound(err) {
			return miurav1alpha1.ReasonPushSecretNotFound,
				fmt.Sprintf("push secret %s/%s does not exist; no build job was started", fn.Namespace, name),
				nil
		}
		return "", "", fmt.Errorf("get push secret %s/%s: %w", fn.Namespace, name, err)
	}
	if _, ok := secret.Data[dockerConfigKey]; !ok {
		return miurav1alpha1.ReasonPushSecretKeyMissing,
			fmt.Sprintf("push secret %s/%s has no %s key; no build job was started", fn.Namespace, name, dockerConfigKey),
			nil
	}
	return "", "", nil
}

// blockBuildOnPushSecret sets Built=False with reason/message and returns
// how soon to re-check the push Secret. The ladder itself is
// blockBuiltOnBackoff's; the bounds are the push-secret ones, which is what
// makes a Secret created shortly after the block get noticed quickly while a
// typo left unfixed for a long time doesn't produce a 5s-interval log storm
// forever.
func blockBuildOnPushSecret(fn *miurav1alpha1.Function, reason, message string) time.Duration {
	return blockBuiltOnBackoff(fn, reason, message, pushSecretRetryInitial, pushSecretRetryMax)
}

// blockBuildOnUnrecordedResult reports a build Job that has completed
// successfully but whose image reference is not recorded yet, and returns the
// delay before looking again.
//
// This is a wait, not a failure: the Job's own status says the build succeeded,
// and the record container persists the digest a moment later. The previous
// image keeps serving in the meantime, exactly as it does across a failed
// build, and no status.builds entry is rewritten — the entry the Job's creation
// recorded stays "Building" until the image is actually known, so history never
// claims a result that has not been read back.
func blockBuildOnUnrecordedResult(fn *miurav1alpha1.Function, jobName string) time.Duration {
	return blockBuiltOnBackoff(fn,
		miurav1alpha1.ReasonBuildResultNotRecorded,
		fmt.Sprintf("build job %s succeeded but has not recorded its image yet", jobName),
		buildResultRetryInitial, buildResultRetryMax,
	)
}

// blockBuiltOnBackoff sets Built=False with reason/message and returns how soon
// to re-check whatever the block is waiting for.
//
// The backoff is derived statelessly from the Built condition's
// LastTransitionTime, i.e. from when this block began: the delay is twice the
// elapsed time, clamped to [initial, max]. Nothing is kept in memory, so a
// controller restart continues the ladder rather than resetting it (and there
// is nothing to leak between Functions). meta.SetStatusCondition only advances
// LastTransitionTime when Status changes (a Reason change alone doesn't move
// it), so a fresh block sets it explicitly here — the condition clock is the
// only state the ladder has. A stable reason/message then leaves that timestamp
// fixed for the whole block, and once the block clears Built moves to another
// reason (a fresh transition), so a later block starts over at initial.
func blockBuiltOnBackoff(fn *miurav1alpha1.Function, reason, message string, initial, max time.Duration) time.Duration {
	previous := meta.FindStatusCondition(fn.Status.Conditions, miurav1alpha1.ConditionBuilt)
	starting := previous == nil || previous.Reason != reason

	meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionBuilt,
		Status:             metav1.ConditionFalse,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: fn.Generation,
	})

	if starting {
		if current := meta.FindStatusCondition(fn.Status.Conditions, miurav1alpha1.ConditionBuilt); current != nil {
			current.LastTransitionTime = metav1.Now()
		}
		return initial
	}

	delay := 2 * time.Since(previous.LastTransitionTime.Time)
	if delay < initial {
		delay = initial
	}
	if delay > max {
		delay = max
	}
	return delay
}

// buildSpecHash derives a deterministic, name-safe hash from the
// resolved commit and the parts of the Function's spec that affect the
// built image. Embedding it (truncated) in the build Job's name means
// the Job's identity alone captures "this exact build": a change to any
// of these fields produces a different name, and so a new Job/build,
// without needing a dedicated status field to remember the last-built
// spec. This implements docs/function.md's "any change to source, ref,
// path, or build.* triggers an immediate rebuild" rule.
func buildSpecHash(commit string, fn *miurav1alpha1.Function) string {
	type hashInput struct {
		Commit          string            `json:"commit"`
		SourcePath      string            `json:"sourcePath"`
		MainPackage     string            `json:"mainPackage"`
		BaseImage       string            `json:"baseImage"`
		Env             map[string]string `json:"env,omitempty"`
		Registry        string            `json:"registry"`
		ImageRepository string            `json:"imageRepository"`
		PushSecretRef   string            `json:"pushSecretRef"`
	}
	in := hashInput{
		Commit:          commit,
		SourcePath:      fn.Spec.Source.Path,
		MainPackage:     fn.Spec.Build.MainPackage,
		BaseImage:       fn.Spec.Build.BaseImage,
		Env:             fn.Spec.Build.Env,
		Registry:        fn.Spec.Build.Registry,
		ImageRepository: fn.Spec.Build.ImageRepository,
	}
	if fn.Spec.Build.PushSecretRef != nil {
		in.PushSecretRef = fn.Spec.Build.PushSecretRef.Name
	}
	// encoding/json sorts map keys, so this marshal is stable across
	// calls for equal input.
	b, _ := json.Marshal(in)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])[:10]
}

// buildJobName returns the deterministic Job name for fn's current
// build: "<name>-build-<hash10>". fn.Name is capped at 40 characters by
// a CEL validation rule in api/v1alpha1, so this always fits the
// 63-character DNS label limit ("-build-" is 7 chars, the hash 10).
func buildJobName(fn *miurav1alpha1.Function, hash string) string {
	return fmt.Sprintf("%s-build-%s", fn.Name, hash)
}

// reconcileBuild ensures a build Job exists for fn's currently resolved
// commit and build spec, and updates the Built condition and
// status.image/status.builds from that Job's observed state. It returns
// a requeue duration while a build is still in progress, or while the
// build is blocked on the registry push Secret (see
// pushSecretBlocker).
func (r *FunctionReconciler) reconcileBuild(ctx context.Context, fn *miurav1alpha1.Function) (time.Duration, error) {
	logger := log.FromContext(ctx)

	commit := fn.Status.Source.ResolvedCommit
	hash := buildSpecHash(commit, fn)
	jobName := buildJobName(fn, hash)

	var job batchv1.Job
	err := r.Get(ctx, client.ObjectKey{Namespace: fn.Namespace, Name: jobName}, &job)
	switch {
	case apierrors.IsNotFound(err):
		reason, message, checkErr := r.pushSecretBlocker(ctx, fn)
		if checkErr != nil {
			return 0, checkErr
		}
		if reason != "" {
			logger.Info("build blocked on registry push secret", "reason", reason, "message", message)
			return blockBuildOnPushSecret(fn, reason, message), nil
		}

		newJob := r.desiredBuildJob(fn, jobName, commit)
		if err := controllerutil.SetControllerReference(fn, newJob, r.Scheme); err != nil {
			return 0, fmt.Errorf("set owner reference on build job %s: %w", jobName, err)
		}
		// The ServiceAccount the Pod runs as (and the Role/RoleBinding granting it
		// its API access) is ensured before the Job that references it exists:
		// a referenced-but-missing ServiceAccount leaves the Pod stuck in
		// ContainerCreating forever, the same failure the push-secret preflight
		// exists to prevent. See ensureBuildResultWriter.
		if err := r.ensureBuildResultWriter(ctx, fn); err != nil {
			return 0, err
		}
		if err := r.Create(ctx, newJob); err != nil && !apierrors.IsAlreadyExists(err) {
			return 0, fmt.Errorf("create build job %s: %w", jobName, err)
		}
		logger.Info("created build job", "job", jobName, "commit", commit)

		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionBuilt,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonBuilding,
			Message:            fmt.Sprintf("build job %s started for commit %s", jobName, commit),
			ObservedGeneration: fn.Generation,
		})
		r.upsertBuildStatus(fn, miurav1alpha1.FunctionBuildStatus{
			Commit:    commit,
			StartTime: &metav1.Time{Time: time.Now()},
			Result:    buildResultBuilding,
			JobName:   jobName,
		})
		return requeueBuildPoll, nil
	case err != nil:
		return 0, fmt.Errorf("get build job %s: %w", jobName, err)
	}

	return r.observeBuildJob(ctx, fn, &job)
}

// observeBuildJob inspects an existing build Job's status and updates
// the Built condition, status.image (only on success — a failed build
// leaves the previous image serving unchanged), and status.builds.
//
// The image reference comes from the Job's result ConfigMap (buildResultImage),
// never from the Pod: a successful Job whose result is not recorded yet waits on
// a backoff with reason ResultNotRecorded rather than being called a failure, so
// a Pod deleted by an external sweeper can no longer wedge a Function.
func (r *FunctionReconciler) observeBuildJob(ctx context.Context, fn *miurav1alpha1.Function, job *batchv1.Job) (time.Duration, error) {
	logger := log.FromContext(ctx)

	switch {
	case job.Status.Succeeded > 0:
		image, recorded, readErr := r.buildResultImage(ctx, job)
		if readErr != nil {
			// An API failure, not a missing result: requeue like every other one.
			return 0, fmt.Errorf("read build result of job %s/%s: %w", job.Namespace, job.Name, readErr)
		}
		if !recorded {
			// The Job's status says the build succeeded; only the digest is not
			// persisted yet. Waiting (on a backoff) is the whole point of the
			// ConfigMap handoff: the Job object, not a Pod's termination message,
			// is the source of truth, so a missing result is a lag rather than a
			// failed build. The previous image keeps serving meanwhile.
			logger.Info("build job succeeded but its image is not recorded yet", "job", job.Name)
			return blockBuildOnUnrecordedResult(fn, job.Name), nil
		}

		fn.Status.Image = image
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionBuilt,
			Status:             metav1.ConditionTrue,
			Reason:             miurav1alpha1.ReasonBuildSucceeded,
			Message:            fmt.Sprintf("built %s", image),
			ObservedGeneration: fn.Generation,
		})
		r.upsertBuildStatus(fn, miurav1alpha1.FunctionBuildStatus{
			Commit:         fn.Status.Source.ResolvedCommit,
			Image:          image,
			StartTime:      job.Status.StartTime,
			CompletionTime: job.Status.CompletionTime,
			Result:         buildResultSucceeded,
			JobName:        job.Name,
		})
		return 0, nil

	case jobFailed(job):
		logger.Info("build job failed", "job", job.Name)
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionBuilt,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonBuildFailed,
			Message:            fmt.Sprintf("build job %s failed", job.Name),
			ObservedGeneration: fn.Generation,
		})
		r.upsertBuildStatus(fn, miurav1alpha1.FunctionBuildStatus{
			Commit:         fn.Status.Source.ResolvedCommit,
			StartTime:      job.Status.StartTime,
			CompletionTime: job.Status.CompletionTime,
			Result:         buildResultFailed,
			JobName:        job.Name,
		})
		return 0, nil

	default:
		meta.SetStatusCondition(&fn.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionBuilt,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonBuilding,
			Message:            fmt.Sprintf("build job %s is running", job.Name),
			ObservedGeneration: fn.Generation,
		})
		return requeueBuildPoll, nil
	}
}

// jobFailed reports whether job has reached a terminal failure (the
// JobFailed condition, set once its backoffLimit is exhausted) rather
// than merely being mid-retry.
func jobFailed(job *batchv1.Job) bool {
	for _, c := range job.Status.Conditions {
		if c.Type == batchv1.JobFailed && c.Status == corev1.ConditionTrue {
			return true
		}
	}
	return false
}

// buildResultImage reads the image reference a completed build Job recorded in
// its result ConfigMap (named after the Job). recorded is false, with no error,
// when that ConfigMap does not exist yet — a wait, not a failure; every other
// error is an API failure the caller reports as a reconcile error.
//
// This is the replacement for reading the build container's
// /dev/termination-log out of the finished Pod. That read made the digest
// hostage to Pod state: a cluster-side sweeper that deletes finished Pods
// (observed live 2026-12-08, which is why this exists) leaves a Job reporting
// Complete with nothing to read, and the reconciler then has to call a build
// that actually succeeded a failure — and requeue it forever. The Job's own
// status plus this ConfigMap are the source of truth instead; neither depends
// on a Pod still existing.
func (r *FunctionReconciler) buildResultImage(ctx context.Context, job *batchv1.Job) (image string, recorded bool, err error) {
	var cm corev1.ConfigMap
	if err := r.Get(ctx, client.ObjectKey{Namespace: job.Namespace, Name: job.Name}, &cm); err != nil {
		if apierrors.IsNotFound(err) {
			return "", false, nil
		}
		return "", false, err
	}

	// Belt only: the record container writes the owner reference in the same
	// call that creates the ConfigMap, so a ConfigMap found here normally already
	// carries it. Without one, nothing garbage-collects the ConfigMap when
	// ttlSecondsAfterFinished removes the Job (the sweep only catches ConfigMaps
	// that are no longer today's build), so attach it while the Job still exists.
	if buildResultNeedsOwner(&cm) {
		if err := controllerutil.SetControllerReference(job, &cm, r.Scheme); err != nil {
			return "", false, fmt.Errorf("set owner reference on build result configmap %s: %w", cm.Name, err)
		}
		if err := r.Update(ctx, &cm); err != nil {
			return "", false, fmt.Errorf("update build result configmap %s: %w", cm.Name, err)
		}
		log.FromContext(ctx).Info("attached build result configmap to its build job",
			"configmap", cm.Namespace+"/"+cm.Name)
	}

	image, err = recordedBuildImage(&cm)
	if err != nil {
		return "", false, err
	}
	return image, true, nil
}

// recordedBuildImage returns the image reference cm carries. The value is the
// full "registry/repository@sha256:..." `ko build` printed, taken verbatim: the
// digest is what makes status.image a stable identity, so nothing here parses or
// normalizes it.
func recordedBuildImage(cm *corev1.ConfigMap) (string, error) {
	image := cm.Data[buildResultConfigMapDataKey]
	if image == "" {
		// A recorded-but-empty result is a record-side bug (ko printed nothing), not
		// a lag: retrying would never change the answer, and accepting it would set
		// status.image to the empty string.
		return "", fmt.Errorf("build result configmap %s/%s carries no %q entry",
			cm.Namespace, cm.Name, buildResultConfigMapDataKey)
	}
	return image, nil
}

// buildResultNeedsOwner reports whether cm still has to be given its owner
// reference. That is the case only when it has no controller at all — the record
// container could not write one. A ConfigMap a different controller owns is left
// alone: SetControllerReference would refuse it, and fighting another writer over
// a ConfigMap this operator can still read is not worth failing a built Function
// over (the sweep collects it once it is no longer today's build).
func buildResultNeedsOwner(cm *corev1.ConfigMap) bool {
	return metav1.GetControllerOf(cm) == nil
}

// RBAC for the build result handoff. The "record" container of every build Pod
// creates its Job's result ConfigMap, which is what the reconciler reads back —
// and build.go itself reads them, sweeps strays, and ensures the three objects
// that grant the Pod that write. controller-gen cannot scope a marker to a
// namespace, so these are cluster-wide grants; the operator only ever writes
// ConfigMaps in a Function's own namespace, and the ServiceAccount/Role/
// RoleBinding it ensures there are the same three fixed names.
//
// The Pod's own grant lives in the Role this creates (create on configmaps, get
// on the one Job it belongs to), not here: the operator's grant is what reads and
// sweeps, the Role's is what the record container gets.
//
// +kubebuilder:rbac:groups="",resources=configmaps,verbs=get;list;watch;create;update;patch;delete
// +kubebuilder:rbac:groups="",resources=serviceaccounts,verbs=get;list;watch;create;update;patch
// +kubebuilder:rbac:groups=rbac.authorization.k8s.io,resources=roles,verbs=get;list;watch;create;update;patch
// +kubebuilder:rbac:groups=rbac.authorization.k8s.io,resources=rolebindings,verbs=get;list;watch;create;update;patch

// ensureBuildResultWriter makes sure the build Pod's ServiceAccount, the Role
// granting it the little it needs (creating the Job's result ConfigMap, reading
// its own Job) and the RoleBinding joining the two all exist in fn's namespace.
// Each is created or reconciled idempotently, and all three are ensured before
// any build Job that references the ServiceAccount is created — a Pod whose
// ServiceAccount does not exist never leaves ContainerCreating, which is exactly
// the failure the push-secret preflight exists to prevent for Secrets.
//
// Nothing here carries an owner reference: the three objects are shared by every
// build Pod in the namespace, so tying them to one Function would delete them
// out from under the others. They are namespace-scoped leftovers by design, of
// the same kind as the KnativeServing instance (see IMPLEMENTERS.md).
func (r *FunctionReconciler) ensureBuildResultWriter(ctx context.Context, fn *miurav1alpha1.Function) error {
	logger := log.FromContext(ctx)

	sa := &corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{
		Namespace: fn.Namespace,
		Name:      buildServiceAccountName,
	}}
	if op, err := controllerutil.CreateOrUpdate(ctx, r.Client, sa, func() error { return nil }); err != nil {
		return fmt.Errorf("reconcile build service account %s/%s: %w", fn.Namespace, buildServiceAccountName, err)
	} else if op != controllerutil.OperationResultNone {
		logger.Info("reconciled build service account", "serviceaccount", buildServiceAccountName,
			"namespace", fn.Namespace, "operation", op)
	}

	// The Pod's whole grant: create its Job's result ConfigMap, and read its own Job
	// (the owner-reference UID and the miura.io/function label are read off that
	// object, not injected into the environment). Nothing else — in particular no
	// get/list on ConfigMaps, so a compromised build Pod cannot read another
	// Function's result.
	role := &rbacv1.Role{ObjectMeta: metav1.ObjectMeta{
		Namespace: fn.Namespace,
		Name:      buildServiceAccountName,
	}}
	if op, err := controllerutil.CreateOrUpdate(ctx, r.Client, role, func() error {
		role.Rules = buildResultWriterRules()
		return nil
	}); err != nil {
		return fmt.Errorf("reconcile build role %s/%s: %w", fn.Namespace, buildServiceAccountName, err)
	} else if op != controllerutil.OperationResultNone {
		logger.Info("reconciled build role", "role", buildServiceAccountName,
			"namespace", fn.Namespace, "operation", op)
	}

	binding := &rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{
		Namespace: fn.Namespace,
		Name:      buildServiceAccountName,
	}}
	if op, err := controllerutil.CreateOrUpdate(ctx, r.Client, binding, func() error {
		// roleRef is immutable in the API, so it is written from the same constants
		// on every pass — an existing binding can only ever be re-applied with the
		// value it already has.
		binding.RoleRef = rbacv1.RoleRef{
			APIGroup: rbacv1.GroupName,
			Kind:     "Role",
			Name:     buildServiceAccountName,
		}
		binding.Subjects = []rbacv1.Subject{{
			APIGroup:  "",
			Kind:      "ServiceAccount",
			Name:      buildServiceAccountName,
			Namespace: fn.Namespace,
		}}
		return nil
	}); err != nil {
		return fmt.Errorf("reconcile build role binding %s/%s: %w", fn.Namespace, buildServiceAccountName, err)
	} else if op != controllerutil.OperationResultNone {
		logger.Info("reconciled build role binding", "rolebinding", buildServiceAccountName,
			"namespace", fn.Namespace, "operation", op)
	}

	return nil
}

// buildResultWriterRules is the complete grant the build Pod's Role carries: the
// record container creates its Job's result ConfigMap and reads that Job for the
// UID/label it attributes the ConfigMap with. Both are deliberately minimal — a
// build Pod runs arbitrary user code from the Function's repository, so no
// verb on ConfigMaps beyond create (nothing to read or overwrite), and only get
// on Jobs (nothing to list, watch or patch).
func buildResultWriterRules() []rbacv1.PolicyRule {
	return []rbacv1.PolicyRule{
		{
			APIGroups: []string{""},
			Resources: []string{"configmaps"},
			Verbs:     []string{"create"},
		},
		{
			APIGroups: []string{"batch"},
			Resources: []string{"jobs"},
			Verbs:     []string{"get"},
		},
	}
}

// sweepBuildResultConfigMaps deletes the build-result ConfigMaps of earlier
// builds that nothing will collect on their own, following the label-sweep
// contract the edge and eventing stages use.
//
// It is a safety net, not the primary cleanup: the record container owner-
// references every ConfigMap it writes to its Job, so ttlSecondsAfterFinished
// garbage-collects them with the Job. Only a ConfigMap without a Job owner
// reference (one created by hand, or by a build that could not write it) can
// outlive its usefulness, and only once it is no longer today's build —
// buildResultConfigMapIsStale is the predicate. It runs at the end of the build
// stage, after the Job's own state has been read, so a build that has just
// succeeded keeps its result for this pass.
func (r *FunctionReconciler) sweepBuildResultConfigMaps(ctx context.Context, fn *miurav1alpha1.Function) error {
	commit := fn.Status.Source.ResolvedCommit
	if commit == "" {
		return nil
	}
	jobName := buildJobName(fn, buildSpecHash(commit, fn))

	list := &corev1.ConfigMapList{}
	if err := r.List(ctx, list,
		client.InNamespace(fn.Namespace),
		client.MatchingLabels{labelManaged: labelManagedValue, labelFunction: fn.Name},
	); err != nil {
		return fmt.Errorf("list managed build result configmaps in %s: %w", fn.Namespace, err)
	}

	logger := log.FromContext(ctx)
	for i := range list.Items {
		cm := &list.Items[i]
		if !buildResultConfigMapIsStale(cm, fn.Name, jobName) {
			continue
		}
		if err := r.Delete(ctx, cm); err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete stale build result configmap %s: %w", cm.Name, err)
		}
		logger.Info("deleted stale build result configmap",
			"configmap", cm.Name, "namespace", fn.Namespace,
			"function", fn.Namespace+"/"+fn.Name)
	}
	return nil
}

// buildResultConfigMapIsStale reports whether cm is a stray build-result
// ConfigMap the sweep should delete: not today's build's result, and without a
// Job owner reference (so Kubernetes will not collect it with the Job that
// produced it).
//
// The label check makes the predicate correct on its own — a ConfigMap that does
// not name this build's Function was put there by something else, or by a
// version of miura that did not attribute it, and is not this version's to
// delete.
func buildResultConfigMapIsStale(cm *corev1.ConfigMap, functionName, jobName string) bool {
	if cm.Labels[labelManaged] != labelManagedValue || cm.Labels[labelFunction] != functionName {
		return false
	}
	if cm.Name == jobName {
		return false
	}
	for _, ref := range cm.OwnerReferences {
		if ref.Kind == "Job" && ref.APIVersion == "batch/v1" {
			// Owned by a build Job: ttlSecondsAfterFinished (or the Job's deletion)
			// takes it, so the sweep leaves it alone.
			return false
		}
	}
	return true
}

// upsertBuildStatus records entry in fn.Status.Builds, replacing any
// existing entry for the same JobName (so re-observing the same Job
// doesn't grow history) or otherwise prepending it as the newest entry,
// then caps the list at the operator's configured build history limit.
func (r *FunctionReconciler) upsertBuildStatus(fn *miurav1alpha1.Function, entry miurav1alpha1.FunctionBuildStatus) {
	for i, existing := range fn.Status.Builds {
		if existing.JobName == entry.JobName {
			fn.Status.Builds[i] = entry
			return
		}
	}
	fn.Status.Builds = append([]miurav1alpha1.FunctionBuildStatus{entry}, fn.Status.Builds...)
	limit := r.Config.BuildHistoryLimit
	if limit > 0 && len(fn.Status.Builds) > limit {
		fn.Status.Builds = fn.Status.Builds[:limit]
	}
}

// desiredBuildJob builds the batch/v1 Job that clones fn's resolved
// commit and builds it with ko. See IMPLEMENTERS.md for the full design
// rationale.
func (r *FunctionReconciler) desiredBuildJob(fn *miurav1alpha1.Function, jobName, commit string) *batchv1.Job {
	registry := fn.Spec.Build.Registry
	if registry == "" {
		registry = r.Config.DefaultRegistry
	}
	imageRepo := fn.Spec.Build.ImageRepository
	if imageRepo == "" {
		imageRepo = fmt.Sprintf("%s/%s", fn.Namespace, fn.Name)
	}
	baseImage := fn.Spec.Build.BaseImage
	if baseImage == "" {
		baseImage = r.Config.DefaultBaseImage
	}
	pushSecret := r.effectivePushSecret(fn)
	sourcePath := fn.Spec.Source.Path
	if sourcePath == "" {
		sourcePath = "."
	}
	mainPackage := fn.Spec.Build.MainPackage
	if mainPackage == "" {
		mainPackage = "."
	}
	workDir := path.Join(checkoutDir, sourcePath)

	buildEnv := []corev1.EnvVar{
		{Name: "KO_DOCKER_REPO", Value: registry + "/" + imageRepo},
		{Name: "KO_DEFAULTBASEIMAGE", Value: baseImage},
		{Name: "DOCKER_CONFIG", Value: dockerConfigMountDir},
	}
	for _, k := range sortedKeys(fn.Spec.Build.Env) {
		buildEnv = append(buildEnv, corev1.EnvVar{Name: k, Value: fn.Spec.Build.Env[k]})
	}

	cloneScript := fmt.Sprintf(
		"set -eu; git clone --quiet %q %q; cd %q; git checkout --quiet %q",
		fn.Spec.Source.URL, checkoutDir, checkoutDir, commit,
	)
	// `ko build --bare` uses KO_DOCKER_REPO verbatim as the destination
	// repository (no importpath-derived suffix) and pushes by default;
	// its stdout on success is the resulting image@digest reference,
	// which is what status.image/status.builds[].image are expected to
	// hold. It is written into the shared workspace, not to
	// /dev/termination-log: the record container persists it from there
	// into the Job's result ConfigMap, which outlives the Pod (see
	// buildResultImage and IMPLEMENTERS.md, "Build Job design").
	buildScript := fmt.Sprintf(
		`set -eu; image=$(ko build --bare %q); printf '%%s' "$image" >%q`,
		mainPackage, buildResultFile,
	)

	recordEnv := []corev1.EnvVar{
		// The record container addresses its own Job (the owner reference and the
		// miura.io/function label are read off it) so its environment carries
		// nothing but its own coordinates; in-cluster auth comes from the Pod's
		// ServiceAccount (buildServiceAccountName).
		{Name: "JOB_NAME", Value: jobName},
		{Name: "JOB_NAMESPACE", Value: fn.Namespace},
	}

	return &batchv1.Job{
		ObjectMeta: metav1.ObjectMeta{
			Name:      jobName,
			Namespace: fn.Namespace,
			Labels: map[string]string{
				labelFunction: fn.Name,
			},
		},
		Spec: batchv1.JobSpec{
			TTLSecondsAfterFinished: int32Ptr(buildJobTTLSeconds),
			BackoffLimit:            int32Ptr(buildJobBackoffLimit),
			Template: corev1.PodTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{
					Labels: map[string]string{
						labelFunction: fn.Name,
					},
				},
				Spec: corev1.PodSpec{
					RestartPolicy: corev1.RestartPolicyNever,
					// A dedicated, deliberately minimal identity: the record container's
					// only API write is creating this Job's result ConfigMap, and the
					// namespace default ServiceAccount cannot do it. Ensured before the
					// Job exists (ensureBuildResultWriter) — a missing ServiceAccount
					// leaves the Pod in ContainerCreating forever.
					ServiceAccountName: buildServiceAccountName,
					Volumes: []corev1.Volume{
						{
							Name:         workspaceVolumeName,
							VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}},
						},
						{
							Name: pushSecretVolumeName,
							VolumeSource: corev1.VolumeSource{
								Secret: &corev1.SecretVolumeSource{
									SecretName: pushSecret,
									Items: []corev1.KeyToPath{
										{Key: dockerConfigKey, Path: "config.json"},
									},
								},
							},
						},
					},
					InitContainers: []corev1.Container{
						{
							Name:    cloneContainerName,
							Image:   r.Config.GitImage,
							Command: []string{"sh", "-c", cloneScript},
							VolumeMounts: []corev1.VolumeMount{
								{Name: workspaceVolumeName, MountPath: workspaceMountPath},
							},
						},
					},
					Containers: []corev1.Container{
						{
							Name:       buildContainerName,
							Image:      r.Config.KoImage,
							Command:    []string{"sh", "-c", buildScript},
							WorkingDir: workDir,
							Env:        buildEnv,
							VolumeMounts: []corev1.VolumeMount{
								{Name: workspaceVolumeName, MountPath: workspaceMountPath},
								{Name: pushSecretVolumeName, MountPath: dockerConfigMountDir, ReadOnly: true},
							},
						},
						{
							// The record container is the third container of the same Pod, next
							// to the build one: it waits for the result file the build container
							// wrote into the shared workspace, then records the image reference
							// in the Job's result ConfigMap. That ConfigMap — not the Pod's logs
							// or a terminated container's message — is what the reconciler reads
							// back, so the digest survives anything that deletes finished Pods.
							Name:    recordContainerName,
							Image:   r.Config.BuildResultImage,
							Command: []string{"sh", "-c", recordScript()},
							Env:     recordEnv,
							VolumeMounts: []corev1.VolumeMount{
								{Name: workspaceVolumeName, MountPath: workspaceMountPath, ReadOnly: true},
							},
						},
					},
				},
			},
		},
	}
}

// recordScriptTemplate is the record container's script: %s is the result file's
// path in the shared workspace, %d the wait bound in recordPollInterval ticks.
// It is a template rather than a literal so the file it waits for and the path
// the build container writes through cannot drift apart, and so the contract is
// testable as data (build_test.go). Any other percent sign in the script must be
// written %%: fmt.Sprintf is what renders this.
//
// What it does, in order:
//
//   - waits for the build container's result file, bounded (see
//     recordWaitTimeout). A failing `ko build` exits that container nonzero and
//     fails the whole Pod already, so the bound only guards a record-side
//     inability to reach the API server: it fails the Job (backoffLimit 1, then
//     the existing Failed path) instead of hanging it forever.
//   - reads the Job's own metadata for everything the ConfigMap is attributed
//     with: the UID for the owner reference, so ttlSecondsAfterFinished
//     garbage-collects the ConfigMap with the Job, and the miura.io/function
//     label the sweep selects on. One object, which is why the container's env
//     carries nothing but JOB_NAME/JOB_NAMESPACE. Reading it is the `get` on
//     batch/jobs in the Role ensureBuildResultWriter creates; the downward API
//     could not do this, since it exposes the Pod's own UID and not its owner's.
//   - `kubectl create`s the ConfigMap, treating AlreadyExists as success so a
//     rerun is idempotent and an earlier successful record is never overwritten.
//     `create` and not `apply` on purpose: it needs only the create verb, while
//     apply would also need get and patch on ConfigMaps.
//
// The manifest is assembled into a shell variable and piped in, rather than
// written out to the workspace first: a heredoc may not be attached to the
// command being command-substituted — `if ! out=$(kubectl create -f - <<EOF` —
// because dash/busybox sh, which is what the record container runs (`sh -c`),
// fails to parse it (live failure on staging: "syntax error near unexpected
// token `then' while looking for matching `)'", every record container exiting
// 2 and failing every build Job, 2026-12-08). A heredoc feeding `cat` *inside*
// the substitution is valid POSIX and parses everywhere, and it is what keeps
// the read-only workspace mount and the create-only RBAC intact: the manifest
// is a shell variable, so nothing is written to any volume and the container's
// only write stays the API call. The body below is the same manifest, with the
// same unquoted delimiter so $JOB_NAME/$job_uid/$function_name/$image expand
// when `cat` reads it.
const recordScriptTemplate = `set -eu
result=%s
i=0
while [ ! -f "$result" ]; do
  i=$((i+1))
  if [ "$i" -gt %d ]; then
    echo "timed out waiting for the build result file $result" >&2
    exit 1
  fi
  sleep 2
done
image=$(cat "$result")
job_uid=$(kubectl get job "$JOB_NAME" -n "$JOB_NAMESPACE" -o go-template='{{.metadata.uid}}')
function_name=$(kubectl get job "$JOB_NAME" -n "$JOB_NAMESPACE" -o go-template='{{index .metadata.labels "miura.io/function"}}')
manifest=$(cat <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $JOB_NAME
  labels:
    miura.io/managed: "true"
    miura.io/function: "$function_name"
  ownerReferences:
  - apiVersion: batch/v1
    kind: Job
    name: $JOB_NAME
    uid: $job_uid
    controller: true
    blockOwnerDeletion: true
data:
  image: "$image"
EOF
)
if ! out=$(printf '%%s' "$manifest" | kubectl create -n "$JOB_NAMESPACE" -f - 2>&1); then
  case "$out" in
  *AlreadyExists* | *"already exists"*) : ;;
  *)
    echo "$out" >&2
    exit 1
    ;;
  esac
fi
`

// recordScript renders recordScriptTemplate for the constants above.
func recordScript() string {
	return fmt.Sprintf(recordScriptTemplate, buildResultFile, int(recordWaitTimeout/recordPollInterval))
}

// int32Ptr returns a pointer to a copy of v — batch/v1 JobSpec fields
// like TTLSecondsAfterFinished/BackoffLimit take *int32, and a local
// helper avoids depending on k8s.io/utils/ptr purely for this.
func int32Ptr(v int32) *int32 {
	return &v
}

// sortedKeys returns m's keys in sorted order, so generated env vars
// (and the build-spec hash above) are deterministic across reconciles.
func sortedKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
