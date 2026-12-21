#!/usr/bin/env bash
# occams-agentic bootstrap — safe manifest-v2 lifecycle & harness manager for ~/.agents/
set -euo pipefail

command -v python3 >/dev/null 2>&1 || { printf 'ERROR: bootstrap requires python3 on PATH.\n' >&2; exit 1; }
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
exec python3 -B - "$REPO_ROOT" "$@" <<'PY'
from __future__ import annotations

import argparse, datetime as dt, hashlib, json, os, re, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

BACKUP_KEEP, TMP_PREFIX = 5, ".occams-bootstrap-tmp"
GEN_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z(?:-[0-9]+)?$")
HASH_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
SECTION_ROOTS = ("skills", "scripts", "conventions", "prompts", ".occams-agentic", ".occams-agentic/backups")


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def is_within(path: str, parent: str) -> bool:
    return path == parent or path.startswith(parent.rstrip(os.sep) + os.sep)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return "sha256:" + h.hexdigest()


def lstat_mode(p: Path) -> tuple[str, os.stat_result | None]:
    try:
        st = os.lstat(p)
    except FileNotFoundError:
        return "missing", None
    except NotADirectoryError:
        return "notdir", None
    m = st.st_mode
    if stat.S_ISLNK(m): return "link", st
    if stat.S_ISDIR(m): return "dir", st
    if stat.S_ISREG(m): return "reg", st
    return "other", st


def squared(path: str) -> str:
    """Absolute and free of `//`, `/./`, `/../`, and a trailing slash, links left as they are. (normpath alone keeps a leading `//`.)"""
    return re.sub(r"^/+", "/", os.path.abspath(path))


def plain_path(k: str) -> bool:
    return all(0x20 <= ord(c) <= 0x7E for c in k) and not any(p in ("", ".", "..") for p in k.split("/"))


def valid_key(k: str) -> bool:
    parts = k.split("/")
    return plain_path(k) and (k == "AGENTS.md" or (parts[0] in ("scripts", "conventions", "prompts") and len(parts) == 2) or (parts[0] == "skills" and len(parts) >= 3))


def name_ok(v: object) -> bool:
    """One path component of a harness entry."""
    return isinstance(v, str) and bool(re.fullmatch(r"[A-Za-z0-9._-]+", v)) and v not in (".", "..")


def valid_wiring(path: str, made: object) -> bool:
    """One record of the manifest's "wired": exactly what wire_harnesses() writes. Below $HOME that is <dir>/<file> for the
    instructions and <dir>/<folder>/<name> for a prompt or skill; $HOME itself may be spelled in any script."""
    if not isinstance(made, str) or path != squared(path) or any(ord(c) < 0x20 or 0x7F <= ord(c) <= 0x9F or 0xD800 <= ord(c) <= 0xDFFF for c in path): return False
    kind, _, rel = made.partition(":")
    if not plain_path(rel) or kind not in ("link", "copy"): return False
    (folder, _, name), home = rel.rpartition("/"), os.environ.get("HOME", "")
    if home and is_within(path, base := os.path.realpath(os.path.expanduser(home))):
        *dirs, last = os.path.relpath(path, base).split("/")
        if len(dirs) < (2 if folder else 1) or not all(map(name_ok, dirs)) or not (folder or name_ok(last)): return False
    return rel == "AGENTS.md" or name == path.rpartition("/")[2] and (folder == "prompts" and name.endswith(".md") or (kind, folder) == ("link", "skills"))


def symlink_ancestor(root: Path, rel: str) -> str | None:
    parts, cur = rel.split("/"), root
    for i in range(len(parts) - 1):
        cur = cur / parts[i]
        if cur.is_symlink():
            return "/".join(parts[: i + 1])
    return None


