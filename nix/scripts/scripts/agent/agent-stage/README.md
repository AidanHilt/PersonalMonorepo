# agent-stage

Stages the changes committed by an IMPLEMENT subagent worktree branch
(`pi-agent-<id>`, created by the `@gotgenes/pi-subagents-worktrees`
extension) onto the current branch, for human review -- without committing.

See `agent-plan-create`'s plan-file generation and
`nix/agentic-ai-stack/personas/work/agent/AGENTS.md`'s planning workflow for how
this fits into the overall dispatch -> validate -> stage -> review -> commit
pipeline; `agent-stage --help` is the detailed reference for this script's
own flags and exit behavior.

## The standard

- Only ever stages a branch matching `pi-agent-*` -- the naming convention
  the worktrees extension uses.
- Before staging, verifies the branch's own `.agent/validated.json`
  artifact (written by a passing `agent-validate` run inside the
  subagent's worktree) actually matches the branch's "source-only" tree,
  so a human never stages code that the subagent itself never finished
  validating. The check recomputes the hash from the branch's *committed*
  tree with only the repository-root `.agent/` excluded, via a temporary
  index (never the real one), and propagates any `git read-tree` / `git rm`
  / `git write-tree` failure with its captured diagnostics instead of
  silently falling back to the full branch tree. `--force` skips the check
  at the user's own risk.
- Uses `git merge --squash` (stages into the working tree and index, no
  commit), and strips the root `.agent/` back out of what gets staged if
  the squash introduced it.
- Conflicts are the user's to resolve, and the tree is never thrown away.
  When the squash produces CONFLICTS, `agent-stage` does not abort and does
  not reset: it leaves the conflicted working tree and index exactly as the
  squash left them, lists the conflicted files, prints the resolution
  guidance, finishes the usual `.agent/` cleanup and branch-log/slot
  handling, and exits 0 -- the stage worked, only settling the conflicts is
  manual. Resolve the markers, `git add` each resolved file, then commit;
  `kommit` cannot commit while the index still holds unresolved entries.
  A hard failure (no unmerged paths) prints the captured git output plus
  `git status --short` and exits non-zero, clearing only half-started merge
  state (`git merge --abort` / `git merge --quit`, both no-ops otherwise) --
  there is no `git reset --hard` anywhere. The destination tree is verified
  clean before staging, so anything left behind can only have come from the
  merge itself, never from the user's in-progress work.
- Works from any directory inside the destination worktree: it resolves
  the repository root once with `git rev-parse --show-toplevel`, so both the
  hash exclusion and the post-squash unstage/delete always target the root
  `.agent/` bookkeeping directory. Invoking it from e.g.
  `nix/agentic-ai-stack` therefore does not stage
  `.agent/validated.json`.
- `--slot <n>` frees a dispatch slot after a successful stage by removing
  both files `agent-plan-create` allocated for that dispatch: the
  per-dispatch `IMPLEMENT-<n>.md` agent definition and its plan file
  `/tmp/pi-agent-plans/IMPLEMENT-<n>.md` (see
  `nix/agentic-ai-stack/personas/work/agent/AGENTS.md`'s "Worktrees" section).
  Cleanup only ever runs after a successful stage.
- Never commits, never deletes the branch, never pushes. Committing is the
  user's job (`kommit`).
