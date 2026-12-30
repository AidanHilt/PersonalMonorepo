package csireconcile

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"

	"github.com/AidanHilt/PersonalMonorepo/functions/restore-scanner/internal/restoreindex"
)

const (
	// longhornGroup is the API group of Longhorn's own CRs.
	longhornGroup = "longhorn.io"
	// backupsResource is the resource Longhorn's Backup CRs live under.
	backupsResource = "backups"
	// backupStateCompleted is the only backup state a restore source can come
	// from: an in-flight, new or errored backup has no complete snapshot behind
	// it.
	backupStateCompleted = "Completed"
	// backupVolumeLabel and backupNameLabel are the labels Longhorn's backup
	// controller writes onto every Backup CR.
	backupVolumeLabel = "backup-volume"
	backupNameLabel   = "backup-name"
)

// claimRef identifies one claim by namespace and name.
type claimRef struct {
	namespace string
	name      string
}

// String renders the reference for logs and errors.
func (c claimRef) String() string {
	return c.namespace + "/" + c.name
}

// boundClaim is one claim the cluster has bound through a Longhorn volume.
type boundClaim struct {
	namespace string
	name      string
	uid       string
	volume    string
}

// ref is the claim's identity.
func (c boundClaim) ref() claimRef {
	return claimRef{namespace: c.namespace, name: c.name}
}

// backupRecord is the subset of a longhorn.io Backup CR discovery reads.
// Backups are consumed unstructured because this module does not depend on
// Longhorn's Go API types.
type backupRecord struct {
	// Name is the Backup CR's name, which Longhorn also uses as the backupstore
	// backup name.
	Name string
	// BackupName is the backup-name label's value, empty when Longhorn has not
	// written one.
	BackupName string
	// VolumeName is status.volumeName, the volume the backup was taken from.
	VolumeName string
	// VolumeLabel is the backup-volume label's value.
	VolumeLabel string
	// State is status.state.
	State string
	// CreatedAt is status.backupCreatedAt, zero when Longhorn has recorded none
	// this package can read.
	CreatedAt time.Time
}

// volume is the volume the backup was taken from, reporting a CR that names two
// different volumes: attributing such a backup to either volume would bind one
// claim's backup to another claim.
func (record backupRecord) volume() (string, error) {
	switch {
	case record.VolumeName == "" && record.VolumeLabel == "":
		return "", errors.New("records no volume")
	case record.VolumeName == "":
		return record.VolumeLabel, nil
	case record.VolumeLabel == "":
		return record.VolumeName, nil
	case record.VolumeName != record.VolumeLabel:
		return "", fmt.Errorf(
			"names volume %q in status and %q in its %s label",
			record.VolumeName, record.VolumeLabel, backupVolumeLabel,
		)
	default:
		return record.VolumeName, nil
	}
}

// backupName is the backup's name in the backupstore.
func (record backupRecord) backupName() string {
	if record.BackupName != "" {
		return record.BackupName
	}
	return record.Name
}

// backupRecordOf normalizes one unstructured Backup CR.
func backupRecordOf(backup *unstructured.Unstructured) backupRecord {
	record := backupRecord{
		Name:        backup.GetName(),
		BackupName:  backup.GetLabels()[backupNameLabel],
		VolumeLabel: backup.GetLabels()[backupVolumeLabel],
	}
	record.VolumeName, _, _ = unstructured.NestedString(backup.Object, "status", "volumeName")
	record.State, _, _ = unstructured.NestedString(backup.Object, "status", "state")
	created, _, _ := unstructured.NestedString(backup.Object, "status", "backupCreatedAt")
	if parsed, err := time.Parse(time.RFC3339, created); err == nil {
		record.CreatedAt = parsed.UTC()
	}
	return record
}

