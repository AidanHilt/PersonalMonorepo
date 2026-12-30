// Package restore follows a claim's restore provenance to the exact backup
// its data came from, and decides whether the witness journal's materialized
// state can prove that backup is not older than the newest backup the audit saw
// being created.
//
// The chain is fixed by how a Longhorn restore is expressed as CSI objects:
// the claim's dataSource names a VolumeSnapshot, whose bound
// VolumeSnapshotContent carries the driver handle
// bak://<volume>/<backup>. Nothing here writes to the API server: every call is
// a read, so verifying a claim never disturbs its data.
//
// This package decides what the API says about a restore source. The data-side
// half -- whether the claim's own journal is an intact prefix of the witness
// journal -- is the caller's, because only the caller opens both journals.
package restore

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"strings"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/ledger"
)

// SnapshotAPIGroup is the group a claim's restore dataSource names.
const SnapshotAPIGroup = "snapshot.storage.k8s.io"

// LonghornDriver is the CSI driver whose handles carry a backup reference.
const LonghornDriver = "driver.longhorn.io"

// HandleScheme is the Longhorn backup URL scheme.
const HandleScheme = "bak://"

// Reader is the read-only API surface this package needs.
type Reader interface {
	Get(ctx context.Context, path string, out any) (bool, error)
	List(ctx context.Context, path string, query url.Values, out any) error
}

// Source is the resolved restore provenance of one claim.
type Source struct {
	Namespace      string
	PVCName        string
	PVCUID         string
	VolumeName     string
	DataSourceKind string
	DataSourceName string
	SnapshotName   string
	SnapshotUID    string
	ContentName    string
	ContentDriver  string
	Handle         string
	BackupVolume   string
	BackupName     string
	Notes          []string
}

// Claim is the identity of the audited claim plus its restore source, when it
// has one.
type Claim struct {
	Namespace  string
	PVCName    string
	PVCUID     string
	VolumeName string
	Source     *Source
	// NoSourceReason explains a claim that is not restored from a snapshot.
	NoSourceReason string
}

// Problem is a resolution that could not reach the claim at all, with the
// outcome the audit must report for it.
type Problem struct {
	Outcome string
	Reason  string
	Details []string
}

// Result is a complete verification outcome.
type Result struct {
	Outcome string
	Reason  string
	Source  *Source
	Matched *ledger.Association
	Details []string
}