def read_manifest(path: Path) -> tuple[str, str, dict[str, str], dict[str, str]]:
    """(state, installed, managed: file -> hash, wired: harness path -> "link:" or "copy:" and the managed file or skill
    bootstrap placed there). A manifest without "wired" is older than the record: nothing in a harness is known to be ours."""
    kind, _ = lstat_mode(path)
    if kind == "missing": return "missing", "", {}, {}
    if kind == "notdir": die(f"{path.parent.name} exists and is not a directory — managed section roots must be real directories")
    if kind != "reg": return "corrupt", "", {}, {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return "corrupt", "", {}, {}
    if not isinstance(data, dict): return "corrupt", "", {}, {}
    mv = data.get("manifest_version")
    if "manifest_version" not in data or (type(mv) is int and mv == 1): return "v1", "", {}, {}
    if type(mv) is not int or mv != 2: return "unsupported", "", {}, {}
    managed, wired, inst = data.get("managed"), data.get("wired", {}), data.get("installed", "")
    if not isinstance(managed, dict) or not isinstance(wired, dict) or not isinstance(inst, str) or any(ord(c) < 0x20 or ord(c) == 0x7F for c in inst):
        return "corrupt", "", {}, {}
    parsed: dict[str, str] = {}
    for k, v in managed.items():
        if not (isinstance(k, str) and isinstance(v, str) and valid_key(k) and HASH_RE.fullmatch(v)):
            print(f"NOTICE: manifest contains an illegal managed entry ({k!r}) — treating the manifest as corrupt", file=sys.stderr)
            return "corrupt", "", {}, {}
        parsed[k] = v
    for k, v in wired.items():
        if not valid_wiring(k, v):
            print(f"NOTICE: manifest contains an illegal wired entry ({k!r}) — treating the manifest as corrupt", file=sys.stderr)
            return "corrupt", "", {}, {}
    return "ok", inst, parsed, wired


def load_harnesses(*sources: Path) -> dict[str, dict]:
    """Harness registry: the repo's harnesses.json, then the user's (same name overrides, null removes).
    An entry names a config dir under $HOME and what to place in it: {"dir", "instructions"?, "prompts"?, "skills"?,
    "label"?, "copy"? (regular files instead of symlinks), "opt_in"? (wired only with --with NAME)}."""
    table: dict[str, dict] = {}
    for src in sources:
        if lstat_mode(src)[0] != "reg": continue
        try:
            data = json.loads(src.read_text(encoding="utf-8"))
        except Exception as e:
            die(f"{src}: invalid JSON ({e})")
        if not isinstance(data, dict): die(f"{src}: expected an object of harness entries")
        for name, h in data.items():
            if h is None:
                table.pop(name, None); continue
            if not (name_ok(name) and isinstance(h, dict) and set(h) <= {"label", "dir", "instructions", "prompts", "skills", "copy", "opt_in"}
                    and isinstance(h.get("dir"), str) and all(name_ok(part) for part in h["dir"].split("/"))
                    and all(name_ok(h[k]) for k in ("instructions", "prompts", "skills") if k in h)
                    and isinstance(h.get("label", ""), str) and all(isinstance(h.get(k, False), bool) for k in ("copy", "opt_in"))):
                die(f"{src}: invalid harness entry {name!r}")
            table[name] = h
    return table


def behind_symlink(given: str, home: str) -> bool:
    """Whether given, a squared path, is a symlink or passes through one that lies below $HOME; links above $HOME (/home, /var)
    are the system's. Where a component lies is asked of the file system, so no other spelling of $HOME hides it."""
    cur = os.sep
    for part in given.strip(os.sep).split(os.sep):
        below = bool(home) and is_within(os.path.realpath(cur), os.path.realpath(home))
        cur = os.path.join(cur, part)
        if os.path.islink(cur) and (below or cur == given): return True
    return False


def resolve_home(repo_root: str) -> tuple[Path, Path, Path, Path]:
    home = os.environ.get("HOME", "")
    raw = os.environ.get("AGENTS_HOME") or (os.path.join(home, ".agents") if home else "")
    if not raw: die("AGENTS_HOME is empty")
    given = squared(os.path.expanduser(raw))
    ah_s = os.path.realpath(given)
    if ah_s == os.sep: die("AGENTS_HOME must not be /")
    if home and ah_s == os.path.realpath(home): die("AGENTS_HOME must not be your home directory")
    if ah_s == repo_root: die(f"AGENTS_HOME must not equal the source repo ({repo_root})")
    for sec in ("skills", "scripts", "conventions", "prompts"):
        ms, ss = os.path.join(ah_s, sec), os.path.join(repo_root, sec)
        if is_within(ss, ms) or is_within(ms, ss): die(f"managed {sec}/ overlaps source {sec}/ — refusing to run")
    md_s = os.path.join(ah_s, ".occams-agentic")
    if is_within(md_s, repo_root) or is_within(repo_root, md_s): die("internal state dir overlaps source repo — refusing to run")
    if behind_symlink(given, home) or ah_s != os.path.realpath(os.path.expanduser(raw)):  # the latter: a `..` that steps out of a link
        die(f"AGENTS_HOME ({given}) is a symlink or is reached through one — refusing to follow it to {ah_s} (to install there, set AGENTS_HOME to that path)")
    ah = Path(ah_s)
    try:
        kind, _ = lstat_mode(ah)
    except OSError as e:
        die(f"cannot access AGENTS_HOME ({ah}): {e}")
    if kind not in ("missing", "dir"): die(f"AGENTS_HOME ({ah}) exists and is not a directory")
    for rel in SECTION_ROOTS:
        try:
            k, _ = lstat_mode(ah / rel)
        except OSError as e:
            die(f"cannot inspect {rel}: {e}")
        if k == "link": die(f"{rel} is a symlink — managed section roots must be real directories (target left untouched)")
        if k not in ("missing", "dir"): die(f"{rel} exists and is not a directory — managed section roots must be real directories")
    md = Path(md_s)
    return ah, md, md / "manifest.json", md / "backups"


def real_dir(base: Path, rel: str) -> Path | None:
    """base/rel when every component is a real directory: never follow a link out of base."""
    for part in rel.split("/"):
        base = base / part
        if lstat_mode(base)[0] != "dir": return None
    return base


def wiring_home(ah: Path) -> Path | None:
    """$HOME when ah is its ~/.agents: harnesses are wired, and unwired, for that location only."""
    home = os.environ.get("HOME", "") and squared(os.path.expanduser(os.environ["HOME"]))
    return Path(home) if home and str(ah) == os.path.realpath(os.path.join(home, ".agents")) else None


def leads_to(link: Path, target: Path) -> bool:
    """Whether following link hop by hop arrives at target, whatever is there by now: a file, a symlink, or nothing."""
    at = str(link)
    for _ in range(40):  # the system gives up there as well
        if not os.path.islink(at): return False
        aim = os.path.join(os.path.dirname(at), os.readlink(at))
        folder, name = os.path.split(aim)
        at = os.path.realpath(aim) if name in ("", ".", "..") else os.path.join(os.path.realpath(folder), name)
        if at == str(target): return True
    return False


def hash_or_none(path: Path) -> str | None:
    try: return sha256_file(path)
    except OSError: return None


def wiring_key(home: Path, dest: Path) -> str:
    """The path the manifest records for dest: the same one whichever way $HOME is spelled."""
    return os.path.join(os.path.realpath(home), dest.relative_to(home))


NO_RECORD = "no record that bootstrap made it; remove it yourself if you do not need it"


def ours(ah: Path, wired: dict[str, str], managed: dict[str, str]) -> tuple[dict[str, tuple[str, str, Path]], dict[Path, tuple[str, str]]]:
    """The harness entries the manifest records: path -> (kind, managed file or skill, dest) for those nobody has changed since,
    a link with the very text bootstrap wrote or a copy still identical to the managed file; and dest -> (kind, error) for those
    that cannot be checked, which are not touched."""
    home, out, blind = wiring_home(ah), {}, {}
    for path, made in sorted(wired.items()) if home else ():
        kind, _, rel = made.partition(":")
        if not is_within(path, base := os.path.realpath(home)): continue
        dest = home / os.path.relpath(path, base)
        try:
            if not real_dir(home, dest.parent.relative_to(home).as_posix()): continue
            now = lstat_mode(dest)[0]
            if (kind == now == "link" and os.readlink(dest) == str(ah / rel)) or (kind == "copy" and now == "reg" and sha256_file(dest) == managed.get(rel)):
                out[path] = (kind, rel, dest)
        except OSError as e:
            blind[dest] = (kind, e.strerror or str(e))
    return out, blind


def not_ours(harnesses: dict[str, dict], ah: Path, managed: dict[str, str], mine: dict[str, tuple[str, str, Path]],
             blind: dict[Path, tuple[str, str]]) -> dict[Path, tuple[str, str]]:
    """dest -> (kind, reason) for what is, or may be, wiring for these managed files but not known to be bootstrap's: made by
    hand, there before it, wired before the manifest kept a record, or unreadable. Reported, never removed."""
    home, out = wiring_home(ah), {dest: (kind, f"cannot be read: {e}") for dest, (kind, e) in blind.items()}
    prompts = sorted(rel for rel in managed if re.fullmatch(r"prompts/[^/]+\.md", rel))
    skills = sorted({rel.split("/")[1] for rel in managed if re.fullmatch(r"skills/[^/]+/SKILL\.md", rel)})

    def unreadable(where: Path, kind: str, e: OSError) -> None:
        if managed and not any(where == dest or where in dest.parents for dest in out): out[where] = (kind, f"cannot be read: {e.strerror or e}")

    for h in harnesses.values() if home else ():
        try:
            root = real_dir(home, h["dir"])
            if not root: continue
            pairs = [(root / h["instructions"], "AGENTS.md")] if "instructions" in h and "AGENTS.md" in managed else []
            if "prompts" in h and (pdir := real_dir(root, h["prompts"])): pairs += [(pdir / Path(rel).name, rel) for rel in prompts]
            if "skills" in h and (sdir := real_dir(root, h["skills"])): pairs += [(sdir / sk, f"skills/{sk}") for sk in skills]
        except OSError as e:
            unreadable(home / h["dir"], "directory", e); continue
        for dest, rel in pairs:
            if dest in out or wiring_key(home, dest) in mine: continue
            try: kind = lstat_mode(dest)[0]
            except OSError as e:
                unreadable(dest.parent, "directory", e); continue
            try:
                if kind == "link" and leads_to(dest, ah / rel): out[dest] = ("link", NO_RECORD)
                elif kind == "reg" and h.get("copy") and sha256_file(dest) == managed.get(rel): out[dest] = ("copy", NO_RECORD)
            except OSError as e: unreadable(dest, "copy", e)
    return out


def report_kept(kept: dict[Path, tuple[str, str]]) -> int:
    """Print what stays in the harness directories, and why; returns how many of those were unreadable, each of them a warning."""
    for dest, (kind, why) in kept.items():
        if why != NO_RECORD: print(f"WARN: {dest} {why} — left in place", file=sys.stderr)
        print(f"KEEP: harness {kind} {dest} ({why})")
    return sum(why != NO_RECORD for _, why in kept.values())


def run_uninstall(repo: Path, ah: Path, mdir: Path, mfile: Path, args: argparse.Namespace) -> int:
    dry_run = args.dry_run
    state, _, managed, wired = read_manifest(mfile)
    if state != "ok": die(f"cannot uninstall: manifest is {state} — refusing to delete without a valid v2 manifest")
    home_s, problems, plan, edited = str(ah), [], [], []
    for rel in sorted(managed):
        dest = ah / rel
        if not valid_key(rel): problems.append(f"malformed entry: {rel!r}")
        elif not is_within(os.path.realpath(str(dest.parent)), home_s): problems.append(f"symlinked parent escapes home: {rel!r}")
        elif (sa := symlink_ancestor(ah, rel)): problems.append(f"symlinked ancestor {sa!r} for {rel!r}")
        else:
            k, _ = lstat_mode(dest)
            if k == "reg" and sha256_file(dest) != managed[rel]: edited.append(rel)
            elif k in ("link", "reg"): plan.append(("link" if k == "link" else "file", rel, dest))
            elif k != "missing": problems.append(f"not a regular file/symlink ({k}): {rel!r}")
    if problems:
        for pr in problems: print(f"refusing: {pr}", file=sys.stderr)
        die("uninstall aborted — nothing was deleted")
    home_env = os.environ.get("HOME", "")
    links: list[tuple[str, Path]] = []
    kept: dict[Path, tuple[str, str]] = {}
    if not args.no_harness and home_env:
        if not wiring_home(ah):
            print(f"  skipping harness unwiring (custom AGENTS_HOME != {Path(os.path.expanduser(home_env)) / '.agents'})")
        else:
            mine, blind = ours(ah, wired, managed)
            links = [(kind, dest) for kind, _, dest in mine.values()]
            kept = not_ours(load_harnesses(repo / "harnesses.json", ah / "harnesses.json"), ah, managed, mine, blind)
    if dry_run: print("Mode: dry-run uninstall — plan only; nothing will be deleted")
    for rel in edited: print(f"KEEP: {rel} (edited since install)")
    report_kept(kept)
    if dry_run:
        for kind, rel, _ in plan: print(f"REMOVE: {kind} {rel}")
        for kind, dest in links: print(f"REMOVE: {kind} {dest}")
        print("REMOVE: .occams-agentic/ (manifest and backups)")
        return 0
    dirs: set[Path] = set()
    for kind, rel, p in plan:
        os.unlink(p)
        print(f"removed {kind} {rel}")
        cur = p.parent
        while cur != ah and is_within(str(cur), home_s):
            dirs.add(cur); cur = cur.parent
    for d in sorted(dirs, key=lambda x: len(x.parts), reverse=True):
        if d.is_dir() and not d.is_symlink():
            try: d.rmdir()
            except OSError: pass
    for kind, dest in links:
        try:
            os.unlink(dest); print(f"removed harness {kind} {dest}")
        except OSError as e:
            print(f"WARNING: could not remove {dest}: {e}", file=sys.stderr)
    shutil.rmtree(mdir)
    print("removed .occams-agentic/ (manifest and backups)\nUninstall complete (wiki/, repos/, scratch/, edited and unmanaged files preserved).")
    return 0


class Bootstrap:
    def __init__(self, repo: Path, ver: str, ah: Path, mdir: Path, mfile: Path, bdir: Path, args: argparse.Namespace) -> None:
        self.repo, self.ver, self.ah, self.mdir, self.mfile, self.bdir, self.args = repo, ver, ah, mdir, mfile, bdir, args
        self.harnesses = {} if args.no_harness else load_harnesses(repo / "harnesses.json", ah / "harnesses.json")
        self.opted = set(args.with_) | ({"claude"} if args.claude else set())
        if unknown := sorted(self.opted - set(self.harnesses)) if not args.no_harness else []:
            die(f"unknown harness {', '.join(unknown)} (known: {', '.join(sorted(self.harnesses))})")
        self.c = dict(installs=0, updates=0, skips=0, prunes=0, backups=0, warnings=0)
        self.backup_stamp, self.old_installed = "", ""
        self.old_managed, self.new_managed, self.src_path, self.wired = {}, {}, {}, {}
        self.shipped_skills, self.warned, self.temps, self.backup_used = [], set(), set(), set()

    def warn(self, msg: str, once: str | None = None) -> None:
        if once and once in self.warned: return
        if once: self.warned.add(once)
        self.c["warnings"] += 1
        print(f"WARN: {msg}", file=sys.stderr)

    def write_atomic(self, src: Path | bytes, dest: Path, mode: int | None = None) -> None:
        dest.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_s = tempfile.mkstemp(prefix=f"{TMP_PREFIX}.{dest.name}.", dir=str(dest.parent))
        tmp = Path(tmp_s); self.temps.add(tmp)
        try:
            with os.fdopen(fd, "wb") as out:
                if isinstance(src, bytes): out.write(src)
                else:
                    with src.open("rb") as inp: shutil.copyfileobj(inp, out)
            os.chmod(tmp, mode if mode is not None else stat.S_IMODE(os.stat(src).st_mode))
            os.replace(tmp, dest); self.temps.discard(tmp)
        except Exception:
            tmp.unlink(missing_ok=True); self.temps.discard(tmp); raise

    def backup(self, rel: str, src: Path | None = None) -> None:
        parts = rel.split("/")
        if not rel or rel.startswith("/") or any(p in ("", ".", "..") for p in parts):
            die(f"refusing unsafe backup key: {rel!r}")
        if not self.backup_stamp:
            base = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            cand, n = base, 2
            if not self.args.dry_run:
                self.bdir.mkdir(parents=True, exist_ok=True)
                if lstat_mode(self.bdir)[0] != "dir":
                    die(f"backups path is not a real directory: {self.bdir}")
                os.chmod(self.bdir, 0o700)
            while True:
                if lstat_mode(self.bdir / cand)[0] == "missing":
                    if self.args.dry_run:
                        break
                    try:
                        os.mkdir(self.bdir / cand, 0o700)
                        os.chmod(self.bdir / cand, 0o700)
                        break
                    except FileExistsError:
                        pass
                cand, n = f"{base}-{n}", n + 1
            self.backup_stamp = cand
        stamp_dir = self.bdir / self.backup_stamp
        if not self.args.dry_run and lstat_mode(stamp_dir)[0] != "dir":
            die(f"backup generation is not a real directory: {stamp_dir}")
        cur = stamp_dir
        for part in parts[:-1]:
            cur = cur / part
            ck = lstat_mode(cur)[0]
            if ck == "missing":
                if not self.args.dry_run:
                    os.mkdir(cur, 0o700)
            elif ck != "dir":
                die(f"refusing to back up through symlink or non-directory: {cur}")
        out_rel, bpath, n = rel, cur / parts[-1], 2
        while lstat_mode(bpath)[0] != "missing" or out_rel in self.backup_used:
            out_rel, bpath, n = f"{rel}.{n}", cur / f"{parts[-1]}.{n}", n + 1
        if not is_within(os.path.realpath(str(bpath)), os.path.realpath(str(self.bdir))):
            die(f"refusing backup outside backups directory: {bpath}")
        orig = src or (self.ah / rel)
        if not self.args.dry_run:
            if orig.is_symlink():
                os.symlink(os.readlink(orig), bpath)
            else:
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
                fd = os.open(bpath, flags, 0o600)
                try:
                    with os.fdopen(fd, "wb") as out_fh, orig.open("rb") as in_fh:
                        shutil.copyfileobj(in_fh, out_fh)
                except Exception:
                    bpath.unlink(missing_ok=True); raise
                shutil.copystat(orig, bpath, follow_symlinks=False)
        self.backup_used.add(out_rel)
        print(f"BACKUP: {rel} -> .occams-agentic/backups/{self.backup_stamp}/{out_rel}")
        self.c["backups"] += 1

    def cleanup_litter(self) -> None:
        if self.args.dry_run or not self.ah.is_dir(): return
        def rm_tmp(p: Path) -> None:
            if p.name.startswith(TMP_PREFIX + ".") and lstat_mode(p)[0] in ("reg", "link"):
                p.unlink(missing_ok=True)
        for p in self.ah.iterdir(): rm_tmp(p)
        for rname in ("skills", "scripts", "conventions", "prompts", ".occams-agentic"):
            root = self.ah / rname
            if lstat_mode(root)[0] != "dir": continue
            for dp_s, dnames, fnames in os.walk(root, followlinks=False):
                dp = Path(dp_s)
                keep = []
                for d in dnames:
                    if (dp / d).is_symlink(): rm_tmp(dp / d)
                    elif len(dp.parts) - len(root.parts) < 3: keep.append(d)
                dnames[:] = keep
                for fn in fnames: rm_tmp(dp / fn)

    def sync_backup_modes(self, rotate: bool = False) -> None:
        if self.args.dry_run: return
        os.chmod(self.mdir, 0o700)
        if lstat_mode(self.bdir)[0] != "dir": return
        os.chmod(self.bdir, 0o700)
        gens = []
        for ch in self.bdir.iterdir():
            if GEN_RE.fullmatch(ch.name):
                k, st = lstat_mode(ch)
                if k == "dir" and st:
                    os.chmod(ch, 0o700); gens.append((st.st_mtime_ns, ch))
        if rotate:
            for _, old in sorted(gens, key=lambda x: x[0], reverse=True)[BACKUP_KEEP:]:
                shutil.rmtree(old); print(f"  rotated out old backup generation: {old.name}")

    def install_file(self, rel: str, src: Path) -> None:
        dest, shash = self.ah / rel, sha256_file(src)
        if (sa := symlink_ancestor(self.ah, rel)):
            self.warn(f"{rel}: ancestor '{sa}' is a symlink — skipping (target untouched; not claimed in manifest)", f"sa:{sa}"); return
        k, st = lstat_mode(dest)
        if k == "missing":
            print(f"INSTALL: {rel}")
            if not self.args.dry_run: self.write_atomic(src, dest)
            self.c["installs"] += 1; self.new_managed[rel] = shash
        elif k == "notdir": self.warn(f"{rel}: an ancestor path is not a directory — skipped (not claimed in manifest)")
        elif k == "dir": self.warn(f"{rel}: destination is a directory — skipped (not claimed in manifest)")
        elif k == "other": self.warn(f"{rel}: destination is a special file (fifo/socket/device) — retained; not claimed in manifest")
        elif k == "link":
            print(f"UPDATE: {rel} (replaces symlink; target untouched)"); self.backup(rel)
            if not self.args.dry_run: self.write_atomic(src, dest)
            self.c["updates"] += 1; self.new_managed[rel] = shash
        else:
            smode, dmode = stat.S_IMODE(os.stat(src).st_mode), stat.S_IMODE(st.st_mode)  # type: ignore[union-attr]
            if sha256_file(dest) == shash:
                if dmode != smode:
                    print(f"UPDATE: {rel} (mode {dmode:04o} -> {smode:04o})")
                    if not self.args.dry_run: os.chmod(dest, smode)
                    self.c["updates"] += 1
                else:
                    print(f"SKIP: {rel} (identical)"); self.c["skips"] += 1
            else:
                print(f"UPDATE: {rel}"); self.backup(rel)
                if not self.args.dry_run: self.write_atomic(src, dest)
                self.c["updates"] += 1
            self.new_managed[rel] = shash

    def prune(self) -> None:
        # The whole plan comes first: a deletion must not change what is decided next, or a dry run could not foresee it
        gone: dict[str, str] = {}
        plan: list[tuple[str, str, bool]] = []  # (file, why it may go, back it up first)
        for rel in sorted(self.old_managed):
            if rel in self.src_path: continue
            if (sa := symlink_ancestor(self.ah, rel)):
                self.warn(f"PRUNE skipped: {rel} — ancestor '{sa}' is a symlink; not traversing"); continue
            dest = self.ah / rel
            k, _ = lstat_mode(dest)
            if k in ("notdir", "dir", "other"):
                self.warn(f"PRUNE skipped: {rel} ({'not a directory ancestor' if k == 'notdir' else 'directory' if k == 'dir' else 'special file'})"); continue
            gone[rel] = self.old_managed[rel]
            if k == "missing": continue
            if k == "link": plan.append((rel, "symlink; link removed, target untouched", True))
            elif sha256_file(dest) == self.old_managed[rel]: plan.append((rel, "unmodified", False))
            else: plan.append((rel, "user-modified — backed up first", True))
        mine = {} if self.args.no_harness else ours(self.ah, self.wired, self.old_managed)[0]
        wiring = {path: (kind, dest) for path, (kind, rel, dest) in mine.items() if rel in gone or f"{rel}/SKILL.md" in gone}
        kept = not_ours(self.harnesses, self.ah, gone, mine, {})
        doomed, empty = {rel for rel, _, _ in plan}, []
        dirs = {d.as_posix() for rel in doomed for d in Path(rel).parents if len(d.parts) > 1}  # never a section root
        for cur in sorted(dirs, key=lambda d: (-d.count("/"), d)):  # deepest first
            if any(m.startswith(cur + "/") for m in self.new_managed): continue
            if all(f"{cur}/{name}" in doomed for name in os.listdir(self.ah / cur)):
                doomed.add(cur); empty.append(cur)
            else:
                self.warn(f"retained {cur}/ — unmanaged files remain (not touched)", "rm:" + "/".join(cur.split("/")[:2]))

        for rel, why, keep in plan:
            print(f"PRUNE: {rel} ({why})")
            if keep: self.backup(rel)
            if not self.args.dry_run: os.unlink(self.ah / rel)
            self.c["prunes"] += 1
        for path, (kind, dest) in wiring.items():  # what bootstrap placed in harness directories for the dropped files
            print(f"PRUNE: harness {kind} {dest}")
            try:
                if not self.args.dry_run: dest.unlink(missing_ok=True)
            except OSError as e:
                self.warn(f"could not remove {dest}: {e}"); continue
            self.wired.pop(path)
            self.c["prunes"] += 1
        self.c["warnings"] += report_kept(kept)
        for cur in empty:
            print(f"  rmdir: {cur}/ (empty)")
            try:
                if not self.args.dry_run: (self.ah / cur).rmdir()
            except OSError as e:
                self.warn(f"could not remove {cur}/: {e}")

    def wire_harnesses(self) -> None:
        home_s = os.environ.get("HOME", "")
        if self.args.no_harness or not home_s: return
        if not (home := wiring_home(self.ah)):
            print(f"  skipping harness wiring (custom AGENTS_HOME != {Path(os.path.expanduser(home_s)) / '.agents'})"); return
        shown = False
        def header() -> None:
            nonlocal shown
            if not shown: print("\n=== Wiring installed harnesses ==="); shown = True

        def record(kind: str, dest: Path, rel: Path) -> None:  # only for what this run writes: a SKIP claims nothing
            key, made = wiring_key(home, dest), f"{kind}:{rel.as_posix()}"
            if valid_wiring(key, made): self.wired[key] = made  # never one that the next run would call corrupt

        def atomic_symlink(target: Path, dest: Path) -> None:
            tmp = dest.parent / f"{TMP_PREFIX}.link.{os.urandom(6).hex()}"
            os.symlink(target, tmp); self.temps.add(tmp)
            try:
                os.replace(tmp, dest); self.temps.discard(tmp)
            except Exception:
                tmp.unlink(missing_ok=True); self.temps.discard(tmp); raise

        def wire_symlink(label: str, dest: Path, target: Path, bkey: str, shash: str) -> None:
            dk, _ = lstat_mode(dest)
            if dk == "missing":
                print(f"LINK: {label} ({dest} -> {target})")
                if not self.args.dry_run: os.symlink(target, dest)
                self.c["installs"] += 1; record("link", dest, target.relative_to(self.ah))
            elif dk == "link" and leads_to(dest, target):
                print(f"SKIP: {label} ({dest} already linked)"); self.c["skips"] += 1
            elif dk == "reg" and hash_or_none(dest) == shash:
                print(f"UPDATE: {label} ({dest} -> {target}, replacing identical file)")
                if not self.args.dry_run: atomic_symlink(target, dest)
                self.c["updates"] += 1; record("link", dest, target.relative_to(self.ah))
            elif dk not in ("link", "reg"):
                self.warn(f"{dest}: directory or special file — skipped")
            elif not self.args.force:
                self.warn(f"{dest}: existing {'symlink' if dk == 'link' else 'file'} — skipped (use --force to back up and replace)")
            else:
                print(f"UPDATE: {label} ({dest} -> {target})"); self.backup(f"harness/{bkey}", dest)
                if not self.args.dry_run: atomic_symlink(target, dest)
                self.c["updates"] += 1; record("link", dest, target.relative_to(self.ah))

        def wire_copy(label: str, dest: Path, src: Path, bkey: str, shash: str, old_hash: str | None) -> None:
            dk, _ = lstat_mode(dest)
            if dk == "missing":
                print(f"INSTALL: {label} ({dest}, regular-file copy)")
                if not self.args.dry_run: self.write_atomic(src, dest)
                self.c["installs"] += 1; record("copy", dest, src.relative_to(self.repo))
            elif dk == "link":
                print(f"UPDATE: {label} ({dest}, replacing symlink with regular-file copy)")
                self.backup(f"harness/{bkey}", dest)
                if not self.args.dry_run: self.write_atomic(src, dest)
                self.c["updates"] += 1; record("copy", dest, src.relative_to(self.repo))
            elif dk == "reg":
                dhash = hash_or_none(dest)
                if dhash == shash:
                    print(f"SKIP: {label} ({dest}, identical)"); self.c["skips"] += 1
                elif (old_hash is not None and dhash == old_hash) or self.args.force:
                    print(f"UPDATE: {label} ({dest}, regular-file copy)")
                    if not (old_hash is not None and dhash == old_hash):
                        self.backup(f"harness/{bkey}", dest); record("copy", dest, src.relative_to(self.repo))
                    if not self.args.dry_run: self.write_atomic(src, dest)
                    self.c["updates"] += 1
                else:
                    self.warn(f"{dest}: {'customized' if dhash else 'unreadable'} regular file — skipped (use --force to back up and overwrite)")
            else:
                self.warn(f"{dest}: directory or special file — skipped")

        prompts = [rel for rel in sorted(self.new_managed) if rel.startswith("prompts/") and rel.endswith(".md")]
        skills = [sk for sk in self.shipped_skills if f"skills/{sk}/SKILL.md" in self.new_managed]
        def wire(name: str, h: dict) -> None:
            if h.get("opt_in") and name not in self.opted: return
            label, root, kind = h.get("label") or name, home, "dir"
            for part in h["dir"].split("/"):  # every component must be a real directory: never follow a link out of $HOME
                root = root / part
                kind = lstat_mode(root)[0]
                if kind != "dir": break
            if kind == "missing":  # harness not installed: never create its directory
                if name in self.opted: self.warn(f"{label}: {root} does not exist — nothing wired")
                return
            header()
            if kind != "dir": self.warn(f"{label}: {root} is not a real directory — skipped"); return
            copy = bool(h.get("copy"))  # e.g. Octet opens its files with O_NOFOLLOW: regular files, never symlinks
            if "instructions" in h and "AGENTS.md" in self.new_managed:
                dest, shash, bkey = root / h["instructions"], self.new_managed["AGENTS.md"], f"{name}/instructions/{h['instructions']}"
                if copy: wire_copy(label, dest, self.repo / "AGENTS.md", bkey, shash, self.old_managed.get("AGENTS.md"))
                else: wire_symlink(label, dest, self.ah / "AGENTS.md", bkey, shash)
            for sub, items in (("prompts", prompts), ("skills", skills)):
                if sub not in h or not items: continue
                if sub == "skills" and copy:
                    self.warn(f"{label} skills: copy-mode harnesses cannot take skill links — skipped"); continue
                tdir = root / h[sub]
                tk, _ = lstat_mode(tdir)
                if tk == "missing":
                    if not self.args.dry_run: tdir.mkdir()
                elif tk != "dir":
                    self.warn(f"{label} {sub}: {tdir} is not a real directory — skipped"); continue
                if sub == "prompts":
                    for rel in items:
                        fname, shash, bkey = Path(rel).name, self.new_managed[rel], f"{name}/{sub}/{Path(rel).name}"
                        if copy: wire_copy(f"{label} prompt", tdir / fname, self.src_path[rel], bkey, shash, self.old_managed.get(rel))
                        else: wire_symlink(f"{label} prompt", tdir / fname, self.ah / rel, bkey, shash)
                else:
                    for sk in items:  # a skill is linked as a directory; anything already there is left alone
                        dest, target = tdir / sk, self.ah / "skills" / sk
                        dk, _ = lstat_mode(dest)
                        if dk == "missing":
                            print(f"LINK: {label} skill ({dest} -> {target})")
                            if not self.args.dry_run: os.symlink(target, dest)
                            self.c["installs"] += 1; record("link", dest, target.relative_to(self.ah))
                        elif dk == "link" and leads_to(dest, target):
                            print(f"SKIP: {label} skill ({dest} already linked)"); self.c["skips"] += 1
                        else:
                            self.warn(f"{dest}: exists and is not a link to {target} — skipped")

        for name, h in self.harnesses.items():
            try: wire(name, h)
            except OSError as e: self.warn(f"{h.get('label') or name}: {e} — the rest of this harness is skipped")

    def bootstrap_wiki(self) -> None:
        if self.args.no_wiki: return
        wdir, tpl = self.ah / "wiki", self.repo / "wiki-template"
        wk = lstat_mode(wdir)[0]
        if wk not in ("missing", "dir"):
            self.warn(f"wiki: {wdir} is not a real directory — skipped"); return
        if wk == "dir" and (wdir / "index.md").is_file():
            print("  wiki already exists — preserved (user data; not managed)"); return
        if not tpl.is_dir(): return
        if self.args.dry_run: print("INSTALL: wiki/ (template, install-once)"); return
        if wk == "missing":
            os.mkdir(wdir)
        for dp_s, dnames, fnames in os.walk(tpl, followlinks=False):
            dp = Path(dp_s)
            rel_dir = dp.relative_to(tpl)
            dst_dir = wdir if rel_dir == Path(".") else wdir / rel_dir
            keep_dirs = []
            for d in sorted(dnames):
                s_entry, d_entry = dp / d, dst_dir / d
                rel_s = (rel_dir / d).as_posix() if rel_dir != Path(".") else d
                if s_entry.is_symlink():
                    if not os.path.lexists(d_entry):
                        os.symlink(os.readlink(s_entry), d_entry)
                    continue
                dk = lstat_mode(d_entry)[0]
                if dk == "missing":
                    os.mkdir(d_entry)
                    keep_dirs.append(d)
                elif dk == "dir":
                    keep_dirs.append(d)
                else:
                    self.warn(f"wiki/{rel_s}: exists and is not a real directory — skipped", f"wiki:{rel_s}")
            dnames[:] = keep_dirs
            for fn in sorted(fnames):
                s_entry, d_entry = dp / fn, dst_dir / fn
                if os.path.lexists(d_entry):
                    continue
                if s_entry.is_symlink():
                    os.symlink(os.readlink(s_entry), d_entry)
                elif s_entry.is_file():
                    shutil.copy2(s_entry, d_entry, follow_symlinks=False)
        raw_dir = wdir / "raw"
        rk = lstat_mode(raw_dir)[0]
        if rk == "missing":
            os.mkdir(raw_dir); rk = "dir"
        if rk == "dir":
            rr = raw_dir / "repos"
            if not os.path.lexists(rr):
                rr.symlink_to("../../repos", target_is_directory=True)
        else:
            self.warn("wiki/raw: exists and is not a real directory — skipped", "wiki:raw")
        if not os.path.lexists(wdir / ".git") and shutil.which("git"):
            subprocess.run(["git", "-C", str(wdir), "init", "--quiet"], check=False); print("  wiki initialized as git repo")
        print("  wiki template installed (install-once; excluded from managed manifest)")

    def run(self) -> int:
        try:
            self.cleanup_litter()
            state, self.old_installed, self.old_managed, self.wired = read_manifest(self.mfile)
            if not self.args.no_harness and wiring_home(self.ah):  # an entry somebody changed or removed since is no longer ours, even if it comes back
                self.wired = {path: self.wired[path] for path in ours(self.ah, self.wired, self.old_managed)[0]}
            notices = {
                "missing": "no manifest found — existing files are treated as user data: divergent destinations will be backed up, but nothing will be pruned this run",
                "v1": "legacy v1 manifest detected — it cannot enumerate managed files: nothing will be pruned this run; a v2 manifest will be written",
                "unsupported": "unsupported manifest_version detected — nothing will be pruned this run; a v2 manifest will be written",
                "corrupt": "manifest is unreadable or contains illegal entries — nothing will be pruned this run; a fresh v2 manifest will be written",
            }
            fresh = state == "missing" and not self.ah.exists()  # a first install: no existing files to warn about
            if state in notices and not fresh: print(f"NOTICE: {notices[state]}", file=sys.stderr)
            self.src_path["AGENTS.md"] = self.repo / "AGENTS.md"
            for entry in sorted((self.repo / "skills").iterdir()):
                if entry.is_dir() and not entry.is_symlink():
                    self.shipped_skills.append(entry.name)
                    for dp_s, dnames, fnames in os.walk(entry, followlinks=False):
                        dp = Path(dp_s); dnames[:] = sorted(d for d in dnames if not (dp / d).is_symlink())
                        for fn in sorted(fnames):
                            if (f := dp / fn).is_file() and not f.is_symlink():
                                self.src_path[f"skills/{entry.name}/{f.relative_to(entry).as_posix()}"] = f
            for sec in ("scripts", "conventions", "prompts"):
                if (sdir := self.repo / sec).is_dir():
                    for e in sorted(sdir.iterdir()):
                        if e.is_file() and not e.is_symlink(): self.src_path[f"{sec}/{e.name}"] = e
            for lock in (self.ah / "skills" / ".skill-lock.json", self.ah / ".skill-lock.json"):
                if lock.is_file() and not lock.is_symlink():
                    txt = lock.read_text(encoding="utf-8", errors="ignore")
                    for sk in self.shipped_skills:
                        if sk in txt: self.warn(f"another manager appears to own skill '{sk}' (mentioned in {lock}); installing occams copy anyway.")
            dirs = ["", "skills", "scripts", "conventions", "prompts", "repos", "scratch", ".occams-agentic"] + ([] if self.args.no_wiki else ["wiki"])
            for rel in dirs:
                d = self.ah / rel if rel else self.ah
                if lstat_mode(d)[0] == "missing":
                    if self.args.dry_run: print(f"INSTALL: {rel + '/' if rel else d} (directory)")
                    else:
                        try: d.mkdir(parents=True, exist_ok=True); print(f"  created dir: {rel or '.'}")
                        except OSError as e: die(f"cannot create directory {rel or d}: {e}")
            self.sync_backup_modes()
            print("\n=== Installing managed files ===")
            for rel in sorted(self.src_path):
                if rel.startswith("skills/") and (self.ah / "skills" / (sk := rel.split("/", 2)[1])).is_symlink():
                    self.warn(f"skills/{sk} is a symlink — skipping this skill (target untouched; not claimed in manifest)", f"sk:{sk}"); continue
                self.install_file(rel, self.src_path[rel])
            if not fresh: print(f"\n=== {'Pruning files dropped from source' if state == 'ok' else f'Pruning disabled this run (manifest: {state})'} ===")
            if state == "ok": self.prune()
            self.wire_harnesses()
            print(); self.bootstrap_wiki(); self.sync_backup_modes(rotate=True)
            if self.args.dry_run: print("  (dry-run) manifest not written")
            else:
                now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                payload = {"manifest_version": 2, "version": self.ver, "installed": self.old_installed or now,
                           "updated": now, "source": str(self.repo), "managed": dict(sorted(self.new_managed.items())),
                           "wired": dict(sorted(self.wired.items()))}
                self.write_atomic((json.dumps(payload, indent=2) + "\n").encode("utf-8"), self.mfile, mode=0o600)
                print(f"  manifest v2 written: .occams-agentic/manifest.json ({len(self.new_managed)} managed files)")
        finally:
            for t in list(self.temps): t.unlink(missing_ok=True); self.temps.discard(t)
        c = self.c
        print(f"\n=== {'Dry-run plan complete (nothing was written)' if self.args.dry_run else 'Bootstrap complete'} ===")
        print(f"Version: {self.ver}\nLocation: {self.ah}")
        print(f"Planned/applied: {c['installs']} installs, {c['updates']} updates, {c['skips']} skips, {c['prunes']} prunes, {c['backups']} backups, {c['warnings']} warnings")
        return 0


def main() -> int:
    repo = Path(sys.argv[1]).resolve()
    ver = (repo / "VERSION").read_text(encoding="utf-8").strip()
    p = argparse.ArgumentParser(prog="bootstrap.sh", description="occams-agentic manifest-v2 installer & harness manager")
    for flag, h in (
        ("--update", "Alias for install (idempotent in-place update)"),
        ("--dry-run", "Print planned actions; write nothing"),
        ("--uninstall", "Remove managed files, .occams-agentic/, and the harness links and copies bootstrap made (keeps files you edited and wiki/repos/scratch)"),
        ("--force", "Overwrite conflicting harness files (backing up first)"),
        ("--no-wiki", "Skip install-once wiki template bootstrap"),
        ("--no-harness", "Leave harness directories alone: no wiring on install, no unlinking on uninstall"),
        ("--claude", "Alias for --with claude: wire ~/.claude/ (CLAUDE.md, commands/, skills/) when ~/.claude/ exists"),
        ("--version", "Print version and exit"),
    ):
        p.add_argument(flag, action="store_true", help=h)
    p.add_argument("--with", dest="with_", action="append", default=[], metavar="NAME", help="Wire an opt-in harness from harnesses.json (repeatable)")
    args = p.parse_args(sys.argv[2:])
    if args.version: print(f"occams-agentic {ver}"); return 0
    if args.uninstall and args.update: die("--uninstall cannot be combined with --update")
    ah, mdir, mfile, bdir = resolve_home(str(repo))
    print(f"occams-agentic v{ver} bootstrap\nTarget: {ah}")
    if args.uninstall: return run_uninstall(repo, ah, mdir, mfile, args)
    if args.update: print("Mode: update (--update is an alias for install; install is idempotent)")
    if args.dry_run: print("Mode: dry-run — plan only; nothing will be written")
    if not (repo / "skills").is_dir() or not (repo / "AGENTS.md").is_file():
        die("cannot find skills/ or AGENTS.md in repo root — run from the occams-agentic repo")
    return Bootstrap(repo, ver, ah, mdir, mfile, bdir, args).run()


if __name__ == "__main__":
    raise SystemExit(main())
PY
