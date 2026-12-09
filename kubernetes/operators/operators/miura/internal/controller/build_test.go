package controller

import (
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	miurav1alpha1 "miura/api/v1alpha1"
	"miura/internal/config"
)

// Builder-level tests for the build stage, in the same style as
// gateway_test.go/serving_test.go: pure data shaping, table tests, no fake
// client. That is deliberate — the repo has no fake-client harness, and every
// load-bearing decision here is a shape or a predicate: which containers the
// build Pod has, what the record container's script does, what the image
// reference is read out of, when a result is "not recorded yet", and which
// result ConfigMaps the sweep may delete.
//
// The mechanism these pin is the 2026-12-13 change of source of truth: the build
// Job's own status plus a persisted ConfigMap, never a Pod's logs or a
// terminated container's message (IMPLEMENTERS.md, "Build Job design").

const testDigest = "ghcr.io/example/hello@sha256:5d3d1a1d6b0a2b3b1f93d2c0a7a4b9a26f0bb5f0d1e2c3b4a5968778695a4b3c"

// TestDesiredBuildJobShapes pins the three-container shape: the unchanged clone
// init container, the build container that now writes the pushed reference into
// the shared workspace, and the record container that persists it. It also pins
// what is gone: no termination-log settings, and the Pod runs as the build
// ServiceAccount rather than the namespace default.
func TestDesiredBuildJobShapes(t *testing.T) {
	r := &FunctionReconciler{Config: &config.Config{
		DefaultRegistry:   "ghcr.io/example",
		DefaultPushSecret: "push",
		DefaultBaseImage:  "cgr.dev/chainguard/static:latest",
		KoImage:           "ghcr.io/ko-build/ko:latest",
		GitImage:          "alpine/git:latest",
		BuildResultImage:  "bitnami/kubectl:latest",
	}}
	fn := testFunction("hello", "team-a")
	fn.Spec.Source = miurav1alpha1.SourceSpec{URL: "https://example.com/hello"}
	fn.Spec.Build = miurav1alpha1.BuildSpec{MainPackage: "./cmd/hello", Registry: "ghcr.io/example"}

	job := r.desiredBuildJob(fn, "hello-build-0123456789", "0123456789abcdef0123456789abcdef01234567")
	pod := job.Spec.Template.Spec

	if job.Name != "hello-build-0123456789" || job.Namespace != "team-a" {
		t.Errorf("job = %s/%s, want hello-build-0123456789/team-a", job.Namespace, job.Name)
	}
	// The Job's own label is what the record container reads the ConfigMap's
	// miura.io/function label off, so it has to be there.
	if got := job.Labels[labelFunction]; got != fn.Name {
		t.Errorf("job label %s = %q, want %q", labelFunction, got, fn.Name)
	}

	if len(pod.InitContainers) != 1 || pod.InitContainers[0].Name != cloneContainerName {
		t.Fatalf("init containers = %+v, want exactly the %s container", pod.InitContainers, cloneContainerName)
	}
	if len(pod.Containers) != 2 {
		t.Fatalf("containers = %d, want 2 (build, record)", len(pod.Containers))
	}
	byName := map[string]corev1.Container{}
	for _, c := range pod.Containers {
		byName[c.Name] = c
	}
	build, ok := byName[buildContainerName]
	if !ok {
		t.Fatalf("no %s container in %+v", buildContainerName, pod.Containers)
	}
	record, ok := byName[recordContainerName]
	if !ok {
		t.Fatalf("no %s container in %+v", recordContainerName, pod.Containers)
	}

	// Pod identity: the record container's one API write depends on it.
	if pod.ServiceAccountName != buildServiceAccountName {
		t.Errorf("pod serviceAccountName = %q, want %q", pod.ServiceAccountName, buildServiceAccountName)
	}
	if pod.RestartPolicy != corev1.RestartPolicyNever {
		t.Errorf("restartPolicy = %q, want Never", pod.RestartPolicy)
	}

	// The build script writes the pushed reference into the shared workspace
	// file, and never touches a termination log any more.
	buildScript := strings.Join(build.Command, " ")
	if !strings.Contains(buildScript, buildResultFile) {
		t.Errorf("build script %q does not write %q", buildScript, buildResultFile)
	}
	if strings.Contains(buildScript, "termination") {
		t.Errorf("build script %q still targets a termination log", buildScript)
	}
	if build.TerminationMessagePolicy != "" || build.TerminationMessagePath != "" {
		t.Errorf("build container still sets termination message settings: policy=%q path=%q",
			build.TerminationMessagePolicy, build.TerminationMessagePath)
	}
	// The record container reads the same file, read-only.
	var recordMount *corev1.VolumeMount
	for i, m := range record.VolumeMounts {
		if m.Name == workspaceVolumeName {
			recordMount = &record.VolumeMounts[i]
		}
	}
	if recordMount == nil || recordMount.MountPath != workspaceMountPath || !recordMount.ReadOnly {
		t.Errorf("record container workspace mount = %+v, want %s mounted read-only", record.VolumeMounts, workspaceMountPath)
	}
	if record.Image != "bitnami/kubectl:latest" {
		t.Errorf("record container image = %q, want the --build-result-image value", record.Image)
	}

	// The record container's env is exactly its own coordinates: everything else
	// it needs (owner UID, the Function label) comes off the Job object itself.
	wantEnv := []corev1.EnvVar{
		{Name: "JOB_NAME", Value: "hello-build-0123456789"},
		{Name: "JOB_NAMESPACE", Value: "team-a"},
	}
	if !reflect.DeepEqual(record.Env, wantEnv) {
		t.Errorf("record container env = %+v, want %+v", record.Env, wantEnv)
	}
}