// observe reads the cluster and folds what it saw into one observation per claim.
//
// Only a claim an enabled Longhorn backup job selects is observed. A claim nothing
// backs up has no backup to restore from, so history recorded for it would refuse a
// later re-creation a fresh start for coverage it never had. Nothing is ever removed
// on that account: an observation only adds, so every record the index already holds
// survives an observation that does not mention it, including records of claims no
// job enrolls any more. A claim whose enrollment the cluster cannot settle fails the
// run before anything is written, because classifying it either way would be a
// guess.
//
// A failure to read the cluster is returned as an error rather than as an empty
// observation set: an empty set asserts nothing, but a caller that read nothing
// cannot tell the two apart, so it must not write an index on the strength of it.
func (r *Reconciler) observe(
	ctx context.Context, index restoreindex.Index,
) ([]restoreindex.Observation, error) {
	claims, err := r.discoverClaims(ctx)
	if err != nil {
		return nil, err
	}
	claims, err = r.enrolledClaims(ctx, claims)
	if err != nil {
		return nil, err
	}
	backups, err := r.discoverBackups(ctx)
	if err != nil {
		return nil, err
	}
	return r.observations(index, claims, backups)
}

// volumeBinding is what the volume list says about one PersistentVolume: whether it
// is Longhorn-backed, the CSI volume handle behind it, and the claim its claimRef
// records.
type volumeBinding struct {
	// name is the PersistentVolume's name.
	name string
	// longhorn is true for a volume the Longhorn driver provisions.
	longhorn bool
	// handle is the CSI volume handle, the volume generation Longhorn names a
	// backup by.
	handle string
	// claim is the claim the volume's claimRef records, zero when it records none.
	claim claimIdentity
}

// claimIdentity is one claim object's identity.
type claimIdentity struct {
	namespace string
	name      string
	uid       string
}

// String renders the identity for error messages.
func (i claimIdentity) String() string {
	return fmt.Sprintf("%s/%s (uid %q)", i.namespace, i.name, i.uid)
}

// binds reports why the volume does not belong to exactly claim, and "" when it
// does.
//
// A claim names a volume by name only, and a name is not an identity: the volume
// records which claim object it belongs to, so only an exact namespace, name and
// UID match makes the pair one both separately read lists agree on.
func (v volumeBinding) binds(claim *corev1.PersistentVolumeClaim) error {
	uid := string(claim.UID)
	if uid == "" {
		return fmt.Errorf("claim %s/%s carries no uid, so volume %s cannot be matched to it",
			claim.Namespace, claim.Name, v.name,
		)
	}
	if v.claim.uid == "" {
		return fmt.Errorf("volume %s records no claim reference, so it cannot be the volume of claim %s/%s",
			v.name, claim.Namespace, claim.Name,
		)
	}
	if v.claim.namespace != claim.Namespace || v.claim.name != claim.Name || v.claim.uid != uid {
		return fmt.Errorf("volume %s is bound to %s, not to %s/%s (uid %q)",
			v.name, v.claim, claim.Namespace, claim.Name, uid,
		)
	}
	return nil
}

