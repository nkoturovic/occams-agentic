# Skill Authoring

A skill is on-demand procedural expertise in `skills/<name>/`. Harnesses load every skill's `description` into every session and its body only when it triggers, so budget each part for where it lands.

```yaml
---
name: <directory-name>
description: <Outcome>. Use when <triggers>. Do not use for <near misses> (use <the skill that fits>).
compatibility: <tool or runtime prerequisites; optional>
---
```

- **Frontmatter:** `name` matches the directory; `name` and `description` come first; no other keys.
- **`description`** (≤ 200 characters) routes, it does not summarise: the outcome, the words users actually say, and the boundary with each neighbouring skill by name.
- **Body** (≤ 160 lines, one workflow): imperative steps, runnable commands, and a verification gate after each step that can fail. Logic goes in `scripts/`, called as `"$SKILL/scripts/<tool>"`; detail needed only in some cases goes in `references/`, each file named by its backticked relative path where it is needed.
- **Standalone:** `cp -r skills/<name> <anywhere>` must yield a working skill. Bundle helpers in `scripts/` and never depend on `~/.agents/`, a sibling skill, this repo, or a specific framework; a helper several skills need is vendored byte-identically into each, and `tests/test-all.sh` fails on drift.
- **Harness-agnostic:** never hardcode harness-specific roles, tool names, or vendor-only XML.

## Discovery, Shadowing & Verification

Codex, GitHub Copilot, Pi, OpenCode v2, Octet, and T3 Code discover `~/.agents/skills/**/SKILL.md` and a repository's `.agents/skills/` natively; Antigravity, Gemini CLI, and Claude Code (opt-in via `--claude`) read skills linked into their local skills directory. A harness-local skill shadows a global one of the same name.

Before shipping: verify YAML frontmatter parses and matches the directory name (`bash tests/test-all.sh` in this repo), run the skill from a bare copy of its directory, confirm the target harness lists it, and test one trigger phrase and one near miss.
