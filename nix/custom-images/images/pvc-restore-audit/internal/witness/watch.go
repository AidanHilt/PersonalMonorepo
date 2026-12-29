package witness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"sort"
	"strings"
	"time"

	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/chain"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/kube"
	"github.com/AidanHilt/PersonalMonorepo/nix/custom-images/images/pvc-restore-audit/internal/ledger"
)

// watch is the steady state: take a checkpoint, watch snapshots from its
// resourceVersion, and associate a completed backup with every snapshot that
// was provably created after the checkpoint.
func (r *Runner) watch(ctx context.Context) error {
	for {
		if ctx.Err() != nil {
			r.logger.Info("shutdown", "note", "context cancelled")
			return nil
		}
		if r.state.Checkpoint == nil || r.state.Checkpoint.Volume != r.state.Volume {
			if err := r.takeCheckpoint(ctx); err != nil {
				return err
			}
		}

		lastRV, err := r.watchSnapshots(ctx)
		if ctx.Err() != nil {
			r.logger.Info("shutdown", "note", "context cancelled")
			return nil
		}
		if err == nil || errors.Is(err, io.EOF) {
			// The stream ended at its server timeout: resume from the last
			// resourceVersion seen. An API server replays every change after
			// that version, so nothing is skipped and no snapshot is wrongly
			// treated as ambiguous.
			r.state.Checkpoint.ResourceVersion = lastRV
			continue
		}
		r.logger.Warn("watch", "note",
			"watch was interrupted; re-listing and treating snapshots unseen by the watch as ambiguous",
			"resource_version", lastRV, "error", err.Error())
		if err := r.refreshAfterGap(ctx); err != nil {
			return err
		}
	}
}

// watchSnapshots streams snapshot events until the stream ends. It returns the
// last resourceVersion seen and a nil error for a clean end.
func (r *Runner) watchSnapshots(ctx context.Context) (string, error) {
	lastRV := r.state.Checkpoint.ResourceVersion
	body, err := r.api.Watch(ctx, kube.LonghornSnapshotsAPIPath(r.state.LonghornNamespace),
		lastRV, r.watchTimeout)
	if err != nil {
		return lastRV, err
	}
	defer func() { _ = body.Close() }()

	events := make(chan kube.WatchEvent)
	errs := make(chan error, 1)
	go decodeWatch(ctx, body, events, errs)

	ticker := time.NewTicker(r.tick)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return lastRV, nil
		case err := <-errs:
			return lastRV, err
		case <-ticker.C:
			if err := r.assessBackups(ctx); err != nil {
				return lastRV, err
			}
			if err := r.expireMissingCandidates(ctx); err != nil {
				return lastRV, err
			}
		case event := <-events:
			if rv := resourceVersionOf(event.Object); rv != "" {
				lastRV = rv
			}
			if err := r.handleEvent(ctx, event); err != nil {
				if isExpired(err) {
					return lastRV, err
				}
				return lastRV, err
			}
		}
	}
}

// resourceVersionOf reads an event object's resourceVersion.
func resourceVersionOf(raw json.RawMessage) string {
	var object struct {
		Metadata kube.ObjectMeta `json:"metadata"`
	}
	if err := json.Unmarshal(raw, &object); err != nil {
		return ""
	}
	return object.Metadata.ResourceVersion
}

// decodeWatch turns the JSON stream into events. A stream error is reported
// once and ends the goroutine.
func decodeWatch(ctx context.Context, body io.Reader, events chan<- kube.WatchEvent, errs chan<- error) {
	decoder := json.NewDecoder(body)
	for {
		var event kube.WatchEvent
		if err := decoder.Decode(&event); err != nil {
			select {
			case errs <- err:
			case <-ctx.Done():
			}
			return
		}
		select {
		case events <- event:
		case <-ctx.Done():
			return
		}
	}
}

