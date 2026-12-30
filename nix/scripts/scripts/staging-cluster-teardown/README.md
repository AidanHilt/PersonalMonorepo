# staging-cluster-teardown

Stops the single-node RKE2 cluster that `nix/mono-flake`'s `staging-rke2` module
carries on `big-boi-desktop` and deletes `/var/lib/rancher/rke2` and
`/var/lib/longhorn`. Every Longhorn volume and every PVC's data on that cluster
goes with them; only what
`kubernetes/argocd/configuration-data/staging-cluster/` declares comes back on
the next `staging-cluster-setup`.

`staging-cluster-teardown --help` is the reference for the flags. This file is
the contract: what the status check, the identity check and the backup gate in
front of the teardown prove, what they refuse, and what they deliberately do not
do.

The gate is the default and runs every time. `--skip-backup` is the one way past
it, and only by asking for it: it skips the backup, the restore index, the
snapshot pair and the audit ledger, never the status check or the identity
check, and it never turns a failed gate into a skip. See "Skipping the gate".

## Already torn down: the status check

The first thing asked of the host, over the same ssh command the helper runs
through, is `staging-rke2-helper status`. It is read-only: it reports the service's
own state, any process still running out of `/var/lib/rancher/rke2`, and whether
`/var/lib/rancher/rke2` and `/var/lib/longhorn` exist. It stops no service, kills no
process and touches no directory. Its answer is exactly five `key=value` lines, in
this order:

```
service=<what systemctl is-active reports, or unknown>
processes=<count, or unreadable>
data-dir-rke2=<present|absent|unreadable>
data-dir-longhorn=<present|absent|unreadable>
state=<absent|present|incomplete>
```

Only a server that is not up (`inactive` or `failed`), no leftover rke2 process, and
neither directory present is `absent`. Everything else is either `present` (the
server is `active`, `reloading`, `activating` or `deactivating`) or `incomplete`.

The run then does one of three things:

- **Nothing left → success.** On `state=absent` the run prints that the cluster is
already torn down and exits 0 without asking for a kubeconfig or running the backup
gate: there is nothing to back up and nothing to delete. The facts are checked again
here, so a report that says `state=absent` while one of them disagrees is refused
rather than believed.
- **The server is up → the identity check, then the gate.** Leftover rke2 processes
never make a running cluster look gone, and a running cluster still goes through the
identity check and the teardown described below. The backup gate runs after the
identity check unless `--skip-backup` was asked for, which skips the gate and nothing
before or around it (see "Skipping the gate").
- **Anything else → refuse.** A stopped server with either data directory still there
is a half-finished teardown: the run ends non-zero with nothing stopped and nothing
deleted, and the report names the directory that is left. So does an unreadable
answer: a state systemd could not report, a `pgrep` that failed instead of finding
nothing, a path behind a directory this caller cannot search, output that is not
the five lines above, or a helper that answers `unknown subcommand: status` because
it was installed before the subcommand existed.

Nothing about this check can make the teardown more destructive: it either skips a
teardown that has nothing to do, or hands over to the same gate as before, which
still refuses on everything it refused before.

## Identity: the context and `--target` are one machine

The gate destroys a cluster only after proving it is the one on `--target`, and it
settles that on what the machine says about itself rather than on how a kubeconfig
happens to spell its API server. The host is asked, over the same ssh command the
helper runs through, for two things:

- the names it answers to: `/proc/sys/kernel/hostname`, `hostname` and
  `hostname -f`;
- every global address it holds: `ip -o addr show scope global`.

The context's API server host is that machine when it is exactly one of those names,
or an IP literal among those addresses. The cluster then has to agree from its own
end: its single node has to name itself with one of those names (`metadata.name` or
its `Hostname` address) and report at least one address the host holds
(`InternalIP`/`ExternalIP`). Names are compared exactly, lowercased with one trailing
root label folded, so `big-boi-desktop` and `big-boi-desktop.lan` are the same machine
only when the host reports both; a name is never shortened, extended or resolved into
another one to make a pair match.

What that covers, and what it does not:

- An ssh config alias, a `ProxyJump` and a search domain are all fine on `--target`:
  the question is asked of whatever machine ssh reaches, so the string `--target`
  carries is never compared with anything.
- `--target aidan@<address>` works alongside a kubeconfig naming the machine by an
  address too; the module puts the host's addresses on the API server certificate
  for exactly that. A name on one side and an address on the other is *not* covered:
  nothing here resolves, so neither side can be turned into the other.
