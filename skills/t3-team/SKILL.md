---
name: t3-team
description: Orchestrate multi-model, cross-family agent teams natively inside T3 Code using delegate_task rosters (frontier, budget, local, cross-family), git worktree isolation, and non-author adversarial review. Use when asked to run a multi-model team, swarm subagents across providers, or run cross-family review inside T3 Code. Do not use for durable multi-hour CI/PR workflows (use T3 workflows), repo-specific forge/landing rules, or standalone terminal sessions outside T3 Code.
compatibility: T3 Code with t3-code MCP tools (delegate_task, orchestrator_capabilities, task_status, t3_thread_send).
---

# T3 Code Multi-Model Agent Teams

`delegate_task.role` only prepends a prompt line and does **not** route models. Use these rosters to pick explicit `delegate_task` `target` objects while respecting T3's built-in orchestration rules.

## 1. Option Keys & Availability Rule

Call `orchestrator_capabilities` once per session for live models and valid option values (`target.options` is `{ key: value }` in `delegate_task`, vs `[{ id, value }]` in `~/.t3/workflows/*.ts` `T3.agent`).

- `antigravity` (`google`): `thought_level`
- `claudeAgent` (`anthropic`): `effort`
- `codex` (`openai`): `reasoningEffort`
- `pi` (`deepseek` / `meta` / `qwen` / `glm` / `local`): `thinking`

**Unavailable / quota-capped provider:** Follow T3's rule — say so and **never switch providers or families unasked** (silent switching can break cross-family review or move onto metered API). When quota-constrained within the same subscription, ask before downgrading (suggested in-provider order: lower effort → smaller model on the same provider: `opus-5-5`/`fable-5-2` → `sonnet-5-5`, `gpt-6.3-astra` → `gpt-6.2-sol`, `gemini-4-neon` → `gemini-helium`).

## 2. Named Team Rosters

### `frontier` — High-stakes architecture, complex edits, cross-family review
| Role | `role` | `isolation` | Family | `delegate_task` `target` |
|---|---|---|---|---|
| Explorer / Triage | `research` | `shared` | `deepseek` | `{"providerInstanceId":"pi","model":"deepseek/deepseek-flash","options":{"thinking":"high"}}` |
| Deep Researcher / Design | `design` | `shared` | `google` | `{"providerInstanceId":"antigravity","model":"gemini-4-neon","options":{"thought_level":"xhigh"}}` |
| Primary Implementer | `implementation` | `worktree` | `anthropic` | `{"providerInstanceId":"claudeAgent","model":"claude-opus-5-5","options":{"effort":"high"}}` |
| Parallel Implementer | `implementation` | `worktree` | `openai` | `{"providerInstanceId":"codex","model":"gpt-6.3-astra","options":{"reasoningEffort":"xhigh"}}` |
| Adversarial Reviewer | `review` | `shared` | *(non-author)* | `codex/gpt-6.3-astra` (`xhigh`) for Anthropic edits, `claudeAgent/claude-opus-5-5` or `claude-fable-5-2` (`xhigh`/`max`) for OpenAI edits, or `antigravity/gemini-4-neon` (`xhigh`) for either |

### `budget` — Fast, cost-effective daily coding & broad sweeps
| Role | `role` | `isolation` | Family | `delegate_task` `target` |
|---|---|---|---|---|
| Explorer / Analyst | `research` | `shared` | `deepseek` | `{"providerInstanceId":"pi","model":"deepseek/deepseek-flash","options":{"thinking":"low"}}` *(or `"high"` for deep reads)* |
| Implementer | `implementation` | `worktree` | `anthropic` | `{"providerInstanceId":"claudeAgent","model":"claude-sonnet-5-5","options":{"effort":"high"}}` |
| Alt Implementer | `implementation` | `worktree` | `openai` | `{"providerInstanceId":"codex","model":"gpt-6.2-sol","options":{"reasoningEffort":"high"}}` |
| Cross-Family Reviewer | `review` | `shared` | `google` | `{"providerInstanceId":"antigravity","model":"gemini-helium","options":{"thought_level":"high"}}` |
| Quick Test / Lint | `test` | `shared` | `anthropic` | `{"providerInstanceId":"claudeAgent","model":"claude-haiku-5-5","options":{"effort":"medium"}}` |

### `local` — Zero external API burn on a local OpenAI-compatible server
Read `/v1/status` on the local OpenAI-compatible server first (and check `orchestrator_capabilities` for the local provider's model ID). Target the currently loaded model and run at most `serving - in_flight` concurrent `local` children (wait when no free slots remain). When independent non-author review is required, pick a reviewer whose family differs from the loaded model's (e.g., `antigravity/gemini-helium` or `codex/gpt-6.2-sol` — never `deepseek/deepseek-flash` for a local `deepseek-*` model).

### `cross-family` — Independent 2-reviewer adversarial panel
Pick the first **2** families with `family !== implementerFamily` (prefer `!== leadFamily` for security/perimeter changes):
1. `anthropic`: `claudeAgent` / `claude-opus-5-5` (`effort: "xhigh"`) or `claude-fable-5-2` (`effort: "max"`)
2. `openai`: `codex` / `gpt-6.3-astra` (`reasoningEffort: "xhigh"`)
3. `google`: `antigravity` / `gemini-4-neon` (`thought_level: "xhigh"`)
4. `deepseek`: `pi` / `deepseek/deepseek-flash` (`thinking: "high"`)

## 3. Team-Specific Rules (Beyond T3 Defaults)

1. **Reviewers are NOT automatically read-only:** `role: "review"` only adds a prompt line, and `shared` isolation can edit the live checkout. Every `review` brief in `shared` isolation MUST explicitly state: *"Strictly read-only — modify ZERO files."*
2. **Cross-family & fresh-context reviews:** Enforce `family(reviewer) !== family(implementer)`. Always launch reviews and re-checks as a **fresh `delegate_task`** (matching T3's default); use `t3_thread_send` only to send findings back to the *implementer* to fix. Loop `MUST-FIX` / `SHOULD-FIX` / `NIT` until explicit `APPROVE` with zero unresolved `MUST-FIX`.
3. **Parallelism boundary:** Fan out independent **cloud** children in parallel (`isolation: "worktree"` with disjoint files for parallel writers); keep **`local`** children within the local server's free slots (`<= serving - in_flight` from `/v1/status`).