// handleEvent applies one watch event.
func (r *Runner) handleEvent(ctx context.Context, event kube.WatchEvent) error {
	switch event.Type {
	case "BOOKMARK":
		return nil
	case "ERROR":
		var status struct {
			Code    int    `json:"code"`
			Reason  string `json:"reason"`
			Message string `json:"message"`
		}
		if err := json.Unmarshal(event.Object, &status); err != nil {
			return fmt.Errorf("witness: decode error event: %w", err)
		}
		if status.Code == 410 || status.Reason == "Expired" {
			return fmt.Errorf("%w: %s", kube.ErrExpired, status.Message)
		}
		return fmt.Errorf("witness: watch error %d %s: %s", status.Code, status.Reason, status.Message)
	case "ADDED":
		snapshot, err := decodeSnapshot(event.Object)
		if err != nil {
			return err
		}
		return r.observeSnapshot(ctx, snapshot)
	case "DELETED":
		snapshot, err := decodeSnapshot(event.Object)
		if err != nil {
			return err
		}
		return r.retireSnapshot(ctx, snapshot)
	default:
		// MODIFIED and anything else: a candidate becomes associable once its
		// backup completes, which the backup list finds.
		return nil
	}
}

func decodeSnapshot(raw json.RawMessage) (*kube.LonghornSnapshot, error) {
	var snapshot kube.LonghornSnapshot
	if err := json.Unmarshal(raw, &snapshot); err != nil {
		return nil, fmt.Errorf("witness: decode snapshot event: %w", err)
	}
	return &snapshot, nil
}

// observeSnapshot records a snapshot that was created after the checkpoint.
func (r *Runner) observeSnapshot(ctx context.Context, snapshot *kube.LonghornSnapshot) error {
	if !r.mayBeCandidate(snapshot) {
		return nil
	}
	candidate := ledger.Candidate{
		Snapshot:    snapshot.Metadata.Name,
		SnapshotUID: snapshot.Metadata.UID,
		State:       ledger.CandidatePending,
	}
	record, err := r.log.Append(chain.KindCandidate, r.state.Epoch, &r.state.PVC, candidate)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.log, record.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	r.logger.Info("candidate", "snapshot", snapshot.Metadata.Name, "volume", snapshot.Spec.Volume,
		"ready", snapshot.Status.ReadyToUse, "seq", record.Seq)
	return r.assessBackups(ctx)
}

// retireSnapshot handles a snapshot object that is being removed. A backup that
// completed before the object went away is still associable; anything else can
// never be proved.
func (r *Runner) retireSnapshot(ctx context.Context, snapshot *kube.LonghornSnapshot) error {
	if !r.hasPendingCandidate(snapshot.Metadata.Name) {
		return nil
	}
	if err := r.assessBackups(ctx); err != nil {
		return err
	}
	for _, candidate := range r.state.Candidates {
		if candidate.Snapshot == snapshot.Metadata.Name {
			if candidate.State == ledger.CandidateAssociated {
				return nil
			}
		}
	}
	return r.expire(ctx, snapshot.Metadata.Name, "snapshot was deleted before a completed backup was observed")
}

func (r *Runner) hasPendingCandidate(name string) bool {
	for _, candidate := range r.state.Candidates {
		if candidate.Snapshot == name && candidate.State == ledger.CandidatePending {
			return true
		}
	}
	return false
}

func (r *Runner) hasPendingCandidates() bool {
	for _, candidate := range r.state.Candidates {
		if candidate.State == ledger.CandidatePending {
			return true
		}
	}
	return false
}

// mayBeCandidate reports whether a watched snapshot can count as ordering
// proof: same volume, taken by the snapshot step of a recurring job, and not
// present in the checkpoint or a gap.
func (r *Runner) mayBeCandidate(snapshot *kube.LonghornSnapshot) bool {
	if snapshot.Spec.Volume != r.state.Volume || !snapshot.Spec.CreateSnapshot {
		return false
	}
	if r.state.Checkpoint != nil && r.state.Checkpoint.Contains(snapshot.Metadata.Name) {
		return false
	}
	if job := snapshotJob(snapshot); job != "" && job != r.state.RecurringJob {
		return false
	}
	for _, candidate := range r.state.Candidates {
		if candidate.Snapshot == snapshot.Metadata.Name {
			return false
		}
	}
	return true
}

