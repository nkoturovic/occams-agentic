# Skill Authoring Guide

A skill is on-demand procedural expertise at `skills/<name>/SKILL.md`, loaded only when user intent matches its description.

## Format

```markdown
---
name: <lowercase-hyphen-name>
description: <Positive triggers: Use when... Negative trigger: Do not use for...>
compatibility: <Optional concise tool/runtime prerequisites>
---

# Skill Title

Concise workflow steps, runnable commands, and verification checks.
```

## Rules

- **Frontmatter:** `name` matches the directory; `description` states concrete positive ("Use when...") and negative ("Do not use for...") triggers; optional `compatibility` lists prerequisites. No extra keys.
- **Concise & self-contained:** Target ~40–160 lines, one workflow per directory; push bulky docs or logic into `wiki/raw/` or `~/.agents/scripts/<tool>`.
- **Harness-agnostic:** Use runnable `~/.agents/scripts/...` examples; never hardcode harness-specific roles or vendor-only XML.

## Discovery, Shadowing & Verification

Codex, Pi, OpenCode v2, Octet, and T3 Code discover `~/.agents/skills/**/SKILL.md` natively; Antigravity/Gemini CLI can link desired skills into their local skills dir. Harness-local skills always shadow `~/.agents/skills/` by name.

Before shipping: verify YAML frontmatter parses and matches directory name, confirm harness discovery, and test one positive and one negative trigger phrase.
