package controller

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"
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
	"miura/internal/funcrepo"
)

const (
	// requeueListingPoll is how often an in-progress listing Job's status
	// is re-checked — the build stage's own fixed poll (requeueBuildPoll),
	// repeated for the same reason: a Job's completion has no notification
	// channel to the controller beyond the reconciler's next look, plus
	// the Owns(&batchv1.Job{}) watch, which fires the moment it finishes.
	requeueListingPoll = requeueBuildPoll

	listingResultRetryInitial = 30 * time.Second
	listingResultRetryMax     = 5 * time.Minute

	// funcrepoValidationRetryInitial/Max bound the backoff an Invalid
	// layout re-reports itself on. The layout of the same commit is
	// identical every time, so this backoff is honest housekeeping rather
	// than a fix mechanism: a repository fix arrives as a new commit (new
	// listing) or a spec change, both of which reconcile immediately.
	funcrepoValidationRetryInitial = 30 * time.Second
	funcrepoValidationRetryMax     = 5 * time.Minute

	// listingBundleFile is where the list container writes the bundle
	// document, and where the record container reads it from — the shared
	// workspace emptyDir, exactly like the build container's result file
	// (buildResultFile).
	listingBundleFile = workspaceMountPath + "/bundle.yaml"
)

const (
	// listingBundleDataKey is the ConfigMap key the bundle is recorded
	// under. The whole bundle is ONE value: ConfigMap data keys must be
	// valid configmap keys and forbid the "/" a repository path carries,
	// so a path-keyed map is not possible.
	listingBundleDataKey = "bundle"

	// listingContainerName is the bundle-collecting container's name
	// ("list"), next to the reused cloneContainerName/recordContainerName.
	listingContainerName = "list"
)

// funcrepoListingJobName returns the deterministic listing Job name:
// "<funcrepo name>-list-<hash10>", the content-hash identity pattern from
// build.go's buildJobName and eventing.go's children. The hash input is
// exactly what the Job's content depends on — url, ref, root, resolved
// commit — so a change in any of them produces a different Job name, and a
// stale clone/list run cannot be mistaken for today's. ref/root are
// defaulted the way the controller resolves them before the list side runs,
// so the hash cannot disagree with itself across reconciles.
func funcrepoListingJobName(fr *miurav1alpha1.FunctionRepository, commit string) string {
	type hashInput struct {
		URL    string `json:"url"`
		Ref    string `json:"ref"`
		Root   string `json:"root"`
		Commit string `json:"commit"`
	}
	ref := fr.Spec.Source.Ref
	if ref == "" {
		ref = "main"
	}
	root := fr.Spec.Source.Root
	if root == "" {
		root = "."
	}
	b, _ := json.Marshal(hashInput{URL: fr.Spec.Source.URL, Ref: ref, Root: root, Commit: commit})
	sum := sha256.Sum256(b)
	return fmt.Sprintf("%s-list-%s", fr.Name, hex.EncodeToString(sum[:])[:10])
}