- DNS is never consulted, so a stale record or a split-horizon view cannot make two
  machines look like one — and a name the host does not answer to is refused even
  when a resolver here would map it to the right machine.
- A host that reports no hostname or no global address, and a cluster whose node
  reports no address of its own, are refused as unproven rather than accepted. The
  remedy on the host side is to fix its networking; on the cluster side, to address
  it by the spelling the host itself uses.
- This proves *which machine*, not that the kubeconfig is fresh: a stale credential
  is caught by the API server not answering, further down the gate.

## The backup gate

Before anything is stopped, the gate runs every `RecurringJob` an enrolled
volume is attached to, once, on demand, and requires the backups that run
produced to hold up three ways at once:

1. **The backup itself.** The `Backup` CR that run produced reaches
   `Completed`, and its own status names the volume, the snapshot Longhorn took
   and the job Longhorn attributes the backup to.
2. **The environment's durable restore index.** `restore-index-<environment>.json`
   in the backup target carries a record for that claim, at that claim's uid, at
   that volume generation, holding that backup name at that backupstore
   creation time.
3. **The prepared wrapper pair.** Exactly one `VolumeSnapshot` and one
   `VolumeSnapshotContent` carry the reconciler's environment/claim/backup
   labels, are bound to each other, both report `readyToUse`, and the content
   names `bak://<volume>/<backup>` under `driver.longhorn.io` with
   `deletionPolicy: Retain`.

For the claim `pvc-restore-audit` watches, a fourth fact is required: the
audit's ledger, on `/var/lib/staging-restore-audit` on the host (which a
teardown does not delete), must carry the association it witnessed between that
exact snapshot and that exact backup, under the job it enforces. The audit is
never stopped, restarted or scaled by this script.

Any failure, unreadable or ambiguous answer, identity drift or expiry of the
gate's single 30-minute budget ends the run with **nothing stopped and nothing
deleted**. The only way past the gate is `--skip-backup`, which has to be asked
for and is never reached from a failure; see "Skipping the gate".

An index read that returns a document which is not JSON is not an answer. The
reconciler rewrites `restore-index-<environment>.json` as it records backups, so a
single read can catch a partial write, and the same object can read back valid a
moment later. Such a read is retried, with one warning in the log, until the same
30-minute deadline; a read still unparseable at the deadline ends the gate exactly
like any other missing proof. The retry covers the document being unparseable, and
nothing else: a document that parses but disagrees with this environment or with
this backup is reported and refused at once, because no later reconciler tick turns
it into a record of this backup. An unparseable read is never taken as fresh, as
current or as evidence.

## Skipping the gate: `--skip-backup`

`--skip-backup` is an explicit, deliberate acceptance of data loss, for staging
data that is disposable. It changes what is proven, not what is checked first:

- **The status check and the identity check still run.** A host reporting a
  half-finished teardown is refused, and so is a context whose API server or
  node is not the machine `--target` names. `--skip-backup` skips no part of
  either.
- **The gate does not run at all.** No `RecurringJob` is run, no `Job` is
  cloned, no `Backup` CR is read, and the restore index, the prepared wrapper
  pair and the `pvc-restore-audit` ledger are never read. Nothing in this mode
  records a volume as restorable, so no claim on the next cluster can be
  restored from what this run left behind.
- **The teardown then proceeds as usual**: the helper's `stop`, then `teardown`,
  deleting `/var/lib/rancher/rke2` and `/var/lib/longhorn`.
- **Every PVC's data goes**, including every claim an enabled Longhorn backup
  job protects — the flag takes the volume out before that job's next tick and
  does not take one on demand. The run warns about this before it stops
  anything, and its summary says no backup was taken and no restore readiness
  was verified.
- **It is a bare token, and only a bare token.** The flag takes no value: any
  `--skip-backup=<value>` spelling, `=false` included, is refused with a
  non-zero exit before the host or the cluster is contacted. A value can only
  be misread as consent to destroying data, so no spelling of one is accepted
  and no `=false` is honoured as "do not skip".
- **It is never a fallback.** A gate that fails is a refusal: nothing is
  stopped, and the run says so. Reaching the destructive path without a
  verified backup takes this flag on the command line, never a failed backup.

A cluster the status check reports already gone is still a successful no-op with
the flag set: there is nothing to back up and nothing to delete either way.

## What "enrolled" means

