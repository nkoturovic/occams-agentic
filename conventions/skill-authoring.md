# Skill Authoring Guide

A skill is **on-demand procedural expertise** stored at `skills/<name>/SKILL.md` and loaded only when user intent matches its description.

## File Format

```markdown
---
name: <lowercase-hyphen-name>
description: <Positive triggers: Use when... Negative trigger: Do not use for...>
compatibility: <Optional concise tool/runtime prerequisites>
---

# Skill Title

Concise workflow steps, script invocations, and verification checks.
```

## Frontmatter Rules

- **`name`**: lowercase-hyphen matching the directory name (`skills/<name>/SKILL.md`).
- **`description`**: Specific and pushy — list natural-language positive triggers ("Use when...") AND at least one negative trigger ("Do not use for...") to prevent mis-dispatch.
- **`compatibility`** (optional): Brief runtime requirements. No extra frontmatter keys.

## Content Rules

1. **Keep it concise.** Target ~50–220 lines; move bulky reference docs into `wiki/raw/` or scripts.
2. **Use runnable examples.** Complete commands with `~/.agents/scripts/<tool>` paths for universal scripts.
3. **Stay harness-agnostic.** Never hardcode harness-specific role names, internal XML tags, or vendor-only workarounds.
4. **One skill per directory.** Keep each `skills/<name>/` self-contained and focused on one workflow.

## Discovery & Shadowing

Harnesses scan `~/.agents/skills/**/SKILL.md` plus their own harness-local skill directory. When a skill name exists in both places, the harness-local copy wins (skill shadowing), letting you override universal defaults without editing `~/.agents/skills/`.

## Verification

1. Confirm YAML frontmatter parses cleanly and `name` matches the directory.
2. Confirm your harness discovers the skill and displays its description.
3. Test both a positive trigger phrase and a nearby negative case to verify accurate routing.
