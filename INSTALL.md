# Install occams-agentic

## Quick Install (for agents)

```bash
git clone https://github.com/nkoturovic/occams-agentic.git
cd occams-agentic
./bin/bootstrap.sh
```

Done. The framework is now at `~/.agents/`.

To preview without writing files: `./bin/bootstrap.sh --dry-run`

## Prerequisites

Before installing, ensure these are available:

| Tool | Required For | How to Check |
|------|-------------|-------------|
| `git` | Cloning the repo | `git --version` |
| `bash` (≥4) | Running bootstrap (macOS: `brew install bash` — the stock `/bin/bash` 3.2 is refused) | `bash --version` |
| `python3` | Bootstrap manifest parsing (or `jq`), some scripts | `python3 --version` |
| `ffmpeg` | Video/audio processing | `ffmpeg -version` |
| `wget` | First whisper model download | `wget --version` |
| `gh` | PR integration skill | `gh --version` |

Optional but recommended:
- **whisper.cpp** for transcription (via nix or local build)

### Optional API Keys

Most scripts run locally — no external API keys required. The only optional key is for `analyze-video.py` (video analysis fallback for harnesses without native video support):

- `OPENROUTER_API_KEY` — only needed if you use script-based video analysis instead of native model vision

To set up:
```bash
mkdir -p ~/.config/secrets
cp -n env.example ~/.config/secrets/env   # -n won't overwrite existing
chmod 600 ~/.config/secrets/env
# Edit ~/.config/secrets/env — uncomment and fill keys you need
printf '\n[ -f "$HOME/.config/secrets/env" ] && . "$HOME/.config/secrets/env"\n' >> ~/.profile
```

## What Gets Installed

```
~/.agents/
├── AGENTS.md              ← Framework instructions (read by any harness)
├── skills/                ← 6 universal skills
├── scripts/               ← 8 universal scripts
├── conventions/           ← Principles, skill authoring guide
├── wiki/                  ← Wiki template (install-once, then yours)
└── .occams-agentic/
    ├── manifest.json      ← v2 manifest: sha256 of every managed file
    └── backups/           ← Replaced/pruned file backups (mode 700)
```

Your existing `~/.agents/wiki/` is preserved if it already exists.

### Ownership model (manifest v2)

The bootstrap manages exactly the files recorded in
`~/.agents/.occams-agentic/manifest.json`: `AGENTS.md`, every file inside the
shipped skills (dotfiles included), and the top-level `scripts/` and
`conventions/` files. Everything else is **unmanaged** and is never modified
or deleted: your wiki, `repos/`, `scratch/`, your own skills, stray files you
drop inside a managed skill, and any legacy `*.bak.*` files from older
bootstrap versions.

Safety rules on every run:

- **Per-file atomic writes.** Files are written via a same-directory
  `mktemp` temp (created `O_EXCL`, unpredictable name) + mode preservation +
  atomic rename. Skill directories are never swapped or recursively deleted.
  Stale bootstrap-owned temp files/symlinks from interrupted runs are
  cleaned (reserved `.occams-bootstrap-tmp.*` names only, links never
  followed). Special nodes (FIFO/socket/device) at managed paths are warned
  about and retained — never hashed (a FIFO read would block), never
  replaced.
- **Backups before replacement.** Whenever a managed file on disk differs
  from the shipped version, it is copied to
  `.occams-agentic/backups/<UTC stamp>/<path>` (`cp -a`) before being
  replaced. The newest **5 backup generations** are kept (ordered by mtime,
  not name); older ones are rotated out. `.occams-agentic/`, `backups/`, and
  generation dirs are enforced to mode 700 on every real run. Backups cover
  only managed files — keep your own backups of personal data outside that
  scope.
- **Pruning of dropped files.** If a file disappears from the repo (e.g. a
  renamed script), the bootstrap removes it — but only if the previous v2
  manifest lists it. An unmodified prune needs no backup; a file you edited
  is backed up first. Empty owned directories are removed; a directory that
  still holds unmanaged files is retained with a warning.
- **Strict manifest validation.** Manifest reads are all-or-nothing: every
  entry must be an allowlisted path (`AGENTS.md`, `skills/<skill>/…`,
  top-level `scripts/`/`conventions/` files) with an exact
  `sha256:<64 lowercase hex>` value. Absolute paths, `..`/`.`/empty
  segments, doubled slashes, and control characters are rejected; any single
  illegal entry marks the whole manifest corrupt — no ownership is assumed
  and nothing is pruned that run.
