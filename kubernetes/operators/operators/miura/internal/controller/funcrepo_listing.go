// Listing mechanics for the FunctionRepository reconciler: the clone Job
// that checks the repository out at the resolved commit, collects every
// miura.yaml/miura-defaults.yaml under the scan root, and records the
// bundle — as ONE ConfigMap data value, named after the Job — for the
// reconciler to read back. It mirrors build.go's build Job wholesale: the
// same ConfigMap handoff, the same per-namespace ServiceAccount/Role/
// RoleBinding (the shared miura-build set — same grants, same names), the
// same ttlSecondsAfterFinished, and the same sweep of stale result
// ConfigMaps. See docs/funcrepo.md, "Sync mechanics" step 2, and
// IMPLEMENTERS.md, "Build Job design" (the principle — a Job's status plus
// a persisted object it names is the source of truth — is the same one
// here).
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

	// listingResultRetryInitial/listingResultRetryMax bound the backoff a
	// succeeded listing Job whose bundle is not recorded yet is re-checked
	// on — the same 30s..5m ladder as the build handoff's
	// buildResultRetryInitial/Max, for the same reasons: the delay is
	// derived from the condition's own timestamp so a restart continues it,
	// and a missing record is usually a moment's lag.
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

// reconcileListing ensures a listing Job and its bundle ConfigMap exist for
// the resolved commit and that the bundle is readable, returning the parsed
// bundle (nil when the listing is not usable yet) plus a requeue duration.
//
// The skip rule of docs/funcrepo.md's "Sync mechanics" step 2: when
// status.syncedCommit already equals the resolved commit AND the bundle
// ConfigMap named after the last listing Job still exists, the Job is
// skipped entirely and each drift re-apply reuses the stored bundle. The
// Job's TTL will eventually garbage-collect job and ConfigMap together
// (owner reference); a vanished one after that TTL simply re-lists the same
// commit.
//
// Failure semantics mirror the build stage's: a succeeded-but-unrecorded
// Job is a wait on a backoff (the record container may still be writing —
// the same ResultNotRecorded logic), a failed Job is terminal until
// something the hash depends on changes (children keep serving the previous
// synced commit meanwhile), and a recorded-but-unparseable bundle is a
// record-side defect named loudly rather than treated as a layout problem.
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

// bundleOf parses the bundle ConfigMap the record container wrote. An empty
// bundle is the valid "no files found" empty layout (the apply degenerates
// into a pure sweep), not an unrecorded result — the record container
// always writes the data key. A bundle that does not parse is the record
// side's defect, reported on Synced=False/Listing and retried on the
// ladder.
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

// blockFuncrepoSyncedOnBackoff sets Synced=False with reason/message and
// returns how soon to re-check whatever the block is waiting for. It is
// blockBuiltOnBackoff's stateless ladder repeated for the Synced
// condition: the delay is twice the elapsed time since the condition's
// LastTransitionTime, clamped to [initial, max], derived statelessly so a
// controller restart continues the ladder instead of resetting it.
// meta.SetStatusCondition only advances LastTransitionTime when Status
// changes, so a fresh block sets it explicitly here — the condition clock
// is the only state the ladder has.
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

// desiredListingJob builds the batch/v1 Job that clones the funcrepo's
// repository at the resolved commit and records the layout bundle. Shape
// mirrors desiredBuildJob: clone init container (git image), the
// collecting container, and the record container (kubectl image) whose one
// API write is the Job's result ConfigMap — each granted by the shared
// miura-build set below.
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
					RestartPolicy: corev1.RestartPolicyNever,
					// One shared, minimal identity per namespace, the same
					// set every build Pod runs as: the record container's
					// only API write is creating this Job's bundle ConfigMap,
					// and reading its own Job for the owner-UID/labels it
					// attributes it with. build.go's Role grants exactly
					// create on configmaps and get on jobs — identical needs.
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
							// The record container is the shared handoff
							// pattern (buildResultWriter): it waits for the
							// bundle file the list container wrote, then
							// persists it as one ConfigMap data value named
							// after the Job — value, not path-keyed map,
							// because ConfigMap data keys forbid "/". Its
							// output is therefore parse-failure-loud never
							// truncate-silent.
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

// listingRecordScript is the record container's script: read the Job's own
// metadata for everything the ConfigMap is attributed with (the UID for
// the owner reference, so ttlSecondsAfterFinished garbage-collects the
// ConfigMap with the Job, and the funcrepo labels the sweep selects on),
// then `kubectl create` the ConfigMap with the whole bundle as one
// `bundle` data value. `create`, not `apply`, on purpose (create-only
// RBAC), with AlreadyExists tolerated so a rerun is idempotent — the same
// contract as recordScript in build.go, minus the build-specifics.
//
// The empty-bundle case is emitted as `bundle: ""` rather than as a block
// scalar: a block scalar with no content lines would not parse.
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

// ensureListingResultWriter makes sure the listing Pod's identity exists —
// the SAME namespace-scoped miura-build ServiceAccount/Role/RoleBinding the
// build stage ensures (ensureBuildResultWriter): the two Pod shapes have
// identical minimal needs (create on the Job's result ConfigMap, get on
// their own Job), so minting a second set per namespace would duplicate a
// grant for nothing, and reusing the names means one of the two stages
// always finds the objects already ensured. This is a deliberate duplicate
// of build.go's ensure logic, not a shared refactor: build.go is not to be
// modified this round, and the funcrepo stays purely additive.
//
// Like ensureBuildResultWriter, nothing here carries an owner reference:
// the three objects are shared by every build- and listing-Pod in the
// namespace.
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

// sweepFuncrepoListingConfigMaps deletes the listing-result ConfigMaps of
// earlier listings that nothing will collect on their own — the same
// safety-net the build stage's sweep is (sweepBuildResultConfigMaps),
// keyed on the funcrepo label pair instead of the function label. The
// record container owner-references every ConfigMap it writes to its Job,
// so ttlSecondsAfterFinished normally collects them; only a stray without
// a Job owner reference (one created by hand, or by a listing that could
// not write one) can outlive its usefulness, and only once it is not
// today's listing.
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
