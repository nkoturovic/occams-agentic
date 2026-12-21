---
description: Lint the global wiki and report the top findings. Fixes nothing unless asked.
---
Run the wiki linter and report; fix nothing unless asked.

```bash
python3 ~/.agents/scripts/wiki-lint.py
```

1. Counts: errors, warnings, info.
2. The three highest-impact findings, each with its page and fix.
3. Ask whether to fix; fixes follow `~/.agents/wiki/AGENTS.md`.

$ARGUMENTS