// TestRecordScript pins the record container's contract as data: it waits for
// the build container's result file (bounded), reads the image verbatim, and
// creates the ConfigMap named after the Job with the labels and the owner
// reference the read path and the sweep rely on — tolerating AlreadyExists so a
// rerun cannot fail the Job.
func TestRecordScript(t *testing.T) {
	script := recordScript()

	wantSubstrings := []struct {
		why  string
		want string
	}{
		{"waits for the build container's result file", "while [ ! -f \"$result\" ]"},
		{"result file is the shared workspace file", "result=" + buildResultFile},
		{"bounded wait", "timed out waiting for the build result file"},
		{"reads the image verbatim (no parsing/normalizing)", "image=$(cat \"$result\")"},
		{"addresses its own Job by the injected env", "kubectl get job \"$JOB_NAME\" -n \"$JOB_NAMESPACE\""},
		{"owner reference UID comes off the Job", "job_uid=$(kubectl get job"},
		{"the Function label comes off the Job's labels", `index .metadata.labels "miura.io/function"`},
		{"creates the ConfigMap (not apply: only the create verb is granted)", "printf '%s' \"$manifest\" | kubectl create -n \"$JOB_NAMESPACE\" -f -"},
		{"the manifest is assembled in a shell variable, not written to a volume", "manifest=$(cat <<EOF"},
		{"the ConfigMap is named after the Job", "name: $JOB_NAME"},
		{"managed label for the sweep", `miura.io/managed: "true"`},
		{"function label for the sweep", `miura.io/function: "$function_name"`},
		{"owner reference to the batch/v1 Job", "apiVersion: batch/v1"},
		{"owner reference is a controller reference", "controller: true"},
		{"owner reference carries the Job UID", "uid: $job_uid"},
		{"the digest is recorded under data.image", `image: "$image"`},
		{"AlreadyExists is success", "*AlreadyExists*"},
	}
	for _, tc := range wantSubstrings {
		if !strings.Contains(script, tc.want) {
			t.Errorf("record script missing %s (%q):\n%s", tc.why, tc.want, script)
		}
	}

	// A heredoc must not be attached to the command being command-substituted:
	// dash/busybox sh, the record container's shell, cannot parse
	// `$(kubectl ... <<EOF ... EOF)` at all (live failure on staging: every record
	// container exited 2 with "syntax error near unexpected token `then'", failing
	// every build Job, 2026-12-08). The manifest is held in a shell variable and
	// piped in instead, which is why nothing here writes to the workspace.
	if strings.Contains(script, "-f - <<EOF") {
		t.Errorf("record script attaches a heredoc to the substituted kubectl command, which dash/busybox sh cannot parse:\n%s", script)
	}

	// The wait bound is the constant, in recordPollInterval ticks.
	if want := "if [ \"$i\" -gt " + strconv.Itoa(int(recordWaitTimeout/recordPollInterval)) + " ]"; !strings.Contains(script, want) {
		t.Errorf("record script does not bound its wait (%q):\n%s", want, script)
	}
	// A failing `ko build` must still fail the Job through the Pod, so the record
	// script's own failure path exits nonzero.
	if !strings.Contains(script, "exit 1") {
		t.Errorf("record script never exits nonzero:\n%s", script)
	}
}