Longhorn selects volumes, not claims, so coverage is read from the Longhorn
`Volume` CR the claim's PV is bound to:

- `recurring-job-group.longhorn.io/<group>: enabled` attaches every job in that
  group whose `spec.task` is `backup` and whose `spec.enabled` is not false;
- `recurring-job.longhorn.io/<job-name>: enabled` attaches that one job, which
  must exist, be `task: backup`, and be enabled;
- `recurring-job.longhorn.io/source` is the claim-to-volume sync marker, not a
  job name, and is never read as one.

`recurring-job-group.longhorn.io/default` is not an assignment: Longhorn gives
that group to every volume carrying no recurring-job label at all, and this
repository puts no backup job in it. A volume whose only backup label is that one
is reported as not enrolled, exactly like a volume carrying no label; a volume
carrying it *and* an explicit assignment is judged on the explicit one alone, with
the automatic group named in the report. The `default` entry never adds a job,
never hides one and never turns an opt-out back into enrollment.

The gate refuses rather than skipping when:

- an enabled backup job lists `default` in `spec.groups`: it would back up every
  volume nothing labelled, so "not enrolled" could not be established for any of
  them;
- an enabled backup job's `spec.name` does not equal its `metadata.name`
  (Longhorn rejects such a job, so its group silently backs nothing up);
- a group label points at a group with no enabled `task: backup` job, or a
  pinned job does not exist, is disabled, or is not a backup job;
- one volume resolves to more than one backup job: an on-demand backup cannot
  be attributed to exactly one of them, so the operator has to pick;
- a bound claim's PV or its Longhorn volume cannot be read.

Explicit opt-outs are respected and reported, not treated as failures: a volume
with no recurring-job label beyond the automatic `default` group, or whose every
explicit recurring-job label is disabled, is named in the output with the statement
that its data is deleted with the teardown and nothing brings it back.
`miura.io/auto-enroll: "false"` is an admission-time opt-out of automatic
enrolment; a volume a human labelled anyway still gets backed up, which is what
Longhorn itself decides.

Longhorn volumes that carry an explicit backup label but are behind no bound claim
are reported and not gated: no claim will ask for them back under a name, and only
their newest completed backup could ever come back. A volume carrying only the
automatic `default` group is not labelled for backup and is not reported.

## How the on-demand backup is taken

Longhorn 1.8 has no "run this `RecurringJob` now" field, and this gate does not
forge one: it never writes a `Snapshot` or a `Backup` CR, and it never writes the
`RecurringJob` label either. Longhorn renders each `RecurringJob` into one
`CronJob` named after it, whose `jobTemplate` is the run a scheduled tick
starts, so the gate takes the same run by cloning that template with
`kubectl create job --from=cronjob/<cronjob>`, labels the Job as its own, and
reads the Job back to prove it is that template's run: the clone must carry the
controller owner reference `kubectl` puts on it — that `CronJob`'s `batch/v1`
apiVersion, name and uid — and its `spec` must be the template's, once the API
server's own defaulting is accounted for. Image, arguments, `parameters` and
retention are therefore the job's, not this script's guesses, and the
`RecurringJob` label a resulting backup carries is Longhorn's own attribution of
that run to that job — the one label both the restore path and the audit read.

Finding the `CronJob` is the gate's own decision, and it refuses rather than
guesses: a `CronJob` owned by the `RecurringJob` is that job's, and one that
records no owner is that job's when it carries the name Longhorn gives it.
Exactly one candidate is required; none means the enabled job has no runnable
form, and two mean no template can be named.

A `CronJob`'s run selects volumes itself, so one run covers every claim of that
job at once and the backup plane serves those uploads one at a time. Each
volume is then proved on its own backup: exactly one backup of it that the
pre-run read did not hold, `Completed`, created after the run began, naming its
volume, a snapshot, a backupstore name and that job's own label. A successful
`Job` is never evidence by itself, and an older backup never satisfies it.

The gate refuses when:

- the `RecurringJob` has no `CronJob`, has more than one claiming it, or that
  `CronJob` carries no `jobTemplate`;
- the created `Job` does not carry exactly the controller owner reference a
  `--from` clone gets — that `CronJob`'s `batch/v1` apiVersion, name and uid — or
  carries no owner, a foreign one, or more than one: it is then not this run's
  Job, and its backups prove nothing about the job;
- the created `Job` carries `manualSelector: true`, so its pod selector is
  declared rather than generated from its own identity, or its `jobTemplate`
  declares that `selector` or the generated pod-template labels itself: the Job's
  copy of those fields is then the server's, not the template's, and what the run
  executes cannot be compared with the template at all;