// snapshotJob reads the recurring job a snapshot names, when it names one.
//
// Which label Longhorn puts on a Snapshot CR varies by version, so this is
// deliberately permissive: a job name found anywhere is enforced, and its
// absence is not proof against the snapshot. The backup's own recurring-job
// label is what pins the association to the job.
func snapshotJob(snapshot *kube.LonghornSnapshot) string {
	for _, labels := range []map[string]string{
		snapshot.Status.Labels, snapshot.Metadata.Labels, snapshot.Spec.Labels,
	} {
		if job := jobFromLabels(labels); job != "" {
			return job
		}
	}
	return ""
}

// jobFromLabels finds a recurring job name in Longhorn's label conventions:
// either an explicit RecurringJob key or the per-job enablement label.
func jobFromLabels(labels map[string]string) string {
	for key, value := range labels {
		if key == "RecurringJob" && value != "" {
			return value
		}
		const prefix = "recurring-job.longhorn.io/"
		if name, ok := strings.CutPrefix(key, prefix); ok && value == "enabled" && name != "" {
			return name
		}
	}
	return ""
}

// backupJob is the recurring job a backup reports, if any.
func backupJob(backup *kube.LonghornBackup) string {
	if job := jobFromLabels(backup.Status.Labels); job != "" {
		return job
	}
	return jobFromLabels(backup.Metadata.Labels)
}

// assessBackups associates every pending candidate that has a completed backup
// naming its exact volume and snapshot.
func (r *Runner) assessBackups(ctx context.Context) error {
	if !r.hasPendingCandidates() {
		return nil
	}

	var backups kube.List[kube.LonghornBackup]
	if err := r.api.List(ctx, kube.LonghornBackupsAPIPath(r.state.LonghornNamespace),
		url.Values{}, &backups); err != nil {
		return fmt.Errorf("witness: list backups: %w", err)
	}

	for _, candidate := range append([]ledger.Candidate(nil), r.state.Candidates...) {
		if candidate.State != ledger.CandidatePending {
			continue
		}
		backup, ok := matchBackup(backups.Items, r.state.Volume, candidate.Snapshot, r.state.RecurringJob)
		if !ok {
			continue
		}
		association := ledger.Association{
			Snapshot: candidate.Snapshot,
			Backup:   backup.Metadata.Name,
			Volume:   backup.Status.VolumeName,
			State:    backup.Status.State,
			Epoch:    r.state.Epoch,
		}
		record, err := r.log.Append(chain.KindAssociation, r.state.Epoch, &r.state.PVC, association)
		if err != nil {
			return err
		}
		state, err := ledger.Replay(r.log, record.Seq)
		if err != nil {
			return err
		}
		// Persist before reporting: the report is only worth printing once the
		// association is durable.
		if err := r.persist(state); err != nil {
			return err
		}
		r.logger.Info("association", "snapshot", candidate.Snapshot, "backup", backup.Metadata.Name,
			"volume", backup.Status.VolumeName, "state", backup.Status.State,
			"job", backupJob(backup), "seq", record.Seq)
	}
	return nil
}

// matchBackup finds the completed backup for one snapshot. A backup that names
// a different recurring job is not ours; a backup with no job label is accepted
// because its volume and snapshot identity already pin it, and the observed job
// is logged. When several completed backups name the same snapshot, the lowest
// name wins so the pick does not depend on the API server's list order.
func matchBackup(
	backups []kube.LonghornBackup, volume, snapshot, job string,
) (*kube.LonghornBackup, bool) {
	var matches []*kube.LonghornBackup
	for i := range backups {
		backup := &backups[i]
		if backup.Status.State != kube.BackupStateCompleted {
			continue
		}
		if backup.Status.VolumeName != volume || backup.Status.SnapshotName != snapshot {
			continue
		}
		if observed := backupJob(backup); observed != "" && observed != job {
			continue
		}
		matches = append(matches, backup)
	}
	if len(matches) == 0 {
		return nil, false
	}
	sort.SliceStable(matches, func(i, j int) bool {
		return matches[i].Metadata.Name < matches[j].Metadata.Name
	})
	return matches[0], true
}

