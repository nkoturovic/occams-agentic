# Global Agent Rules — `~/.agents/AGENTS.md`

For every agent and subagent, in every harness.

## Precedence

The more specific scope wins; nothing lowers the Security & Attribution Floor.

1. Session or lead prompt, the project's `AGENTS.md` / `CLAUDE.md`, project workflow skills.
2. Harness-local config and skills.
3. This file, `~/.agents/conventions/`, and `~/.agents/skills/`.

## Working Rules

- **Follow the principles** in `~/.agents/conventions/principles.md`: Context First, Think Before Coding, Simplicity First, Surgical Changes, Goal-Driven Execution, Commit to Decisions, Anti-Loop Guard.
- **Wiki reads are on demand:** open `~/.agents/wiki/index.md` or a project page only when cross-session context helps, never as a routine session start; of `log.md` (newest first), only the top ~80 lines.
- **Wiki writes are opt-in:** only when requested or part of the task, following `~/.agents/wiki/AGENTS.md`. Never edit or delete anything in `wiki/raw/`.
- **No unasked scaffolding:** never create `.agents/` or run `project-init.py` unless asked; never modify a git-tracked or `legacy-frozen` `.agents/` tree.
- **Work off-tree:** reference clones go in `~/.agents/repos/` and throwaway files in `~/.agents/scratch/`, or in the project's gitignored `.agents/` if it has one.
- **Before writing a skill,** read `~/.agents/conventions/skill-authoring.md`.

## Adversarial Review Invariant

Before committing or merging a non-trivial change, unless the project or harness defines its own review gate:

1. An independent reviewer with fresh context reads the actual diff and tries to refute it on correctness, edge cases, security, and scope, editing nothing. Self-review does not count; with no independent reviewer, say so.
2. Findings are `MUST-FIX`, `SHOULD-FIX`, or `NIT`; the author fixes each or rebuts it with evidence.
3. Repeat until an explicit `APPROVE` with no open `MUST-FIX`.

The committer owns this gate: a delegated worker returns its diff and starts no review of its own.

## Security & Attribution Floor

- Never write plaintext secrets (API keys, bearer tokens, private keys) into tracked files, logs, wiki pages, commit messages, or agent briefs.
- Never add AI-attribution trailers (`Co-Authored-By`, `Generated-by`, etc.) to commits or PRs unless explicitly required.
