package csireconcile

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// The resource names and labels enrollment resolves a volume's backup coverage
// through. They are a contract with Longhorn's own CRs and with the labels this
// stack's charts and policies write, so each is declared once and never repeated as
// a literal.
const (
	// recurringJobsResource is the resource Longhorn's RecurringJob CRs live under.
	recurringJobsResource = "recurringjobs"
	// volumesResource is the resource Longhorn's Volume CRs live under.
	volumesResource = "volumes"
	// groupLabelPrefix and jobLabelPrefix are the two label namespaces Longhorn
	// selects a volume's recurring jobs by.
	groupLabelPrefix = "recurring-job-group.longhorn.io"
	jobLabelPrefix   = "recurring-job.longhorn.io"
	// jobSourceLabel is the one key under jobLabelPrefix that is not a job name: it
	// is the marker that makes Longhorn copy a claim's recurring-job labels onto
	// the volume it provisions, and on its own it selects nothing.
	jobSourceLabel = "source"
	// defaultJobGroup is Longhorn's group for every volume that carries no
	// recurring-job label, so a backup job in it selects volumes nothing labelled.
	defaultJobGroup = "default"
	// backupTask is the only RecurringJob task that produces a restore source.
	backupTask = "backup"
	// labelEnabled is the only recurring-job label value that selects anything.
	labelEnabled = "enabled"
)

// recurringJobRecord is the subset of a longhorn.io RecurringJob CR enrollment reads.
// RecurringJobs are consumed unstructured because this module does not depend on
// Longhorn's Go API types.
type recurringJobRecord struct {
	// Name is the CR's name, which is what a per-job label pins.
	Name string
	// Task is spec.task: only a backup job produces a restore source.
	Task string
	// Enabled is spec.enabled, true when the CR leaves it unset.
	Enabled bool
	// Groups is spec.groups: the recurring-job groups the job selects.
	Groups []string
}

// usable reports whether the job both produces backups and is switched on.
func (record recurringJobRecord) usable() bool {
	return record.Task == backupTask && record.Enabled
}

// recurringJobOf normalizes one unstructured RecurringJob CR.
func recurringJobOf(job *unstructured.Unstructured) recurringJobRecord {
	record := recurringJobRecord{Name: job.GetName(), Enabled: true}
	record.Task, _, _ = unstructured.NestedString(job.Object, "spec", "task")
	if enabled, found, err := unstructured.NestedBool(job.Object, "spec", "enabled"); err == nil && found {
		record.Enabled = enabled
	}
	groups, _, _ := unstructured.NestedStringSlice(job.Object, "spec", "groups")
	record.Groups = groups
	return record
}

// enrollment is what one volume's recurring-job labels resolve to: the enabled
// backup jobs that select it, or the reason none does.
type enrollment struct {
	// jobs are the enabled backup jobs that select the volume, ordered by name.
	jobs []string
	// reason explains why no job selects the volume, empty when one does.
	reason string
}

// enrolled reports whether exactly one enabled backup job selects the volume.
func (e enrollment) enrolled() bool {
	return len(e.jobs) == 1
}