// ResolveClaim reads the claim and, when it has one, follows its dataSource to
// the backup its data came from. A claim with no dataSource resolves to a
// Claim with no Source and a reason, which the caller reports according to the
// action it is taking; a missing or unreadable object is a Problem.
func ResolveClaim(ctx context.Context, reader Reader, namespace, pvcName string) (*Claim, *Problem) {
	var pvc kube.PVC
	found, err := reader.Get(ctx, kube.PVCAPIPath(namespace, pvcName), &pvc)
	if err != nil {
		return nil, problemf(ledger.OutcomeInconclusive, "cannot read claim %s/%s: %v", namespace, pvcName, err)
	}
	if !found {
		return nil, problemf(ledger.OutcomeInconclusive, "claim %s/%s does not exist", namespace, pvcName)
	}

	claim := &Claim{
		Namespace:  namespace,
		PVCName:    pvcName,
		PVCUID:     pvc.Metadata.UID,
		VolumeName: pvc.Spec.VolumeName,
	}

	dataSource := pvc.Spec.DataSource
	if dataSource == nil {
		dataSource = pvc.Spec.DataSourceRef
	}
	if dataSource == nil {
		claim.NoSourceReason = fmt.Sprintf("claim %s/%s has no dataSource, so no restore provenance exists", namespace, pvcName)
		return claim, nil
	}
	if dataSource.Kind != "VolumeSnapshot" || dataSource.APIGroup != SnapshotAPIGroup {
		claim.NoSourceReason = fmt.Sprintf("claim dataSource is %s.%s/%s, not %s/VolumeSnapshot",
			dataSource.Kind, dataSource.APIGroup, dataSource.Name, SnapshotAPIGroup)
		return claim, nil
	}

	var snapshot kube.VolumeSnapshot
	found, err = reader.Get(ctx, kube.VolumeSnapshotAPIPath(namespace, dataSource.Name), &snapshot)
	switch {
	case err != nil:
		return nil, problemf(ledger.OutcomeInconclusive, "cannot read VolumeSnapshot %s/%s: %v",
			namespace, dataSource.Name, err)
	case !found:
		return nil, problemf(ledger.OutcomeInconclusive, "VolumeSnapshot %s/%s does not exist",
			namespace, dataSource.Name)
	}

	source := &Source{
		Namespace:      namespace,
		PVCName:        pvcName,
		PVCUID:         pvc.Metadata.UID,
		VolumeName:     pvc.Spec.VolumeName,
		DataSourceKind: dataSource.Kind,
		DataSourceName: dataSource.Name,
		SnapshotName:   snapshot.Metadata.Name,
		SnapshotUID:    snapshot.Metadata.UID,
	}
	if source.VolumeName == "" {
		source.Notes = append(source.Notes, "claim is not bound to a volume")
	}

	contentName := snapshot.Spec.Source.VolumeSnapshotContentName
	if contentName == "" {
		contentName = snapshot.Spec.VolumeSnapshotContentName
	}
	if contentName == "" {
		contentName = snapshot.Status.BoundVolumeSnapshotContentName
	}
	if contentName == "" {
		return nil, problemf(ledger.OutcomeInconclusive,
			"VolumeSnapshot %s/%s names no VolumeSnapshotContent", namespace, snapshot.Metadata.Name)
	}
	source.ContentName = contentName

	var content kube.VolumeSnapshotContent
	found, err = reader.Get(ctx, kube.VolumeSnapshotContentAPIPath(contentName), &content)
	switch {
	case err != nil:
		return nil, problemf(ledger.OutcomeInconclusive, "cannot read VolumeSnapshotContent %s: %v", contentName, err)
	case !found:
		return nil, problemf(ledger.OutcomeInconclusive, "VolumeSnapshotContent %s does not exist", contentName)
	}
	source.ContentDriver = content.Spec.Driver
	if content.Spec.Driver != LonghornDriver {
		return nil, problemf(ledger.OutcomeInconclusive,
			"VolumeSnapshotContent %s is driven by %q, not %q",
			contentName, content.Spec.Driver, LonghornDriver)
	}
	if ref := content.Spec.VolumeSnapshotRef; ref.UID != "" && snapshot.Metadata.UID != "" &&
		ref.UID != snapshot.Metadata.UID {
		return nil, problemf(ledger.OutcomeFail,
			"VolumeSnapshotContent %s belongs to snapshot uid %s, not %s",
			contentName, ref.UID, snapshot.Metadata.UID)
	}
	if content.Spec.Source.SnapshotHandle == nil || *content.Spec.Source.SnapshotHandle == "" {
		return nil, problemf(ledger.OutcomeInconclusive,
			"VolumeSnapshotContent %s carries no snapshotHandle", contentName)
	}
	source.Handle = *content.Spec.Source.SnapshotHandle

	volume, backup, err := ParseHandle(source.Handle)
	if err != nil {
		return nil, problemf(ledger.OutcomeInconclusive, "%v", err)
	}
	source.BackupVolume = volume
	source.BackupName = backup
	if ready := snapshot.Status.ReadyToUse; ready != nil && !*ready {
		source.Notes = append(source.Notes, "VolumeSnapshot reports readyToUse=false")
	}
	claim.Source = source
	return claim, nil
}

// ParseHandle splits a Longhorn snapshot handle into its volume and backup
// name.
func ParseHandle(handle string) (volume, backup string, err error) {
	rest, ok := strings.CutPrefix(handle, HandleScheme)
	if !ok {
		return "", "", fmt.Errorf("snapshot handle %q does not use the %q backup scheme", handle, HandleScheme)
	}
	volume, backup, ok = strings.Cut(rest, "/")
	if !ok || volume == "" || backup == "" {
		return "", "", fmt.Errorf("snapshot handle %q does not name both a volume and a backup", handle)
	}
	if strings.Contains(backup, "/") {
		return "", "", fmt.Errorf("snapshot handle %q names more than one backup", handle)
	}
	return volume, backup, nil
}

