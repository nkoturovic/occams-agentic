# LLM Wiki Schema

A persistent, compounding knowledge base following the 3-layer Karpathy pattern:
1. **`raw/`** — Immutable source documents. Agents read, never edit or delete (exception: `git clone`/`git pull` inside `repos/`).
2. **`wiki/`** — Compiled Markdown pages owned by the agent and curated with the human.
3. **`AGENTS.md`** — This schema defining page conventions, hygiene, and workflows.

Ephemeral outputs belong in `~/.agents/scratch/` (outside the vault).

## Layout & Vault Hygiene

```
~/.agents/wiki/
├── AGENTS.md          # This schema
├── index.md           # Master routing catalog
├── log.md             # Newest-first activity log (skim top ~80 lines)
├── overview.md        # High-level synthesis
├── concepts/          # Architectural concepts
├── domain/            # Cross-project facts
├── entities/          # People, orgs, tools
├── patterns/          # Proven reusable patterns
├── projects/          # Per-project summaries (link to local .agents/wiki/)
├── sources/           # Summaries of ingested raw sources
└── raw/               # Immutable sources (articles/, docs/, papers/, user/, repos/ -> ../../repos)
```

- **No root junk directories:** Never create `Clippings/`, `Untitled/`, `Templates/`, or `Attachments/` at the vault root. Place incoming clippings and docs under `raw/<category>/` with `YYYY-MM-DD_slug.ext` filenames.
- **Two-tier symmetry:** Projects may keep a gitignored `.agents/wiki/` linked bidirectionally from `projects/<slug>.md`.
- **`legacy-frozen` exception:** Never modify tracked or `legacy-frozen` `.agents/` trees inside repositories.

## Page Frontmatter Schema

Every non-root compiled page MUST begin with flat YAML frontmatter:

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

- Use valid YAML lists for `related:` (`[slug-1, slug-2]` or indented `- slug-1`), never nested `[[...]]` inside YAML.
- In body prose, link compiled pages with `[[slug]]` and raw files explicitly with `[[raw/path/to/file]]` (never bare `[[raw-slug]]`).

## Writing Rules

- **Current-State-Only:** Pages document current truth, not chronological changelogs. Replace superseded facts in place; keep historical records in `log.md`.
- **Pointer-Over-Copy:** Cite canonical code, configs, and raw docs (`[ref: path/to/file:L42]`, `[ref: raw/docs/spec.md]`, `[ref: session YYYY-MM-DD]`) instead of pasting bulky volatile files into wiki prose.
- **Newest-First `log.md`:** Prepend new entries right after the `# Wiki Log` header using `## [YYYY-MM-DD] op | Title`. When checking recent activity, skim only the top ~80 lines.
- **Promotion Rule:** Keep knowledge project-local until validated across **2+ projects**, then promote to global `domain/` or `patterns/` with explicit user approval.
- **Human Gate:** Ask before creating or restructuring pages unless the user already requested the wiki update.

## Core Workflows

1. **Ingest:** Read source in `raw/` → create/update `sources/<slug>.md` → update affected concept/entity/project pages → update `index.md` → prepend `log.md`.
2. **Query:** Read `index.md` → load only relevant pages → answer with `[[wikilink]]` citations → file durable findings if worthwhile.
3. **Lint:** Run `python3 ~/.agents/scripts/wiki-lint.py` after substantial edits; confirm **0 errors, 0 warnings** and verify `raw/` is untouched.
