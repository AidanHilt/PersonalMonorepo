package controller

import (
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
	"miura/internal/funcrepo"
)

// Listing-level tests for the funcrepo clone Job, in the same
// pure-data-shaping style as build_test.go: the Job's identity and
// container shape, the scripts' load-bearing invariants, and the sweep
// predicate. No fake client — those are the decisions that would otherwise
// drift.

func testFuncrepo(name, namespace string) *miurav1alpha1.FunctionRepository {
	fr := &miurav1alpha1.FunctionRepository{}
	fr.Name = name
	fr.Namespace = namespace
	fr.Spec.Source = miurav1alpha1.FuncrepoSourceSpec{
		URL:  "https://example.com/team/functions",
		Ref:  "main",
		Root: ".",
	}
	return fr
}

// TestFuncrepoListingJobName pins the content-hash identity: the same
// (url, ref, root, commit) always renders the same name, and any change to
// an input renders a different one — which is what stops a stale listing
// run from being mistaken for today's.
func TestFuncrepoListingJobName(t *testing.T) {
	fr := testFuncrepo("team-repo", "team-a")
	commit := "0123456789abcdef0123456789abcdef01234567"

	first := funcrepoListingJobName(fr, commit)
	if !strings.HasPrefix(first, "team-repo-list-") || len(first) != len("team-repo-list-")+10 {
		t.Errorf("job name = %q, want team-repo-list-<hash10>", first)
	}
	if again := funcrepoListingJobName(fr, commit); again != first {
		t.Errorf("job name not deterministic: %q then %q", first, again)
	}

	if after := funcrepoListingJobName(fr, "ffffffffffffffffffffffffffffffffffffffff"); after == first {
		t.Error("commit change did not move the job name")
	}
	urlMoved := testFuncrepo("team-repo", "team-a")
	urlMoved.Spec.Source.URL = "https://example.com/other"
	if funcrepoListingJobName(urlMoved, commit) == first {
		t.Error("url change did not move the job name")
	}
	refMoved := testFuncrepo("team-repo", "team-a")
	refMoved.Spec.Source.Ref = "release"
	if funcrepoListingJobName(refMoved, commit) == first {
		t.Error("ref change did not move the job name")
	}
	rootMoved := testFuncrepo("team-repo", "team-a")
	rootMoved.Spec.Source.Root = "services"
	if funcrepoListingJobName(rootMoved, commit) == first {
		t.Error("root change did not move the job name")
	}
}

