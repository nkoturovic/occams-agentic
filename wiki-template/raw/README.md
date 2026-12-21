# Raw Sources

Immutable source documents. Read-only for agents (except `git clone`/`git pull` inside `repos/`).

Create subdirectories on demand: `articles/`, `docs/`, `papers/`, `user/`, plus `repos/` (symlink to `../../repos/`).

**Naming:** `YYYY-MM-DD_slug.ext`

After adding a source, ingest it into `sources/<slug>.md` and reference it with explicit `[[raw/...]]` links.
