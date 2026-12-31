#!/usr/bin/env bash
# Read into npmExtensions' installPhase (extra-extensions.nix) and run there,
# after node_modules has been copied into $out.
#
# @gotgenes/pi-subagents-worktrees: cleanupWorktree() commits a subagent
# worktree with `git add -A`, which respects .gitignore. This repo gitignores
# .agent/, so agent-validate's validated.json never reached the branch commit,
# and agent-stage reads that artifact FROM the branch. Force-add it after
# stageAll(), before the commit. runGit throws on a non-zero exit, hence the
# try/catch: absent is fine (a no-changes worktree is removed uncommitted).
# The needle appears once at v0.3.3 -- commitStaged's hook-retry path uses
# stageAll(worktreePath).
#
# The insertion below sits at the indentation the surrounding TypeScript uses
# (4-space `try`, 6-space body), so it must stay a file rather than a Nix
# indented string, which would strip its common indentation.
worktreeTs="$out/node_modules/@gotgenes/pi-subagents-worktrees/src/worktree.ts"
substituteInPlace "$worktreeTs" \
  --replace 'stageAll(worktree.path);' 'stageAll(worktree.path);
    try {
      // stageAll respects .gitignore, and repos commonly gitignore .agent/
      // (agent-validate bookkeeping). agent-stage reads the validation
      // artifact from the branch commit, not the (now-removed) worktree, so
      // the artifact must ride along in the commit: force-add it.
      runGit(worktree.path, ["add", "-f", "--", ".agent/validated.json"]);
    } catch (err) {
      debugLog("force-add .agent/validated.json (absent is fine)", err);
    }'

# Fail loudly if the patch above stopped applying (substituteInPlace is a
# no-op when its needle is gone).
grep -Fq '"add", "-f", "--", ".agent/validated.json"' "$worktreeTs" || {
  echo "ERROR: extensions/patches/pi-subagents-worktrees/10-worktree-force-add.sh: the @gotgenes/pi-subagents-worktrees patch did not apply." >&2
  echo "       The extension source changed (version bump?); re-verify the substituteInPlace needle/replacement." >&2
  exit 1
}
