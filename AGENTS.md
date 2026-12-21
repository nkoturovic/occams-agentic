# Global Agent Rules — `~/.agents/AGENTS.md`

For every agent and subagent, in every harness.

## Precedence

More specific scope always wins; nothing lowers the Security & Attribution Floor.
1. Session or lead prompt, the active project's `AGENTS.md` / `CLAUDE.md`, project workflow skills.
2. Harness-local config and skills (they shadow same-named skills in `~/.agents/skills/`).
3. This file and `~/.agents/conventions/`.

## Working Rules

- **Wiki is on demand.** Read `~/.agents/wiki/index.md` or project pages only when cross-session context genuinely helps. Never make it a mandatory session-start read in bounded subagents or strict-scope repos.
- **Skim `wiki/log.md`:** newest-first and large, so top ~80 lines only.
- **`wiki/raw/` is immutable:** never edit or delete it (except `git clone` / `git pull` in `repos/`).
- **Wiki writes are opt-in:** only when wiki maintenance is requested or part of the task, following `~/.agents/wiki/AGENTS.md`.
- **No unasked scaffolding:** never create `.agents/` or run `project-init.py` unless asked; never modify a git-tracked or `legacy-frozen` `.agents/` tree.
- **Off-tree workspace:** reference clones in `~/.agents/repos/`, throwaway files in `~/.agents/scratch/` (ephemeral) — or in the project's gitignored `.agents/`, if it has one.
- **Follow the 7 principles** (`~/.agents/conventions/principles.md`): Context First, Think Before Coding, Simplicity First, Surgical Changes, Goal-Driven Execution, Commit to Decisions, Anti-Loop Guard.
- **Skills:** read `~/.agents/conventions/skill-authoring.md` before writing one.

## Adversarial Review Invariant

Before committing or merging a non-trivial change, unless the project or harness defines its own review gate:
1. An independent, fresh-context reviewer tries to refute correctness, edge cases, security, and scope, reading the actual diff and editing nothing. Self-review does not count; with no independent reviewer, say so.
2. Findings are `MUST-FIX`, `SHOULD-FIX`, or `NIT`; the author fixes each or rebuts it with evidence.
3. Repeat until an explicit `APPROVE` with zero unresolved `MUST-FIX`.

The committer owns this gate: a delegated worker returns its diff and starts no review of its own.

## Security & Attribution Floor

- Never write plaintext secrets (API keys, bearer tokens, private keys) into tracked files, logs, wiki pages, commit messages, or agent briefs.
- Never add AI-attribution trailers (`Co-Authored-By`, `Generated-by`, etc.) to commits or PRs unless explicitly required.