// TestBuildResultImageFromConfigMap covers the read path's data half: the
// digest-pinned reference recorded under data.image is returned verbatim, and a
// present-but-empty record is an error rather than a silent empty
// status.image.
func TestBuildResultImageFromConfigMap(t *testing.T) {
	cases := []struct {
		name    string
		data    map[string]string
		want    string
		wantErr bool
	}{
		{
			name: "the recorded digest is returned verbatim",
			data: map[string]string{buildResultConfigMapDataKey: testDigest},
			want: testDigest,
		},
		{
			name:    "a ConfigMap without data.image is an error",
			data:    map[string]string{"other": "x"},
			wantErr: true,
		},
		{
			name:    "an empty data.image is an error",
			data:    map[string]string{buildResultConfigMapDataKey: ""},
			wantErr: true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cm := &corev1.ConfigMap{
				ObjectMeta: metav1.ObjectMeta{Name: "hello-build-0123456789", Namespace: "team-a"},
				Data:       tc.data,
			}
			got, err := recordedBuildImage(cm)
			if tc.wantErr {
				if err == nil {
					t.Fatalf("recordedBuildImage = %q, want an error", got)
				}
				return
			}
			if err != nil {
				t.Fatalf("recordedBuildImage: %v", err)
			}
			if got != tc.want {
				t.Errorf("recordedBuildImage = %q, want %q", got, tc.want)
			}
		})
	}
}

// TestBuildResultNeedsOwner pins the owner-reference fallback's trigger: only a
// ConfigMap with no controller at all is adopted. One already owned by (any)
// controller — its own Job in the normal path — is left alone, and so is one a
// different writer controls, whose ownership SetControllerReference would
// refuse.
func TestBuildResultNeedsOwner(t *testing.T) {
	unowned := &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: "hello-build-0123456789"}}
	if !buildResultNeedsOwner(unowned) {
		t.Error("buildResultNeedsOwner(unowned) = false, want true")
	}

	owned := unowned.DeepCopy()
	owned.OwnerReferences = []metav1.OwnerReference{{
		APIVersion: "batch/v1",
		Kind:       "Job",
		Name:       "hello-build-0123456789",
		UID:        "0e5f0e0f-0000-4000-8000-000000000000",
		Controller: boolPtr(true),
	}}
	if buildResultNeedsOwner(owned) {
		t.Error("buildResultNeedsOwner(owned by its job) = true, want false")
	}
}

// TestBlockBuildOnUnrecordedResult covers the "Job succeeded but the result is
// not persisted yet" state: Built=False/ResultNotRecorded, the message naming
// the Job, and the stateless 30s..5m ladder derived from the condition's own
// LastTransitionTime — including that a second pass lengthens from the persisted
// timestamp rather than from now, and that the timestamp does not move.
func TestBlockBuildOnUnrecordedResult(t *testing.T) {
	t.Run("first entry settles at the initial delay and stamps the clock", func(t *testing.T) {
		fn := testFunction("hello", "team-a")
		fn.Status.Conditions = []metav1.Condition{{
			Type:               miurav1alpha1.ConditionBuilt,
			Status:             metav1.ConditionFalse,
			Reason:             miurav1alpha1.ReasonBuilding,
			Message:            "build job hello-build-0123456789 is running",
			LastTransitionTime: metav1.NewTime(time.Now().Add(-time.Hour)),
		}}

		if got := blockBuildOnUnrecordedResult(fn, "hello-build-0123456789"); got != buildResultRetryInitial {
			t.Errorf("first delay = %v, want %v", got, buildResultRetryInitial)
		}
		c := findCondition(t, fn, miurav1alpha1.ConditionBuilt)
		if c.Status != metav1.ConditionFalse || c.Reason != miurav1alpha1.ReasonBuildResultNotRecorded {
			t.Errorf("Built = %s/%s, want False/%s", c.Status, c.Reason, miurav1alpha1.ReasonBuildResultNotRecorded)
		}
		if !strings.Contains(c.Message, "hello-build-0123456789") {
			t.Errorf("Built message = %q, want it to name the job", c.Message)
		}
		if age := time.Since(c.LastTransitionTime.Time); age > time.Minute {
			t.Errorf("LastTransitionTime is %v old, want a fresh stamp on first entry", age)
		}
	})

	t.Run("a later pass derives its delay from the persisted timestamp", func(t *testing.T) {
		cases := []struct {
			name    string
			elapsed time.Duration
			want    time.Duration
		}{
			{name: "doubles past the initial floor", elapsed: 2 * time.Minute, want: 4 * time.Minute},
			{name: "clamps to the cap", elapsed: 20 * time.Minute, want: buildResultRetryMax},
		}
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				stamped := metav1.NewTime(time.Now().Add(-tc.elapsed))
				fn := testFunction("hello", "team-a")
				fn.Status.Conditions = []metav1.Condition{{
					Type:               miurav1alpha1.ConditionBuilt,
					Status:             metav1.ConditionFalse,
					Reason:             miurav1alpha1.ReasonBuildResultNotRecorded,
					Message:            "build job hello-build-0123456789 succeeded but has not recorded its image yet",
					LastTransitionTime: stamped,
				}}

				if got := blockBuildOnUnrecordedResult(fn, "hello-build-0123456789"); got != tc.want {
					t.Errorf("delay after %v = %v, want %v", tc.elapsed, got, tc.want)
				}
				c := findCondition(t, fn, miurav1alpha1.ConditionBuilt)
				if !c.LastTransitionTime.Equal(&stamped) {
					t.Errorf("LastTransitionTime moved to %v, want it fixed at %v (the ladder's clock)",
						c.LastTransitionTime, stamped)
				}
			})
		}
	})
}