// discoverClaims lists the cluster's claims and volumes and returns the
// namespace/name/volume identities bound to each other without ambiguity.
//
// A claim naming a volume the volume list does not hold, a claim whose Longhorn
// volume does not record it back, and a claim naming a volume without being bound
// are reported rather than skipped: an inconsistent read is not evidence that the
// claim has no history.
func (r *Reconciler) discoverClaims(ctx context.Context) ([]boundClaim, error) {
	bindings, err := r.listVolumeBindings(ctx)
	if err != nil {
		return nil, err
	}
	claims, err := r.listClaims(ctx)
	if err != nil {
		return nil, err
	}

	bound := make([]boundClaim, 0, len(claims))
	var errs []error
	for at := range claims {
		claim := &claims[at]
		// Only a claim that names a volume is bound to anything.
		if claim.Spec.VolumeName == "" {
			continue
		}
		binding, listed := bindings[claim.Spec.VolumeName]
		if !listed {
			errs = append(errs, fmt.Errorf(
				"claim %s/%s names volume %s, which the volume list does not hold",
				claim.Namespace, claim.Name, claim.Spec.VolumeName,
			))
			continue
		}
		// Only a Longhorn volume carries a Longhorn backup to attribute.
		if !binding.longhorn {
			continue
		}
		if binding.handle == "" {
			errs = append(errs, fmt.Errorf(
				"claim %s/%s names volume %s, which records no CSI volume handle",
				claim.Namespace, claim.Name, binding.name,
			))
			continue
		}
		if claim.Status.Phase != corev1.ClaimBound {
			errs = append(errs, fmt.Errorf(
				"claim %s/%s names volume %s but is %q, so its binding cannot be read",
				claim.Namespace, claim.Name, binding.name, claim.Status.Phase,
			))
			continue
		}
		if err := binding.binds(claim); err != nil {
			errs = append(errs, err)
			continue
		}
		bound = append(bound, boundClaim{
			namespace: claim.Namespace,
			name:      claim.Name,
			uid:       string(claim.UID),
			volume:    binding.handle,
		})
	}
	return bound, errors.Join(errs...)
}

// listClaims reads every claim in the cluster.
func (r *Reconciler) listClaims(ctx context.Context) ([]corev1.PersistentVolumeClaim, error) {
	requestCtx, cancel := r.request(ctx)
	defer cancel()

	claims, err := r.core.PersistentVolumeClaims(metav1.NamespaceAll).List(requestCtx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("listing persistentvolumeclaims: %w", err)
	}
	return claims.Items, nil
}

// listVolumeBindings reads what every PersistentVolume holds: its driver, its CSI
// volume handle and the claim it is bound to.
func (r *Reconciler) listVolumeBindings(ctx context.Context) (map[string]volumeBinding, error) {
	requestCtx, cancel := r.request(ctx)
	defer cancel()

	volumes, err := r.core.PersistentVolumes().List(requestCtx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("listing persistentvolumes: %w", err)
	}
	bindings := make(map[string]volumeBinding, len(volumes.Items))
	for at := range volumes.Items {
		volume := &volumes.Items[at]
		binding := volumeBinding{name: volume.Name}
		if volume.Spec.CSI != nil && volume.Spec.CSI.Driver == LonghornDriver {
			binding.longhorn = true
			binding.handle = volume.Spec.CSI.VolumeHandle
		}
		if ref := volume.Spec.ClaimRef; ref != nil {
			binding.claim = claimIdentity{
				namespace: ref.Namespace,
				name:      ref.Name,
				uid:       string(ref.UID),
			}
		}
		bindings[volume.Name] = binding
	}
	return bindings, nil
}

// discoverBackups reads every Longhorn Backup CR, trying the configured API
// versions in order so a CRD served under only one of them still works.
func (r *Reconciler) discoverBackups(ctx context.Context) ([]backupRecord, error) {
	var lastErr error
	for _, version := range r.cfg.LonghornAPIVersions {
		gvr := schema.GroupVersionResource{
			Group: longhornGroup, Version: version, Resource: backupsResource,
		}
		requestCtx, cancel := r.request(ctx)
		list, err := r.dynamic.Resource(gvr).Namespace(r.cfg.LonghornNamespace).
			List(requestCtx, metav1.ListOptions{})
		cancel()
		if err != nil {
			lastErr = err
			continue
		}
		records := make([]backupRecord, 0, len(list.Items))
		for i := range list.Items {
			records = append(records, backupRecordOf(&list.Items[i]))
		}
		r.logf("read %d longhorn backup record(s) via %s", len(records), version)
		return records, nil
	}
	if lastErr == nil {
		return nil, errors.New("no Longhorn API version is configured")
	}
	return nil, fmt.Errorf("listing longhorn backups: %w", lastErr)
}