func (r *FunctionRepositoryReconciler) reconcileListing(ctx context.Context, fr *miurav1alpha1.FunctionRepository, commit string) (*[]funcrepo.BundleEntry, time.Duration, error) {
	logger := log.FromContext(ctx)
	jobName := funcrepoListingJobName(fr, commit)

	// The skip fast-path: today's commit has synced and its bundle survived.
	if fr.Status.SyncedCommit == commit {
		var cm corev1.ConfigMap
		err := r.Get(ctx, client.ObjectKey{Namespace: fr.Namespace, Name: jobName}, &cm)
		switch {
		case err == nil:
			return r.bundleOf(ctx, fr, &cm, jobName)
		case apierrors.IsNotFound(err):
			// The TTL collected Job and bundle: fall through to a re-list.
			logger.Info("listing job and bundle are gone although the commit is synced; re-listing", "job", jobName)
		default:
			return nil, 0, fmt.Errorf("get listing bundle configmap %s: %w", jobName, err)
		}
	}

	// A listing is needed for this commit.
	var job batchv1.Job
	err := r.Get(ctx, client.ObjectKey{Namespace: fr.Namespace, Name: jobName}, &job)
	switch {
	case apierrors.IsNotFound(err):
		// The ServiceAccount the Pod runs as is ensured before the Job that
		// references it exists — a referenced-but-missing ServiceAccount
		// leaves the Pod stuck in ContainerCreating forever (the same
		// reasoning as ensureBuildResultWriter in build.go).
		if err := r.ensureListingResultWriter(ctx, fr.Namespace); err != nil {
			return nil, 0, err
		}
		newJob := r.desiredListingJob(fr, jobName, commit)
		if err := controllerutil.SetControllerReference(fr, newJob, r.Scheme); err != nil {
			return nil, 0, fmt.Errorf("set owner reference on listing job %s: %w", jobName, err)
		}
		if err := r.Create(ctx, newJob); err != nil && !apierrors.IsAlreadyExists(err) {
			return nil, 0, fmt.Errorf("create listing job %s: %w", jobName, err)
		}
		logger.Info("created listing job", "job", jobName, "commit", commit)

		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionSynced,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonSyncedListing,
			Message:            fmt.Sprintf("listing job %s started for commit %s", jobName, commit),
			ObservedGeneration: fr.Generation,
		})
		return nil, requeueListingPoll, nil
	case err != nil:
		return nil, 0, fmt.Errorf("get listing job %s: %w", jobName, err)
	}

	switch {
	case job.Status.Succeeded > 0:
		var cm corev1.ConfigMap
		if err := r.Get(ctx, client.ObjectKey{Namespace: fr.Namespace, Name: job.Name}, &cm); err != nil {
			if !apierrors.IsNotFound(err) {
				return nil, 0, fmt.Errorf("get listing bundle configmap %s: %w", job.Name, err)
			}
			// The Job's status says the checkout succeeded; only the bundle
			// is not persisted yet. A wait, not a failure — the record
			// container may still be writing, and the previous syncedCommit
			// keeps its children serving meanwhile.
			logger.Info("listing job succeeded but its bundle is not recorded yet", "job", job.Name)
			requeue := blockFuncrepoSyncedOnBackoff(fr, miurav1alpha1.ReasonSyncedListing,
				fmt.Sprintf("listing job %s succeeded but has not recorded its bundle yet", job.Name),
				listingResultRetryInitial, listingResultRetryMax)
			return nil, requeue, nil
		}
		return r.bundleOf(ctx, fr, &cm, job.Name)

	case jobFailed(&job):
		logger.Info("listing job failed", "job", job.Name)
		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionSynced,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonSyncedListing,
			Message:            fmt.Sprintf("listing job %s failed: %s", job.Name, jobFailureMessage(&job)),
			ObservedGeneration: fr.Generation,
		})
		return nil, 0, nil

	default:
		meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
			Type:               miurav1alpha1.ConditionSynced,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonSyncedListing,
			Message:            fmt.Sprintf("listing job %s is running", job.Name),
			ObservedGeneration: fr.Generation,
		})
		return nil, requeueListingPoll, nil
	}
}

func (r *FunctionRepositoryReconciler) bundleOf(_ context.Context, fr *miurav1alpha1.FunctionRepository, cm *corev1.ConfigMap, jobName string) (*[]funcrepo.BundleEntry, time.Duration, error) {
	entries, problems := funcrepo.ParseBundle(cm.Data[listingBundleDataKey])
	if len(problems) > 0 {
		requeue := blockFuncrepoSyncedOnBackoff(fr, miurav1alpha1.ReasonSyncedListing,
			fmt.Sprintf("listing bundle of job %s does not parse: %s", jobName, strings.Join(problems, "; ")),
			listingResultRetryInitial, listingResultRetryMax)
		return nil, requeue, nil
	}
	return &entries, 0, nil
}

// jobFailureMessage returns the terminal JobFailed condition's message when
// the Job carries one, else a short stable string — the detail the
// Synced=False/Listing condition names.
func jobFailureMessage(job *batchv1.Job) string {
	for _, c := range job.Status.Conditions {
		if c.Type == batchv1.JobFailed && c.Status == corev1.ConditionTrue && c.Message != "" {
			return c.Message
		}
	}
	return "no failure detail reported"
}

