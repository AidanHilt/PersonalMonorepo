# personas/dm/agent/

This directory is a direct, 1:1 mirror of the final `PI_CODING_AGENT_DIR`
tree the launcher seeds for the **DM** persona (a Pathfinder 2e planning
assistant): every file already lives at its final relative path
(`settings.json`, `AGENTS.md`, `extensions/<name>/config.json`, ...), so
`start-agent.sh --profile dm` lays it onto that persona's own, persistent
agent directory (`/var/lib/pi/.pi/agent-dm/` — see IMPLEMENTERS.md's
"Fixed agent dir" section) with a single recursive copy — no per-file
translation. It is the `agent/` half of this persona's directory, beside
the nono profile it runs under (`personas/dm/profile.base.json`), and a
sibling of `personas/work/agent/` (the work persona's tree). The resources
every persona shares live in `personas/shared/` (e.g.
`personas/shared/web-search.json` mirrors `~/.pi/web-search.json`, i.e.
`/var/lib/pi/.pi/web-search.json`).

The two persona trees never overlap: a work launch seeds
`/var/lib/pi/.pi/agent-work/` from `personas/work/agent/`, a DM launch seeds
`/var/lib/pi/.pi/agent-dm/` from here. What they DO share, deliberately,
is the runtime side:

- the `pi-extra-extensions`/`pi-extra-skills` build outputs, laid into
  both agent dirs (one build output each — persona difference is
  configuration-layer only, never a reduced bundle), and
- a single `auth.json`, because the DM agent dir's `auth.json` is a
  symlink to the one shared OAuth store at `/var/lib/pi/.pi/auth.json`.

**Config only. Never a secret, token, or key — not even a placeholder
that looks real enough to paste over by accident.**

| File | Purpose |
|---|---|
| `AGENTS.md` | The DM persona's behavioral guidelines (PF2e encounter/mechanics/campaign-assistant framing). Deliberately short — this is a seed, not a procedure document. |
| `settings.json` | Provider/model/compaction settings. Differs from the work tree's only in the default model (`ollama-cloud/glm-5.3-flash` here, `codex-failover/auto` there) and in having no `enabledModels` scope. |
| `models.json` | Custom provider catalogue: the `bbd-local` llama.cpp endpoint (`apiKey` is `$LLAMA_API_KEY` interpolation, never a value). |
| `extensions/pi-permission-system/config.json` | The allow/ask/deny policy for `@gotgenes/pi-permission-system`, starting from the work tree's and pruned of its Nix-tooling allows. |
| `extensions/nono-sandbox/index.ts` | Sandbox-denial detection/guidance — copied unchanged from the work tree (sandbox-denial UX is persona-independent). |
| `skills/nono-sandbox/SKILL.md` | The same denial-diagnosis skill, copied unchanged. |

Deliberately **absent** here (do not add them):

- `agents/` — there is no plan/dispatch/implement workflow in this
  persona, so no `IMPLEMENT` agent definitions.
- `subagents-worktrees.json` — nothing here dispatches worktree-isolated
  subagents.
- any skill beyond `nono-sandbox` — additional PF2 skills would be grown
  here later; they are not part of this persona's first cut.

Credentials live at runtime, outside this directory and outside the
repo entirely — see IMPLEMENTERS.md's "Credentials" section.
