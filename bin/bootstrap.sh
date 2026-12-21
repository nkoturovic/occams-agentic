#!/usr/bin/env bash
# occams-agentic bootstrap — safe manifest-v2 lifecycle manager for ~/.agents/
#
# Usage: ./bin/bootstrap.sh [--update] [--dry-run] [--uninstall] [--version] [-h|--help]
set -euo pipefail

command -v python3 >/dev/null 2>&1 || {
  printf 'ERROR: bootstrap requires python3 on PATH.\n' >&2
  exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

exec python3 -B - "$REPO_ROOT" "$@" <<'PY'
from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

BACKUP_KEEP = 5
TMP_PREFIX = ".occams-bootstrap-tmp"
GEN_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z(?:-[0-9]+)?$")
HASH_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
SECTION_ROOTS = ("skills", "scripts", "conventions", ".occams-agentic", ".occams-agentic/backups")


def say(msg: str = "") -> None:
    print(msg)


def note(msg: str) -> None:
    print(f"  {msg}")


def notice(msg: str) -> None:
    print(f"NOTICE: {msg}", file=sys.stderr)


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def is_same_or_within(path: str, parent: str) -> bool:
    return path == parent or path.startswith(parent.rstrip(os.sep) + os.sep)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return "sha256:" + h.hexdigest()


def valid_managed_key(k: str) -> bool:
    if not k or any(ord(c) < 0x20 or ord(c) > 0x7E for c in k):
        return False
    parts = k.split("/")
    if any(p in ("", ".", "..") for p in parts):
        return False
    if k == "AGENTS.md":
        return True
    if parts[0] in ("scripts", "conventions"):
        return len(parts) == 2
    return parts[0] == "skills" and len(parts) >= 3


def valid_managed_value(v: str) -> bool:
    return bool(HASH_RE.fullmatch(v))


def symlink_ancestor(agents_home: Path, rel: str) -> str | None:
    parts = rel.split("/")
    cur = agents_home
    for i in range(len(parts) - 1):
        cur = cur / parts[i]
        if cur.is_symlink():
            return "/".join(parts[: i + 1])
    return None


def read_manifest(manifest_file: Path) -> tuple[str, str, dict[str, str]]:
    try:
        st = os.lstat(manifest_file)
    except FileNotFoundError:
        return "missing", "", {}
    except NotADirectoryError:
        die(f"{manifest_file.parent.name} exists and is not a directory — managed section roots must be real directories")
    if not stat.S_ISREG(st.st_mode):
        return "corrupt", "", {}
    try:
        data = json.loads(manifest_file.read_text(encoding="utf-8"))
    except Exception:
        return "corrupt", "", {}
    if not isinstance(data, dict):
        return "corrupt", "", {}
    mv = data.get("manifest_version")
    if "manifest_version" not in data or (type(mv) is int and mv == 1):
        return "v1", "", {}
    if type(mv) is not int or mv != 2:
        return "unsupported", "", {}
    managed = data.get("managed")
    if not isinstance(managed, dict):
        return "corrupt", "", {}
    if "installed" in data:
        inst = data["installed"]
        if not isinstance(inst, str) or any(ord(c) < 0x20 or ord(c) == 0x7F for c in inst):
            return "corrupt", "", {}
    else:
        inst = ""
    parsed: dict[str, str] = {}
    for k, v in managed.items():
        if not isinstance(k, str) or not isinstance(v, str) or not valid_managed_key(k) or not valid_managed_value(v):
            notice(f"manifest contains an illegal managed entry ({k!r}) — treating the manifest as corrupt")
            return "corrupt", "", {}
        parsed[k] = v
    return "ok", inst, parsed


def parse_args(argv: list[str], version: str) -> tuple[bool, bool, bool]:
    dry_run = update = uninstall = False
    for arg in argv:
        if arg == "--dry-run":
            dry_run = True
        elif arg == "--update":
            update = True
        elif arg == "--uninstall":
            uninstall = True
        elif arg == "--version":
            say(f"occams-agentic {version}")
            sys.exit(0)
        elif arg in ("-h", "--help"):
            say("Usage: bootstrap.sh [--update] [--dry-run] [--uninstall] [--version]")
            say("  --update     Alias for install (idempotent in-place update)")
            say("  --dry-run    Print planned INSTALL/UPDATE/SKIP/PRUNE/BACKUP/REMOVE actions; write nothing")
            say("  --uninstall  Remove all manifest-tracked managed files and .occams-agentic/ (preserves wiki/repos/scratch)")
            say("  --version    Print version and exit")
            sys.exit(0)
        else:
            die(f"Unknown option: {arg}")
    if uninstall and update:
        die("--uninstall cannot be combined with --update")
    return dry_run, update, uninstall


def resolve_and_validate_home(repo_root: str) -> tuple[Path, Path, Path, Path]:
    home = os.environ.get("HOME", "")
    raw = os.environ.get("AGENTS_HOME") or (os.path.join(home, ".agents") if home else "")
    if not raw:
        die("AGENTS_HOME is empty")
    agents_home_s = os.path.realpath(os.path.expanduser(raw))
    if agents_home_s == os.sep:
        die("AGENTS_HOME must not be /")
    if home and agents_home_s == os.path.realpath(home):
        die("AGENTS_HOME must not be your home directory")
    if agents_home_s == repo_root:
        die(f"AGENTS_HOME must not equal the source repo ({repo_root})")
    for sec in ("skills", "scripts", "conventions"):
        m_sec = os.path.join(agents_home_s, sec)
        s_sec = os.path.join(repo_root, sec)
        if is_same_or_within(s_sec, m_sec):
            die(f"source {sec}/ ({s_sec}) lies inside managed {sec}/ — refusing to run")
        if is_same_or_within(m_sec, s_sec):
            die(f"managed {sec}/ ({m_sec}) lies inside source {sec}/ — refusing to run")
    manifest_dir_s = os.path.join(agents_home_s, ".occams-agentic")
    if is_same_or_within(manifest_dir_s, repo_root):
        die(f"internal state dir ({manifest_dir_s}) would land inside the source repo — refusing to run")
    if is_same_or_within(repo_root, manifest_dir_s):
        die("source repo lies inside the internal state dir — refusing to run")

    ah = Path(agents_home_s)
    try:
        ah_st = os.lstat(ah)
    except FileNotFoundError:
        ah_st = None
    except OSError as e:
        die(f"cannot access AGENTS_HOME ({ah}): {e}")
    if ah_st is not None and not stat.S_ISDIR(ah_st.st_mode):
        die(f"AGENTS_HOME ({ah}) exists and is not a directory")

    for rel in SECTION_ROOTS:
        p = ah / rel
        try:
            st = os.lstat(p)
        except FileNotFoundError:
            continue
        except NotADirectoryError:
            die(f"{rel}: parent path is not a directory — managed section roots must be real directories")
        except OSError as e:
            die(f"cannot inspect {rel}: {e}")
        if stat.S_ISLNK(st.st_mode):
            die(f"{rel} is a symlink — managed section roots must be real directories (target left untouched)")
        if not stat.S_ISDIR(st.st_mode):
            die(f"{rel} exists and is not a directory — managed section roots must be real directories")
    return ah, Path(manifest_dir_s), Path(manifest_dir_s) / "manifest.json", Path(manifest_dir_s) / "backups"


def run_uninstall(agents_home: Path, manifest_dir: Path, manifest_file: Path, dry_run: bool) -> int:
    state, _, managed = read_manifest(manifest_file)
    if state != "ok":
        die(f"cannot uninstall: manifest is {state} — refusing to delete without a valid v2 manifest")

    home_s = str(agents_home)
    problems: list[str] = []
    plan: list[tuple[str, str, Path]] = []

    for rel in sorted(managed):
        if not valid_managed_key(rel):
            problems.append(f"malformed entry: {rel!r}")
            continue
        dest = agents_home / rel
        parent_real = os.path.realpath(str(dest.parent))
        if not is_same_or_within(parent_real, home_s):
            problems.append(f"symlinked parent escapes home: {rel!r}")
            continue
        sa = symlink_ancestor(agents_home, rel)
        if sa:
            problems.append(f"symlinked ancestor {sa!r} for {rel!r}")
            continue
        try:
            st = os.lstat(dest)
        except FileNotFoundError:
            continue
        except NotADirectoryError:
            problems.append(f"non-directory ancestor for {rel!r}")
            continue
        if stat.S_ISLNK(st.st_mode):
            plan.append(("link", rel, dest))
        elif stat.S_ISREG(st.st_mode):
            plan.append(("file", rel, dest))
        else:
            problems.append(f"not a regular file/symlink: {rel!r}")

    if problems:
        for pr in problems:
            print(f"refusing: {pr}", file=sys.stderr)
        die("uninstall aborted — nothing was deleted")

    if dry_run:
        say("Mode: dry-run uninstall — plan only; nothing will be deleted")
        for kind, rel, _ in plan:
            say(f"REMOVE: {kind} {rel}")
        say("REMOVE: .occams-agentic/ (manifest and backups)")
        return 0

    for kind, rel, p in plan:
        os.unlink(p)
        say(f"removed {kind} {rel}")

    # Remove now-empty owned directories bottom-up, never touching unmanaged content
    dirs_to_try: set[Path] = set()
    for _, _, p in plan:
        cur = p.parent
        while cur != agents_home and is_same_or_within(str(cur), home_s):
            dirs_to_try.add(cur)
            cur = cur.parent
    for d in sorted(dirs_to_try, key=lambda x: len(x.parts), reverse=True):
        if d.is_dir() and not d.is_symlink():
            try:
                d.rmdir()
            except OSError:
                pass

    shutil.rmtree(manifest_dir)
    say("removed .occams-agentic/ (manifest and backups)")
    say("Uninstall complete (wiki/, repos/, scratch/, and unmanaged files preserved).")
    return 0


class Bootstrap:
    def __init__(self, repo_root: Path, version: str, agents_home: Path, manifest_dir: Path,
                 manifest_file: Path, backups_dir: Path, dry_run: bool) -> None:
        self.repo_root = repo_root
        self.version = version
        self.agents_home = agents_home
        self.manifest_dir = manifest_dir
        self.manifest_file = manifest_file
        self.backups_dir = backups_dir
        self.dry_run = dry_run
        self.warnings = self.installs = self.updates = self.skips = self.prunes = self.backups = 0
        self.backup_stamp = ""
        self.old_installed = ""
        self.old_managed: dict[str, str] = {}
        self.new_managed: dict[str, str] = {}
        self.src_path: dict[str, Path] = {}
        self.shipped_skills: list[str] = []
        self.skill_skipped: set[str] = set()
        self.ancestor_warned: set[str] = set()
        self.rmdir_warned: set[str] = set()
        self.active_temps: set[Path] = set()

    def warn(self, msg: str) -> None:
        self.warnings += 1
        print(f"WARN: {msg}", file=sys.stderr)

    def cleanup_active_temps(self) -> None:
        for t in list(self.active_temps):
            try:
                t.unlink(missing_ok=True)
            except OSError:
                pass
            self.active_temps.discard(t)

    def cleanup_temp_litter(self) -> None:
        if self.dry_run or not self.agents_home.is_dir():
            return
        # Clean top-level temp files directly in AGENTS_HOME (e.g., interrupted AGENTS.md writes)
        try:
            top_entries = list(self.agents_home.iterdir())
        except OSError:
            top_entries = []
        for cand in top_entries:
            if not cand.name.startswith(TMP_PREFIX + "."):
                continue
            try:
                st = os.lstat(cand)
                if stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
                    cand.unlink(missing_ok=True)
            except OSError:
                pass

        # Walk ONLY managed roots; never walk wiki/, repos/, scratch/, or any unmanaged directory
        for root_name in ("skills", "scripts", "conventions", ".occams-agentic"):
            root = self.agents_home / root_name
            try:
                rst = os.lstat(root)
            except OSError:
                continue
            if not stat.S_ISDIR(rst.st_mode):
                continue
            root_depth = len(root.parts)
            for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
                dp = Path(dirpath)
                depth = len(dp.parts) - root_depth
                keep_dirs = []
                for d in dirnames:
                    cand = dp / d
                    if cand.is_symlink():
                        if d.startswith(TMP_PREFIX + "."):
                            try:
                                cand.unlink(missing_ok=True)
                            except OSError:
                                pass
                    elif depth < 3:
                        keep_dirs.append(d)
                dirnames[:] = keep_dirs
                for fn in filenames:
                    if not fn.startswith(TMP_PREFIX + "."):
                        continue
                    cand = dp / fn
                    try:
                        st = os.lstat(cand)
                        if stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
                            cand.unlink(missing_ok=True)
                    except OSError:
                        pass

    def enumerate_source(self) -> None:
        self.src_path["AGENTS.md"] = self.repo_root / "AGENTS.md"
        skills_dir = self.repo_root / "skills"
        for entry in sorted(skills_dir.iterdir()):
            if entry.is_dir() and not entry.is_symlink():
                skill = entry.name
                self.shipped_skills.append(skill)
                for dirpath, dirnames, filenames in os.walk(entry, followlinks=False):
                    dirnames[:] = sorted(d for d in dirnames if not (Path(dirpath) / d).is_symlink())
                    for fn in sorted(filenames):
                        f = Path(dirpath) / fn
                        if f.is_file() and not f.is_symlink():
                            rel = f"skills/{skill}/{f.relative_to(entry).as_posix()}"
                            self.src_path[rel] = f
        for sec in ("scripts", "conventions"):
            sec_dir = self.repo_root / sec
            if sec_dir.is_dir():
                for entry in sorted(sec_dir.iterdir()):
                    if entry.is_file() and not entry.is_symlink():
                        self.src_path[f"{sec}/{entry.name}"] = entry

    def check_skill_locks(self) -> None:
        for lock in (self.agents_home / "skills" / ".skill-lock.json", self.agents_home / ".skill-lock.json"):
            if not lock.is_file() or lock.is_symlink():
                continue
            text = lock.read_text(encoding="utf-8", errors="ignore")
            for skill in self.shipped_skills:
                if skill in text:
                    self.warn(
                        f"another manager appears to own skill '{skill}' (mentioned in {lock}); "
                        "installing the occams copy anyway — divergent files will be backed up. "
                        "Resolve by letting only one manager own this skill."
                    )

    def create_dirs(self) -> None:
        for rel in ("", "skills", "scripts", "conventions", "repos", "scratch", "wiki", ".occams-agentic"):
            d = self.agents_home / rel if rel else self.agents_home
            if not d.is_dir():
                label = f"{rel}/" if rel else str(d)
                if self.dry_run:
                    say(f"INSTALL: {label} (directory)")
                else:
                    try:
                        d.mkdir(parents=True, exist_ok=True)
                    except OSError as e:
                        die(f"cannot create directory {label}: {e}")
                    note(f"created dir: {rel or '.'}")

    def enforce_state_modes(self) -> None:
        if self.dry_run:
            return
        os.chmod(self.manifest_dir, 0o700)
        try:
            st = os.lstat(self.backups_dir)
        except FileNotFoundError:
            return
        if stat.S_ISDIR(st.st_mode):
            os.chmod(self.backups_dir, 0o700)
            for child in self.backups_dir.iterdir():
                if not GEN_RE.fullmatch(child.name):
                    continue
                try:
                    cst = os.lstat(child)
                    if stat.S_ISDIR(cst.st_mode):
                        os.chmod(child, 0o700)
                except OSError:
                    pass

    def ensure_backup_stamp(self) -> None:
        if self.backup_stamp:
            return
        base = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        cand, n = base, 2
        while (self.backups_dir / cand).exists() or (self.backups_dir / cand).is_symlink():
            cand = f"{base}-{n}"
            n += 1
        self.backup_stamp = cand
        if not self.dry_run:
            (self.backups_dir / cand).mkdir(parents=True, exist_ok=True)
            os.chmod(self.backups_dir, 0o700)
            os.chmod(self.backups_dir / cand, 0o700)

    def do_backup(self, rel: str) -> None:
        self.ensure_backup_stamp()
        dest = self.agents_home / rel
        bpath = self.backups_dir / self.backup_stamp / rel
        if not self.dry_run:
            bpath.parent.mkdir(parents=True, exist_ok=True)
            if dest.is_symlink():
                os.symlink(os.readlink(dest), bpath)
            else:
                shutil.copy2(dest, bpath, follow_symlinks=False)
        say(f"BACKUP: {rel} -> .occams-agentic/backups/{self.backup_stamp}/{rel}")
        self.backups += 1

    def rotate_backups(self) -> None:
        if self.dry_run:
            return
        try:
            st = os.lstat(self.backups_dir)
        except FileNotFoundError:
            return
        if not stat.S_ISDIR(st.st_mode):
            return
        gens: list[tuple[int, Path]] = []
        for child in self.backups_dir.iterdir():
            if not GEN_RE.fullmatch(child.name):
                continue
            try:
                cst = os.lstat(child)
                if stat.S_ISDIR(cst.st_mode):
                    gens.append((cst.st_mtime_ns, child))
            except OSError:
                pass
        gens.sort(key=lambda x: x[0], reverse=True)
        for _, old_dir in gens[BACKUP_KEEP:]:
            shutil.rmtree(old_dir)
            note(f"rotated out old backup generation: {old_dir.name}")

    def write_atomic(self, src: Path, dest: Path) -> None:
        dest.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_s = tempfile.mkstemp(prefix=f"{TMP_PREFIX}.{dest.name}.", dir=str(dest.parent))
        tmp = Path(tmp_s)
        self.active_temps.add(tmp)
        try:
            with os.fdopen(fd, "wb") as out_fh, src.open("rb") as in_fh:
                shutil.copyfileobj(in_fh, out_fh)
            os.chmod(tmp, stat.S_IMODE(os.stat(src).st_mode))
            os.replace(tmp, dest)
            self.active_temps.discard(tmp)
        except Exception:
            tmp.unlink(missing_ok=True)
            self.active_temps.discard(tmp)
            raise

    def install_file(self, rel: str, src: Path) -> None:
        dest = self.agents_home / rel
        shash = sha256_file(src)
        sa = symlink_ancestor(self.agents_home, rel)
        if sa:
            if sa not in self.ancestor_warned:
                self.warn(f"{rel}: ancestor '{sa}' is a symlink — skipping (target untouched; not claimed in manifest)")
                self.ancestor_warned.add(sa)
            return
        try:
            st = os.lstat(dest)
        except FileNotFoundError:
            say(f"INSTALL: {rel}")
            if not self.dry_run:
                self.write_atomic(src, dest)
            self.installs += 1
            self.new_managed[rel] = shash
            return
        except NotADirectoryError:
            self.warn(f"{rel}: an ancestor path is not a directory — skipped (not claimed in manifest)")
            return

        if stat.S_ISLNK(st.st_mode):
            say(f"UPDATE: {rel} (replaces symlink; target untouched)")
            self.do_backup(rel)
            if not self.dry_run:
                self.write_atomic(src, dest)
            self.updates += 1
            self.new_managed[rel] = shash
        elif stat.S_ISDIR(st.st_mode):
            self.warn(f"{rel}: destination is a directory — skipped (not claimed in manifest)")
        elif stat.S_ISREG(st.st_mode):
            src_mode = stat.S_IMODE(os.stat(src).st_mode)
            dest_mode = stat.S_IMODE(st.st_mode)
            if sha256_file(dest) == shash:
                if dest_mode != src_mode:
                    say(f"UPDATE: {rel} (mode {dest_mode:04o} -> {src_mode:04o})")
                    if not self.dry_run:
                        os.chmod(dest, src_mode)
                    self.updates += 1
                else:
                    say(f"SKIP: {rel} (identical)")
                    self.skips += 1
                self.new_managed[rel] = shash
            else:
                say(f"UPDATE: {rel}")
                self.do_backup(rel)
                if not self.dry_run:
                    self.write_atomic(src, dest)
                self.updates += 1
                self.new_managed[rel] = shash
        else:
            self.warn(f"{rel}: destination is a special file (fifo/socket/device) — retained; not claimed in manifest")

    def has_managed_under(self, prefix: str) -> bool:
        p = prefix + "/"
        return any(k.startswith(p) for k in self.new_managed)

    def prune_rmdir_walk(self, rel: str) -> None:
        if self.dry_run:
            return
        cur = str(Path(rel).parent)
        while cur not in (".", "", "skills", "scripts", "conventions"):
            abs_d = self.agents_home / cur
            if not abs_d.is_dir() or abs_d.is_symlink():
                break
            try:
                abs_d.rmdir()
                note(f"rmdir: {cur}/ (empty)")
            except OSError:
                if cur not in self.rmdir_warned and not self.has_managed_under(cur):
                    self.warn(f"retained {cur}/ — unmanaged files remain (not touched)")
                    self.rmdir_warned.add(cur)
                break
            cur = str(Path(cur).parent)

    def prune_old_managed(self) -> None:
        for rel in sorted(self.old_managed):
            if rel in self.src_path:
                continue
            sa = symlink_ancestor(self.agents_home, rel)
            if sa:
                self.warn(f"PRUNE skipped: {rel} — ancestor '{sa}' is a symlink; not traversing")
                continue
            dest = self.agents_home / rel
            try:
                st = os.lstat(dest)
            except FileNotFoundError:
                continue
            except NotADirectoryError:
                self.warn(f"PRUNE skipped: {rel} — ancestor is not a directory")
                continue
            if stat.S_ISLNK(st.st_mode):
                say(f"PRUNE: {rel} (symlink; link removed, target untouched)")
                self.do_backup(rel)
                if not self.dry_run:
                    os.unlink(dest)
                self.prunes += 1
                self.prune_rmdir_walk(rel)
            elif stat.S_ISDIR(st.st_mode):
                self.warn(f"PRUNE skipped: {rel} is a directory")
            elif not stat.S_ISREG(st.st_mode):
                self.warn(f"PRUNE skipped: {rel} is a special file (fifo/socket/device) — retained")
            else:
                if sha256_file(dest) == self.old_managed[rel]:
                    say(f"PRUNE: {rel} (unmodified)")
                    if not self.dry_run:
                        os.unlink(dest)
                else:
                    say(f"PRUNE: {rel} (user-modified — backed up first)")
                    self.do_backup(rel)
                    if not self.dry_run:
                        os.unlink(dest)
                self.prunes += 1
                self.prune_rmdir_walk(rel)

    def bootstrap_wiki(self) -> None:
        wiki_dir = self.agents_home / "wiki"
        if (wiki_dir / "index.md").is_file():
            note("wiki already exists — preserved (user data; not managed)")
            return
        tpl = self.repo_root / "wiki-template"
        if not tpl.is_dir():
            note("no wiki-template in source — skipping wiki bootstrap")
            return
        if self.dry_run:
            say("INSTALL: wiki/ (template, install-once)")
            return
        shutil.copytree(tpl, wiki_dir, dirs_exist_ok=True, symlinks=True)
        for sub in ("concepts", "domain", "entities", "patterns", "projects", "sources",
                    "raw/articles", "raw/docs", "raw/papers", "raw/user"):
            (wiki_dir / sub).mkdir(parents=True, exist_ok=True)
        raw_repos = wiki_dir / "raw" / "repos"
        if raw_repos.is_symlink():
            raw_repos.unlink()
        if not raw_repos.exists():
            raw_repos.symlink_to("../../repos", target_is_directory=True)
        if not (wiki_dir / ".git").exists() and shutil.which("git"):
            subprocess.run(["git", "-C", str(wiki_dir), "init", "--quiet"], check=False)
            note("wiki initialized as git repo")
        note("wiki template installed (install-once; excluded from managed manifest)")

    def write_manifest(self) -> None:
        if self.dry_run:
            note("(dry-run) manifest not written")
            return
        self.manifest_dir.mkdir(parents=True, exist_ok=True)
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        payload = {
            "manifest_version": 2,
            "version": self.version,
            "installed": self.old_installed or now,
            "updated": now,
            "source": str(self.repo_root),
            "managed": dict(sorted(self.new_managed.items())),
        }
        fd, tmp_s = tempfile.mkstemp(prefix=f"{TMP_PREFIX}.manifest.", dir=str(self.manifest_dir))
        tmp = Path(tmp_s)
        self.active_temps.add(tmp)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(payload, fh, indent=2)
                fh.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.manifest_file)
            self.active_temps.discard(tmp)
        except Exception:
            tmp.unlink(missing_ok=True)
            self.active_temps.discard(tmp)
            raise
        note(f"manifest v2 written: .occams-agentic/manifest.json ({len(self.new_managed)} managed files)")


