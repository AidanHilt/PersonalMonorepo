#!/usr/bin/env bash
worktreeTs="$out/node_modules/@gotgenes/pi-subagents-worktrees/src/worktree.ts"
substituteInPlace "$worktreeTs" \
  --replace 'stageAll(worktree.path);' 'stageAll(worktree.path);
    try {
      runGit(worktree.path, ["add", "-f", "--", ".agent/validated.json"]);
    } catch (err) {
      debugLog("force-add .agent/validated.json (absent is fine)", err);
    }'

grep -Fq '"add", "-f", "--", ".agent/validated.json"' "$worktreeTs" || {
  echo "ERROR: extensions/patches/pi-subagents-worktrees/10-worktree-force-add.sh: the @gotgenes/pi-subagents-worktrees patch did not apply." >&2
  echo "       The extension source changed (version bump?); re-verify the substituteInPlace needle/replacement." >&2
  exit 1
}
