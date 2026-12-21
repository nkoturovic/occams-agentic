# Raw Sources

Immutable source documents. Agents read from here and never edit or delete files (except `git clone`/`git pull` inside `repos/`).

## Subdirectories

- `articles/` — Web articles and clippings
- `docs/` — Specifications, RFCs, API docs
- `papers/` — Papers and whitepapers
- `repos/` — Symlink to `../../repos/` (cloned reference repositories)
- `user/` — User-supplied notes and reference files

**Filename convention:** `YYYY-MM-DD_slug.ext`

Once added, ask your agent to ingest the file into a compiled summary under `sources/` and link it via explicit `[[raw/...]]` references.