// TestDesiredListingJob pins the three-container shape (clone init, list,
// record), the shared identity, the labels the sweep selects on, and the
// build Job's TTL/backoff values the listing Job mirrors.
func TestDesiredListingJob(t *testing.T) {
	r := &FunctionRepositoryReconciler{Config: &config.Config{
		GitImage:         "alpine/git:latest",
		BuildResultImage: "bitnami/kubectl:latest",
	}}
	fr := testFuncrepo("team-repo", "team-a")
	commit := "0123456789abcdef0123456789abcdef01234567"

	job := r.desiredListingJob(fr, funcrepoListingJobName(fr, commit), commit)
	pod := job.Spec.Template.Spec

	wantLabels := map[string]string{
		funcrepo.LabelManaged:           funcrepo.LabelManagedValue,
		funcrepo.LabelFuncrepo:          fr.Name,
		funcrepo.LabelFuncrepoNamespace: fr.Namespace,
	}
	if got := job.Labels; len(got) != len(wantLabels) {
		t.Errorf("job labels = %v, want %v", got, wantLabels)
	}
	for key, want := range wantLabels {
		if got := job.Labels[key]; got != want {
			t.Errorf("job label %s = %q, want %q", key, got, want)
		}
	}
	if got := job.Spec.Template.ObjectMeta.Labels; len(got) != len(wantLabels) {
		t.Errorf("pod labels = %v, want %v", got, wantLabels)
	}
	if job.Spec.TTLSecondsAfterFinished == nil || *job.Spec.TTLSecondsAfterFinished != buildJobTTLSeconds {
		t.Errorf("ttl = %v, want the build Job's %d", job.Spec.TTLSecondsAfterFinished, buildJobTTLSeconds)
	}
	if job.Spec.BackoffLimit == nil || *job.Spec.BackoffLimit != buildJobBackoffLimit {
		t.Errorf("backoffLimit = %v, want %d", job.Spec.BackoffLimit, buildJobBackoffLimit)
	}
	if pod.ServiceAccountName != buildServiceAccountName {
		t.Errorf("serviceAccountName = %q, want the shared %q", pod.ServiceAccountName, buildServiceAccountName)
	}

	if len(pod.InitContainers) != 1 || pod.InitContainers[0].Name != cloneContainerName {
		t.Fatalf("init containers = %+v, want exactly the clone container", pod.InitContainers)
	}
	if len(pod.Containers) != 2 {
		t.Fatalf("containers = %d, want 2 (list, record)", len(pod.Containers))
	}
	byName := map[string]string{}
	for _, c := range pod.Containers {
		byName[c.Name] = c.Image
	}
	if got := byName[listingContainerName]; got != r.Config.GitImage {
		t.Errorf("list container image = %q, want the git image", got)
	}
	if got := byName[recordContainerName]; got != r.Config.BuildResultImage {
		t.Errorf("record container image = %q, want the build result image", got)
	}

	// The bundle and scan-root environment the scripts read.
	envOf := func(name string) corev1.Container {
		for _, c := range pod.Containers {
			if c.Name == name {
				return c
			}
		}
		return corev1.Container{}
	}
	listEnv := envOf(listingContainerName)
	if got := envValue(listEnv, "FUNCREPO_ROOT"); got != "." {
		t.Errorf("list FUNCREPO_ROOT = %q, want the root verbatim", got)
	}
	if got := envValue(listEnv, "BUNDLE_FILE"); got != listingBundleFile {
		t.Errorf("list BUNDLE_FILE = %q, want %q", got, listingBundleFile)
	}
	recordEnv := envOf(recordContainerName)
	if got := envValue(recordEnv, "BUNDLE_FILE"); got != listingBundleFile {
		t.Errorf("record BUNDLE_FILE = %q, want %q", got, listingBundleFile)
	}
	if got := envValue(recordEnv, "JOB_NAMESPACE"); got != fr.Namespace {
		t.Errorf("record JOB_NAMESPACE = %q, want %q", got, fr.Namespace)
	}
}

func envValue(c corev1.Container, name string) string {
	for _, env := range c.Env {
		if env.Name == name {
			return env.Value
		}
	}
	return ""
}

// TestListingCloneScript pins the two properties the clone must keep: the
// URL/SHA arrive as environment variables (never interpolated into the
// script text), and the checkout shallow-clones, fetches the exact
// resolved SHA, and checks it out.
func TestListingCloneScript(t *testing.T) {
	script := listingCloneScript()
	if !strings.Contains(script, `git clone --no-checkout --depth 1 "$FUNCREPO_URL"`) {
		t.Errorf("clone script does not shallow-clone $FUNCREPO_URL: %s", script)
	}
	if !strings.Contains(script, `fetch --depth 1 origin "$FUNCREPO_SHA"`) {
		t.Errorf("clone script does not fetch the resolved SHA: %s", script)
	}
	if !strings.Contains(script, `checkout FETCH_HEAD`) {
		t.Errorf("clone script does not check out FETCH_HEAD: %s", script)
	}
}