// Verify decides one claim against the witness journal's materialized state. A
// nil state means no evidence exists yet, which can never pass.
func Verify(
	ctx context.Context, reader Reader, current *ledger.Ledger, namespace, pvcName string,
) (Result, error) {
	claim, problem := ResolveClaim(ctx, reader, namespace, pvcName)
	if problem != nil {
		return Result{Outcome: problem.Outcome, Reason: problem.Reason, Details: problem.Details}, nil
	}
	if claim.Source == nil {
		return Result{
			Outcome: ledger.OutcomeInconclusive,
			Reason:  claim.NoSourceReason,
			Details: []string{fmt.Sprintf("claim %s/%s (uid %s) is bound to volume %s",
				claim.Namespace, claim.PVCName, claim.PVCUID, claim.VolumeName)},
		}, nil
	}

	source := claim.Source
	result := Result{Source: source, Details: sourceNotes(source)}
	if current == nil {
		result.Outcome = ledger.OutcomeInconclusive
		result.Reason = "no witness journal state exists yet, so no backup has been proved"
		return result, nil
	}

	association, matched := current.Match(source.BackupVolume, source.BackupName)
	switch {
	case !matched && current.MatchesBaseline(source.BackupVolume, source.BackupName):
		result.Outcome = ledger.OutcomeInconclusive
		if latest := current.LatestFor(source.BackupVolume); latest != nil {
			result.Outcome = ledger.OutcomeFail
			result.Reason = fmt.Sprintf(
				"restore source %s/%s is the epoch's unproved baseline while newer proved backup %s/%s exists",
				source.BackupVolume, source.BackupName, latest.Volume, latest.Backup)
			result.Details = append(result.Details, "the claim was restored from an older backup than the audit proved exists")
			return result, nil
		}
		result.Reason = fmt.Sprintf(
			"restore source %s/%s is the epoch's baseline: adopted at first boot, never proved newer than it",
			source.BackupVolume, source.BackupName)
		return result, nil
	case !matched:
		result.Outcome = ledger.OutcomeInconclusive
		result.Reason = fmt.Sprintf(
			"restore source %s/%s matches no association the audit proved, so its freshness cannot be shown",
			source.BackupVolume, source.BackupName)
		if latest := current.LatestFor(source.BackupVolume); latest != nil {
			result.Details = append(result.Details,
				fmt.Sprintf("newest proved backup of that volume is %s/%s", latest.Volume, latest.Backup))
		}
		return result, nil
	}

	latest := current.LatestFor(source.BackupVolume)
	if latest != nil && (latest.Volume != association.Volume || latest.Backup != association.Backup) {
		result.Outcome = ledger.OutcomeFail
		result.Reason = fmt.Sprintf(
			"restore source %s/%s is older than the newest proved backup %s/%s",
			association.Volume, association.Backup, latest.Volume, latest.Backup)
		return result, nil
	}
	result.Matched = association

	contradiction, err := checkBackupObject(ctx, reader, current, association)
	switch {
	case err != nil:
		result.Outcome = ledger.OutcomeInconclusive
		result.Reason = fmt.Sprintf("cannot re-read backup %s: %v", association.Backup, err)
		return result, nil
	case contradiction != "":
		result.Outcome = ledger.OutcomeFail
		result.Reason = contradiction
		return result, nil
	}

	result.Outcome = ledger.OutcomePass
	result.Reason = fmt.Sprintf("restore source %s/%s is the newest backup the audit proved was created",
		association.Volume, association.Backup)
	return result, nil
}

// checkBackupObject re-reads the backup the ledger matched. A backup that was
// cleaned up is fine -- the recorded association is the evidence -- but one
// that is still present and disagrees is a contradiction.
func checkBackupObject(
	ctx context.Context, reader Reader, current *ledger.Ledger, association *ledger.Association,
) (string, error) {
	if current.LonghornNamespace == "" {
		return "", nil
	}
	path := kube.LonghornBackupsAPIPath(current.LonghornNamespace) + "/" + association.Backup
	var backup kube.LonghornBackup
	found, err := reader.Get(ctx, path, &backup)
	if err != nil && !errors.Is(err, kube.ErrNotFound) {
		return "", err
	}
	if !found {
		return "", nil
	}
	switch {
	case backup.Status.State != kube.BackupStateCompleted:
		return fmt.Sprintf("backup %s is recorded Completed but now reports %q",
			association.Backup, backup.Status.State), nil
	case backup.Status.VolumeName != association.Volume:
		return fmt.Sprintf("backup %s covers volume %s, not %s",
			association.Backup, backup.Status.VolumeName, association.Volume), nil
	case backup.Status.SnapshotName != association.Snapshot:
		return fmt.Sprintf("backup %s covers snapshot %s, not %s",
			association.Backup, backup.Status.SnapshotName, association.Snapshot), nil
	}
	return "", nil
}

func sourceNotes(source *Source) []string {
	notes := []string{
		fmt.Sprintf("claim %s/%s (uid %s) is bound to volume %s", source.Namespace, source.PVCName, source.PVCUID, source.VolumeName),
		fmt.Sprintf("dataSource %s/%s -> VolumeSnapshot %s", source.DataSourceKind, source.DataSourceName, source.SnapshotName),
		fmt.Sprintf("VolumeSnapshot %s -> VolumeSnapshotContent %s", source.SnapshotName, source.ContentName),
		fmt.Sprintf("snapshotHandle %s (driver %s)", source.Handle, source.ContentDriver),
	}
	return append(notes, source.Notes...)
}

func problemf(outcome, format string, args ...any) *Problem {
	return &Problem{Outcome: outcome, Reason: fmt.Sprintf(format, args...)}
}
