#!/usr/bin/env python3
"""Lint a Karpathy-style LLM wiki (stdlib-only Python 3)."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import stat
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any

VALID_TYPES = {"concept", "entity", "source-summary", "comparison", "project", "domain", "pattern", "language"}
EXPECTED_ROOT_DIRS = {"raw", "concepts", "entities", "projects", "domain", "patterns", "languages", "sources", "comparisons"}
SPECIAL_ROOT_FILES = {"log.md", "AGENTS.md"}
ROOT_CONTENT_FILES = {"index.md", "overview.md"}
ISO_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
FENCE_OPEN_RE = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")
INLINE_CODE_RE = re.compile(r"(?<!`)(`+)(?!`)[^\n]*?(?<!`)\1(?!`)")


@dataclass
class Finding:
    level: str
    category: str
    message: str


def is_valid_iso_date(val: Any) -> bool:
    if not isinstance(val, str) or not ISO_DATE_RE.fullmatch(val):
        return False
    try:
        dt.date.fromisoformat(val)
        return True
    except ValueError:
        return False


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


def extract_wikilinks(text: str) -> list[str]:
    return [b for raw in re.findall(r"(?<!!)\[\[([^\]|]+)(?:\|[^\]]+)?\]\]", text) if (b := raw.split("#", 1)[0].strip())]


def strip_yaml_comment(s: str) -> str:
    quote, escaped = "", False
    for i, ch in enumerate(s):
        if escaped:
            escaped = False
            continue
        if quote == '"' and ch == "\\":
            escaped = True
            continue
        if ch in ('"', "'"):
            if not quote:
                quote = ch
            elif quote == ch:
                quote = ""
        elif ch == "#" and not quote and (i == 0 or s[i - 1] in (" ", "\t")):
            return s[:i].rstrip()
    return s.rstrip()


def unquote_yaml(s: str) -> str:
    s = s.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in ('"', "'"):
        return re.sub(r'\\(["\\])', r"\1", s[1:-1]) if s[0] == '"' else s[1:-1].replace("''", "'")
    return s


def split_yaml_inline_list(inner: str) -> list[str]:
    items: list[str] = []
    buf: list[str] = []
    quote, i, n = "", 0, len(inner)
    while i < n:
        ch = inner[i]
        if quote == '"':
            if ch == "\\" and i + 1 < n:
                buf.append(ch); buf.append(inner[i + 1]); i += 2; continue
            if ch == '"':
                quote = ""
            buf.append(ch)
        elif quote == "'":
            if ch == "'" and i + 1 < n and inner[i + 1] == "'":
                buf.append("''"); i += 2; continue
            if ch == "'":
                quote = ""
            buf.append(ch)
        else:
            if ch in ('"', "'") and not "".join(buf).strip():
                quote = ch
                buf.append(ch)
            elif ch == ",":
                if item := unquote_yaml("".join(buf)):
                    items.append(item)
                buf = []
            else:
                buf.append(ch)
        i += 1
    if tail := unquote_yaml("".join(buf)):
        items.append(tail)
    return items


def parse_frontmatter(text: str) -> dict[str, Any]:
    norm = text.replace("\r\n", "\n").replace("\r", "\n")
    open_m = re.match(r"^---[ \t]*\n", norm)
    if not open_m:
        return {}
    rest = norm[open_m.end() :]
    close_m = re.search(r"(?:^|\n)---[ \t]*(?:\n|\Z)", rest)
    if not close_m:
        return {}
    data: dict[str, Any] = {}
    list_key: str | None = None
    for line in rest[: close_m.start()].splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        if list_key is not None and re.match(r"^\s*-\s+", line):
            if isinstance(data[list_key], list):
                item = unquote_yaml(strip_yaml_comment(re.sub(r"^\s*-\s+", "", line).strip()))
                data[list_key].append(item)
            continue
        if line[:1] in (" ", "\t"):
            list_key = None
            continue
        list_key = None
        if ":" not in line:
            continue
        k, raw_v = line.split(":", 1)
        k, v = k.strip(), strip_yaml_comment(raw_v.strip())
        if not v:
            data[k], list_key = [], k
        elif v.startswith("[") and v.endswith("]"):
            inner = v[1:-1].strip()
            data[k] = split_yaml_inline_list(inner) if inner else []
        else:
            data[k] = unquote_yaml(v)
    return data


def discover_pages(wiki_root: Path, findings: list[Finding] | None = None) -> list[Path]:
    pages: list[Path] = []
    for dp, dnames, fnames in os.walk(wiki_root, followlinks=False):
        rel = Path(dp).relative_to(wiki_root)
        dnames[:] = sorted(d for d in dnames if not d.startswith(".") and not (rel == Path(".") and d == "raw"))
        for fn in sorted(fnames):
            if fn.endswith(".md") and not fn.startswith("_") and not (rel == Path(".") and fn in SPECIAL_ROOT_FILES):
                p = Path(dp) / fn
                rel_s = p.relative_to(wiki_root).as_posix()
                try:
                    st = os.lstat(p)
                except OSError as e:
                    if findings is not None:
                        findings.append(Finding("warning", "non-regular-file", f"Unreadable entry skipped ({e.strerror or e}): {rel_s}"))
                    continue
                if stat.S_ISLNK(st.st_mode):
                    try:
                        tst = os.stat(p)
                    except OSError:
                        if findings is not None:
                            findings.append(Finding("warning", "non-regular-file", f"Broken symlink skipped: {rel_s}"))
                        continue
                    if not stat.S_ISREG(tst.st_mode):
                        if findings is not None:
                            findings.append(Finding("warning", "non-regular-file", f"Symlink to non-regular file skipped: {rel_s}"))
                        continue
                elif not stat.S_ISREG(st.st_mode):
                    if findings is not None:
                        findings.append(Finding("warning", "non-regular-file", f"Non-regular file skipped: {rel_s}"))
                    continue
                pages.append(p)
    return sorted(pages)


def build_aliases(wiki_root: Path, pages: list[Path]) -> dict[str, set[Path]]:
    aliases: dict[str, set[Path]] = {}
    targets = list(pages) + [p for s in SPECIAL_ROOT_FILES if (p := wiki_root / s).is_file()]
    for p in targets:
        rel = p.relative_to(wiki_root).as_posix()
        for alias in (p.name.removesuffix(".md"), rel, rel.removesuffix(".md")):
            aliases.setdefault(alias, set()).add(p)
    return aliases


def resolve_link(target: str, wiki_root: Path, aliases: dict[str, set[Path]]) -> tuple[bool, set[Path]]:
    norm = target.strip().lstrip("/")
    norm_no_md = norm.removesuffix(".md")
    if norm.startswith("raw/"):
        if any(seg in ("", ".", "..") for seg in norm.split("/")):
            return False, set()
        return ((wiki_root / norm).exists() or (wiki_root / f"{norm_no_md}.md").exists()), set()
    hits = aliases.get(norm) or aliases.get(norm_no_md) or set()
    return bool(hits), hits


def git_head_date(repo_path: Path) -> str:
    try:
        res = subprocess.run(["git", "log", "-1", "--format=%cs"], cwd=str(repo_path), capture_output=True, text=True, timeout=5)
        return res.stdout.strip()[:10] if res.returncode == 0 else ""
    except Exception:
        return ""


def lint_wiki(wiki_root: Path) -> list[Finding]:
    findings: list[Finding] = []
    add = lambda lvl, cat, msg: findings.append(Finding(lvl, cat, msg))
    index_file = wiki_root / "index.md"
    if not index_file.is_file():
        return [Finding("error", "index", f"Missing index file: {index_file}")]

    for child in sorted(wiki_root.iterdir()):
        if child.is_dir() and not child.name.startswith(".") and child.name not in EXPECTED_ROOT_DIRS:
            add("warning", "unexpected-dir", f"Unexpected vault root directory: {child.name}/")

    pages = discover_pages(wiki_root, findings)
    aliases = build_aliases(wiki_root, pages)
    page_keys = {p: p.relative_to(wiki_root).as_posix().removesuffix(".md") for p in pages}
    texts = {p: p.read_text(encoding="utf-8", errors="ignore") for p in pages}
    inbound = {k: 0 for k in page_keys.values()}
    compiled_slugs = {s for p in pages for s in (p.name.removesuffix(".md"), page_keys[p])}

    # 1) Dead & ambiguous wikilinks + inbound graph
    for p in pages:
        src_key, src_rel = page_keys[p], p.relative_to(wiki_root).as_posix()
        for target in extract_wikilinks(strip_code(texts[p])):
            ok, resolved = resolve_link(target, wiki_root, aliases)
            if not ok:
                add("warning", "dead-link", f"{src_rel} -> [[{target}]]")
            elif len(resolved) > 1:
                cands = ", ".join(sorted(rp.relative_to(wiki_root).as_posix() for rp in resolved))
                add("warning", "ambiguous-link", f"{src_rel} -> [[{target}]] matches multiple pages: {cands}")
            for rp in resolved:
                if (rkey := page_keys.get(rp)) and rkey != src_key:
                    inbound[rkey] += 1

    # 2) Index coverage & orphans
    indexed = {
        page_keys[rp]
        for link in extract_wikilinks(strip_code(texts[index_file]))
        for rp in resolve_link(link, wiki_root, aliases)[1]
        if rp in page_keys
    }
    for p, key in page_keys.items():
        rel = p.relative_to(wiki_root)
        if len(rel.parts) == 1 and p.name in ROOT_CONTENT_FILES:
            continue
        rel_s = rel.as_posix()
        if key not in indexed and inbound[key] == 0:
            add("warning", "orphan", f"Orphan page (not in index, no inbound links): {rel_s}")
        elif key not in indexed:
            add("info", "index-coverage", f"Not in index.md (has inbound links): {rel_s}")

        # 3) Frontmatter schema, dates, type, related, sources, traceability
        txt, fm = texts[p], parse_frontmatter(texts[p])
        created, updated = fm.get("created"), fm.get("updated")
        if not created or not updated:
            add("warning", "frontmatter", f"Missing created/updated in {rel_s}")
        for field, val in (("created", created), ("updated", updated)):
            if val and not is_valid_iso_date(val):
                add("warning", "frontmatter-date", f"Invalid {field} date ({val!r}) in {rel_s} (expected YYYY-MM-DD)")
        ptype = fm.get("type")
        if not isinstance(ptype, str) or ptype not in VALID_TYPES:
            add("warning", "frontmatter-type", f"Invalid or missing type ({ptype!r}) in {rel_s}")
        if "related" in fm:
            related = fm["related"]
            if not isinstance(related, list):
                add("warning", "frontmatter-related", f"related: must be a YAML list in {rel_s} (got {type(related).__name__})")
            else:
                for item in related:
                    if not (isinstance(item, str) and item.strip() in compiled_slugs):
                        add("warning", "broken-related-slug", f"Unresolved related slug ({item!r}) in {rel_s}")
        sources = fm.get("sources")
        src_items = sources if isinstance(sources, list) else ([sources] if isinstance(sources, str) and sources.strip() else [])
        for item in src_items:
            if not isinstance(item, str):
                continue
            ref = item.strip()
            if ref.startswith("[[") and ref.endswith("]]"):
                ref = ref[2:-2].split("|", 1)[0].split("#", 1)[0].strip()
            if "://" not in ref and ref.startswith("raw/"):
                target = ref.rstrip("/") if ref.rstrip("/").startswith("raw/") else ref
                if not resolve_link(target, wiki_root, aliases)[0]:
                    add("warning", "broken-source", f"Broken source reference ({item!r}) in {rel_s}")
        has_sources = bool(sources) if isinstance(sources, list) else bool(str(sources or "").strip("[] "))
        if not (has_sources or "## Related" in txt or "## References" in txt or "[ref:" in txt):
            add("info", "traceability", f"No source attribution in {rel_s}")

        # 4) Project paths & git HEAD staleness
        if len(rel.parts) == 2 and rel.parts[0] == "projects":
            if m := re.search(r"^-\s*\*{0,2}Path:?\*{0,2}:?\s*`([^`]+)`\s*$", txt, flags=re.MULTILINE):
                proj = Path(m.group(1)).expanduser()
                if not proj.exists():
                    add("warning", "project-path", f"Project path does not exist: {rel_s} -> {m.group(1)}")
                elif is_valid_iso_date(updated) and (head := git_head_date(proj)) and head > str(updated):
                    add("warning", "stale-project-page", f"{rel_s} updated={updated}, git HEAD={head}")
    return findings


def main() -> int:
    p = argparse.ArgumentParser(description="Lint a Karpathy-style LLM wiki")
    p.add_argument("--wiki-dir", default=None, help="Path to wiki root (default: $AGENTS_HOME/wiki or ~/.agents/wiki)")
    p.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON report")
    args = p.parse_args()
    if args.wiki_dir:
        wiki_root = Path(args.wiki_dir).expanduser().resolve()
    else:
        ah = os.environ.get("AGENTS_HOME")
        wiki_root = (Path(ah).expanduser() / "wiki" if ah else Path.home() / ".agents" / "wiki").resolve()

    findings = lint_wiki(wiki_root)
    counts = {"error": 0, "warning": 0, "info": 0}
    for f in findings:
        counts[f.level] = counts.get(f.level, 0) + 1
    if args.as_json:
        print(json.dumps({"counts": counts, "findings": [f.__dict__ for f in findings]}, indent=2))
        return 1 if counts["error"] > 0 else 0
    print(f"Wiki Lint Report ({wiki_root})\n  errors: {counts['error']}  warnings: {counts['warning']}  info: {counts['info']}\n")
    if not findings:
        print("  All clean.")
    else:
        icons = {"error": "✗", "warning": "⚠", "info": "•"}
        for f in findings:
            print(f"  {icons.get(f.level, '-')} [{f.category}] {f.message}")
    return 1 if counts["error"] > 0 else 0


if __name__ == "__main__":
    raise SystemExit(main())
