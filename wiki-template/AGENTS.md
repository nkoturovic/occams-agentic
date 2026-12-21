# LLM Wiki Schema

Schema for this vault: `index.md` routes, `overview.md` synthesises, `log.md` is history, this file governs.

## Layers

1. **`raw/`** — immutable sources, added at the human's request as `raw/<category>/YYYY-MM-DD_slug.ext` (`articles/`, `docs/`, `papers/`, `user/`; `repos/` links to `../../repos`). Keep paths stable.
2. **Pages** — one topic each, in the directory of their `type`: `concepts/`, `entities/`, `projects/`, `domain/`, `patterns/`, `languages/`, `comparisons/`, `sources/`. No other root directories (`Clippings/`, `Untitled/`, `Templates/`, `Attachments/`).
3. **This schema.** Scratch stays outside the vault, in `~/.agents/scratch/`.

A project may keep a gitignored `.agents/wiki/`, linked from `projects/<slug>.md`: read another project's on demand, never modify it. A project documented in an external authority gets a pointer, not a mirror.

## Page Format

Every page below the root starts with flat YAML frontmatter:

```yaml
---
summary: "One-line current-state description"
type: concept | entity | source-summary | comparison | project | domain | pattern | language
tags: [relevant, tags]
sources: [raw/path/to/source]
related: [slug-1, slug-2]
created: YYYY-MM-DD
updated: YYYY-MM-DD
confidence: high | medium | low
---
```

- `related:` is a YAML list of page slugs, never `[[...]]`; Obsidian properties (`title`, `aliases`, `cssclasses`) do not replace schema fields.
- Link pages as `[[slug]]` and raw files as `[[raw/path/to/file]]`; a bare `[[slug]]` must match exactly one page, never a raw file name.
- Cite every factual claim (`[ref: path:L42]`, `[ref: owner/repo#123]`, `[ref: session YYYY-MM-DD]`, or `[unverified]`) and end with `## References` and `## Related`.
- A `projects/` page has a line `- Path: ` plus the absolute path in backticks, nothing else: the linter uses it to flag pages older than the repository.

## Governance

1. **Current state only.** Update truth in place; history goes to `log.md`, never into `## Previous State` sections or changelogs.
2. **Pointer over copy.** Each fact lives on one page: link to it, and cite volatile material (configs, commit SHAs, external docs) instead of mirroring it.
3. **Human gate.** Ask before creating, retiring, or restructuring pages unless the request covers it; prefer updating a page to adding an overlapping one. Promote a project-local finding to `domain/` or `patterns/` only after it held in 2+ projects (name them) and the human approved.
4. **Lint gate.** After every edit, run `python3 ~/.agents/scripts/wiki-lint.py` until 0 errors and 0 warnings. Commit by staging the changed paths, never `git add -A`.

## Workflows

- **Read:** `index.md`, then only the matching pages (for a project: `projects/<slug>.md`, then its local wiki or external docs); `log.md` only when recency matters. Answer with `[[wikilinks]]`.
- **Ingest:** file the source under `raw/`, write `sources/<slug>.md`, update every page it changes, refresh `index.md`, log, lint.
- **Log:** prepend `## [YYYY-MM-DD] op | Short title` under the header of `log.md`, then the scope or source, the pages created, updated, or retired, and the resulting state; never rewrite older entries. `op`: `ingest`, `update`, `query`, `lint`, `retire`, `refactor`.
