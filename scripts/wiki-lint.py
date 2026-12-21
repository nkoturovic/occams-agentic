#!/usr/bin/env python3
"""Lint a Karpathy-style LLM wiki (stdlib-only Python 3).

Checks:
- Dead & ambiguous wikilinks (bare [[slug]] never resolves against raw/; [[raw/...]] & [[log]] valid)
- Orphan pages & index coverage
- Frontmatter created/updated ISO dates, valid type: enum, related: list/slugs, and raw/ sources:
- Unexpected vault root junk directories (e.g., Clippings/, Untitled/)
- Missing project paths & stale project pages vs git HEAD
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

VALID_TYPES = {
    "concept", "entity", "source-summary", "comparison",
    "project", "domain", "pattern", "language",
}
EXPECTED_ROOT_DIRS = {
    "raw", "concepts", "entities", "projects", "domain",
    "patterns", "languages", "sources", "comparisons",
}
SPECIAL_ROOT_FILES = {"log.md", "AGENTS.md"}
ROOT_CONTENT_FILES = {"index.md", "overview.md"}
ISO_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def is_valid_iso_date(val: Any) -> bool:
    if not isinstance(val, str) or not ISO_DATE_RE.fullmatch(val):
        return False
    try:
        dt.date.fromisoformat(val)
        return True
    except ValueError:
        return False


@dataclass
class Finding:
    level: str  # error | warning | info
    category: str
    message: str


def strip_code(text: str) -> str:
    text = re.sub(r"```.*?```", "", text, flags=re.DOTALL)
    return re.sub(r"`[^`\n]+`", "", text)


def extract_wikilinks(text: str) -> list[str]:
    links: list[str] = []
    for raw in re.findall(r"(?<!!)\[\[([^\]|]+)(?:\|[^\]]+)?\]\]", text):
        base = raw.split("#", 1)[0].strip()
        if base:
            links.append(base)
    return links


def parse_frontmatter(text: str) -> dict[str, Any]:
    norm = text.replace("\r\n", "\n").replace("\r", "\n")
    if not norm.startswith("---\n"):
        return {}
    m = re.search(r"\n---(?:\n|\Z)", norm[4:])
    if not m:
        return {}
    fm_lines = norm[4 : 4 + m.start()].splitlines()
    data: dict[str, Any] = {}
    current_list_key: str | None = None
    for line in fm_lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if current_list_key is not None and re.match(r"^\s*-\s+", line):
            val = re.sub(r"^\s*-\s+", "", line).strip().strip("\"'")
            if isinstance(data[current_list_key], list):
                data[current_list_key].append(val)
            continue
        current_list_key = None
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        key, val = k.strip(), v.strip()
        if not val:
            data[key] = []
            current_list_key = key
        elif val.startswith("[") and val.endswith("]"):
            inner = val[1:-1].strip()
            data[key] = [item.strip().strip("\"'") for item in inner.split(",") if item.strip()] if inner else []
        else:
            data[key] = val.strip("\"'")
    return data


def discover_pages(wiki_root: Path) -> list[Path]:
    pages: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(wiki_root, followlinks=False):
        rel_dir = Path(dirpath).relative_to(wiki_root)
        # Skip hidden dirs (.git, .obsidian, ...) and raw/ at root
        dirnames[:] = sorted(
            d for d in dirnames
            if not d.startswith(".") and not (rel_dir == Path(".") and d == "raw")
        )
        for fn in sorted(filenames):
            if not fn.endswith(".md") or fn.startswith("_"):
                continue
            if rel_dir == Path(".") and fn in SPECIAL_ROOT_FILES:
                continue
            pages.append(Path(dirpath) / fn)
    return sorted(pages)


def build_alias_index(wiki_root: Path, pages: list[Path]) -> dict[str, set[Path]]:
    aliases: dict[str, set[Path]] = {}
    targets = list(pages)
    for special in SPECIAL_ROOT_FILES:
        sp = wiki_root / special
        if sp.is_file():
            targets.append(sp)
    for p in targets:
        rel = p.relative_to(wiki_root).as_posix()
        rel_no_md = rel.removesuffix(".md")
        slug = p.name.removesuffix(".md")
        for alias in (slug, rel, rel_no_md):
            aliases.setdefault(alias, set()).add(p)
    return aliases


def resolve_link(target: str, wiki_root: Path, aliases: dict[str, set[Path]]) -> tuple[bool, set[Path]]:
    norm = target.strip().lstrip("/")
    norm_no_md = norm.removesuffix(".md")
    if norm.startswith("raw/"):
        parts = norm.split("/")
        if any(seg in ("", ".", "..") for seg in parts):
            return False, set()
        cand = wiki_root / norm
        cand_md = wiki_root / f"{norm_no_md}.md"
        return (cand.exists() or cand_md.exists()), set()
    hits = aliases.get(norm) or aliases.get(norm_no_md) or set()
    return bool(hits), hits


def git_head_date(repo_path: Path) -> str:
    try:
        res = subprocess.run(
            ["git", "log", "-1", "--format=%cs"],
            cwd=str(repo_path), capture_output=True, text=True, timeout=5,
        )
        if res.returncode == 0:
            return res.stdout.strip()[:10]
    except Exception:
        pass
    return ""


def lint_wiki(wiki_root: Path) -> list[Finding]:
    findings: list[Finding] = []
    index_file = wiki_root / "index.md"
    if not index_file.is_file():
        return [Finding("error", "index", f"Missing index file: {index_file}")]

    # Check unexpected vault root directories (e.g., Clippings/, Untitled/)
    for child in sorted(wiki_root.iterdir()):
        if child.is_dir() and not child.name.startswith(".") and child.name not in EXPECTED_ROOT_DIRS:
            findings.append(Finding("warning", "unexpected-dir", f"Unexpected vault root directory: {child.name}/"))

    pages = discover_pages(wiki_root)
    aliases = build_alias_index(wiki_root, pages)
    page_keys = {p: p.relative_to(wiki_root).as_posix().removesuffix(".md") for p in pages}
    inbound: dict[str, int] = {k: 0 for k in page_keys.values()}

    # 1) Dead wikilinks & inbound graph
    for p in pages:
        src_key = page_keys[p]
        src_rel = p.relative_to(wiki_root).as_posix()
        text = strip_code(p.read_text(encoding="utf-8", errors="ignore"))
        for target in extract_wikilinks(text):
            ok, resolved = resolve_link(target, wiki_root, aliases)
            if not ok:
                findings.append(Finding("warning", "dead-link", f"{src_rel} -> [[{target}]]"))
            elif len(resolved) > 1:
                candidates = ", ".join(sorted(rp.relative_to(wiki_root).as_posix() for rp in resolved))
                findings.append(
                    Finding("warning", "ambiguous-link", f"{src_rel} -> [[{target}]] matches multiple pages: {candidates}")
                )
            for rp in resolved:
                rkey = page_keys.get(rp)
                if rkey and rkey != src_key:
                    inbound[rkey] += 1

    # 2) Index coverage & orphan detection
    index_links = extract_wikilinks(strip_code(index_file.read_text(encoding="utf-8", errors="ignore")))
    indexed_keys: set[str] = set()
    for link in index_links:
        _, resolved = resolve_link(link, wiki_root, aliases)
        for rp in resolved:
            if rp in page_keys:
                indexed_keys.add(page_keys[rp])

    for p, key in page_keys.items():
        rel = p.relative_to(wiki_root)
        if len(rel.parts) == 1 and p.name in ROOT_CONTENT_FILES:
            continue
        in_index = key in indexed_keys
        has_in = inbound.get(key, 0) > 0
        if not in_index and not has_in:
            findings.append(Finding("warning", "orphan", f"Orphan page (not in index, no inbound links): {rel.as_posix()}"))
        elif not in_index:
            findings.append(Finding("info", "index-coverage", f"Not in index.md (has inbound links): {rel.as_posix()}"))

    # 3) Frontmatter dates, valid type:, related: schema/slugs, traceability
    compiled_slugs: set[str] = set()
    for p in pages:
        rel_no_md = p.relative_to(wiki_root).as_posix().removesuffix(".md")
        compiled_slugs.add(p.name.removesuffix(".md"))
        compiled_slugs.add(rel_no_md)

    for p in pages:
        rel = p.relative_to(wiki_root)
        if len(rel.parts) == 1 and p.name in ROOT_CONTENT_FILES:
            continue
        txt = p.read_text(encoding="utf-8", errors="ignore")
        fm = parse_frontmatter(txt)
        created = fm.get("created")
        updated = fm.get("updated")
        if not created or not updated:
            findings.append(Finding("warning", "frontmatter", f"Missing created/updated in {rel.as_posix()}"))
        if created and not is_valid_iso_date(created):
            findings.append(
                Finding("warning", "frontmatter-date", f"Invalid created date ({created!r}) in {rel.as_posix()} (expected YYYY-MM-DD)")
            )
        if updated and not is_valid_iso_date(updated):
            findings.append(
                Finding("warning", "frontmatter-date", f"Invalid updated date ({updated!r}) in {rel.as_posix()} (expected YYYY-MM-DD)")
            )
        page_type = fm.get("type")
        if not isinstance(page_type, str) or page_type not in VALID_TYPES:
            findings.append(Finding("warning", "frontmatter-type", f"Invalid or missing type ({page_type!r}) in {rel.as_posix()}"))
        if "related" in fm:
            related = fm["related"]
            if not isinstance(related, list):
                findings.append(
                    Finding(
                        "warning",
                        "frontmatter-related",
                        f"related: must be a YAML list in {rel.as_posix()} (got {type(related).__name__})",
                    )
                )
            else:
                for item in related:
                    slug_ref = item.strip() if isinstance(item, str) else ""
                    if not slug_ref or slug_ref not in compiled_slugs:
                        findings.append(
                            Finding("warning", "broken-related-slug", f"Unresolved related slug ({item!r}) in {rel.as_posix()}")
                        )
        sources = fm.get("sources")
        source_items = sources if isinstance(sources, list) else ([sources] if isinstance(sources, str) and sources.strip() else [])
        for item in source_items:
            if not isinstance(item, str):
                continue
            src_ref = item.strip()
            if src_ref.startswith("[[") and src_ref.endswith("]]"):
                src_ref = src_ref[2:-2].split("|", 1)[0].split("#", 1)[0].strip()
            if "://" in src_ref:
                continue
            if src_ref.startswith("raw/"):
                target = src_ref.rstrip("/")
                if not target.startswith("raw/"):
                    target = src_ref
                ok, _ = resolve_link(target, wiki_root, aliases)
                if not ok:
                    findings.append(
                        Finding("warning", "broken-source", f"Broken source reference ({item!r}) in {rel.as_posix()}")
                    )
        has_sources = bool(sources) if isinstance(sources, list) else bool(str(sources or "").strip("[] "))
        if not (has_sources or "## Related" in txt or "## References" in txt or "[ref:" in txt):
            findings.append(Finding("info", "traceability", f"No source attribution in {rel.as_posix()}"))

    # 4) Project paths & git HEAD staleness
    projects_dir = wiki_root / "projects"
    if projects_dir.is_dir():
        for p in sorted(projects_dir.glob("*.md")):
            if p.name.startswith("_"):
                continue
            txt = p.read_text(encoding="utf-8", errors="ignore")
            fm = parse_frontmatter(txt)
            updated = str(fm.get("updated") or "")
            m = re.search(r"^-\s*\*{0,2}Path:?\*{0,2}:?\s*`([^`]+)`\s*$", txt, flags=re.MULTILINE)
            if not m:
                continue
            raw_path = m.group(1)
            proj = Path(raw_path).expanduser()
            rel_s = p.relative_to(wiki_root).as_posix()
            if not proj.exists():
                findings.append(Finding("warning", "project-path", f"Project path does not exist: {rel_s} -> {raw_path}"))
                continue
            head_date = git_head_date(proj)
            if is_valid_iso_date(updated) and head_date and head_date > updated:
                findings.append(Finding("warning", "stale-project-page", f"{rel_s} updated={updated}, git HEAD={head_date}"))

    return findings


def main() -> int:
    parser = argparse.ArgumentParser(description="Lint a Karpathy-style LLM wiki")
    parser.add_argument("--wiki-dir", default=None, help="Path to wiki root (default: $AGENTS_HOME/wiki or ~/.agents/wiki)")
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON report")
    args = parser.parse_args()

    if args.wiki_dir:
        wiki_root = Path(args.wiki_dir).expanduser().resolve()
    else:
        agents_home = os.environ.get("AGENTS_HOME")
        wiki_root = (Path(agents_home).expanduser() / "wiki" if agents_home else Path.home() / ".agents" / "wiki").resolve()

    findings = lint_wiki(wiki_root)
    counts = {"error": 0, "warning": 0, "info": 0}
    for f in findings:
        counts[f.level] = counts.get(f.level, 0) + 1

    if args.as_json:
        print(json.dumps({"counts": counts, "findings": [f.__dict__ for f in findings]}, indent=2))
        return 1 if counts["error"] > 0 else 0

    print(f"Wiki Lint Report ({wiki_root})")
    print(f"  errors: {counts['error']}  warnings: {counts['warning']}  info: {counts['info']}\n")
    if not findings:
        print("  All clean.")
    else:
        icons = {"error": "✗", "warning": "⚠", "info": "•"}
        for f in findings:
            print(f"  {icons.get(f.level, '-')} [{f.category}] {f.message}")
    return 1 if counts["error"] > 0 else 0


if __name__ == "__main__":
    raise SystemExit(main())