// TestBuildResultConfigMapIsStale pins the sweep's predicate: earlier builds'
// ConfigMaps are selected only when nothing else will collect them (no Job owner
// reference), today's build is never selected, and anything miura did not
// attribute to this Function is left alone.
func TestBuildResultConfigMapIsStale(t *testing.T) {
	const (
		fnName  = "hello"
		jobName = "hello-build-0123456789"
	)
	ownedByJob := []metav1.OwnerReference{{
		APIVersion: "batch/v1",
		Kind:       "Job",
		Name:       "hello-build-aaaaaaaaaa",
		UID:        "0e5f0e0f-0000-4000-8000-000000000000",
		Controller: boolPtr(true),
	}}
	managedLabels := func(function string) map[string]string {
		return map[string]string{labelManaged: labelManagedValue, labelFunction: function}
	}

	cases := []struct {
		name string
		cm   *corev1.ConfigMap
		want bool
	}{
		{
			name: "today's result is never stale",
			cm:   &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: jobName, Labels: managedLabels(fnName)}},
			want: false,
		},
		{
			name: "an unowned earlier result is stale",
			cm: &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{
				Name: "hello-build-fedcba9876", Labels: managedLabels(fnName),
			}},
			want: true,
		},
		{
			name: "an earlier result owned by its job is left to the job's ttl",
			cm: &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{
				Name: "hello-build-aaaaaaaaaa", Labels: managedLabels(fnName), OwnerReferences: ownedByJob,
			}},
			want: false,
		},
		{
			name: "another function's result is not ours to delete",
			cm: &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{
				Name: "hello-build-fedcba9876", Labels: managedLabels("other"),
			}},
			want: false,
		},
		{
			name: "an unmanaged configmap is not ours to delete",
			cm: &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{
				Name: "hello-build-fedcba9876", Labels: map[string]string{labelFunction: fnName},
			}},
			want: false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := buildResultConfigMapIsStale(tc.cm, fnName, jobName); got != tc.want {
				t.Errorf("buildResultConfigMapIsStale = %v, want %v", got, tc.want)
			}
		})
	}
}

// TestBuildResultWriterRules pins the build Pod's RBAC as data: create on
// ConfigMaps (its one write) and get on the Job it belongs to (the owner UID and
// the Function label). Nothing on ConfigMaps beyond create — a build Pod runs
// arbitrary user code, and has no business reading another Function's result.
func TestBuildResultWriterRules(t *testing.T) {
	type grant struct{ group, resource, verbs string }
	var got []grant
	for _, rule := range buildResultWriterRules() {
		got = append(got, grant{
			group:    strings.Join(rule.APIGroups, ","),
			resource: strings.Join(rule.Resources, ","),
			verbs:    strings.Join(rule.Verbs, ";"),
		})
	}
	want := []grant{
		{group: "", resource: "configmaps", verbs: "create"},
		{group: "batch", resource: "jobs", verbs: "get"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("buildResultWriterRules = %+v, want %+v", got, want)
	}
}

// TestRecordContainerNamesTheJob is the invariant that ties the handoff
// together: the record container creates the ConfigMap *named after its Job*
// (`name: $JOB_NAME`, TestRecordScript), and the reconciler looks that result up
// by the Job's name (buildResultImage). The container's `JOB_NAME` therefore has
// to be the Job's own name, derived from the same buildJobName the reconciler
// computes — not something recomputed in the script.
func TestRecordContainerNamesTheJob(t *testing.T) {
	r := &FunctionReconciler{Config: &config.Config{}}
	fn := testFunction("hello", "team-a")
	commit := "0123456789abcdef0123456789abcdef01234567"

	job := r.desiredBuildJob(fn, buildJobName(fn, buildSpecHash(commit, fn)), commit)
	if got, want := job.Name, "hello-build-"+buildSpecHash(commit, fn); got != want {
		t.Errorf("job name = %q, want %q", got, want)
	}
	var jobNameEnv string
	for _, c := range job.Spec.Template.Spec.Containers {
		if c.Name != recordContainerName {
			continue
		}
		for _, env := range c.Env {
			if env.Name == "JOB_NAME" {
				jobNameEnv = env.Value
			}
		}
	}
	if jobNameEnv != job.Name {
		t.Errorf("record container JOB_NAME = %q, want the job name %q", jobNameEnv, job.Name)
	}
}

func boolPtr(v bool) *bool { return &v }