func blockFuncrepoSyncedOnBackoff(fr *miurav1alpha1.FunctionRepository, reason, message string, initial, max time.Duration) time.Duration {
	previous := meta.FindStatusCondition(fr.Status.Conditions, miurav1alpha1.ConditionSynced)
	// The ladder's key is the block's identity, not just the reason: two
	// different blocks can legitimately share the Synced/Listing reason (a
	// missing record and a failed Job), and one must not inherit the
	// other's clock. Message equality keys exactly that.
	starting := previous == nil || previous.Reason != reason || previous.Message != message

	meta.SetStatusCondition(&fr.Status.Conditions, metav1.Condition{
		Type:               miurav1alpha1.ConditionSynced,
		Status:             metav1.ConditionFalse,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: fr.Generation,
	})

	if starting {
		// A fresh block begins (or restarts) the ladder here: set the
		// condition's clock explicitly, since a reason/message change while
		// the Status stays False would not have moved it.
		if current := meta.FindStatusCondition(fr.Status.Conditions, miurav1alpha1.ConditionSynced); current != nil {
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

func (r *FunctionRepositoryReconciler) desiredListingJob(fr *miurav1alpha1.FunctionRepository, jobName, commit string) *batchv1.Job {
	root := fr.Spec.Source.Root
	if root == "" {
		root = "."
	}
	labels := map[string]string{
		funcrepo.LabelManaged:           funcrepo.LabelManagedValue,
		funcrepo.LabelFuncrepoNamespace: fr.Namespace,
		funcrepo.LabelFuncrepo:          fr.Name,
	}

	return &batchv1.Job{
		ObjectMeta: metav1.ObjectMeta{
			Name:      jobName,
			Namespace: fr.Namespace,
			Labels:    labels,
		},
		Spec: batchv1.JobSpec{
			TTLSecondsAfterFinished: int32Ptr(buildJobTTLSeconds),
			BackoffLimit:            int32Ptr(buildJobBackoffLimit),
			Template: corev1.PodTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{Labels: labels},
				Spec: corev1.PodSpec{
					RestartPolicy:      corev1.RestartPolicyNever,
					ServiceAccountName: buildServiceAccountName,
					Volumes: []corev1.Volume{
						{
							Name:         workspaceVolumeName,
							VolumeSource: corev1.VolumeSource{EmptyDir: &corev1.EmptyDirVolumeSource{}},
						},
					},
					InitContainers: []corev1.Container{
						{
							Name:    cloneContainerName,
							Image:   r.Config.GitImage,
							Command: []string{"sh", "-c", listingCloneScript()},
							Env: []corev1.EnvVar{
								{Name: "FUNCREPO_URL", Value: fr.Spec.Source.URL},
								// A commit SHA, always: ref resolution happens
								// in-process first, so the clone never chases a
								// moving branch.
								{Name: "FUNCREPO_SHA", Value: commit},
							},
							VolumeMounts: []corev1.VolumeMount{
								{Name: workspaceVolumeName, MountPath: workspaceMountPath},
							},
						},
					},
					Containers: []corev1.Container{
						{
							// The list container walks the checkout and writes
							// one bundle document: a flat list of {path,
							// content} entries keyed by repository-root-
							// relative path. The find is deliberately simple —
							// every file matching the two layout file names
							// under the scan root; the scan-root filter, the
							// hidden/underscore skips, and the stop-descending
							// rule are all applied in Go with one authority
							// (internal/funcrepo.Scan), so the Job cannot and
							// must not reimplement them. A ConfigMap over
							// ~1 MiB makes kubectl create fail loudly, which
							// is the documented "fix is splitting the
							// repository" behavior.
							Name:    listingContainerName,
							Image:   r.Config.GitImage,
							Command: []string{"sh", "-c", listingScript()},
							Env: []corev1.EnvVar{
								{Name: "CHECKOUT_DIR", Value: checkoutDir},
								{Name: "FUNCREPO_ROOT", Value: root},
								{Name: "BUNDLE_FILE", Value: listingBundleFile},
							},
							VolumeMounts: []corev1.VolumeMount{
								{Name: workspaceVolumeName, MountPath: workspaceMountPath},
							},
						},
						{
							Name:    recordContainerName,
							Image:   r.Config.BuildResultImage,
							Command: []string{"sh", "-c", listingRecordScript()},
							Env: []corev1.EnvVar{
								{Name: "JOB_NAME", Value: jobName},
								{Name: "JOB_NAMESPACE", Value: fr.Namespace},
								{Name: "BUNDLE_FILE", Value: listingBundleFile},
							},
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

// listingCloneScript is the clone init container's script: a shallow clone
// of the recorded URL, then a fetch of the exact resolved SHA (the URL and
// SHA arrive as environment variables, never interpolated into the script,
// so repository-side characters cannot inject into the shell) and a
// checkout of the fetched commit into the shared workspace. A server that
// rejects fetching a SHA fails the Job, which the reconciler reports as
// Synced=False/Listing — there is no fallback logic, per the plan's note.
func listingCloneScript() string {
	return fmt.Sprintf(`set -eu
git clone --no-checkout --depth 1 "$FUNCREPO_URL" %q
git -C %q fetch --depth 1 origin "$FUNCREPO_SHA"
git -C %q checkout FETCH_HEAD
`, checkoutDir, checkoutDir, checkoutDir)
}

// listingScript is the list container's script: from inside the checkout,
// find every layout file under the scan root and emit ONE YAML bundle — a
// flat list of {path, content} entries, paths repository-root-relative,
// contents as block scalars. The Go side (funcrepo.ParseBundle) re-derives
// every boundary; this script only collects.
//
// A failed find fails the Job (set -e; the loop consumes find's output
// from a file, never a pipe, so find's status is not swallowed): a mistyped
// scan root must not silently produce an empty bundle, whose "empty
// layout" sync would prune every existing child. The bundle is written to
// a sibling temp path and renamed into place — an atomic rename within the
// workspace emptyDir — so the concurrently running record container can
// only ever observe a complete document (it treats the bundle's existence
// as completeness; the pre-rename file is named .tmp and never mistaken
// for an empty layout).
//
// Shell constraints this is shaped around (dash/busybox sh, like every
// miura Job container): no NUL-delimited read loops, so paths are newline-
// separated — a repository path containing a literal newline would be
// split (harmless-by-design: the Go scan filters it out or reports it, and
// never silently misapplies it). A path's YAML scalar is single-quoted
// with doubled quotes. Content block scalars are indented by four; an
// empty file's content is emitted as the empty string, since a block
// scalar with no lines to anchor to would not parse.
func listingScript() string {
	return `set -eu
cd "$CHECKOUT_DIR"
if [ -n "$FUNCREPO_ROOT" ] && [ "$FUNCREPO_ROOT" != "." ]; then
  find_root="$FUNCREPO_ROOT"
else
  find_root="."
fi
find "$find_root" -type f \( -name 'miura.yaml' -o -name 'miura-defaults.yaml' \) -print > "/tmp/bundle-files.txt"
> "$BUNDLE_FILE.tmp"
while IFS= read -r path || [ -n "$path" ]; do
  relpath=${path#./}
  [ -n "$relpath" ] || continue
  qpath=$(printf '%s' "$relpath" | sed "s/'/''/g")
  if [ -s "$path" ]; then
    printf -- "- path: '%s'\n  content: |\n" "$qpath" >> "$BUNDLE_FILE.tmp"
    while IFS= read -r line || [ -n "$line" ]; do
      printf '    %s\n' "$line" >> "$BUNDLE_FILE.tmp"
    done < "$path"
  else
    printf -- "- path: '%s'\n  content: \"\"\n" "$qpath" >> "$BUNDLE_FILE.tmp"
  fi
done < "/tmp/bundle-files.txt"
mv -f "$BUNDLE_FILE.tmp" "$BUNDLE_FILE"
`
}

func listingRecordScript() string {
	return fmt.Sprintf(`set -eu
i=0
while [ ! -f "$BUNDLE_FILE" ]; do
  i=$((i+1))
  if [ "$i" -gt %d ]; then
    echo "timed out waiting for the listing bundle file $BUNDLE_FILE" >&2
    exit 1
  fi
  sleep 2
done
job_uid=$(kubectl get job "$JOB_NAME" -n "$JOB_NAMESPACE" -o go-template='{{.metadata.uid}}')
funcrepo_name=$(kubectl get job "$JOB_NAME" -n "$JOB_NAMESPACE" -o go-template='{{index .metadata.labels "miura.io/funcrepo"}}')
funcrepo_namespace=$(kubectl get job "$JOB_NAME" -n "$JOB_NAMESPACE" -o go-template='{{index .metadata.labels "miura.io/funcrepo-namespace"}}')
{
  cat <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: $JOB_NAME
  labels:
    miura.io/managed: "true"
    miura.io/funcrepo: "$funcrepo_name"
    miura.io/funcrepo-namespace: "$funcrepo_namespace"
  ownerReferences:
  - apiVersion: batch/v1
    kind: Job
    name: $JOB_NAME
    uid: $job_uid
    controller: true
    blockOwnerDeletion: true
data:
EOF
  if [ -s "$BUNDLE_FILE" ]; then
    printf '  bundle: |\n'
    while IFS= read -r line || [ -n "$line" ]; do
      printf '    %%s\n' "$line"
    done < "$BUNDLE_FILE"
  else
    printf '  bundle: ""\n'
  fi
} > /tmp/configmap.yaml
if ! out=$(kubectl create -n "$JOB_NAMESPACE" -f /tmp/configmap.yaml 2>&1); then
  case "$out" in
  *AlreadyExists* | *"already exists"*) : ;;
  *)
    echo "$out" >&2
    exit 1
    ;;
  esac
fi
`, int(recordWaitTimeout/recordPollInterval))
}

func (r *FunctionRepositoryReconciler) ensureListingResultWriter(ctx context.Context, namespace string) error {
	logger := log.FromContext(ctx)

	sa := &corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{
		Namespace: namespace,
		Name:      buildServiceAccountName,
	}}
	if op, err := controllerutil.CreateOrUpdate(ctx, r.Client, sa, func() error { return nil }); err != nil {
		return fmt.Errorf("reconcile build service account %s/%s: %w", namespace, buildServiceAccountName, err)
	} else if op != controllerutil.OperationResultNone {
		logger.Info("reconciled build service account", "serviceaccount", buildServiceAccountName,
			"namespace", namespace, "operation", op)
	}

	role := &rbacv1.Role{ObjectMeta: metav1.ObjectMeta{
		Namespace: namespace,
		Name:      buildServiceAccountName,
	}}
	if op, err := controllerutil.CreateOrUpdate(ctx, r.Client, role, func() error {
		// The same fixed rules buildResultWriterRules() grants; stated
		// literally here so listing's grant contract is readable in one
		// place.
		role.Rules = []rbacv1.PolicyRule{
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
		return nil
	}); err != nil {
		return fmt.Errorf("reconcile build role %s/%s: %w", namespace, buildServiceAccountName, err)
	} else if op != controllerutil.OperationResultNone {
		logger.Info("reconciled build role", "role", buildServiceAccountName,
			"namespace", namespace, "operation", op)
	}

	binding := &rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{
		Namespace: namespace,
		Name:      buildServiceAccountName,
	}}
	if op, err := controllerutil.CreateOrUpdate(ctx, r.Client, binding, func() error {
		binding.RoleRef = rbacv1.RoleRef{
			APIGroup: rbacv1.GroupName,
			Kind:     "Role",
			Name:     buildServiceAccountName,
		}
		binding.Subjects = []rbacv1.Subject{{
			APIGroup:  "",
			Kind:      "ServiceAccount",
			Name:      buildServiceAccountName,
			Namespace: namespace,
		}}
		return nil
	}); err != nil {
		return fmt.Errorf("reconcile build role binding %s/%s: %w", namespace, buildServiceAccountName, err)
	} else if op != controllerutil.OperationResultNone {
		logger.Info("reconciled build role binding", "rolebinding", buildServiceAccountName,
			"namespace", namespace, "operation", op)
	}

	return nil
}

func (r *FunctionRepositoryReconciler) sweepFuncrepoListingConfigMaps(ctx context.Context, fr *miurav1alpha1.FunctionRepository) error {
	if fr.Status.ResolvedCommit == "" {
		return nil
	}
	jobName := funcrepoListingJobName(fr, fr.Status.ResolvedCommit)

	list := &corev1.ConfigMapList{}
	if err := r.List(ctx, list,
		client.InNamespace(fr.Namespace),
		client.MatchingLabels{
			funcrepo.LabelManaged:           funcrepo.LabelManagedValue,
			funcrepo.LabelFuncrepo:          fr.Name,
			funcrepo.LabelFuncrepoNamespace: fr.Namespace,
		},
	); err != nil {
		return fmt.Errorf("list managed funcrepo listing configmaps in %s: %w", fr.Namespace, err)
	}

	logger := log.FromContext(ctx)
	for i := range list.Items {
		cm := &list.Items[i]
		if !funcrepoListingConfigMapIsStale(cm, fr.Name, jobName) {
			continue
		}
		if err := r.Delete(ctx, cm); err != nil && !apierrors.IsNotFound(err) {
			return fmt.Errorf("delete stale funcrepo listing configmap %s: %w", cm.Name, err)
		}
		logger.Info("deleted stale funcrepo listing configmap",
			"configmap", cm.Name, "namespace", fr.Namespace,
			"functionrepository", fr.Namespace+"/"+fr.Name)
	}
	return nil
}

// funcrepoListingConfigMapIsStale is sweepBuildResultConfigMaps' predicate
// with the funcrepo labels. The label check keeps it correct on its own: a
// ConfigMap that does not name this funcrepo was put there by something
// else and is not this version's to delete.
func funcrepoListingConfigMapIsStale(cm *corev1.ConfigMap, funcrepoName, jobName string) bool {
	labels := cm.Labels
	if labels[funcrepo.LabelFuncrepo] != funcrepoName || labels[funcrepo.LabelManaged] != funcrepo.LabelManagedValue {
		return false
	}
	if cm.Name == jobName {
		return false
	}
	for _, ref := range cm.OwnerReferences {
		if ref.Kind == "Job" && ref.APIVersion == "batch/v1" {
			// Owned by a listing Job: ttlSecondsAfterFinished takes it.
			return false
		}
	}
	return true
}