// expireMissingCandidates expires pending candidates whose snapshot no longer
// exists and which have no completed backup, which is what a retained-snapshot
// cleanup or a lost watch window leaves behind.
func (r *Runner) expireMissingCandidates(ctx context.Context) error {
	if !r.hasPendingCandidates() {
		return nil
	}
	if err := r.assessBackups(ctx); err != nil {
		return err
	}
	names, _, _, err := r.listSnapshots(ctx)
	if err != nil {
		return err
	}
	for _, candidate := range append([]ledger.Candidate(nil), r.state.Candidates...) {
		if candidate.State != ledger.CandidatePending {
			continue
		}
		if _, ok := names[candidate.Snapshot]; ok {
			continue
		}
		if err := r.expire(ctx, candidate.Snapshot, "snapshot is no longer present and no completed backup named it"); err != nil {
			return err
		}
	}
	return nil
}

// expire records that a candidate can never be associated.
func (r *Runner) expire(ctx context.Context, snapshot, reason string) error {
	expired := ledger.Candidate{Snapshot: snapshot, State: ledger.CandidateExpired, Reason: reason}
	for _, candidate := range r.state.Candidates {
		if candidate.Snapshot == snapshot {
			expired.SnapshotUID = candidate.SnapshotUID
		}
	}
	record, err := r.log.Append(chain.KindAssociationExpired, r.state.Epoch, &r.state.PVC, expired)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.log, record.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	r.logger.Info("candidate expired", "snapshot", snapshot, "reason", reason, "seq", record.Seq)
	return nil
}

// takeCheckpoint records the snapshot list of the audited volume and the
// resourceVersion a watch resumes from. Nothing listed here can ever become a
// candidate: a list says nothing about when an entry was created.
func (r *Runner) takeCheckpoint(ctx context.Context) error {
	names, ready, resourceVersion, err := r.listSnapshots(ctx)
	if err != nil {
		return err
	}
	checkpoint := &ledger.Checkpoint{
		Volume:          r.state.Volume,
		ResourceVersion: resourceVersion,
		Snapshots:       snapshotNames(names),
		ReadySnapshots:  ready,
	}
	if r.state.Checkpoint != nil {
		checkpoint.GapSnapshots = r.state.Checkpoint.GapSnapshots
	}
	record, err := r.log.Append(chain.KindCheckpoint, r.state.Epoch, &r.state.PVC, checkpoint)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.log, record.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	r.logger.Info("checkpoint", "volume", state.Volume, "resource_version", checkpoint.ResourceVersion,
		"snapshots", len(checkpoint.Snapshots), "ready_recurring", len(checkpoint.ReadySnapshots),
		"seq", record.Seq)
	return nil
}