// TestListingRecordScript pins the handoff contract: the record container
// waits (bounded) for the list container's atomic rename, reads the Job's
// own metadata for attribution, and `create`s (create-only RBAC,
// AlreadyExists tolerated) one ConfigMap data value named bundle — empty
// bundle included.
func TestListingRecordScript(t *testing.T) {
	script := listingRecordScript()
	if !strings.Contains(script, `while [ ! -f "$BUNDLE_FILE" ]`) {
		t.Errorf("record script does not wait for the bundle file: %s", script)
	}
	if !strings.Contains(script, "kubectl create ") {
		t.Errorf("record script must create, not apply: %s", script)
	}
	if strings.Contains(script, "kubectl apply") {
		t.Errorf("record script must not need the apply verbs: %s", script)
	}
	for _, want := range []string{
		`miura.io/funcrepo: "$funcrepo_name"`,
		`miura.io/funcrepo-namespace: "$funcrepo_namespace"`,
		"bundle: |",
		`bundle: ""`,
		"AlreadyExists",
	} {
		if !strings.Contains(script, want) {
			t.Errorf("record script missing %q:\n%s", want, script)
		}
	}
}

// TestListingScriptCollects pins the list container's collect-only
// contract: the find matches exactly the two layout file names under the
// scan root, the bundle is renamed atomically into place, and a failed
// find fails the Job (no pipe to swallow its status).
func TestListingScriptCollects(t *testing.T) {
	script := listingScript()
	if !strings.Contains(script, `-name 'miura.yaml' -o -name 'miura-defaults.yaml'`) {
		t.Errorf("find does not match exactly the two layout file names:\n%s", script)
	}
	if !strings.Contains(script, "> \"$BUNDLE_FILE.tmp\"") || !strings.Contains(script, `mv -f "$BUNDLE_FILE.tmp" "$BUNDLE_FILE"`) {
		t.Errorf("the bundle must be renamed atomically into place:\n%s", script)
	}
	if strings.Contains(script, `|| true`) {
		t.Errorf("the script must not swallow find's status:\n%s", script)
	}
}

// TestFuncrepoListingConfigMapIsStale pins the sweep predicate: today's
// listing result and Job-owned ConfigMaps are kept, everything else
// carrying this funcrepo's labels goes, and objects naming another
// funcrepo are never touched.
func TestFuncrepoListingConfigMapIsStale(t *testing.T) {
	fr := testFuncrepo("team-repo", "team-a")
	jobName := funcrepoListingJobName(fr, "0123456789abcdef0123456789abcdef01234567")

	cmWithName := func(name, funcrepoName string, owner *metav1.OwnerReference) *corev1.ConfigMap {
		cm := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: name}}
		cm.Labels = map[string]string{
			funcrepo.LabelManaged:  funcrepo.LabelManagedValue,
			funcrepo.LabelFuncrepo: funcrepoName,
		}
		if owner != nil {
			cm.OwnerReferences = []metav1.OwnerReference{*owner}
		}
		return cm
	}
	jobOwner := func(name string) *metav1.OwnerReference {
		return &metav1.OwnerReference{
			APIVersion: "batch/v1",
			Kind:       "Job",
			Name:       name,
			UID:        types.UID("job-uid"),
			Controller: &isTrue,
		}
	}

	if funcrepoListingConfigMapIsStale(cmWithName(jobName, fr.Name, nil), fr.Name, jobName) {
		t.Error("today's listing result ConfigMap must be kept")
	}
	if funcrepoListingConfigMapIsStale(cmWithName("stale", fr.Name, jobOwner("old-list")), fr.Name, jobName) {
		t.Error("a Job-owned ConfigMap is ttl garbage, not a sweep candidate")
	}
	if !funcrepoListingConfigMapIsStale(cmWithName("stray", fr.Name, nil), fr.Name, jobName) {
		t.Error("a stray ConfigMap this funcrepo labelled but nothing owns is a sweep candidate")
	}
	if funcrepoListingConfigMapIsStale(cmWithName("other", "other-repo", nil), fr.Name, jobName) {
		t.Error("the sweep must never touch objects naming another funcrepo")
	}
}

var isTrue = true
