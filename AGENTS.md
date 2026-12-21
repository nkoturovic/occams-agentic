# AI Agent Framework — `~/.agents/`

Harness-agnostic instructions, reusable skills, scripts, and persistent knowledge.

## Precedence

When instructions conflict, more specific scope ALWAYS wins:
1. Active project `AGENTS.md` / `CLAUDE.md`, session lead prompts (e.g., Charmer `cm-lead`), and project workflow skills (e.g., `occams-t3-workflow`).
2. Harness-specific skills and configuration (skill shadowing: harness-local wins over `~/.agents/skills/`).
3. This global file (`~/.agents/AGENTS.md`) and `~/.agents/conventions/`.

## Layout

```
~/.agents/
├── AGENTS.md          # Global harness-agnostic instructions (this file)
├── conventions/       # principles.md, skill-authoring.md
├── skills/            # Universal on-demand skills (SKILL.md)
├── scripts/           # Universal CLI tools
├── wiki/              # Persistent 3-layer LLM wiki (raw/ is read-only)
├── repos/             # Cloned reference repos (linked at wiki/raw/repos)
└── scratch/           # Ephemeral workspace (no persistence guarantees)
```

Projects may mirror this with a root `AGENTS.md` plus a gitignored `.agents/` workspace (`wiki/`, `repos/`, `scratch/`, `skills/`).

## Working Rules

- **Wiki is strictly on-demand:** Read `~/.agents/wiki/index.md` or project pages only when cross-session or cross-project context actually helps. Never perform mandatory session-start wiki reads inside bounded subagents or strict-scope repositories.
- **Skim `log.md` lightly:** When recent history is needed, read only the top ~80 lines of `wiki/log.md` (newest-first).
- **`raw/` is immutable:** Read from `wiki/raw/`, never edit or delete source files (except `git clone`/`git pull` in `repos/`).
- Record durable outcomes in `wiki/log.md` and update `wiki/index.md` only when wiki maintenance is part of the task or requested by the user.
- **No unasked scaffolding / `legacy-frozen` guard:** Never auto-create `.agents/` or run `project-init.py` unless the user asks. Never modify tracked or `legacy-frozen` `.agents/` trees inside repositories.
- **Follow the 7 principles** (`~/.agents/conventions/principles.md`): Context First, Think Before Coding, Simplicity First, Surgical Changes, Goal-Driven Execution, Commit to Decisions, and Anti-Loop Guard.

## Adversarial Review Invariant

Before committing or merging non-trivial changes (unless the active project or harness defines its own review gate):
1. Run an independent, fresh-context review whose job is to refute correctness, edge cases, security, and scope — self-review does not count.
2. Classify every finding as `MUST-FIX`, `SHOULD-FIX`, or `NIT`.
3. Return all findings to the original author to fix or explicitly rebut with evidence.
4. Repeat review until an explicit `APPROVE` verdict with zero unresolved `MUST-FIX` findings.

## Security & Attribution Floor

- Never write secrets, API keys, bearer tokens, or private keys into tracked files, logs, wiki pages, or commit messages.
- Never add AI-attribution trailers (`Co-Authored-By`, `Generated-by`, etc.) to commits or PRs unless a repository explicitly requires them.