- **Symlink safety.** `~/.agents` itself may be a symlink (it is resolved
  read-only; the non-GNU fallback also normalizes `..` in not-yet-existing
  tails so overlap guards cannot be bypassed). Symlinked section roots
  (`skills`, `scripts`, `conventions`, `.occams-agentic`, `backups`) are
  **fatal** — the run refuses before writing anything. A symlinked skill
  root is skipped with a warning; a symlinked deeper ancestor (e.g.
  `skills/x/nested` → elsewhere) skips just the files beneath it, never
  claimed in the manifest. A symlink at a managed file path is backed up and
  replaced by the real file without touching its target. Pruning and backup
  rotation never traverse symlinks.
- **AGENTS_HOME guardrails.** The run refuses an empty `AGENTS_HOME`, `/`,
  your home directory, the source repo itself, and any arrangement where
  source and managed `skills`/`scripts`/`conventions`/internal-state
  directories would overlap. A repo clone under `~/.agents/repos/` is
  explicitly fine.
- **First run / legacy manifests.** If the manifest is missing, corrupt, or
  a legacy v1 (count-only) manifest, the run prints a notice, still backs up
  every divergent destination, prunes **nothing**, and writes a fresh v2
  manifest last. Pruning resumes from the next run.
- **No parser, no prune.** Manifest reading uses `python3` (or `jq`); if
  neither is available, the run degrades to the conservative no-prune path.

Portability: Bash ≥ 4 is the only hard shell requirement. The bootstrap
avoids GNU-only `cp`/`mv`/`rm`/`stat` flags (BSD `stat -f` and `readlink`
fallbacks included) and relies on `find -maxdepth/-mindepth/-print0/-delete`,
which stock macOS `find` supports (confirmed against Apple's published
shell_cmds sources); no generic POSIX portability is claimed. Hashing uses
`sha256sum` or `shasum`. One known soft spot: the manifest JSON is emitted
without a full JSON encoder — if the `VERSION` file or source path somehow
contained control characters, the next run's strict parse would treat the
manifest as corrupt and degrade to the safe no-prune path (notice printed,
nothing deleted) rather than failing outright.

### Another manager owns a skill?

If `~/.agents/skills/.skill-lock.json` (or `~/.agents/.skill-lock.json`)
mentions a shipped skill name, the bootstrap warns that another manager
appears to own it — then installs the occams copy anyway, backing up
divergent files. It never parses or writes the other tool's lock file.

Resolution: let exactly one manager own each skill. Either remove the skill
from the other manager's lock/configuration so its warnings stop, or remove
the occams copy (see Uninstall) if the other manager should win.

## Update

```bash
cd occams-agentic  # your clone directory
git pull
./bin/bootstrap.sh --update
```

`--update` is an alias for a plain install run — install is idempotent and
updates files in place. Unchanged files are skipped (no backup, no rewrite),
your divergent edits are backed up as described above, and the wiki, your
skills, and other unmanaged files are left alone.

## Install for Specific Harness

After installing occams-agentic, add harness-specific integration:

**OpenCode:** Install [occams-code](https://github.com/nkoturovic/occams-code)
```bash
git clone https://github.com/nkoturovic/occams-code.git
cd occams-code
./scripts/install.sh
```

**Claude Code:** Add to `~/.claude/CLAUDE.md`:
```markdown
Follow the conventions in ~/.agents/AGENTS.md
```

**Cursor:** Add to `.cursor/rules/agent-framework.mdc`:
```yaml
---
description: Agent framework conventions
globs: ["*"]
alwaysApply: true
---
Follow ~/.agents/AGENTS.md for project structure and conventions.
```

**Other harnesses:** Reference `~/.agents/AGENTS.md` in your harness's instruction file.

**Codex:** Add to project `AGENTS.md`:
```markdown
Include ~/.agents/AGENTS.md for framework conventions and workspace structure.
```

### Starting a New Project

occams-agentic can initialize project workspaces (AGENTS.md + .agents/ + wiki page) when you open a real project. Obvious temp/scratch folders are skipped unless you explicitly initialize them. How it triggers depends on the harness:

| Harness | Auto-init? | How |
|---------|-----------|-----|
| **OpenCode** | ✅ Confirmed | `oc` launcher asks before init; smart defaults favor real projects and skip temp dirs |
| **Claude Code** | ⚙️ Confirmed | Agent reads global AGENTS.md → asks before running init |
| **Cursor** | ⚙️ Confirmed | Agent reads global AGENTS.md via rules → asks before running init |
| **Codex** | ⚙️ Manual first time | No global instruction loading — run `python3 ~/.agents/scripts/project-init.py` |

For any harness, you can always manually initialize:
```bash
python3 ~/.agents/scripts/project-init.py
```

## Troubleshooting

**bootstrap.sh not found:** Make sure you're in the occams-agentic repo directory.

**Wiki not initialized:** The bootstrap creates wiki structure only if `~/.agents/wiki/index.md` doesn't exist. If you have an existing wiki, it will be preserved.

**Skills not discovered:** Ensure your harness scans `~/.agents/skills/**/SKILL.md`.

**"nothing will be pruned this run" notice:** The manifest was missing,
corrupt, or a legacy v1 install. The run still installed/updated everything
(with backups) and wrote a fresh v2 manifest — nothing was deleted. Pruning
of dropped files resumes on the next run.

**"another manager appears to own skill X" warning:** A `.skill-lock.json`
under `~/.agents/` mentions a shipped skill. See "Another manager owns a
skill?" above — pick one owner per skill.

**"skills/X is a symlink — skipping this skill" warning:** That skill root is
a symlink. The bootstrap never writes through it. Remove the link and rerun
if you want the occams copy installed there.

**"... is a symlink — managed section roots must be real directories"
error:** `skills`, `scripts`, `conventions`, `.occams-agentic`, or its
`backups` directory is a symlink. The run refuses before writing anything.
Replace the link with a real directory (a symlinked `~/.agents` root itself
is fine and is resolved automatically).

**"ancestor '...' is a symlink — skipping" warning:** A directory inside a
managed path (e.g. `skills/<skill>/nested`) is a symlink. Files beneath it
are skipped and not claimed in the manifest; the link target is untouched.

**"destination is a special file (fifo/socket/device)" warning:** Something
that is not a regular file/symlink/directory sits at a managed path. It is
retained and excluded from the manifest; move it away and rerun if you want
the managed file installed there.

## Uninstall

occams-agentic is plain files under `~/.agents/`. **Do not** `rm -rf
~/.agents/skills` — that directory can hold your own skills or another
manager's skills. Remove only what the manifest records.

Run this as a script (or paste the whole block at once). It preflights
**every** manifest entry — path allowlist plus real parent containment —
before deleting anything; any malformed, escaping, or otherwise refused
entry exits nonzero so `set -e` stops the script before the final `rm -rf`.
Symlinks are unlinked, never followed — and a managed entry whose real parent
directory escapes `~/.agents` is refused even when the entry itself is just a
symlink (unlinking it would modify the outside directory). The manifest/backup
store is removed only after managed files are gone:

```bash
set -euo pipefail

# 1. List the managed files — review this output before going further:
python3 - <<'PY'
import json, os
home = os.path.expanduser("~/.agents")
with open(os.path.join(home, ".occams-agentic", "manifest.json")) as fh:
    for rel in json.load(fh).get("managed", {}):
        print(rel)
PY

# 2. Validate ALL entries, then delete exactly those files (all-or-nothing):
python3 - <<'PY'
import json, os, sys

home = os.path.realpath(os.path.expanduser("~/.agents"))
with open(os.path.join(home, ".occams-agentic", "manifest.json")) as fh:
    managed = json.load(fh).get("managed", {})

def allowed(rel):
    if rel.startswith("/") or any(ord(c) < 0x20 or ord(c) == 0x7F for c in rel):
        return False
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts):
        return False
    if rel == "AGENTS.md":
        return True
    if parts[0] in ("scripts", "conventions"):
        return len(parts) == 2
    return parts[0] == "skills" and len(parts) >= 3

problems, plan = [], []
for rel in managed:
    if not allowed(rel):
        problems.append("malformed entry: %r" % rel)
        continue
    p = os.path.join(home, rel)
    # Real-parent containment is checked BEFORE any islink handling: unlinking
    # a final symlink whose parent escapes home would delete a link that lives
    # in the outside directory.
    parent = os.path.realpath(os.path.dirname(p))
    if parent != home and not parent.startswith(home + os.sep):
        problems.append("symlinked parent escapes home: %r" % rel)
        continue
    if os.path.islink(p):
        plan.append(("link", rel, p))      # unlinked, never followed
        continue
    if not os.path.exists(p):
        continue                           # already gone
    if not os.path.isfile(p):
        problems.append("not a regular file/symlink: %r" % rel)
        continue
    plan.append(("file", rel, p))

if problems:
    for pr in problems:
        print("refusing:", pr, file=sys.stderr)
    sys.exit("uninstall aborted — nothing was deleted")

for kind, rel, p in plan:
    os.remove(p)
    print("removed", kind, rel)
PY

# 3. Remove now-empty managed dirs (rmdir only succeeds when empty):
rmdir ~/.agents/skills/*/ ~/.agents/scripts ~/.agents/conventions 2>/dev/null || true

# 4. Only reached if step 2 fully succeeded (set -e): remove the manifest +
#    backup store. Copy backups aside first if you want to keep them.
rm -rf ~/.agents/.occams-agentic
```

Anything left in `skills/` afterwards is unmanaged (yours or another
tool's) — inspect and remove it manually if you want it gone.
`~/.agents/wiki/`, `repos/`, and `scratch/` are your data; the steps above
never touch them.