// observations builds the history every considered claim's discovery adds.
//
// Every claim the index records is considered, not only the ones the cluster
// still has: a record outlives its claim object, which is the whole reason it
// exists, so a backup discovered on one of its superseded generations is still
// recorded for it. Claims are only ever added to, so a missing CR, a missing PVC
// and an incomplete Backup CR can never turn into an assertion that a claim has
// no history.
//
// A volume the cluster currently binds to more than one claim, a volume generation
// the index records for more than one claim, a generation a record names while
// another claim is bound through it, and a completed backup whose own volume
// identity contradicts itself are all reported as errors: attributing them would
// bind one claim's data to another claim, and a history that is ambiguous is not
// one to persist. A recorded generation no PersistentVolume names any more is
// checked the same way, because a volume that is gone has no binding left to say
// which claim it was.
func (r *Reconciler) observations(
	index restoreindex.Index, claims []boundClaim, backups []backupRecord,
) ([]restoreindex.Observation, error) {
	byVolume, backupErrs := groupBackups(backups)

	boundByVolume := make(map[string][]boundClaim, len(claims))
	current := make(map[claimRef]boundClaim, len(claims))
	for _, claim := range claims {
		if !slices.Contains(boundByVolume[claim.volume], claim) {
			boundByVolume[claim.volume] = append(boundByVolume[claim.volume], claim)
		}
		current[claim.ref()] = claim
	}

	observations := make([]restoreindex.Observation, 0, len(index.Claims)+len(claims))
	errs := []error{backupErrs, recordedGenerations(index)}
	seen := make(map[claimRef]struct{}, len(index.Claims)+len(claims))

	for _, record := range index.Claims {
		ref := claimRef{namespace: record.Namespace, name: record.Claim}
		seen[ref] = struct{}{}
		observation, err := observationFor(ref, record.UID, record.SourceVolume, record.SourceVolumes,
			current, boundByVolume, byVolume)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		observations = append(observations, observation)
	}
	for _, claim := range claims {
		ref := claim.ref()
		if _, recorded := seen[ref]; recorded {
			continue
		}
		observation, err := observationFor(ref, claim.uid, claim.volume, nil,
			current, boundByVolume, byVolume)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		observations = append(observations, observation)
	}
	return observations, errors.Join(errs...)
}

// observationFor builds one claim's observation: its current binding, every
// generation it already records, and the completed backups found on the
// generations that belong to it alone.
//
// A generation the record already names but another claim is bound through now
// belongs to nobody this run can name, so it is reported rather than dropped or
// handed to its new owner.
func observationFor(
	ref claimRef,
	uid string,
	sourceVolume string,
	generations []string,
	current map[claimRef]boundClaim,
	boundByVolume map[string][]boundClaim,
	byVolume map[string][]restoreindex.Backup,
) (restoreindex.Observation, error) {
	observation := restoreindex.Observation{
		Namespace:    ref.namespace,
		Claim:        ref.name,
		UID:          uid,
		SourceVolume: sourceVolume,
	}
	volumes := make(map[string]struct{}, len(generations)+1)
	for _, volume := range generations {
		volumes[volume] = struct{}{}
	}
	if bound, present := current[ref]; present {
		observation.UID = bound.uid
		observation.SourceVolume = bound.volume
		volumes[bound.volume] = struct{}{}
	}

	var errs []error
	for volume := range volumes {
		owners := boundByVolume[volume]
		switch {
		case len(owners) == 1 && owners[0].ref() != ref:
			// The record says this generation is this claim's; the cluster says it is
			// another claim's. Nothing can say whose backups those are.
			errs = append(errs, fmt.Errorf(
				"claim %s: volume %s is recorded for it but bound to %s, so its backups cannot be attributed",
				ref, volume, owners[0].ref(),
			))
			continue
		case len(owners) > 1:
			errs = append(errs, fmt.Errorf(
				"claim %s: volume %s is bound by %d claims (%s), so its backups cannot be attributed",
				ref, volume, len(owners), claimNames(owners),
			))
			continue
		}
		observation.Volumes = append(observation.Volumes, volume)
		observation.Backups = append(observation.Backups, byVolume[volume]...)
	}
	return observation, errors.Join(errs...)
}