// enrollmentOf resolves one volume's recurring-job labels against the cluster's
// RecurringJobs.
//
// A group label and a per-job label both count only when they name an enabled job
// whose task is backup, and a group counts only for a job that names that group: a
// label naming a job that is gone, disabled or snapshot-only selects nothing, and is
// reported rather than read as "not enrolled". The automatic default group is never
// enrollment, because Longhorn applies it to every volume carrying no recurring-job
// label and so says nothing about this one. A volume with no recurring-job label at
// all, and one whose recurring-job labels are all disabled, are both confirmed
// unenrolled; more than one selecting job leaves the volume's coverage unresolved,
// because nothing could say which job's backup is its own.
func enrollmentOf(
	labels map[string]string,
	jobs map[string]recurringJobRecord,
	longhornNamespace string,
) (enrollment, error) {
	var (
		groups, pinned, disabled []string
		assigned, defaultGroup   bool
	)
	for key, value := range labels {
		switch {
		case strings.HasPrefix(key, groupLabelPrefix+"/"):
			group := strings.TrimPrefix(key, groupLabelPrefix+"/")
			if group == defaultJobGroup {
				defaultGroup = true
				continue
			}
			assigned = true
			if value == labelEnabled {
				groups = append(groups, group)
				continue
			}
			disabled = append(disabled, group+"="+value)
		case strings.HasPrefix(key, jobLabelPrefix+"/"):
			name := strings.TrimPrefix(key, jobLabelPrefix+"/")
			if name == jobSourceLabel {
				continue
			}
			assigned = true
			if value == labelEnabled {
				pinned = append(pinned, name)
				continue
			}
			disabled = append(disabled, name+"="+value)
		}
	}
	slices.Sort(groups)
	slices.Sort(pinned)
	slices.Sort(disabled)

	var problems []error
	for _, name := range pinned {
		job, found := jobs[name]
		switch {
		case !found:
			problems = append(problems, fmt.Errorf(
				"it pins RecurringJob %s, which is not in %s", name, longhornNamespace,
			))
		case job.Task != backupTask:
			problems = append(problems, fmt.Errorf(
				"it pins RecurringJob %s, which is task %q, not %q", name, job.Task, backupTask,
			))
		case !job.Enabled:
			problems = append(problems, fmt.Errorf("it pins RecurringJob %s, which is disabled", name))
		}
	}
	for _, group := range groups {
		if len(jobsInGroup(jobs, group)) > 0 {
			continue
		}
		problems = append(problems, fmt.Errorf(
			"its volume is in group %s, which holds no enabled %s RecurringJob", group, backupTask,
		))
	}
	if err := errors.Join(problems...); err != nil {
		return enrollment{}, err
	}

	selected := make(map[string]struct{}, len(groups)+len(pinned))
	for _, group := range groups {
		for _, name := range jobsInGroup(jobs, group) {
			selected[name] = struct{}{}
		}
	}
	for _, name := range pinned {
		if job, found := jobs[name]; found && job.usable() {
			selected[name] = struct{}{}
		}
	}
	switch len(selected) {
	case 1:
		return enrollment{jobs: sortedKeys(selected)}, nil
	case 0:
		return enrollment{reason: unselectedReason(assigned, defaultGroup, disabled)}, nil
	default:
		return enrollment{}, fmt.Errorf(
			"it is enrolled in %d backup jobs (%s), so a backup cannot be attributed to exactly one of them",
			len(selected), strings.Join(sortedKeys(selected), ", "),
		)
	}
}

// unselectedReason explains why no job selects a volume it carries labels for.
func unselectedReason(assigned, defaultGroup bool, disabled []string) string {
	switch {
	case assigned:
		return "every recurring-job label on its volume is disabled (" +
			strings.Join(disabled, ", ") + ")"
	case defaultGroup:
		return fmt.Sprintf(
			"its volume carries only the %s recurring-job group, which Longhorn applies to every volume with no recurring-job label and which is never enrollment",
			defaultJobGroup,
		)
	default:
		return "its volume carries no recurring-job label, so no backup job selects it"
	}
}

