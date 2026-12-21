#!/usr/bin/env python3
"""Initialize a project workspace (root AGENTS.md + minimal .agents/ + global wiki page)."""

from __future__ import annotations

import argparse, datetime as dt, json, os, re, shutil, subprocess, sys, unicodedata
from pathlib import Path

FENCE_OPEN_RE = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")
INLINE_CODE_RE = re.compile(r"(?<!`)(`+)(?!`)[^\n]*?(?<!`)\1(?!`)")


def strip_code(text: str) -> str:
    out: list[str] = []
    fence_char, fence_len = "", 0
    for line in text.replace("\r\n", "\n").replace("\r", "\n").splitlines():
        if fence_char:
            stripped = line.lstrip(" ")
            if len(line) - len(stripped) <= 3 and stripped.startswith(fence_char * fence_len):
                if not stripped.lstrip(fence_char).strip(" \t"):
                    fence_char, fence_len = "", 0
            continue
        if m := FENCE_OPEN_RE.match(line):
            marker, info = m.group(1), m.group(2)
            if marker[0] == "~" or "`" not in info:
                fence_char, fence_len = marker[0], len(marker)
                continue
        out.append(INLINE_CODE_RE.sub("", line))
    return "\n".join(out)


def slugify(name: str) -> str:
    """Letters, marks, and digits of any script stay; each run of anything else becomes one hyphen."""
    kept = (ch if unicodedata.category(ch)[0] in "LMN" else "-" for ch in unicodedata.normalize("NFC", name).lower())
    return re.sub(r"-+", "-", "".join(kept)).strip("-") or "project"


def resolve_agents_home() -> Path:
    raw = os.environ.get("AGENTS_HOME")
    return Path(raw).expanduser().resolve() if raw else (Path.home() / ".agents").resolve()


def legacy_or_tracked_agents(project_path: Path) -> str | None:
    local = project_path / ".agents"
    for marker in ("legacy-frozen", ".legacy-frozen", "LEGACY-FROZEN"):
        if os.path.lexists(local / marker): return f"found .agents/{marker}"
    if ((project_path / ".git").exists() or local.exists()) and shutil.which("git"):
        try:
            res = subprocess.run(["git", "-C", str(project_path), "ls-files", "--", ".agents"], capture_output=True, text=True, timeout=5)
            if res.returncode == 0 and res.stdout.strip(): return ".agents/ has git-tracked files"
        except (subprocess.SubprocessError, OSError):
            pass
    return None


def other_owner(page: Path, project_path: Path) -> str | None:
    """The path of a different project on this machine that the wiki page already describes."""
    text = page.read_text(encoding="utf-8", errors="ignore") if page.is_file() else ""
    if m := re.search(r"^-\s*\*{0,2}Path:?\*{0,2}:?\s*`([^`]+)`\s*$", text, flags=re.MULTILINE):
        owner = os.path.expanduser(m.group(1))
        if os.path.exists(owner) and Path(owner).resolve() != project_path: return owner
    return None


def project_page_text(slug: str, name: str, path: Path, local: bool) -> str:
    today = dt.date.today().isoformat()
    local_line = f"- Local workspace: `{path}/.agents/`\n" if local else ""
    summary = json.dumps(f"Working memory for {name}", ensure_ascii=False)
    return (
        f"---\nsummary: {summary}\ntype: project\ntags: [{slug}, project-memory]\n"
        f"sources: []\nrelated: []\ncreated: {today}\nupdated: {today}\nconfidence: medium\n---\n\n"
        f"# {name}\n\n- Path: `{path}`\n{local_line}- Purpose: [fill in]\n\n"
        f"## Current Context\n- Goals: [fill in]\n- Constraints: [fill in]\n\n## References\n- [ref: session {today}]\n\n## Related\n- [fill in]\n"
    )


