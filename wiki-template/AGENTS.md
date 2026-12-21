# LLM Wiki Schema

Persistent 3-layer Karpathy knowledge base:
1. **`raw/`** — Immutable sources. Read-only (exception: `git clone`/`git pull` inside `repos/`).
2. **`wiki/`** — Compiled Markdown pages owned by the agent and curated with the human.
3. **`AGENTS.md`** — This schema. Ephemeral scratch goes in `~/.agents/scratch/`.

## Layout & Hygiene

Root files: `AGENTS.md`, `index.md` (routing catalog), `log.md` (newest-first, skim top ~80 lines), `overview.md` (synthesis).
Category dirs (created on demand): `concepts/`, `domain/`, `entities/`, `patterns/`, `projects/`, `sources/`, `raw/` (`articles/`, `docs/`, `papers/`, `user/`, `repos/ -> ../../repos`).

- **No root junk dirs:** Never create `Clippings/`, `Untitled/`, `Templates/`, or `Attachments/` at root. Put incoming raw files in `raw/<category>/YYYY-MM-DD_slug.ext`.
- **Two-tier symmetry:** Projects may keep a gitignored `.agents/wiki/` linked from `projects/<slug>.md`. Never modify tracked or `legacy-frozen` `.agents/` trees.

## Page Frontmatter

Every non-root compiled page MUST start with flat YAML frontmatter:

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

- `related:` MUST be a YAML list of compiled page slugs (never `[[...]]` inside YAML).
- In prose, link compiled pages with `[[slug]]` and raw files with `[[raw/path/to/file]]` (never bare `[[raw-slug]]`).

## Writing Rules & Workflows

- **Current-State-Only:** Update truth in place; put history in `log.md` (`## [YYYY-MM-DD] op | Title`, newest-first).
- **Pointer-Over-Copy:** Cite canonical sources (`[ref: path:L42]`, `[ref: raw/docs/spec.md]`, `[ref: session YYYY-MM-DD]`) instead of pasting volatile files.
- **Promotion & Human Gate:** Keep findings project-local until validated across **2+ projects**, then promote to global `domain/` or `patterns/` with user approval. Ask before creating or restructuring pages unless requested.
- **Ingest:** Read `raw/` → update `sources/<slug>.md` and affected pages → update `index.md` → prepend `log.md`.
- **Query:** Read `index.md` → load only relevant pages → cite `[[wikilink]]`s.
- **Lint:** Run `python3 ~/.agents/scripts/wiki-lint.py` after substantial edits; confirm **0 errors, 0 warnings** and untouched `raw/`.
