---
description: Lint the global wiki and report the top findings; fixes only on request
---
Run the wiki linter and report. Fix nothing unless asked; fixes follow `~/.agents/wiki/AGENTS.md`.

```bash
python3 ~/.agents/scripts/wiki-lint.py
```

1. Counts: errors, warnings, info.
2. The three highest-impact findings, each with its page and fix.

$ARGUMENTS