def update_index(index_path: Path, slug: str, name: str, dry_run: bool) -> bool:
    text = index_path.read_text(encoding="utf-8") if index_path.exists() else "# Wiki Index\n\n## Projects\n"
    stripped = strip_code(text)
    esc = re.escape(slug)
    if (re.search(rf"(?<!!)\[\[\s*/?(?:projects/)?{esc}(?:\.md)?(?:#[^\]|]*)?(?:\|[^\]]*)?\s*\]\]", stripped)
            or re.search(rf"(?<!!)\[[^\]\n]+\]\(\s*<?(?:\./)?(?:projects/)?{esc}(?:\.md)?(?:#[^)>\s]*)?>?(?:\s+\"[^\"\n]*\")?\s*\)", stripped)):
        return False
    m = re.search(r"^## Projects[ \t]*$", text, flags=re.MULTILINE)
    if not m:
        text = text.rstrip("\n") + "\n\n## Projects\n"
        m = re.search(r"^## Projects[ \t]*$", text, flags=re.MULTILINE)
        assert m is not None
    idx = m.end()
    pos = len(text) if (nxt := text.find("\n## ", idx)) == -1 else nxt
    sec = re.sub(r"\n\((?:Add per-project pages|none yet)[^\n]*\)", "", text[idx:pos])
    before = text[:idx] + sec
    if not before.endswith("\n"): before += "\n"
    if not dry_run:
        index_path.parent.mkdir(parents=True, exist_ok=True)
        index_path.write_text(before + f"- [[{slug}]] — {name}\n" + text[pos:], encoding="utf-8")
    return True


def prepend_log(log_path: Path, name: str, path: Path, slug: str, dry_run: bool) -> None:
    if dry_run: return
    today = dt.date.today().isoformat()
    entry = f"## [{today}] init-project | {name}\nPath: {path}\nPage: projects/{slug}.md\nNotes: Initialized project wiki entry.\n\n"
    log_path.parent.mkdir(parents=True, exist_ok=True)
    if not log_path.exists():
        log_path.write_text("# Wiki Log\n\n" + entry, encoding="utf-8"); return
    text = log_path.read_text(encoding="utf-8")
    if m := re.search(r"^## \[", text, flags=re.MULTILINE):
        updated = text[: m.start()] + entry + text[m.start() :]
    else:
        updated = text + ("" if text.endswith("\n\n") else ("\n" if text.endswith("\n") else "\n\n")) + entry
    log_path.write_text(updated, encoding="utf-8")


def update_gitignore(project_path: Path, dry_run: bool) -> bool:
    if not (project_path / ".git").exists(): return False
    gi = project_path / ".gitignore"
    text = gi.read_text(encoding="utf-8") if gi.exists() else ""
    if {".agents/", ".agents", "/.agents/", "/.agents"} & {ln.strip() for ln in text.splitlines()}: return False
    if not dry_run:
        prefix = "" if not text or text.endswith("\n") else "\n"
        with gi.open("a", encoding="utf-8") as fh:
            fh.write(f"{prefix}\n# AI agent workspace\n.agents/\n")
    return True


def validate_targets(project_path: Path, wiki_root: Path, page: Path, local: bool) -> str | None:
    if (wiki_root.is_symlink() and not wiki_root.exists()) or (wiki_root.exists() and not wiki_root.is_dir()):
        return f"invalid wiki root: {wiki_root}"
    if page.parent.is_symlink() or (page.parent.exists() and not page.parent.is_dir()):
        return f"refusing to use symlink or non-directory: {page.parent}"
    if page.is_symlink() and not page.exists():
        return f"refusing to follow dangling symlink: {page}"
    if page.exists() and not page.is_file():
        return f"refusing to use non-regular file: {page}"
    for wf in (wiki_root / "index.md", wiki_root / "log.md"):
        if wf.is_symlink() or (wf.exists() and not wf.is_file()):
            return f"refusing to write symlink or non-regular file: {wf}"
    if local:
        local_root = project_path / ".agents"
        local_wiki = local_root / "wiki"
        for d in (local_root, local_wiki, local_wiki / "raw", local_root / "repos", local_root / "scratch", local_root / "skills"):
            if d.is_symlink() or (d.exists() and not d.is_dir()):
                return f"refusing to use symlink or non-directory: {d}"
        for fp in (project_path / "AGENTS.md", local_wiki / "index.md", local_wiki / "log.md"):
            if fp.is_symlink() and not fp.exists():
                return f"refusing to follow dangling symlink: {fp}"
            if fp.exists() and not fp.is_file():
                return f"refusing to use non-regular file: {fp}"
        if (project_path / ".git").exists():
            gi = project_path / ".gitignore"
            if gi.is_symlink() or (gi.exists() and not gi.is_file()):
                return f"refusing to write symlink or non-regular file: {gi}"
    return None


