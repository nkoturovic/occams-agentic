#!/usr/bin/env python3
"""Initialize a project workspace (root AGENTS.md + minimal .agents/ + global wiki page).

Harness-agnostic, stdlib-only Python 3. Respects AGENTS_HOME (default ~/.agents).
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import re
import sys
from pathlib import Path


def slugify(name: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", name.strip().lower()).strip("-") or "project"


def resolve_agents_home() -> Path:
    raw = os.environ.get("AGENTS_HOME")
    return Path(raw).expanduser().resolve() if raw else (Path.home() / ".agents").resolve()


def project_page_text(slug: str, name: str, path: Path, local: bool) -> str:
    today = dt.date.today().isoformat()
    local_line = f"- Local workspace: `{path}/.agents/`\n" if local else ""
    return (
        f"---\n"
        f'summary: "Working memory for {name}"\n'
        f"type: project\n"
        f"tags: [{slug}, project-memory]\n"
        f"sources: []\n"
        f"related: []\n"
        f"created: {today}\n"
        f"updated: {today}\n"
        f"confidence: medium\n"
        f"---\n\n"
        f"# {name}\n\n"
        f"- Path: `{path}`\n"
        f"{local_line}"
        f"- Purpose: [fill in]\n\n"
        f"## Current Context\n"
        f"- Goals: [fill in]\n"
        f"- Constraints: [fill in]\n\n"
        f"## References\n"
        f"- [ref: session {today}]\n"
    )


def project_agents_text(slug: str, name: str) -> str:
    return (
        f"# {name}\n\n"
        f"## Project Paths\n"
        f"- Global wiki page: `~/.agents/wiki/projects/{slug}.md`\n"
        f"- Local workspace: `.agents/` (`wiki/`, `repos/`, `scratch/`, `skills/`)\n"
        f"- Global framework: `~/.agents/AGENTS.md`\n\n"
        f"## Project Context\n"
        f"- Purpose: [fill in]\n"
        f"- Constraints: [fill in]\n"
    )


def update_index(index_path: Path, slug: str, name: str, dry_run: bool) -> bool:
    if index_path.exists():
        text = index_path.read_text(encoding="utf-8")
    else:
        text = "# Wiki Index\n\n## Projects\n"
    link_pat = re.compile(rf"(?<!!)\[\[(?:projects/)?{re.escape(slug)}(?:\.md)?(?:#[^\]|]+)?(?:\|[^\]]+)?\]\]")
    if link_pat.search(text):
        return False
    if "## Projects" not in text:
        text = text.rstrip("\n") + "\n\n## Projects\n"
    idx = text.index("## Projects") + len("## Projects")
    nxt = text.find("\n## ", idx)
    pos = len(text) if nxt == -1 else nxt
    before, after = text[:pos], text[pos:]
    before = re.sub(r"\n\((?:Add per-project pages|none yet)[^\n]*\)", "", before)
    if not before.endswith("\n"):
        before += "\n"
    updated = before + f"- [[{slug}]] — {name}\n" + after
    if not dry_run:
        index_path.parent.mkdir(parents=True, exist_ok=True)
        index_path.write_text(updated, encoding="utf-8")
    return True


def prepend_log(log_path: Path, name: str, path: Path, slug: str, dry_run: bool) -> None:
    today = dt.date.today().isoformat()
    entry = (
        f"## [{today}] init-project | {name}\n"
        f"Path: {path}\n"
        f"Page: projects/{slug}.md\n"
        f"Notes: Initialized project wiki entry.\n\n"
    )
    if dry_run:
        return
    log_path.parent.mkdir(parents=True, exist_ok=True)
    if not log_path.exists():
        log_path.write_text("# Wiki Log\n\n" + entry, encoding="utf-8")
        return
    text = log_path.read_text(encoding="utf-8")
    m = re.search(r"^## \[", text, flags=re.MULTILINE)
    if m:
        updated = text[: m.start()] + entry + text[m.start() :]
    else:
        sep = "" if text.endswith("\n\n") else ("\n" if text.endswith("\n") else "\n\n")
        updated = text + sep + entry
    log_path.write_text(updated, encoding="utf-8")


def update_gitignore(project_path: Path, dry_run: bool) -> bool:
    if not (project_path / ".git").exists():
        return False
    gi = project_path / ".gitignore"
    text = gi.read_text(encoding="utf-8") if gi.exists() else ""
    if {".agents/", ".agents", "/.agents/", "/.agents"} & {line.strip() for line in text.splitlines()}:
        return False
    if not dry_run:
        prefix = "" if not text or text.endswith("\n") else "\n"
        with gi.open("a", encoding="utf-8") as fh:
            fh.write(f"{prefix}\n# AI agent workspace\n.agents/\n")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description="Initialize a project workspace and global wiki entry")
    parser.add_argument("--project-path", default=str(Path.cwd()), help="Project directory (default: cwd)")
    parser.add_argument("--name", default=None, help="Override project display name")
    parser.add_argument("--no-local", action="store_true", help="Only update global wiki; skip local AGENTS.md and .agents/")
    parser.add_argument("--dry-run", action="store_true", help="Print planned changes without writing anything")
    parser.add_argument("-q", "--quiet", action="store_true", help="Suppress non-error output")
    args = parser.parse_args()

    project_path = Path(args.project_path).expanduser().resolve()
    if not project_path.is_dir():
        print(f"[ERROR] Invalid project path: {project_path}", file=sys.stderr)
        return 1
    agents_home = resolve_agents_home()
    if project_path in (Path("/"), Path.home().resolve(), agents_home):
        print(f"[ERROR] Refusing to initialize project at protected path: {project_path}", file=sys.stderr)
        return 1

    name = args.name or project_path.name
    slug = slugify(name)
    wiki_root = agents_home / "wiki"
    page = wiki_root / "projects" / f"{slug}.md"
    actions: list[str] = []

    if not page.exists():
        actions.append(f"create global wiki page: {page}")
        if not args.dry_run:
            page.parent.mkdir(parents=True, exist_ok=True)
            page.write_text(project_page_text(slug, name, project_path, not args.no_local), encoding="utf-8")
        prepend_log(wiki_root / "log.md", name, project_path, slug, args.dry_run)
        actions.append(f"log entry in: {wiki_root / 'log.md'}")

    if update_index(wiki_root / "index.md", slug, name, args.dry_run):
        actions.append(f"register [[{slug}]] in: {wiki_root / 'index.md'}")

    if not args.no_local:
        agents_md = project_path / "AGENTS.md"
        if not agents_md.exists():
            actions.append(f"create project AGENTS.md: {agents_md}")
            if not args.dry_run:
                agents_md.write_text(project_agents_text(slug, name), encoding="utf-8")

        local_root = project_path / ".agents"
        local_wiki = local_root / "wiki"
        local_raw = local_wiki / "raw"
        local_repos = local_root / "repos"
        for d in (local_raw, local_repos, local_root / "scratch", local_root / "skills"):
            if not d.exists():
                actions.append(f"mkdir: {d}")
                if not args.dry_run:
                    d.mkdir(parents=True, exist_ok=True)

        raw_repos = local_raw / "repos"
        if not raw_repos.exists() and not raw_repos.is_symlink():
            actions.append(f"symlink: {raw_repos} -> ../../repos")
            if not args.dry_run:
                raw_repos.symlink_to("../../repos", target_is_directory=True)

        for fpath, body in (
            (local_wiki / "index.md", f"# {name} Local Wiki\n\nGlobal page: `~/.agents/wiki/projects/{slug}.md`\n\n## Notes\n"),
            (local_wiki / "log.md", f"# {name} Local Log\n\n"),
        ):
            if not fpath.exists():
                actions.append(f"create: {fpath}")
                if not args.dry_run:
                    fpath.write_text(body, encoding="utf-8")

        if update_gitignore(project_path, args.dry_run):
            actions.append(f"append .agents/ to: {project_path / '.gitignore'}")

    if not args.quiet:
        prefix = "[DRY-RUN]" if args.dry_run else "[OK]"
        if not actions:
            print(f"{prefix} Nothing to change for {name} ({slug})")
        else:
            for act in actions:
                print(f"{prefix} {act}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
