# Skill Authoring Guide

A skill is on-demand procedural expertise in `skills/<name>/`, loaded only when user intent matches its description.

## Format

```markdown
---
name: <lowercase-hyphen-name>
description: <What it does. Use when... Do not use for... (name the skill that fits instead)>
compatibility: <Optional concise tool/runtime prerequisites>
---

# Skill Title

Concise workflow steps, runnable commands, and verification gates.
```

Helpers the workflow runs live beside it in `skills/<name>/scripts/`; detail needed only in some cases goes in `skills/<name>/references/`.

## Rules

- **Frontmatter:** `name` matches the directory; `description` states concrete positive ("Use when...") and negative ("Do not use for...") triggers; optional `compatibility` lists prerequisites. No extra keys.
- **Standalone:** `cp -r skills/<name> <anywhere>` must yield a working skill. Bundle helpers in `scripts/` and call them through the skill's own directory (`"$SKILL/scripts/<tool>"`); never depend on `~/.agents/`, a sibling skill's files, or this repo. A helper several skills need is vendored byte-identically into each, and `tests/test-all.sh` fails on drift.
- **Concise:** Target ~40–160 lines and one workflow per skill; move logic into bundled scripts instead of prose.
- **Harness-agnostic:** Never hardcode harness-specific roles, tool names, or vendor-only XML.

## Discovery, Shadowing & Verification

Codex, GitHub Copilot, Pi, OpenCode v2, Octet, and T3 Code discover `~/.agents/skills/**/SKILL.md` natively (and a repository's `.agents/skills/`); Antigravity/Gemini CLI can link desired skills into their local skills dir. Harness-local skills always shadow `~/.agents/skills/` by name.

Before shipping: verify YAML frontmatter parses and matches directory name, confirm harness discovery, run the skill from a bare copy of its directory, and test one positive and one negative trigger phrase.