- the `Job`'s `spec` is not that `jobTemplate`'s once the API server's own
  defaulting is taken into account. The gate fills the defaults the server
  applies — the job-level ones (including `manualSelector: false`), and the pod
  and container ones — on both sides before comparing them, so normal
  defaulting is never drift. The identity the server stamps on a Job is not
  filled in but checked: its `selector` has to be the `controller-uid` label of
  this Job's own uid, in whichever spelling that server writes it, and nothing
  else, and the `controller-uid` and `job-name` labels on its pod template have
  to name this Job's own name and uid. Both are dropped from both sides only
  once they agree, so a selector or label naming anything else is refused rather
  than read as generated. Anything else that differs is drift: a changed image,
  argument, `parameters` or retention, a field only the Job carries that is not
  one of those defaults, or a missing field of the template, all end the gate.
  The report names the field and both values, so a default a newer API server
  adds is a one-line addition to that list rather than a reason to weaken the
  check;
- the volume is not `attached` — it never attaches a volume or touches a
  workload, so a claim whose consumer is down has to be brought up (or backed up
  by hand) first;
- a backup of that volume is already running, two backups of it become new
  during the run, or the one new backup carries another volume, another job's
  label, no snapshot, or was created before the run began: the result could no
  longer be pinned on this run;
- any *other* Job of that `CronJob` is active or was created at or after this run
  began. `concurrencyPolicy` governs only the Jobs a `CronJob` creates itself,
  so a scheduled tick is not held back by the gate's own Job running, and two
  runs of one job over one volume are indistinguishable afterwards. The gate's
  own Job is excluded from that check by name, because it carries the same owner
  reference such a tick's Job does;
- the `Job` fails, or the new `Backup` CR ends `Error`/`Failed`, disappears, or
  stops being `Completed` before the teardown starts.

## Timing, retention and what a pass does not mean

- **Live, not application-consistent.** Every application keeps running while
  the backup is taken, so a pass means a copy of each protected volume's current
  contents reached the backup target. A database backup that has to be
  crash-consistent is not what this proves; quiescing a workload is a decision
  for the workload's owner and is out of scope here.
- **One budget.** The 30 minutes cover selection, snapshot, upload, the
  reconciler's next tick, the index record and the ledger write. A large volume,
  a slow backup plane or a reconciler that never ticks ends the gate rather than
  waiting longer, and an unparseable index read is read again inside that same
  budget rather than extending it.
- **Retention is untouched.** The gate never changes a `RecurringJob`'s
  `retain`, `cron` or `parameters`, and the `Job` it clones carries the job's own
  `parameters` unchanged. The run adds one backup per volume, which counts
  against the same per-volume ceiling the job enforces, so the job's next tick
  may prune the oldest one — and the backup this run took is the newest, never
  the one pruned. Staging's `frequent` group keeps 2, `standard` keeps 3
  (`kubernetes/argocd/configuration-data/staging-cluster/master-stack.yaml`).
- **The backup is whatever the job takes.** An incremental run stays
  incremental and a full one stays full, because the run is the job's own
  template: the gate writes no `parameters` and has no opinion about them.
  Whatever a scheduled tick would upload, this one uploads.
- **The reconciler has to be running.** `restore-csi-config` must exist with
  `RESTORE_CSI_ENABLED=true` and the CSI credential Secret must be readable:
  without an index and a prepared pair nothing on the next cluster can restore
  these claims, so the gate refuses instead of accepting a backup nobody
  records. A cluster that has not opted into CSI reconciliation cannot be torn
  down by this script.

## Prerequisites

Everything below is needed by a default run. `--skip-backup` removes the backup
stack, the reconciler and the `CronJob` requirements with the gate, and keeps the
rest: `kubectl`, `jq`, ssh, the identified context and its single node, the host's
identity answer, and a helper carrying `status`.

- `kubectl` and `jq` (flake runtime dependencies — run this through `nix run`
  or `nix shell` from `nix/scripts`), and ssh to the target host.
- A kubeconfig context with admin access to the cluster being destroyed, named
  `staging-cluster` by `staging-cluster-setup`. Every API call names it
  explicitly (`--kube-context`), so the ambient current context is never used,
  and its API server and its single node both have to be the machine `--target`
  names (see "Identity" below).
