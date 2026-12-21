# Skill Authoring

A skill is on-demand procedural expertise in `skills/<name>/`. Harnesses load every skill's `description` into every session and its body only when it triggers, so budget each part for where it lands.

```yaml
---
name: <directory-name>
description: >-
  <Outcome>. Use when <triggers>. Do not use for <near misses> (use <the skill that fits>).
compatibility: <tool or runtime prerequisites; optional>
---
```

- **Frontmatter:** only these keys, in this order; `name` equals the directory name.
- **`description`** (≤ 200 characters) routes, it does not summarise: the outcome, the words users actually say, and each neighbouring skill by name.
- **Body** (≤ 160 lines, one workflow): imperative steps, runnable commands, and a verification gate after each step that can fail. Logic goes in `scripts/`, called as `"$SKILL/scripts/<tool>"`; detail needed only in some cases goes in `references/`, each file named by its backticked relative path where it is needed.
- **Standalone:** `cp -r skills/<name> <anywhere>` must yield a working skill. Bundle helpers in `scripts/`; never depend on `~/.agents/`, a sibling skill, or a framework. A helper several skills need is copied byte-identically into each.
- **Harness-agnostic:** no harness-specific roles, tool names, or vendor-only XML.

## Discovery

Most harnesses read `~/.agents/skills/` and a repository's `.agents/skills/` themselves. For one that does not, such as Claude Code, the installer links each skill into the `skills` directory named in its `harnesses.json` entry. Keep names unique: which of two same-named skills wins depends on the harness.

## Before shipping

Run the skill from a bare copy of its directory, confirm the target harness lists it, and test one trigger phrase and one near miss. In the occams-agentic repository, `bash tests/test-all.sh` checks the frontmatter, the budgets, every documented command, and that copied helpers are still identical.