def main() -> int:
    p = argparse.ArgumentParser(description="Initialize a project workspace and global wiki entry")
    p.add_argument("--project-path", default=str(Path.cwd()), help="Project directory (default: cwd)")
    p.add_argument("--name", default=None, help="Override project display name")
    p.add_argument("--no-local", action="store_true", help="Only update global wiki; skip local AGENTS.md and .agents/")
    p.add_argument("--dry-run", action="store_true", help="Print planned changes without writing anything")
    p.add_argument("-q", "--quiet", action="store_true", help="Suppress non-error output")
    args = p.parse_args()

    project_path = Path(args.project_path).expanduser().resolve()
    if not project_path.is_dir():
        print(f"[ERROR] Invalid project path: {project_path}", file=sys.stderr); return 1
    agents_home = resolve_agents_home()
    if project_path in (Path("/"), Path.home().resolve(), agents_home):
        print(f"[ERROR] Refusing to initialize project at protected path: {project_path}", file=sys.stderr); return 1

    raw_name = args.name if args.name is not None else project_path.name
    if not raw_name.strip() or any(ord(c) < 0x20 or ord(c) == 0x7F for c in raw_name):
        print(f"[ERROR] Invalid project name (empty or contains control characters): {raw_name!r}", file=sys.stderr); return 1
    name = raw_name.strip()
    slug, wiki_root, actions = slugify(name), agents_home / "wiki", []
    page = wiki_root / "projects" / f"{slug}.md"

    if err := validate_targets(project_path, wiki_root, page, not args.no_local):
        print(f"[ERROR] {err}", file=sys.stderr); return 1
    if not args.no_local and (reason := legacy_or_tracked_agents(project_path)):
        print(f"[ERROR] Refusing to modify tracked or legacy-frozen .agents/ in {project_path} ({reason}); use --no-local for global wiki only", file=sys.stderr)
        return 1
    if owner := other_owner(page, project_path):
        print(f"[ERROR] projects/{slug}.md already describes {owner}; pass --name to give this project its own page", file=sys.stderr); return 1

    if not os.path.lexists(page):
        actions.append(f"create global wiki page: {page}")
        if not args.dry_run:
            page.parent.mkdir(parents=True, exist_ok=True)
            page.write_text(project_page_text(slug, name, project_path, not args.no_local), encoding="utf-8")
        prepend_log(wiki_root / "log.md", name, project_path, slug, args.dry_run)
        actions.append(f"log entry in: {wiki_root / 'log.md'}")

    if update_index(wiki_root / "index.md", slug, name, args.dry_run):
        actions.append(f"register [[{slug}]] in: {wiki_root / 'index.md'}")

    if not args.no_local:
        local_root, local_wiki = project_path / ".agents", project_path / ".agents" / "wiki"
        for d in (local_wiki / "raw", local_root / "repos", local_root / "scratch", local_root / "skills"):
            if not d.exists():
                actions.append(f"mkdir: {d}")
                if not args.dry_run: d.mkdir(parents=True, exist_ok=True)
        raw_repos = local_wiki / "raw" / "repos"
        if not raw_repos.exists() and not raw_repos.is_symlink():
            actions.append(f"symlink: {raw_repos} -> ../../repos")
            if not args.dry_run: raw_repos.symlink_to("../../repos", target_is_directory=True)
        for fp, body in (
            (project_path / "AGENTS.md", f"# {name}\n\n## Project Paths\n- Global wiki page: `~/.agents/wiki/projects/{slug}.md`\n"
             "- Local workspace: `.agents/` (`wiki/`, `repos/`, `scratch/`, `skills/`)\n- Global framework: `~/.agents/AGENTS.md`\n\n"
             "## Project Context\n- Purpose: [fill in]\n- Constraints: [fill in]\n"),
            (local_wiki / "index.md", f"# {name} Local Wiki\n\nGlobal page: `~/.agents/wiki/projects/{slug}.md`\n\n## Notes\n"),
            (local_wiki / "log.md", f"# {name} Local Log\n\n"),
        ):
            if not os.path.lexists(fp):
                actions.append(f"create: {fp}")
                if not args.dry_run: fp.write_text(body, encoding="utf-8")
        if update_gitignore(project_path, args.dry_run):
            actions.append(f"append .agents/ to: {project_path / '.gitignore'}")

    if not args.quiet:
        prefix = "[DRY-RUN]" if args.dry_run else "[OK]"
        for line in actions or [f"Nothing to change for {name} ({slug})"]: print(f"{prefix} {line}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