- A host at `--target` that reports a hostname and at least one global address:
  those are what the identity check compares, so a host whose networking cannot
  answer the probe is refused rather than guessed at. `ip`(8) is read over ssh for
  it, and `/proc/sys/kernel/hostname` plus `hostname`(1) for the names.
- The backup stack itself: the backup plane's Service, Longhorn's backup target
  and credentials, the `restore-scanner` Function with its CSI half, and (on
  staging) `pvc-restore-audit` with its host directory.
- A `staging-rke2-helper` that carries the `status` subcommand, which means a host
  rebuilt with `kubernetesAdmin.stagingRke2.enable = true` after that subcommand was
  added. A helper from before it answers `unknown subcommand: status`, and the run
  refuses there instead of guessing; rebuild the host and re-run.
- The `CronJob` Longhorn renders for each enabled `RecurringJob`. A job Longhorn
  has not rendered is a job that backs nothing up, so the gate cannot run it and
  refuses rather than writing the backup itself.

## Tests

`nix build .#checks.<system>.staging-cluster-teardown-test` from `nix/scripts`
runs the built script against a `kubectl` stand-in and an `ssh` stand-in, so it
needs no cluster and no host (`test.sh` next to this file). It covers the
selection (enrolled, unenrolled, opted out, a group with no job, a missing
pinned job, a volume carrying only the automatic default group, one carrying the
default group alongside an explicit enrollment, a backup job in the default
group, one volume in two jobs, and a live-like mixed set in which only the audited
claim is enrolled), several volumes covered by one run, a `RecurringJob` with no
`CronJob`, two `CronJob`s claiming one job, a `Job` whose spec is not the
`CronJob`'s template (a job-level field and the pod template's image), a `Job`
whose owner reference is absent, foreign, another apiVersion or kind,
non-controller or duplicated, a failed `Job`, a failed backup, a second backup
of the same volume during the run, a scheduled `Job` of the same `CronJob`
running alongside, a completed backup that is not the run's own (another volume,
another job's label), an index that stays stale, one that is unparseable only on
its first read and then records the backup, one that stays unparseable, one that
parses but is not an index, one the reader cannot read at all, one for another
environment, an ambiguous or mismatched or missing wrapper pair, an
absent, blocked, wrong-volume or unwitnessed audit ledger, a context whose API
server or node is not the target's, an absent context, an API server spelling the
host answers to (its short name, its domain form, an address it holds) and one it
does not (another domain, another address, an ssh alias reaching another machine),
a probe that fails and answers carrying no hostname or no address, a node holding
none of the host's addresses or reporting none, a cluster with no restore
index, a detached volume, and an interrupt in the middle of the gate. No case
ever sees a `Snapshot` or `Backup` CR applied, which is the guard that the gate
clones the job instead of writing one. Every failing case also asserts that the
helper was never asked to stop or tear down, and the passing cases assert that
it was asked in that order.

The status check has its own cases: a host reporting nothing left (which must
succeed with no kubeconfig at all, asserted by running with a `kubectl` path that
does not exist), a stopped server with either data directory still there, a
report whose `state=absent` its own facts contradict, a running cluster with
orphan processes (which still reaches the backup gate), a helper that cannot
answer, a report of the wrong shape, and a state word the script does not know.
Every case where the check refuses also asserts that no API call was made and
that the helper was never asked to stop or tear down. The classification that
produces those reports is covered on its own by the mono-flake's
`staging-rke2-helper-status` check, which runs the helper's exact body against
stub `systemctl`/`pgrep` binaries.

`--skip-backup` has its own cases: the flag on an enrolled cluster (which reaches
`stop` and `teardown` with the identity check still made, and with no `Job`
cloned, no index read, no wrapper pair read and no ledger read), the absence of
the flag on the same fixtures (which still runs the gate), a context or node that
is not the target's and a stopped server with data left (both still refused with
the flag set), and a cluster already gone (still a successful no-op). Those cases
also assert the warnings and the summary: that the run says no backup was taken
and no restore readiness was verified, and never says a backup was verified or
that anything is recoverable.

A valued spelling has its own cases too: `--skip-backup=false`, `--skip-backup=true`,
an empty `--skip-backup=`, and one of those beside `--target`. Each asserts the
non-zero refusal and that no ssh session, no API call and no `stop` or `teardown`
happened at all, which is what makes `=false` a refusal rather than a skip. The bare
token is also run ahead of `--target`, so the flag's meaning does not depend on
where it sits on the command line.
