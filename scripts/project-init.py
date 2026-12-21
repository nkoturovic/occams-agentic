#!/usr/bin/env python3
"""Initialize a project workspace (root AGENTS.md + minimal .agents/ + global wiki page)."""

from __future__ import annotations

import argparse, datetime as dt, json, os, re, shutil, subprocess, sys, unicodedata
from pathlib import Path

FENCE_OPEN_RE = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")
INLINE_CODE_RE = re.compile(r"(?<!`)(`+)(?!`)[^\n]*?(?<!`)\1(?!`)")


def unfenced(text: str) -> list[str]:
    """The lines of a Markdown text outside its fenced code blocks."""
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
        out.append(line)
    return out


def strip_code(text: str) -> str:
    return "\n".join(INLINE_CODE_RE.sub("", line) for line in unfenced(text))


def slugify(name: str) -> str:
    """Letters, marks, and digits of any script stay; each run of anything else becomes one hyphen."""
    kept = (ch if unicodedata.category(ch)[0] in "LMN" else "-" for ch in unicodedata.normalize("NFC", name).lower())
    return re.sub(r"-+", "-", "".join(kept)).strip("-") or "project"


def unwritable(ch: str) -> bool:
    """Control characters, line separators, and undecodable bytes: a one-line Markdown entry cannot hold them."""
    return unicodedata.category(ch) in ("Cc", "Cs", "Zl", "Zp")


def squared(path: str) -> str:
    """Absolute and free of `//`, `/./`, `/../`, and a trailing slash, links left as they are. (normpath alone keeps a leading `//`.)"""
    return re.sub(r"^/+", "/", os.path.abspath(path))


def behind_symlink(given: str, home: str) -> bool:
    """Whether given, a squared path, is a symlink or passes through one that lies below $HOME; links above $HOME (/home, /var)
    are the system's. Where a component lies is asked of the file system, so no other spelling of $HOME hides it."""
    cur = os.sep
    for part in given.strip(os.sep).split(os.sep):
        below = bool(home) and (os.path.realpath(cur) + os.sep).startswith(os.path.realpath(home).rstrip(os.sep) + os.sep)
        cur = os.path.join(cur, part)
        if os.path.islink(cur) and (below or cur == given): return True
    return False


def resolve_agents_home() -> tuple[Path, str | None]:
    """(AGENTS_HOME, what is wrong with it). The rule is bootstrap.sh's: not a symlink, nor reached through one below $HOME."""
    raw = os.path.expanduser(os.environ.get("AGENTS_HOME") or str(Path.home() / ".agents"))
    given, real = squared(raw), os.path.realpath(raw)
    linked = behind_symlink(given, str(Path.home())) or real != os.path.realpath(given)
    return Path(real), f"AGENTS_HOME ({given}) is a symlink or is reached through one: refusing to follow it to {real}" if linked else None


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


def recorded_path(page: Path) -> str | None:
    """What the `- Path:` line of a wiki page says, made canonical when it is a path. Any other text still means the page is spoken for."""
    text = "\n".join(unfenced(page.read_text(encoding="utf-8", errors="ignore")))  # a path in an example claims nothing
    for m in re.finditer(r"^-[ \t]*\*{0,2}Path(:?)\*{0,2}(:?)[ \t]*(\S[^\n]*)$", text, flags=re.MULTILINE):
        quoted = re.match(r"`([^`]+)`(?!\S)", m.group(3))
        if quoted or m.group(1) or m.group(2):
            value = os.path.expanduser(quoted.group(1) if quoted else m.group(3).strip())
            return os.path.realpath(value) if os.path.isabs(value) and "\0" not in value else value
    return None


def describes(page: Path, project_path: Path) -> bool:
    owner = recorded_path(page)
    return bool(owner) and os.path.isabs(owner) and (owner == str(project_path) or os.path.exists(owner) and os.path.samefile(owner, project_path))


def own_page(page: Path, project_path: Path) -> Path | None:
    """The page that already records this project, under whatever name an earlier version gave it; `page` itself wins."""
    others = [p for p in sorted(page.parent.glob("*.md")) if p != page and not p.name.startswith((".", "_"))]
    return next((p for p in (page, *others) if p.is_file() and not p.is_symlink() and describes(p, project_path)), None)


def name_taken(wiki_root: Path, slug: str) -> str | None:
    """The vault page a bare [[slug]] would also match: links go by file name, whatever the directory, and Obsidian ignores case."""
    names = {"index": "index.md", "log": "log.md", "overview": "overview.md", "agents": "AGENTS.md"}  # every vault has these, or will
    for dp, dirs, files in os.walk(wiki_root):
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and (Path(dp) != wiki_root or d != "raw"))
        for fn in sorted(files):
            if fn.endswith(".md") and not fn.startswith("_"):
                stem = unicodedata.normalize("NFC", fn.removesuffix(".md")).lower()  # as slugify() does
                names.setdefault(stem, (Path(dp) / fn).relative_to(wiki_root).as_posix())
    return names.get(slug)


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
    for d in (wiki_root, page.parent):
        if d.is_symlink() or (d.exists() and not d.is_dir()):
            return f"refusing to use symlink or non-directory: {d}"
    for wf in (page, wiki_root / "index.md", wiki_root / "log.md"):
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
    if any(ch == "`" or unwritable(ch) for ch in str(project_path)):
        print(f"[ERROR] A wiki page cannot record this path (it contains a backtick, a line break, or another control character): {str(project_path)!r}", file=sys.stderr)
        return 1
    agents_home, linked = resolve_agents_home()
    if linked:
        print(f"[ERROR] {linked}", file=sys.stderr); return 1
    if project_path in (Path("/"), Path.home().resolve(), agents_home):
        print(f"[ERROR] Refusing to initialize project at protected path: {project_path}", file=sys.stderr); return 1

    raw_name = args.name if args.name is not None else project_path.name
    if not raw_name.strip() or any(map(unwritable, raw_name)):
        print(f"[ERROR] Invalid project name (empty or contains control characters): {raw_name!r}", file=sys.stderr); return 1
    name = raw_name.strip()
    slug, wiki_root, actions = slugify(name), agents_home / "wiki", []
    page = wiki_root / "projects" / f"{slug}.md"

    if err := validate_targets(project_path, wiki_root, page, not args.no_local):
        print(f"[ERROR] {err}", file=sys.stderr); return 1
    if not args.no_local and (reason := legacy_or_tracked_agents(project_path)):
        print(f"[ERROR] Refusing to modify tracked or legacy-frozen .agents/ in {project_path} ({reason}); use --no-local for global wiki only", file=sys.stderr)
        return 1
    try:
        if own := own_page(page, project_path):
            slug, page = own.name.removesuffix(".md"), own
        elif page.exists():
            owner = recorded_path(page)
            print(f"[ERROR] projects/{slug}.md " + (f"already describes {owner}, not {project_path}" if owner else "does not say which project it describes")
                  + f". If it is this one, make its Path line read: - Path: `{project_path}`\n        If not, pass --name to give this project its own page", file=sys.stderr); return 1
        elif (other := name_taken(wiki_root, slug)):
            print(f"[ERROR] [[{slug}]] would match both projects/{slug}.md and {other}; pass --name to give this project's page another name", file=sys.stderr); return 1
    except OSError as e:
        print(f"[ERROR] Cannot read the wiki: {e}", file=sys.stderr); return 1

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