def main() -> int:
    repo_root = Path(sys.argv[1]).resolve()
    version = (repo_root / "VERSION").read_text(encoding="utf-8").strip()
    dry_run, update, uninstall = parse_args(sys.argv[2:], version)
    agents_home, manifest_dir, manifest_file, backups_dir = resolve_and_validate_home(str(repo_root))

    say(f"occams-agentic v{version} bootstrap")
    say(f"Target: {agents_home}")
    if uninstall:
        return run_uninstall(agents_home, manifest_dir, manifest_file, dry_run)

    if update:
        say("Mode: update (--update is an alias for install; install is idempotent)")
    if dry_run:
        say("Mode: dry-run — plan only; nothing will be written")
    if not (repo_root / "skills").is_dir() or not (repo_root / "AGENTS.md").is_file():
        die("cannot find skills/ or AGENTS.md in repo root — run from the occams-agentic repo")

    bs = Bootstrap(repo_root, version, agents_home, manifest_dir, manifest_file, backups_dir, dry_run)
    try:
        bs.cleanup_temp_litter()
        state, bs.old_installed, bs.old_managed = read_manifest(manifest_file)
        if state == "missing":
            notice("no manifest found — existing files are treated as user data: divergent destinations will be backed up, but nothing will be pruned this run")
        elif state == "v1":
            notice("legacy v1 manifest detected — it cannot enumerate managed files: nothing will be pruned this run; a v2 manifest will be written")
        elif state == "unsupported":
            notice("unsupported manifest_version detected — nothing will be pruned this run; a v2 manifest will be written")
        elif state == "corrupt":
            notice("manifest is unreadable or contains illegal entries — nothing will be pruned this run; a fresh v2 manifest will be written")

        bs.enumerate_source()
        bs.check_skill_locks()
        bs.create_dirs()
        bs.enforce_state_modes()

        say("\n=== Installing managed files ===")
        for rel in sorted(bs.src_path):
            if rel.startswith("skills/"):
                skill = rel.split("/", 2)[1]
                if (agents_home / "skills" / skill).is_symlink():
                    if skill not in bs.skill_skipped:
                        bs.warn(f"skills/{skill} is a symlink — skipping this skill (target untouched; not claimed in manifest)")
                        bs.skill_skipped.add(skill)
                    continue
            bs.install_file(rel, bs.src_path[rel])

        say()
        if state == "ok":
            say("=== Pruning files dropped from source ===")
            bs.prune_old_managed()
        else:
            say(f"=== Pruning disabled this run (manifest: {state}) ===")

        say()
        bs.bootstrap_wiki()
        bs.rotate_backups()
        bs.write_manifest()
    finally:
        bs.cleanup_active_temps()

    say()
    say("=== Dry-run plan complete (nothing was written) ===" if dry_run else "=== Bootstrap complete ===")
    say(f"Version: {version}")
    say(f"Location: {agents_home}")
    say(
        f"Planned/applied: {bs.installs} installs, {bs.updates} updates, {bs.skips} skips, "
        f"{bs.prunes} prunes, {bs.backups} backups, {bs.warnings} warnings"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PY