// jobsInGroup returns the usable jobs that select one group, ordered by name.
func jobsInGroup(jobs map[string]recurringJobRecord, group string) []string {
	names := make([]string, 0, len(jobs))
	for name, job := range jobs {
		if job.usable() && slices.Contains(job.Groups, group) {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	return names
}

// jobSetProblems reports the inconsistencies in the RecurringJob set itself that make
// "no recurring-job label means no backup" untrue for every volume at once, so that
// no unlabelled volume could be shown unenrolled.
func jobSetProblems(jobs map[string]recurringJobRecord, longhornNamespace string) error {
	var errs []error
	for _, name := range sortedKeys(jobs) {
		job := jobs[name]
		if !job.usable() || !slices.Contains(job.Groups, defaultJobGroup) {
			continue
		}
		errs = append(errs, fmt.Errorf(
			"RecurringJob %s in %s is an enabled %s job in the %s group, which Longhorn applies to every volume carrying no recurring-job label, so no volume can be shown unenrolled",
			name, longhornNamespace, backupTask, defaultJobGroup,
		))
	}
	return errors.Join(errs...)
}

// enrolledClaims keeps the claims an enabled Longhorn backup job selects, and
// reports every claim whose enrollment the cluster cannot settle.
//
// The reads happen only when a claim exists: enrollment decides how an existing
// claim is classified, and a cluster with no claims has nothing to classify, so a
// job set it cannot read leaves the history it already records alone.
func (r *Reconciler) enrolledClaims(
	ctx context.Context, claims []boundClaim,
) ([]boundClaim, error) {
	if len(claims) == 0 {
		return claims, nil
	}
	jobs, err := r.discoverRecurringJobs(ctx)
	if err != nil {
		return nil, err
	}
	volumes, err := r.discoverVolumeLabels(ctx)
	if err != nil {
		return nil, err
	}
	return r.resolveEnrollment(claims, jobs, volumes)
}

// resolveEnrollment folds the cluster's RecurringJobs and Volume labels into the
// claims that are enrolled in a backup job.
//
// A volume two claims are bound through is reported before any of them is
// classified: which claim its backups belong to is what enrollment is read for, and
// a binding that ambiguous cannot answer it. A claim whose volume the cluster's
// Volume list does not hold is reported too, because the labels that decide its
// coverage are then unknown.
func (r *Reconciler) resolveEnrollment(
	claims []boundClaim,
	jobs map[string]recurringJobRecord,
	volumes map[string]map[string]string,
) ([]boundClaim, error) {
	var errs []error
	if err := jobSetProblems(jobs, r.cfg.LonghornNamespace); err != nil {
		errs = append(errs, err)
	}

	boundByVolume := make(map[string][]boundClaim, len(claims))
	for _, claim := range claims {
		boundByVolume[claim.volume] = append(boundByVolume[claim.volume], claim)
	}
	for _, volume := range sortedKeys(boundByVolume) {
		owners := boundByVolume[volume]
		if len(owners) < 2 {
			continue
		}
		errs = append(errs, fmt.Errorf(
			"volume %s is bound by %d claims (%s), so its backups cannot be attributed",
			volume, len(owners), claimNames(owners),
		))
	}

	enrolled := make([]boundClaim, 0, len(claims))
	for _, claim := range claims {
		labels, listed := volumes[claim.volume]
		if !listed {
			errs = append(errs, fmt.Errorf(
				"claim %s: its Longhorn volume %s is not in %s, so what selects it cannot be read",
				claim.ref(), claim.volume, r.cfg.LonghornNamespace,
			))
			continue
		}
		decision, err := enrollmentOf(labels, jobs, r.cfg.LonghornNamespace)
		if err != nil {
			errs = append(errs, fmt.Errorf("claim %s: %w", claim.ref(), err))
			continue
		}
		if !decision.enrolled() {
			r.logf(
				"claim %s: volume %s is not enrolled in an enabled Longhorn backup job: %s; no history is recorded for it",
				claim.ref(), claim.volume, decision.reason,
			)
			continue
		}
		enrolled = append(enrolled, claim)
	}
	return enrolled, errors.Join(errs...)
}

// sortedKeys returns the keys of one map, ordered by name.
func sortedKeys[T cmp.Ordered, V any](items map[T]V) []T {
	keys := make([]T, 0, len(items))
	for key := range items {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	return keys
}

// listLonghornObjects reads every object of one Longhorn resource in the configured
// namespace, trying the configured API versions in order so a CRD served under only
// one of them still works.
func (r *Reconciler) listLonghornObjects(
	ctx context.Context, resource string,
) ([]unstructured.Unstructured, error) {
	var lastErr error
	for _, version := range r.cfg.LonghornAPIVersions {
		gvr := schema.GroupVersionResource{Group: longhornGroup, Version: version, Resource: resource}
		requestCtx, cancel := r.request(ctx)
		list, err := r.dynamic.Resource(gvr).Namespace(r.cfg.LonghornNamespace).
			List(requestCtx, metav1.ListOptions{})
		cancel()
		if err != nil {
			// Most likely this CRD is served under a different version, so keep
			// trying; a permission or transport failure is reported once every
			// version has failed.
			lastErr = err
			continue
		}
		return list.Items, nil
	}
	if lastErr == nil {
		return nil, errors.New("no Longhorn API version is configured")
	}
	return nil, fmt.Errorf("listing longhorn %s in %s: %w", resource, r.cfg.LonghornNamespace, lastErr)
}

// discoverRecurringJobs reads every Longhorn RecurringJob in the configured
// namespace, keyed by name.
func (r *Reconciler) discoverRecurringJobs(
	ctx context.Context,
) (map[string]recurringJobRecord, error) {
	items, err := r.listLonghornObjects(ctx, recurringJobsResource)
	if err != nil {
		return nil, err
	}
	jobs := make(map[string]recurringJobRecord, len(items))
	for at := range items {
		job := recurringJobOf(&items[at])
		jobs[job.Name] = job
	}
	return jobs, nil
}

// discoverVolumeLabels reads the labels of every Longhorn Volume in the configured
// namespace, keyed by volume name.
//
// The labels are the whole of the enrollment decision: Longhorn carries a claim's
// recurring-job labels onto the volume it provisions only when the claim also
// carries the source marker, so a claim whose labels never reached its volume is one
// no job selects.
func (r *Reconciler) discoverVolumeLabels(
	ctx context.Context,
) (map[string]map[string]string, error) {
	items, err := r.listLonghornObjects(ctx, volumesResource)
	if err != nil {
		return nil, err
	}
	labels := make(map[string]map[string]string, len(items))
	for at := range items {
		labels[items[at].GetName()] = items[at].GetLabels()
	}
	return labels, nil
}
