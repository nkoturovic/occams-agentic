# AI Agent Framework — `~/.agents/`

Harness-agnostic instructions, reusable skills, scripts, and persistent knowledge.

## Precedence

More specific scope ALWAYS wins:
1. Active project `AGENTS.md` / `CLAUDE.md`, session lead prompts, and project workflow skills.
2. Harness-local skills and configuration (harness-local shadows `~/.agents/skills/`).
3. This global file (`~/.agents/AGENTS.md`) and `~/.agents/conventions/`.

## Layout

```
~/.agents/
├── AGENTS.md       # Global harness-agnostic instructions (this file)
├── conventions/    # principles.md, skill-authoring.md
├── prompts/        # Reusable slash-command prompts (notes, wiki, remember, wiki-lint)
├── skills/         # Universal on-demand skills (self-contained: SKILL.md + bundled scripts/)
├── scripts/        # Framework CLI tools (project-init.py, wiki-lint.py)
├── wiki/           # Persistent 3-layer LLM wiki (raw/ is read-only)
├── repos/          # Cloned reference repos (linked at wiki/raw/repos)
└── scratch/        # Ephemeral workspace (no persistence guarantees)
```

Projects may mirror this with a root `AGENTS.md` plus a gitignored `.agents/` workspace (`wiki/`, `repos/`, `scratch/`, `skills/`).

## Working Rules

- **Wiki is strictly on-demand:** Read `~/.agents/wiki/index.md` or project pages only when cross-session context genuinely helps. Never do mandatory session-start wiki reads in bounded subagents or strict-scope repos.
- **Skim `log.md` lightly:** Read only the top ~80 lines of `wiki/log.md` (newest-first).
- **`raw/` is immutable:** Read from `wiki/raw/`, never edit or delete (except `git clone`/`git pull` in `repos/`). Update `wiki/log.md` and `wiki/index.md` only when wiki maintenance is part of the task or requested.
- **No unasked scaffolding / `legacy-frozen` guard:** Never auto-create `.agents/` or run `project-init.py` unless asked. Never modify tracked or `legacy-frozen` `.agents/` trees.
- **Follow the 7 principles** (`~/.agents/conventions/principles.md`): Context First, Think Before Coding, Simplicity First, Surgical Changes, Goal-Driven Execution, Commit to Decisions, Anti-Loop Guard.

## Adversarial Review Invariant

Before committing or merging non-trivial changes (unless the active project or harness defines its own review gate):
1. Run an independent, fresh-context review to refute correctness, edge cases, security, and scope — self-review does not count.
2. Classify findings as `MUST-FIX`, `SHOULD-FIX`, or `NIT`; return them to the author to fix or rebut with evidence.
3. Repeat until an explicit `APPROVE` verdict with zero unresolved `MUST-FIX` findings.

## Security & Attribution Floor

- Never write secrets, API keys, bearer tokens, or private keys into tracked files, logs, wiki pages, or commit messages.
- Never add AI-attribution trailers (`Co-Authored-By`, `Generated-by`, etc.) to commits or PRs unless explicitly required.