// recordedGenerations reports every volume generation the index attributes to more
// than one claim.
//
// A generation belongs to the one claim it was created for, so two records naming
// it cannot say whose data its backups are. Whether the volume still exists makes
// no difference: a volume no PersistentVolume names has no binding left to
// arbitrate.
func recordedGenerations(index restoreindex.Index) error {
	owners := make(map[string][]claimRef, len(index.Claims))
	for _, record := range index.Claims {
		ref := claimRef{namespace: record.Namespace, name: record.Claim}
		for _, volume := range record.SourceVolumes {
			owners[volume] = append(owners[volume], ref)
		}
	}
	volumes := make([]string, 0, len(owners))
	for volume := range owners {
		volumes = append(volumes, volume)
	}
	slices.Sort(volumes)
	var errs []error
	for _, volume := range volumes {
		if len(owners[volume]) < 2 {
			continue
		}
		errs = append(errs, fmt.Errorf(
			"volume %s is recorded for %d claims (%s), so its backups cannot be attributed",
			volume, len(owners[volume]), claimList(owners[volume]),
		))
	}
	return errors.Join(errs...)
}

// claimList renders claim references for an error message, sorted and distinct.
func claimList(claims []claimRef) string {
	names := make([]string, 0, len(claims))
	for _, claim := range claims {
		names = append(names, claim.String())
	}
	slices.Sort(names)
	return strings.Join(slices.Compact(names), ", ")
}

// claimNames renders a bound claim list for an error message.
func claimNames(claims []boundClaim) string {
	refs := make([]claimRef, 0, len(claims))
	for _, claim := range claims {
		refs = append(refs, claim.ref())
	}
	return claimList(refs)
}

// groupBackups folds completed Backup CRs into the references the index records,
// keyed by the volume they belong to.
//
// A completed backup this package cannot read completely is reported instead of
// skipped silently, so the caller refuses to write an index that would have left it
// out. Two CRs describing one reference that disagree about its creation time are
// reported rather than collapsed into the first one read.
func groupBackups(records []backupRecord) (map[string][]restoreindex.Backup, error) {
	byVolume := make(map[string][]restoreindex.Backup, len(records))
	seen := make(map[backupID]restoreindex.Backup, len(records))
	var errs []error
	for _, record := range records {
		if record.State != backupStateCompleted {
			continue
		}
		volume, err := record.volume()
		if err != nil {
			errs = append(errs, fmt.Errorf("completed backup %s: %w", record.Name, err))
			continue
		}
		backup := restoreindex.Backup{
			VolumeName: volume,
			BackupName: record.backupName(),
			CreatedAt:  record.CreatedAt,
		}
		if backup.BackupName == "" {
			errs = append(errs, fmt.Errorf("completed backup of volume %s records no name", volume))
			continue
		}
		if backup.CreatedAt.IsZero() {
			errs = append(errs, fmt.Errorf(
				"completed backup %s of volume %s records no readable creation time",
				backup.BackupName, volume,
			))
			continue
		}
		id := backupIDOf(backup)
		if previous, repeated := seen[id]; repeated {
			if !previous.CreatedAt.Equal(backup.CreatedAt) {
				errs = append(errs, fmt.Errorf(
					"backup %s of volume %s is recorded at both %s and %s",
					backup.BackupName, volume,
					previous.CreatedAt.UTC().Format(time.RFC3339Nano),
					backup.CreatedAt.UTC().Format(time.RFC3339Nano),
				))
			}
			continue
		}
		seen[id] = backup
		byVolume[volume] = append(byVolume[volume], backup)
	}
	return byVolume, errors.Join(errs...)
}