// refreshAfterGap re-lists after an interrupted watch. Every snapshot that
// appeared while the watch was not running is recorded as ambiguous: the audit
// cannot prove it was created after the checkpoint, so it can never be evidence
// of a newer backup.
func (r *Runner) refreshAfterGap(ctx context.Context) error {
	names, ready, resourceVersion, err := r.listSnapshots(ctx)
	if err != nil {
		return err
	}

	known := map[string]struct{}{}
	var carriedGaps []string
	if r.state.Checkpoint != nil {
		for _, name := range r.state.Checkpoint.Snapshots {
			known[name] = struct{}{}
		}
		for _, name := range r.state.Checkpoint.GapSnapshots {
			known[name] = struct{}{}
		}
		carriedGaps = r.state.Checkpoint.GapSnapshots
	}
	for _, candidate := range r.state.Candidates {
		known[candidate.Snapshot] = struct{}{}
	}
	for _, association := range r.state.Associations {
		known[association.Snapshot] = struct{}{}
	}

	var gapNames []string
	for name := range names {
		if _, ok := known[name]; !ok {
			gapNames = append(gapNames, name)
		}
	}
	sort.Strings(gapNames)

	if err := r.assessBackups(ctx); err != nil {
		return err
	}
	for _, candidate := range append([]ledger.Candidate(nil), r.state.Candidates...) {
		if candidate.State != ledger.CandidatePending {
			continue
		}
		if _, ok := names[candidate.Snapshot]; !ok {
			if err := r.expire(ctx, candidate.Snapshot,
				"snapshot disappeared across a watch interruption"); err != nil {
				return err
			}
		}
	}

	if len(gapNames) > 0 {
		gap := struct {
			ResourceVersion string   `json:"resourceVersion"`
			Snapshots       []string `json:"snapshots"`
		}{ResourceVersion: resourceVersion, Snapshots: gapNames}
		if _, err := r.log.Append(chain.KindGap, r.state.Epoch, &r.state.PVC, gap); err != nil {
			return err
		}
		r.logger.Warn("gap", "snapshots", gapNames, "resource_version", resourceVersion,
			"note", "these snapshots cannot be used as ordering proof")
	}

	checkpoint := &ledger.Checkpoint{
		Volume:          r.state.Volume,
		ResourceVersion: resourceVersion,
		Snapshots:       snapshotNames(names),
		ReadySnapshots:  ready,
		GapSnapshots:    ledger.MergeSnapshotNames(carriedGaps, gapNames),
	}
	record, err := r.log.Append(chain.KindCheckpoint, r.state.Epoch, &r.state.PVC, checkpoint)
	if err != nil {
		return err
	}
	state, err := ledger.Replay(r.log, record.Seq)
	if err != nil {
		return err
	}
	if err := r.persist(state); err != nil {
		return err
	}
	r.logger.Info("checkpoint", "volume", state.Volume, "resource_version", checkpoint.ResourceVersion,
		"snapshots", len(checkpoint.Snapshots), "ambiguous", len(checkpoint.GapSnapshots),
		"seq", record.Seq)
	return nil
}

// listSnapshots returns the snapshots of the audited volume keyed by name, the
// ready ones a recurring job created, and the list's resourceVersion.
func (r *Runner) listSnapshots(
	ctx context.Context,
) (map[string]kube.LonghornSnapshot, []string, string, error) {
	var listed kube.List[kube.LonghornSnapshot]
	if err := r.api.List(ctx, kube.LonghornSnapshotsAPIPath(r.state.LonghornNamespace),
		url.Values{}, &listed); err != nil {
		return nil, nil, "", fmt.Errorf("witness: list snapshots: %w", err)
	}
	if listed.Metadata.ResourceVersion == "" {
		return nil, nil, "", errors.New("witness: snapshot list carries no resourceVersion, so no watch can be ordered from it")
	}
	names := make(map[string]kube.LonghornSnapshot, len(listed.Items))
	var ready []string
	for _, snapshot := range listed.Items {
		if snapshot.Spec.Volume != r.state.Volume {
			continue
		}
		names[snapshot.Metadata.Name] = snapshot
		if !snapshot.Spec.CreateSnapshot || !snapshot.Status.ReadyToUse {
			continue
		}
		if job := snapshotJob(&snapshot); job != "" && job != r.state.RecurringJob {
			continue
		}
		ready = append(ready, snapshot.Metadata.Name)
	}
	sort.Strings(ready)
	return names, ready, listed.Metadata.ResourceVersion, nil
}

func snapshotNames(names map[string]kube.LonghornSnapshot) []string {
	out := make([]string, 0, len(names))
	for name := range names {
		out = append(out, name)
	}
	sort.Strings(out)
	return out
}

// isExpired reports an expired resourceVersion, which the watch loop turns into
// an ordering gap rather than a fresh start.
func isExpired(err error) bool {
	return errors.Is(err, kube.ErrExpired)
}
