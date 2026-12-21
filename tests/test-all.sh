#!/usr/bin/env bash
# tests/test-all.sh — hermetic test suite for occams-agentic v2.1
# Fully hermetic: never touches real $HOME or ~/.agents/, zero external network calls.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 required" >&2; exit 1; }
bash -n "$REPO_ROOT/bin/bootstrap.sh"
bash -n "$REPO_ROOT/scripts/transcribe"

exec python3 -B - "$REPO_ROOT" <<'PY'
from __future__ import annotations

import hashlib, http.server, importlib.util, json, os, re, shutil, signal, stat, subprocess, sys, tempfile, threading, time
from pathlib import Path

REPO = Path(sys.argv[1]).resolve()
BOOTSTRAP = REPO / "bin" / "bootstrap.sh"
TMP = Path(tempfile.mkdtemp(prefix="occams-agentic-test."))
CASES = 0


def ok(name: str) -> None:
    global CASES
    CASES += 1
    print(f"ok {CASES} - {name}")


def sha256(p: Path) -> str:
    return "sha256:" + hashlib.sha256(p.read_bytes()).hexdigest()


def run(cmd: list[str], env: dict[str, str] | None = None, cwd: Path | None = None, timeout: int = 30) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, env=env, cwd=str(cwd) if cwd else None, capture_output=True, text=True, timeout=timeout)


def clean_env(**extra: str | None) -> dict[str, str]:
    env = dict(os.environ)
    for k, v in extra.items():
        if v is None: env.pop(k, None)
        else: env[k] = v
    return env


def write_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    os.chmod(path, 0o755)
    return path


def snapshot(root: Path, skip_manifest: bool = False) -> list[str]:
    out: list[str] = []
    for dp, dnames, fnames in os.walk(root, followlinks=False):
        dnames.sort(); fnames.sort()
        for name in dnames + fnames:
            p = Path(dp) / name
            rel = p.relative_to(root).as_posix()
            if skip_manifest and rel == ".occams-agentic/manifest.json":
                continue
            st = os.lstat(p)
            m = stat.S_IMODE(st.st_mode)
            if stat.S_ISLNK(st.st_mode): out.append(f"L {m:04o} {rel} -> {os.readlink(p)}")
            elif stat.S_ISDIR(st.st_mode): out.append(f"D {m:04o} {rel}")
            elif stat.S_ISREG(st.st_mode): out.append(f"F {m:04o} {rel} {sha256(p)}")
            else: out.append(f"O {m:04o} {rel}")
    return sorted(out)


def make_fixture_repo(dst: Path) -> Path:
    for d in ("bin", "skills/alpha/nested", "skills/beta", "scripts", "conventions", "wiki-template"):
        (dst / d).mkdir(parents=True, exist_ok=True)
    shutil.copy2(BOOTSTRAP, dst / "bin/bootstrap.sh")
    os.chmod(dst / "bin/bootstrap.sh", 0o755)
    (dst / "VERSION").write_text("9.9.9-test\n")
    (dst / "AGENTS.md").write_text("fixture AGENTS.md v1\n")
    (dst / "skills/alpha/SKILL.md").write_text("alpha skill\n")
    (dst / "skills/alpha/.hiddenrc").write_text("hidden=true\n")
    (dst / "skills/alpha/nested/deep.md").write_text("deep doc\n")
    (dst / "skills/beta/SKILL.md").write_text("beta skill\n")
    write_exec(dst / "scripts/tool-a.sh", "#!/bin/sh\necho tool-a\n")
    (dst / "scripts/tool-b.sh").write_text("tool-b\n")
    (dst / "conventions/principles.md").write_text("principles v1\n")
    (dst / "wiki-template/index.md").write_text("# fixture wiki\n")
    return dst


def new_case(name: str) -> tuple[Path, Path, Path, Path]:
    case = TMP / name
    src, home = make_fixture_repo(case / "repo"), case / "home"
    home.mkdir(parents=True, exist_ok=True)
    return case, src, home, home / ".agents"


def bs(src: Path, home: Path, ah: Path | str, *args: str, expect_ok: bool = True) -> str:
    res = run(["bash", str(src / "bin/bootstrap.sh"), *args], env=clean_env(HOME=str(home), AGENTS_HOME=str(ah)))
    out = res.stdout + res.stderr
    if expect_ok: assert res.returncode == 0, f"bootstrap failed ({args}):\n{out}"
    else: assert res.returncode != 0, f"bootstrap unexpectedly succeeded ({args}):\n{out}"
    return out


def manifest(ah: Path) -> dict:
    return json.loads((ah / ".occams-agentic/manifest.json").read_text())


EXPECTED_MANAGED = [
    "AGENTS.md", "conventions/principles.md", "scripts/tool-a.sh", "scripts/tool-b.sh",
    "skills/alpha/.hiddenrc", "skills/alpha/SKILL.md", "skills/alpha/nested/deep.md", "skills/beta/SKILL.md",
]


def test_bootstrap() -> None:
    # 1. Fresh install
    _, src, home, ah = new_case("fresh")
    bs(src, home, ah)
    assert (ah / "AGENTS.md").read_text() == (src / "AGENTS.md").read_text()
    assert (ah / "skills/alpha/.hiddenrc").is_file() and (ah / "skills/alpha/nested/deep.md").is_file()
    assert os.access(ah / "scripts/tool-a.sh", os.X_OK) and not os.access(ah / "scripts/tool-b.sh", os.X_OK)
    mf = manifest(ah)
    assert mf["manifest_version"] == 2 and mf["version"] == "9.9.9-test" and mf["source"] == str(src)
    assert sorted(mf["managed"]) == EXPECTED_MANAGED and mf["managed"]["AGENTS.md"] == sha256(ah / "AGENTS.md")
    assert not (ah / ".occams-agentic/backups").exists() and (ah / "wiki/index.md").is_file()
    assert "wiki/index.md" not in mf["managed"] and stat.S_IMODE(os.stat(ah / ".occams-agentic").st_mode) == 0o700
    assert (ah / "wiki/raw/repos").is_symlink() and os.readlink(ah / "wiki/raw/repos") == "../../repos"
    ok("bootstrap fresh install: v2 manifest, hashes, modes, dotfiles, wiki install-once, mode 700")

    # 2. Idempotent --update
    _, src, home, ah = new_case("idempotent")
    bs(src, home, ah)
    inst1 = manifest(ah)["installed"]
    (ah / "scripts/tool-a.sh.bak.19990101").write_text("legacy\n")
    snap1 = snapshot(ah, skip_manifest=True)
    out = bs(src, home, ah, "--update")
    assert all(tok not in out for tok in ("INSTALL:", "UPDATE:", "PRUNE:", "BACKUP:")) and "SKIP: AGENTS.md" in out
    assert snapshot(ah, skip_manifest=True) == snap1 and manifest(ah)["installed"] == inst1
    ok("bootstrap idempotent --update: tree stable, installed preserved, legacy .bak kept")

    # 3. Customized file + unmanaged skill & stray files
    _, src, home, ah = new_case("custom-unmanaged")
    (ah / "skills/user-skill").mkdir(parents=True); (ah / "skills/user-skill/SKILL.md").write_text("mine\n")
    (ah / "skills/alpha").mkdir(parents=True); (ah / "skills/alpha/stray.txt").write_text("stray\n")
    bs(src, home, ah)
    with (ah / "skills/beta/SKILL.md").open("a") as fh: fh.write("user edit\n")
    out = bs(src, home, ah)
    assert "UPDATE: skills/beta/SKILL.md" in out and "BACKUP: skills/beta/SKILL.md" in out
    baks = list((ah / ".occams-agentic/backups").rglob("skills/beta/SKILL.md"))
    assert len(baks) == 1 and "user edit" in baks[0].read_text()
    assert stat.S_IMODE(os.stat(ah / ".occams-agentic/backups").st_mode) == 0o700
    assert stat.S_IMODE(os.stat(baks[0].parents[2]).st_mode) == 0o700
    assert (ah / "skills/user-skill/SKILL.md").read_text() == "mine\n" and (ah / "skills/alpha/stray.txt").read_text() == "stray\n"
    assert "skills/user-skill/SKILL.md" not in manifest(ah)["managed"]
    ok("bootstrap customized backup (mode 700) + unmanaged skills/stray untouched")

    # 4. Unmodified & user-modified prune
    _, src, home, ah = new_case("prune")
    bs(src, home, ah)
    (ah / "skills/beta/stray.txt").write_text("keep\n")
    (src / "skills/beta/SKILL.md").unlink(); (src / "skills/beta").rmdir()
    (src / "skills/alpha/nested/deep.md").unlink(); (src / "skills/alpha/nested").rmdir()
    (src / "scripts/tool-b.sh").unlink()
    out = bs(src, home, ah)
    assert not (ah / "skills/beta/SKILL.md").exists() and not (ah / "scripts/tool-b.sh").exists()
    assert not (ah / "skills/alpha/nested").exists() and (ah / "skills/beta/stray.txt").read_text() == "keep\n"
    assert "PRUNE: scripts/tool-b.sh (unmodified)" in out and "WARN: retained skills/beta/" in out
    assert not (ah / ".occams-agentic/backups").exists()
    with (ah / "scripts/tool-a.sh").open("a") as fh: fh.write("user mod\n")
    (src / "scripts/tool-a.sh").unlink()
    out = bs(src, home, ah)
    assert not (ah / "scripts/tool-a.sh").exists() and "PRUNE: scripts/tool-a.sh (user-modified" in out
    baks = list((ah / ".occams-agentic/backups").rglob("scripts/tool-a.sh"))
    assert baks and "user mod" in baks[0].read_text()
    ok("bootstrap prune: unmodified (no backup, rmdir, stray kept) & user-modified (backed up)")

    # 5. v1 migration, corrupt, unsupported manifest_version
    for kind, payload, marker in (
        ("v1", '{"version":"0.1.0","installed":"2024-01-01T00:00:00Z","files":{"skills":2}}\n', "legacy v1 manifest"),
        ("corrupt", "NOT JSON{{{", "nothing will be pruned"),
        ("unsupported", '{"manifest_version":3,"version":"9.9.9","managed":{}}\n', "unsupported manifest_version"),
    ):
        _, src, home, ah = new_case(f"mf-{kind}")
        bs(src, home, ah)
        (ah / ".occams-agentic/manifest.json").write_text(payload)
        with (ah / "conventions/principles.md").open("a") as fh: fh.write("user edit\n")
        (src / "scripts/tool-b.sh").unlink()
        out = bs(src, home, ah)
        assert marker in out and "Pruning disabled" in out and (ah / "scripts/tool-b.sh").exists()
        assert manifest(ah)["manifest_version"] == 2
        (src / "scripts/tool-a.sh").unlink()
        bs(src, home, ah)
        assert not (ah / "scripts/tool-a.sh").exists() and (ah / "scripts/tool-b.sh").exists()
    ok("bootstrap manifest recovery: v1 migration, corrupt, unsupported manifest_version")

    # 6. --dry-run (including harness dirs!)
    _, src, home, ah = new_case("dry-run")
    (home / ".gemini").mkdir(); (home / ".octet").mkdir()
    bs(src, home, ah)
    with (ah / "conventions/principles.md").open("a") as fh: fh.write("edit\n")
    (src / "scripts/tool-b.sh").unlink()
    (src / "skills/gamma").mkdir(); (src / "skills/gamma/SKILL.md").write_text("g\n")
    (ah / "skills/.skill-lock.json").write_text('{"skills":["alpha"]}\n')
    (home / ".octet/AGENTS.md").unlink(); os.symlink(ah / "AGENTS.md", home / ".octet/AGENTS.md")
    snap_home = snapshot(home)
    out = bs(src, home, ah, "--dry-run")
    for tok in ("INSTALL: skills/gamma/SKILL.md", "UPDATE: conventions/principles.md", "BACKUP: conventions/principles.md",
                "PRUNE: scripts/tool-b.sh", "SKIP: AGENTS.md", "own skill 'alpha'", "replacing symlink"):
        assert tok in out, f"missing {tok} in:\n{out}"
    assert snapshot(home) == snap_home
    ok("bootstrap --dry-run: full managed + harness plan with byte-identical home tree")

    # 7. Symlink defenses: managed file, skill root, prune under skill root, nested ancestor, section roots
    case, src, home, ah = new_case("symlinks")
    bs(src, home, ah)
    tgt = case / "target.txt"; tgt.write_text("TARGET\n")
    (ah / "scripts/tool-b.sh").unlink(); os.symlink(tgt, ah / "scripts/tool-b.sh")
    bs(src, home, ah)
    assert not (ah / "scripts/tool-b.sh").is_symlink() and tgt.read_text() == "TARGET\n"
    baks = list((ah / ".occams-agentic/backups").rglob("scripts/tool-b.sh"))
    assert baks and baks[0].is_symlink() and os.readlink(baks[0]) == str(tgt)
    elsewhere = case / "elsewhere"; elsewhere.mkdir(); (elsewhere / "s.txt").write_text("sentinel\n")
    shutil.rmtree(ah / "skills/beta"); os.symlink(elsewhere, ah / "skills/beta")
    out = bs(src, home, ah)
    assert "skills/beta is a symlink — skipping" in out and not (elsewhere / "SKILL.md").exists()
    assert "skills/beta/SKILL.md" not in manifest(ah)["managed"]
    (ah / "skills/beta").unlink(); bs(src, home, ah); assert (ah / "skills/beta/SKILL.md").is_file()
    (src / "skills/beta/SKILL.md").unlink(); (src / "skills/beta").rmdir()
    shutil.rmtree(ah / "skills/beta"); (elsewhere / "SKILL.md").write_text("keep\n"); os.symlink(elsewhere, ah / "skills/beta")
    out = bs(src, home, ah)
    assert "PRUNE skipped: skills/beta/SKILL.md" in out and (elsewhere / "SKILL.md").read_text() == "keep\n"
    shutil.rmtree(ah / "skills/alpha/nested"); os.symlink(elsewhere, ah / "skills/alpha/nested")
    out = bs(src, home, ah)
    assert "ancestor 'skills/alpha/nested' is a symlink" in out and not (elsewhere / "deep.md").exists()
    for bad_root in ("skills", ".occams-agentic", ".occams-agentic/backups"):
        c2, s2, h2, a2 = new_case(f"secroot-{bad_root.replace('/', '_')}")
        (a2 / bad_root).parent.mkdir(parents=True, exist_ok=True)
        (c2 / "ext").mkdir(exist_ok=True); os.symlink(c2 / "ext", a2 / bad_root)
        out = bs(s2, h2, a2, expect_ok=False)
        assert f"{bad_root} is a symlink" in out
    ok("bootstrap symlink defenses: file, skill root, prune, nested ancestor, fatal section roots")

    # 8. Backup rotation (count + mtime order) + mode-700 invariant
    _, src, home, ah = new_case("rotation")
    bs(src, home, ah)
    for i in range(1, 7):
        with (ah / "conventions/principles.md").open("a") as fh: fh.write(f"edit {i}\n")
        bs(src, home, ah)
    bdir = ah / ".occams-agentic/backups"
    assert len([p for p in bdir.iterdir() if p.is_dir()]) == 5
    assert any("edit 6" in p.read_text() for p in bdir.rglob("principles.md"))
    shutil.rmtree(bdir); bdir.mkdir(mode=0o755)
    os.chmod(ah / ".occams-agentic", 0o755)
    names = [f"20240101T000000Z-{n}" for n in (2, 3, 4, 5, 6, 10)]
    for idx, n in enumerate(names, 1):
        d = bdir / n; d.mkdir(mode=0o755); (d / "m.txt").write_text(n)
        ts = 1704067200 + idx * 86400; os.utime(d, (ts, ts))
    (bdir / "random-dir").mkdir(mode=0o755)
    bs(src, home, ah)
    assert (bdir / "20240101T000000Z-10").is_dir() and not (bdir / "20240101T000000Z-2").exists()
    assert stat.S_IMODE(os.stat(ah / ".occams-agentic").st_mode) == 0o700
    assert stat.S_IMODE(os.stat(bdir).st_mode) == 0o700
    assert stat.S_IMODE(os.stat(bdir / "20240101T000000Z-10").st_mode) == 0o700
    assert stat.S_IMODE(os.stat(bdir / "random-dir").st_mode) == 0o755
    ok("bootstrap backup rotation (newest 5, mtime-ordered) & mode-700 invariant")

    # 9. Hostile manifest entries & installed shapes
    _, src, home, ah = new_case("hostile-mf")
    bs(src, home, ah)
    (home / "escape1").write_text("s1\n")
    (src / "scripts/tool-b.sh").unlink()
    rh = sha256(ah / "scripts/tool-b.sh")
    mp = ah / ".occams-agentic/manifest.json"
    for k, v in (("../escape1", rh), ("skills/../../escape1", rh), ("/abs/path", rh), ("scripts/a\tb", rh),
                 ("scripts/a\nb", rh), ("scripts/c.sh", "sha256:nothex"), ("wiki/index.md", rh), ("skills/alpha", rh)):
        mp.write_text(json.dumps({"manifest_version": 2, "version": "9.9.9-test", "installed": "2024-01-01T00:00:00Z",
                                  "source": "/x", "managed": {"scripts/tool-b.sh": rh, k: v}}))
        out = bs(src, home, ah)
        assert "illegal managed entry" in out and "nothing will be pruned" in out and "PRUNE:" not in out
        assert (home / "escape1").read_text() == "s1\n" and (ah / "scripts/tool-b.sh").exists()
    for bad_inst in ("2024-01-01T00:00:00Z\nscripts/tool-b.sh\t" + rh, None, False, 123, ["x"]):
        mp.write_text(json.dumps({"manifest_version": 2, "version": "9.9.9-test", "installed": bad_inst,
                                  "source": "/x", "managed": {"scripts/tool-b.sh": rh}}))
        out = bs(src, home, ah)
        assert "nothing will be pruned" in out and (ah / "scripts/tool-b.sh").exists()
    mp.write_text(json.dumps({"manifest_version": 2, "version": "9.9.9-test", "source": "/x", "managed": {"scripts/tool-b.sh": rh}}))
    out = bs(src, home, ah)
    assert "PRUNE: scripts/tool-b.sh" in out and not (ah / "scripts/tool-b.sh").exists()
    ok("bootstrap hostile manifest keys & installed-field validation")

    # 10. Overlap guards, tilde, mode-drift, non-dir roots, temp litter, FIFOs
    case, src, home, ah = new_case("guards-misc")
    snap_src = snapshot(src)
    assert "must not equal the source repo" in bs(src, home, src, expect_ok=False)
    assert "must not equal the source repo" in bs(src, home, case / "gone/../repo", expect_ok=False)
    assert snapshot(src) == snap_src
    clone_in = make_fixture_repo(ah / "repos/occams-agentic")
    bs(clone_in, home, ah)
    assert (ah / "AGENTS.md").read_text() == (clone_in / "AGENTS.md").read_text()
    bs(src, home, "~/.agents")
    os.chmod(ah / "scripts/tool-a.sh", 0o644)
    assert "UPDATE: scripts/tool-a.sh (mode" in bs(src, home, ah) and os.access(ah / "scripts/tool-a.sh", os.X_OK)
    victim = case / "victim.txt"; victim.write_text("victim\n")
    (ah / ".occams-bootstrap-tmp.0").write_text("j\n")
    os.symlink(victim, ah / "scripts/.occams-bootstrap-tmp.1")
    os.symlink(victim, ah / "scripts/keep-link")
    for u in ("scratch", "wiki", "repos"): (ah / u / ".occams-bootstrap-tmp.keep").write_text(u)
    bs(src, home, ah)
    assert victim.read_text() == "victim\n" and not (ah / ".occams-bootstrap-tmp.0").exists()
    assert not (ah / "scripts/.occams-bootstrap-tmp.1").is_symlink() and (ah / "scripts/keep-link").is_symlink()
    for u in ("scratch", "wiki", "repos"): assert (ah / u / ".occams-bootstrap-tmp.keep").read_text() == u
    (ah / "scripts/tool-b.sh").unlink(); os.mkfifo(ah / "scripts/tool-b.sh")
    assert "special file" in bs(src, home, ah) and stat.S_ISFIFO(os.lstat(ah / "scripts/tool-b.sh").st_mode)
    assert "scripts/tool-b.sh" not in manifest(ah)["managed"]
    (src / "scripts/tool-a.sh").unlink(); (ah / "scripts/tool-a.sh").unlink(); os.mkfifo(ah / "scripts/tool-a.sh")
    assert "PRUNE skipped: scripts/tool-a.sh" in bs(src, home, ah) and stat.S_ISFIFO(os.lstat(ah / "scripts/tool-a.sh").st_mode)
    _, s3, h3, a3 = new_case("nondir"); a3.mkdir(parents=True); (a3 / "skills").write_text("not dir\n")
    out = bs(s3, h3, a3, expect_ok=False)
    assert "not a directory" in out and "Traceback" not in out
    (a3 / "skills").unlink(); (a3 / "skills").mkdir(); (a3 / "skills/alpha").write_text("file\n")
    out = bs(s3, h3, a3)
    assert "not a directory" in out and "Traceback" not in out
    ok("bootstrap guards: overlaps, repos/ clone, tilde, mode-drift, litter, FIFOs, non-dir roots")

    # 11. Native --uninstall (--dry-run, real, hostile escaping parent)
    _, src, home, ah = new_case("uninstall")
    bs(src, home, ah)
    (ah / "skills/user-own").mkdir(parents=True); (ah / "skills/user-own/SKILL.md").write_text("keep\n")
    snap_pre = snapshot(ah)
    assert "REMOVE: file AGENTS.md" in bs(src, home, ah, "--uninstall", "--dry-run")
    assert snapshot(ah) == snap_pre
    assert "removed file AGENTS.md" in bs(src, home, ah, "--uninstall")
    assert not (ah / "AGENTS.md").exists() and not (ah / ".occams-agentic").exists()
    assert (ah / "wiki/index.md").is_file() and (ah / "skills/user-own/SKILL.md").is_file()
    case, src, home, ah = new_case("uninstall-hostile")
    bs(src, home, ah)
    out_dir = case / "outside"; out_dir.mkdir(); (case / "v.txt").write_text("v\n")
    os.symlink(case / "v.txt", out_dir / "file"); os.symlink(out_dir, ah / "skills/x")
    mf = manifest(ah); mf["managed"]["skills/x/file"] = "sha256:" + "0" * 64
    (ah / ".occams-agentic/manifest.json").write_text(json.dumps(mf))
    assert "escapes home" in bs(src, home, ah, "--uninstall", expect_ok=False)
    assert (ah / "AGENTS.md").is_file() and (out_dir / "file").is_symlink() and (case / "v.txt").read_text() == "v\n"
    ok("bootstrap --uninstall: dry-run, real (preserves user data), hostile all-or-nothing refusal")

    # 12. Multi-harness wiring, --no-wiki, --no-harness, --claude, --force, Octet O_NOFOLLOW!
    case, src, home, ah = new_case("harnesses")
    for d in (".gemini", ".codex", ".pi/agent", ".octet", ".claude"):
        (home / d).mkdir(parents=True)
    # --no-wiki + --no-harness create neither wiki nor harness files
    bs(src, home, ah, "--no-wiki", "--no-harness")
    assert not (ah / "wiki").exists() and not (home / ".gemini/GEMINI.md").exists() and not (home / ".octet/AGENTS.md").exists()
    # Custom AGENTS_HOME != $HOME/.agents skips $HOME harness wiring automatically!
    out = bs(src, home, case / "custom-agents", "--no-wiki")
    assert "skipping harness wiring" in out and not (home / ".gemini/GEMINI.md").exists()
    # Real wiring: Antigravity/Gemini CLI, Codex, Pi symlinked; Octet regular file; Claude untouched!
    out = bs(src, home, ah)
    for rel in (".gemini/GEMINI.md", ".codex/AGENTS.md", ".pi/agent/AGENTS.md"):
        p = home / rel
        assert p.is_symlink() and os.path.realpath(p) == str(ah / "AGENTS.md"), rel
    octet_md = home / ".octet/AGENTS.md"
    assert octet_md.is_file() and not octet_md.is_symlink() and octet_md.read_text() == (src / "AGENTS.md").read_text()
    assert not (home / ".claude/CLAUDE.md").exists()
    # Re-run is idempotent
    out = bs(src, home, ah)
    assert "SKIP: Antigravity/Gemini CLI" in out and "SKIP: Octet" in out
    # Opt-in --claude wires ~/.claude/CLAUDE.md
    bs(src, home, ah, "--claude")
    assert (home / ".claude/CLAUDE.md").is_symlink() and os.path.realpath(home / ".claude/CLAUDE.md") == str(ah / "AGENTS.md")
    # Octet O_NOFOLLOW: pre-existing accidental symlink MUST be backed up, unlinked, replaced with regular file; target untouched!
    sentinel = case / "octet-sentinel.md"; sentinel.write_text("DO NOT TOUCH\n")
    octet_md.unlink(); os.symlink(sentinel, octet_md)
    out = bs(src, home, ah)
    assert "replacing symlink with regular-file copy" in out
    assert octet_md.is_file() and not octet_md.is_symlink() and octet_md.read_text() == (src / "AGENTS.md").read_text()
    assert sentinel.read_text() == "DO NOT TOUCH\n"
    baks = list((ah / ".occams-agentic/backups").rglob("harness/octet-AGENTS.md"))
    assert baks and baks[0].is_symlink() and os.readlink(baks[0]) == str(sentinel)
    # Octet unmodified upgrade (matches previous manifest AGENTS.md hash) updates automatically without --force!
    (src / "AGENTS.md").write_text("fixture AGENTS.md v2\n")
    out = bs(src, home, ah, "--update")
    assert "UPDATE: Octet" in out and octet_md.read_text() == "fixture AGENTS.md v2\n" and not octet_md.is_symlink()
    # Customized Octet + conflicting regular Gemini file: skipped with warning without --force, backed up & replaced with --force!
    octet_md.write_text("custom octet\n")
    (home / ".gemini/GEMINI.md").unlink(); (home / ".gemini/GEMINI.md").write_text("custom gemini\n")
    out = bs(src, home, ah)
    assert "customized regular file — skipped" in out and "existing file — skipped" in out
    assert octet_md.read_text() == "custom octet\n" and not (home / ".gemini/GEMINI.md").is_symlink()
    bs(src, home, ah, "--force")
    assert octet_md.read_text() == "fixture AGENTS.md v2\n" and (home / ".gemini/GEMINI.md").is_symlink()
    assert any("custom gemini" in p.read_text() for p in (ah / ".occams-agentic/backups").rglob("harness/gemini-GEMINI.md"))
    assert any("custom octet" in p.read_text() for p in (ah / ".occams-agentic/backups").rglob("harness/octet-AGENTS.md"))
    # Octet FIFO & symlinked ~/.octet dir guarded safely (no hang, no follow)
    octet_md.unlink(); os.mkfifo(octet_md)
    assert "special file — skipped" in bs(src, home, ah) and stat.S_ISFIFO(os.lstat(octet_md).st_mode)
    shutil.rmtree(home / ".octet"); ext_o = case / "ext-octet"; ext_o.mkdir(); os.symlink(ext_o, home / ".octet")
    assert "not a real directory — skipped" in bs(src, home, ah) and not (ext_o / "AGENTS.md").exists()
    ok("bootstrap multi-harness wiring: Gemini/Codex/Pi, Octet O_NOFOLLOW/symlink/FIFO/dir guards, opt-in --claude, --force, --no-wiki/--no-harness")


def test_project_init() -> None:
    case = TMP / "project-init"
    home, ah, proj = case / "home", case / "home/.agents", case / "my-app"
    home.mkdir(parents=True); proj.mkdir(parents=True)
    run(["git", "-C", str(proj), "init", "--quiet"])
    env = clean_env(HOME=str(home), AGENTS_HOME=str(ah))
    assert run(["bash", str(BOOTSTRAP), "--no-harness"], env=env).returncode == 0
    pi = [sys.executable, "-B", str(REPO / "scripts/project-init.py")]
    for bad in (str(home), "/", str(ah)):
        assert run(pi + ["--project-path", bad], env=env).returncode != 0
    r = run(pi + ["--project-path", str(proj), "--dry-run"], env=env)
    assert r.returncode == 0 and "[DRY-RUN]" in r.stdout and not (proj / "AGENTS.md").exists()
    assert run(pi + ["--project-path", str(proj)], env=env).returncode == 0
    assert (proj / "AGENTS.md").is_file() and (proj / ".agents/wiki/index.md").is_file()
    assert (proj / ".agents/wiki/raw/repos").is_symlink() and os.readlink(proj / ".agents/wiki/raw/repos") == "../../repos"
    assert ".agents/" in (proj / ".gitignore").read_text() and "[[my-app]]" in (ah / "wiki/index.md").read_text()
    assert "init-project | my-app" in "\n".join((ah / "wiki/log.md").read_text().splitlines()[:10])
    lint = json.loads(run([sys.executable, "-B", str(REPO / "scripts/wiki-lint.py"), "--json"], env=env).stdout)
    assert lint["counts"]["error"] == 0 and lint["counts"]["warning"] == 0, lint
    # --no-local + aliased-link dedup + root-anchored .gitignore
    noloc = case / "remote-app"; noloc.mkdir()
    assert run(pi + ["--project-path", str(noloc), "--no-local", "--quiet"], env=env).returncode == 0
    assert not (noloc / ".agents").exists() and (ah / "wiki/projects/remote-app.md").is_file()
    aliased = case / "aliased-app"; aliased.mkdir()
    with (ah / "wiki/index.md").open("a") as fh: fh.write("\n- [[aliased-app|Aliased]] — x\n")
    assert run(pi + ["--project-path", str(aliased), "--no-local", "--quiet"], env=env).returncode == 0
    assert (ah / "wiki/index.md").read_text().count("aliased-app") == 1
    for idx, pat in enumerate(("/.agents/", "/.agents")):
        gp = case / f"gi-{idx}"; gp.mkdir()
        run(["git", "-C", str(gp), "init", "--quiet"]); (gp / ".gitignore").write_text(pat + "\n")
        assert run(pi + ["--project-path", str(gp), "--quiet"], env=env).returncode == 0
        assert (gp / ".gitignore").read_text() == pat + "\n"
    # legacy-frozen marker AND git-tracked .agents/ refusal (while --no-local succeeds)
    frz = case / "frozen-app"; (frz / ".agents").mkdir(parents=True); (frz / ".agents/legacy-frozen").write_text("frozen\n")
    r_frz = run(pi + ["--project-path", str(frz)], env=env)
    assert r_frz.returncode != 0 and "legacy-frozen" in r_frz.stderr and not (frz / "AGENTS.md").exists()
    assert run(pi + ["--project-path", str(frz), "--no-local", "--quiet"], env=env).returncode == 0
    trk = case / "tracked-app"; (trk / ".agents").mkdir(parents=True)
    run(["git", "-C", str(trk), "init", "--quiet"])
    (trk / ".agents/existing.md").write_text("tracked\n")
    run(["git", "-C", str(trk), "add", ".agents/existing.md"])
    r_trk = run(pi + ["--project-path", str(trk)], env=env)
    assert r_trk.returncode != 0 and "git-tracked" in r_trk.stderr and not (trk / "AGENTS.md").exists()
    assert run(pi + ["--project-path", str(trk), "--no-local", "--quiet"], env=env).returncode == 0
    ok("project-init.py: guards, legacy-frozen & git-tracked refusal, --dry-run, --no-local, dedup, wiki-lint 0/0")


def test_wiki_lint() -> None:
    wl, repo = TMP / "wl/wiki", TMP / "wl/proj"
    for d in ("concepts", "projects", "raw/articles"): (wl / d).mkdir(parents=True)
    repo.mkdir(parents=True); run(["git", "-C", str(repo), "init", "--quiet"])
    run(["git", "-C", str(repo), "-c", "user.name=T", "-c", "user.email=t@e", "commit", "--allow-empty", "-m", "i", "--quiet"],
        env=clean_env(GIT_AUTHOR_DATE="2026-06-15T12:00:00Z", GIT_COMMITTER_DATE="2026-06-15T12:00:00Z"))
    (wl / "raw/README.md").write_text("# Raw\n"); (wl / "raw/articles/raw-doc.md").write_text("# Doc\n")
    (wl / "log.md").write_text("# Log\n"); (wl / "overview.md").write_text("# Overview\n")
    (wl / "index.md").write_text("# Index\n- [[overview]]\n- [[foo.v2]]\n- [[demo]]\n- [[raw/README]]\n- [[raw/articles/raw-doc]]\n- [[log]]\n")
    (wl / "concepts/foo.v2.md").write_text(
        "---\nsummary: ok\ntype: concept\nrelated:\n  - overview\nsources: [raw/articles/raw-doc.md, https://example.com/raw/x, notes]\n"
        "created: 2026-01-01\nupdated: 2026-06-20\n---\nSee [[overview]], [[raw/articles/raw-doc]], [[log]], `[[in]]`,\n```\n[[blk]]\n```\n"
    )
    (wl / "projects/demo.md").write_text(f"---\nsummary: d\ntype: project\ncreated: 2026-01-01\nupdated: 2026-06-20\n---\n- Path: `{repo}`\n## References\n")
    wl_cmd = [sys.executable, "-B", str(REPO / "scripts/wiki-lint.py")]
    clean = json.loads(run(wl_cmd + ["--wiki-dir", str(wl), "--json"]).stdout)
    assert clean["counts"]["error"] == 0 and clean["counts"]["warning"] == 0, clean
    (wl / "Clippings").mkdir(); (wl / "Untitled").mkdir(); (wl / "patterns").mkdir()
    (wl / "concepts/bad.md").write_text("---\nsummary: b\ntype: bogus\n---\n[[raw-doc]] [[nope]]\n")
    (wl / "projects/stale.md").write_text(f"---\nsummary: s\ntype: project\ncreated: 2026-01-01\nupdated: 2026-01-02\n---\n- Path: `{repo}`\n")
    (wl / "projects/gone.md").write_text("---\nsummary: g\ntype: project\ncreated: 2026-01-01\nupdated: 2026-06-20\n---\n- Path: `/nonexistent/xyz`\n")
    (wl / "concepts/bad-fm.md").write_text("---\nsummary: f\ntype: concept\nrelated: overview\ncreated: 2026-02-30\nupdated: YYYY-MM-DD\n---\n[[overview]]\n")
    (wl / "concepts/bad-rel.md").write_text("---\nsummary: r\ntype: concept\nrelated: [overview, no-such, raw/README]\ncreated: 2026-01-01\nupdated: 2026-06-20\n---\n[[overview]]\n")
    (wl / "concepts/dup.md").write_text("---\nsummary: d1\ntype: concept\nsources: [raw/missing.md, https://example.com, plain]\ncreated: 2026-01-01\nupdated: 2026-06-20\n---\n[[patterns/dup]]\n")
    (wl / "patterns/dup.md").write_text("---\nsummary: d2\ntype: pattern\nsources: [raw/articles/raw-doc.md]\ncreated: 2026-01-01\nupdated: 2026-06-20\n---\n[[dup]]\n")
    findings = json.loads(run(wl_cmd + ["--wiki-dir", str(wl), "--json"]).stdout)["findings"]
    cats = {f["category"] for f in findings}
    msgs = "\n".join(f["message"] for f in findings)
    for req in ("unexpected-dir", "dead-link", "ambiguous-link", "orphan", "frontmatter", "frontmatter-type",
                "frontmatter-date", "frontmatter-related", "broken-related-slug", "broken-source", "stale-project-page", "project-path"):
        assert req in cats, f"missing {req} in {cats}"
    assert "[[raw-doc]]" in msgs and "Clippings/" in msgs and "[[in]]" not in msgs and "[[blk]]" not in msgs
    assert any("raw/missing.md" in f["message"] for f in findings if f["category"] == "broken-source")
    assert not any("example.com" in f["message"] for f in findings if f["category"] == "broken-source")
    assert any("[[dup]]" in f["message"] for f in findings if f["category"] == "ambiguous-link")
    assert not any("[[patterns/dup]]" in f["message"] for f in findings if f["category"] == "ambiguous-link")
    r_err = run(wl_cmd + ["--wiki-dir", str(TMP / "no-wiki"), "--json"])
    assert r_err.returncode == 1 and "Missing index file" in r_err.stdout
    ok("wiki-lint.py: dotted slugs, raw isolation, code-strip, all 12 warning checks, missing index error")


def test_media_notes() -> None:
    mn_cmd = [sys.executable, "-B", str(REPO / "scripts/media-notes.py")]
    for sub in ([], ["probe"], ["scenes"], ["fuse"], ["clips"]):
        assert run(mn_cmd + sub + ["--help"]).returncode == 0
    assert "15000" in run(mn_cmd + ["fuse", "--help"]).stdout
    mn = TMP / "mn"; mn.mkdir()

    # probe: vault detection, video+audio + sample frames, MP3 attached_pic cover art != video, silent video
    vault = mn / "my-vault"; (vault / ".obsidian").mkdir(parents=True)
    vmedia = vault / "Courses/lec.mp4"; vmedia.parent.mkdir(parents=True); vmedia.write_bytes(b"0" * 2048)
    mp = mn / "mprobe"
    write_exec(mp / "ffprobe", '#!/usr/bin/env bash\ncase "${@: -1}" in\n'
               '*lec.mp4) echo \'{"format":{"duration":"125.4","size":"2097152"},"streams":[{"codec_type":"video","width":1280,"height":720,"disposition":{"attached_pic":0}},{"codec_type":"audio"}]}\' ;;\n'
               '*pod.mp3) echo \'{"format":{"duration":"60.0","size":"1048576"},"streams":[{"codec_type":"video","width":500,"height":500,"disposition":{"attached_pic":1}},{"codec_type":"audio"}]}\' ;;\n'
               '*silent.mp4) echo \'{"format":{"duration":"30.0","size":"524288"},"streams":[{"codec_type":"video","width":1920,"height":1080,"disposition":{"attached_pic":0}}]}\' ;;\n'
               '*na.mp4) echo \'{"format":{"duration":"15.0","size":"N/A"},"streams":[{"codec_type":"video","width":640,"height":480,"disposition":{"attached_pic":0}}]}\' ;;\n'
               'esac\n')
    write_exec(mp / "ffmpeg", '#!/usr/bin/env bash\nprintf "\\xff\\xd8\\xff\\xd9" > "${@: -1}"\n')
    env_p = clean_env(PATH=f"{mp}:{os.environ['PATH']}")
    pr = run(mn_cmd + ["probe", str(vmedia), "--samples", "2", "--out", str(mn / "samples")], env=env_p, cwd=mn)
    assert pr.returncode == 0, pr.stderr
    pd = json.loads(pr.stdout)
    assert pd["path"] == str(vmedia.resolve()) and pd["duration_hms"] == "00:02:05" and pd["size_mb"] == 2.0
    assert pd["has_video"] is True and pd["has_audio"] is True and pd["resolution"] == "1280x720"
    assert pd["obsidian_vault"] == str(vault.resolve()) and len(pd["sample_frames"]) == 2
    assert all(Path(f).is_file() for f in pd["sample_frames"])
    pod = mn / "pod.mp3"; pod.write_bytes(b"0" * 1024)
    pd2 = json.loads(run(mn_cmd + ["probe", str(pod)], env=env_p, cwd=mn).stdout)
    assert pd2["has_video"] is False and pd2["has_audio"] is True and pd2["resolution"] is None and pd2["obsidian_vault"] is None and pd2["sample_frames"] == []
    sil = mn / "silent.mp4"; sil.write_bytes(b"0" * 1024)
    pd3 = json.loads(run(mn_cmd + ["probe", str(sil)], env=env_p, cwd=mn).stdout)
    assert pd3["has_video"] is True and pd3["has_audio"] is False and pd3["resolution"] == "1920x1080"
    na_vid = mn / "na.mp4"; na_vid.write_bytes(b"0" * 524288)
    r_na = run(mn_cmd + ["probe", str(na_vid)], env=env_p, cwd=mn)
    assert r_na.returncode == 0, r_na.stderr
    pd_na = json.loads(r_na.stdout)
    assert pd_na["size_mb"] == 0.5 and pd_na["duration_seconds"] == 15.0
    assert run(mn_cmd + ["probe", str(sil), "--samples", "-1"], env=env_p, cwd=mn).returncode != 0

    # fuse: SRT/VTT/JSON, optional --scenes (audio-only/talking-head), metadata + legacy lecture keys
    (mn / "t.srt").write_text("1\n00:00:02,000 --> 00:00:10,000\nWelcome.\n\n2\n00:00:55,000 --> 00:01:10,000\nTransition.\n\n3\n00:01:15,000 --> 00:01:40,000\nProof.\n")
    (mn / "t.vtt").write_text("WEBVTT\n\n00:02.000 --> 00:10.000\nVTT welcome.\n")
    (mn / "t.json").write_text(json.dumps({"segments": [{"start": 75.0, "end": 100.0, "text": "JSON proof"}]}))
    (mn / "scenes.json").write_text(json.dumps({"video": "/no/vid.mp4", "duration_seconds": 180.0, "scenes": [
        {"scene_id": 1, "start_seconds": 0.0, "end_seconds": 65.0, "midpoint_seconds": 32.5, "keyframe": "keyframes/f1.jpg"},
        {"scene_id": 2, "start_seconds": 65.0, "end_seconds": 120.0, "midpoint_seconds": 92.5, "keyframe": "keyframes/f2.jpg"},
    ]}))
    (mn / "segs.json").write_text(json.dumps({"lecture": {"title": "Calc"}, "sections": [
        {"section_id": 1, "title": "Intro", "start_seconds": 0, "end_seconds": 60},
        {"section_id": 2, "title": "Proof", "start_seconds": 60, "end_seconds": 120},
        {"section_id": 3, "title": "QA", "start_seconds": 125, "end_seconds": 170},
    ]}))
    (mn / "segs-meta.json").write_text(json.dumps({"metadata": {"title": "Pod", "genre": "podcast-notes"}, "sections": [
        {"section_id": 1, "title": "Opening", "start_seconds": 0, "end_seconds": 60},
    ]}))
    for ext in ("srt", "vtt", "json"):
        assert run(mn_cmd + ["fuse", "--transcript", str(mn / f"t.{ext}"), "--scenes", str(mn / "scenes.json"),
                             "--segments", str(mn / "segs.json"), "--out", str(mn / f"f-{ext}.json")]).returncode == 0
    fd_srt = json.loads((mn / "f-srt.json").read_text())
    s1, s2, s3 = fd_srt["segments"]
    assert fd_srt["metadata"] == {"title": "Calc"}
    assert s1["has_visual"] and os.path.isabs(s1["keyframe"]) and "Transition." in s2["transcript_excerpt"] and not s3["has_visual"]
    assert "VTT welcome." in json.loads((mn / "f-vtt.json").read_text())["segments"][0]["transcript_excerpt"]
    assert "JSON proof" in json.loads((mn / "f-json.json").read_text())["segments"][1]["transcript_excerpt"]
    assert run(mn_cmd + ["fuse", "--transcript", str(mn / "t.srt"), "--segments", str(mn / "segs-meta.json"),
                         "--out", str(mn / "f-audio.json")]).returncode == 0
    fa = json.loads((mn / "f-audio.json").read_text())
    assert fa["metadata"]["title"] == "Pod" and not fa["segments"][0]["has_visual"] and fa["segments"][0]["scene"] is None
    assert "Welcome." in fa["segments"][0]["transcript_excerpt"]

    dummy = mn / "dummy.mp4"; dummy.write_bytes(b"")
    (mn / "bad.json").write_text('{"sections":[{"section_id":1,"start_seconds":30,"end_seconds":10}]}')
    for bad_args, tok in (
        (["scenes", str(dummy), "--out", str(mn / "b1"), "--max-frames", "0"], "--max-frames"),
        (["clips", str(dummy), "--segments", str(mn / "f-srt.json"), "--out", str(mn / "b2"), "--max-mb", "0"], "--max-mb"),
        (["fuse", "--transcript", str(mn / "t.srt"), "--segments", str(mn / "bad.json"), "--out", str(mn / "b3")], "invalid time range"),
    ):
        r = run(mn_cmd + bad_args); assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr

    # Mock ffmpeg: 1-pass downscaled scenes runs ONCE; all keyframes fail -> non-zero; scene-detect fail; clips -avoid_negative_ts + last_ok guard
    m_one = mn / "m_one"; pass_log = mn / "passes.log"
    write_exec(m_one / "ffprobe", "#!/usr/bin/env bash\necho 3600.0\n")
    write_exec(m_one / "ffmpeg", f'#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == "-frames:v" ]] && {{ printf "JPG" > "${{@: -1}}"; exit 0; }}; done\necho pass >> "{pass_log}"\nfor i in $(seq 1 15); do echo "frame:$i pts:$i pts_time:$((i*200))"; echo "lavfi.scene_score=0.45"; done\n')
    r = run(mn_cmd + ["scenes", str(dummy), "--out", str(mn / "sc_one"), "--max-frames", "20", "--threshold", "0.50"],
            env=clean_env(PATH=f"{m_one}:{os.environ['PATH']}"))
    assert r.returncode == 0 and len(pass_log.read_text().splitlines()) == 1, (r.stderr, pass_log.read_text())
    sc_one = json.loads((mn / "sc_one/scenes.json").read_text())
    assert sc_one["threshold_used"] == 0.45 and len(sc_one["scenes"]) >= 12

    # High-cut 3600s video (150 cuts, --max-frames 120): never drop tail; raising threshold updates best
    m_hi = mn / "m_hi"
    write_exec(m_hi / "ffprobe", "#!/usr/bin/env bash\necho 3600.0\n")
    write_exec(m_hi / "ffmpeg", '#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == "-frames:v" ]] && { printf "JPG" > "${@: -1}"; exit 0; }; done\nfor i in $(seq 1 150); do echo "frame:$i pts:$i pts_time:$((i*23))"; echo "lavfi.scene_score=0.90"; done\n')
    r = run(mn_cmd + ["scenes", str(dummy), "--out", str(mn / "sc_hi"), "--max-frames", "120", "--threshold", "0.30"],
            env=clean_env(PATH=f"{m_hi}:{os.environ['PATH']}"))
    assert r.returncode == 0, r.stderr
    sc_hi = json.loads((mn / "sc_hi/scenes.json").read_text())
    assert len(sc_hi["scenes"]) == 120 and sc_hi["scenes"][0]["start_seconds"] == 0.0 and sc_hi["scenes"][-1]["end_seconds"] == 3600.0

    m_raise = mn / "m_raise"
    write_exec(m_raise / "ffprobe", "#!/usr/bin/env bash\necho 3600.0\n")
    write_exec(m_raise / "ffmpeg", '#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == "-frames:v" ]] && { printf "JPG" > "${@: -1}"; exit 0; }; done\nfor i in $(seq 1 150); do echo "frame:$i pts:$i pts_time:$((i*23))"; if (( i % 2 == 0 )); then echo "lavfi.scene_score=0.50"; else echo "lavfi.scene_score=0.32"; fi; done\n')
    r = run(mn_cmd + ["scenes", str(dummy), "--out", str(mn / "sc_raise"), "--max-frames", "120", "--threshold", "0.30"],
            env=clean_env(PATH=f"{m_raise}:{os.environ['PATH']}"))
    assert r.returncode == 0, r.stderr
    sc_raise = json.loads((mn / "sc_raise/scenes.json").read_text())
    assert sc_raise["threshold_used"] == 0.35 and len(sc_raise["scenes"]) == 76 and sc_raise["scenes"][-1]["end_seconds"] == 3600.0

    # 40s static periodic fallback with default --min-interval 5 produces 8 scenes (never collapses into 1)
    m_st = mn / "m_st"
    write_exec(m_st / "ffprobe", "#!/usr/bin/env bash\necho 40.0\n")
    write_exec(m_st / "ffmpeg", '#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == "-frames:v" ]] && { printf "JPG" > "${@: -1}"; exit 0; }; done\nexit 0\n')
    r = run(mn_cmd + ["scenes", str(dummy), "--out", str(mn / "sc_static"), "--min-interval", "5", "--max-frames", "120"],
            env=clean_env(PATH=f"{m_st}:{os.environ['PATH']}"))
    assert r.returncode == 0, r.stderr
    sc_st = json.loads((mn / "sc_static/scenes.json").read_text())
    assert sc_st["threshold_used"] is None and len(sc_st["scenes"]) == 8 and sc_st["scenes"][-1]["end_seconds"] == 40.0

    m1 = mn / "m1"; write_exec(m1 / "ffprobe", "#!/usr/bin/env bash\necho 10.0\n")
    write_exec(m1 / "ffmpeg", '#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == "-frames:v" ]] && exit 1; done\necho "frame:0 pts:0 pts_time:0.0"\necho "lavfi.scene_score=0.9"\n')
    r = run(mn_cmd + ["scenes", str(dummy), "--out", str(mn / "sc_f1"), "--max-frames", "2"], env=clean_env(PATH=f"{m1}:{os.environ['PATH']}"))
    assert r.returncode != 0 and "all keyframe extractions failed" in r.stderr

    m2 = mn / "m2"; write_exec(m2 / "ffprobe", "#!/usr/bin/env bash\necho 10.0\n")
    write_exec(m2 / "ffmpeg", '#!/usr/bin/env bash\n[[ "$1" == "-hide_banner" ]] || { echo NO_HIDE >&2; exit 2; }\nprintf "%0.sX" {1..400} >&2; printf "\\nTAIL_ERR\\n" >&2; exit 1\n')
    r = run(mn_cmd + ["scenes", str(dummy), "--out", str(mn / "sc_f2"), "--max-frames", "2"], env=clean_env(PATH=f"{m2}:{os.environ['PATH']}"))
    assert r.returncode != 0 and "TAIL_ERR" in r.stderr and "NO_HIDE" not in r.stderr

    m3 = mn / "m3"; clip_args_log = mn / "clip_args.log"
    write_exec(m3 / "ffmpeg", f'#!/usr/bin/env bash\n[[ "${{2:-}}" == "-encoders" ]] && {{ echo libx264; exit 0; }}\nprintf "%s\\n" "$*" >> "{clip_args_log}"\ndd if=/dev/zero of="${{@: -1}}" bs=1024 count=4 2>/dev/null; exit 1\n')
    cf = mn / "cf.json"; cf.write_text('{"segments":[{"segment_id":1,"has_visual":true,"section":{"start_seconds":0,"end_seconds":2}}]}')
    assert run(mn_cmd + ["clips", str(dummy), "--segments", str(cf), "--out", str(mn / "co"), "--max-mb", "0.001"],
               env=clean_env(PATH=f"{m3}:{os.environ['PATH']}")).returncode == 0
    seg = json.loads(cf.read_text())["segments"][0]
    assert seg["clip_status"] == "error" and seg["clip_path"] is None and not list((mn / "co").iterdir())
    assert "-avoid_negative_ts make_zero" in clip_args_log.read_text()
    assert "scale=-2:'min(720,trunc(ih/2)*2)'" in clip_args_log.read_text()

    if shutil.which("ffmpeg") and shutil.which("ffprobe"):
        tiny = mn / "tiny.mp4"
        run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=navy:s=160x120:d=2",
             "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono", "-t", "2", "-c:v", "mpeg4", "-c:a", "aac", str(tiny)])
        rp = json.loads(run(mn_cmd + ["probe", str(tiny), "--samples", "2", "--out", str(mn / "real_s")], cwd=mn).stdout)
        assert rp["has_video"] and rp["has_audio"] and rp["resolution"] == "160x120" and len(rp["sample_frames"]) == 2
        assert run(mn_cmd + ["scenes", str(tiny), "--out", str(mn / "sc_real"), "--max-frames", "4"]).returncode == 0
        (mn / "ts.json").write_text('{"sections":[{"section_id":1,"title":"P1","start_seconds":0,"end_seconds":2}]}')
        assert run(mn_cmd + ["fuse", "--transcript", str(mn / "t.srt"), "--scenes", str(mn / "sc_real/scenes.json"),
                             "--segments", str(mn / "ts.json"), "--out", str(mn / "tf.json"), "--no-refine"]).returncode == 0
        assert run(mn_cmd + ["clips", str(tiny), "--segments", str(mn / "tf.json"), "--out", str(mn / "cr"), "--max-mb", "10"]).returncode == 0
        sg = json.loads((mn / "tf.json").read_text())["segments"][0]
        assert sg["clip_status"] in ("ok", "re_encoded") and Path(sg["clip_path"]).is_file()
    ok("media-notes.py: probe (vault/attached_pic/samples), 1-pass scenes, optional --scenes fuse, clips -avoid_negative_ts + smoke")


def test_analyze_video() -> None:
    av = [sys.executable, "-B", str(REPO / "scripts/analyze-video.py")]
    h = run(av + ["--help"]).stdout
    for tok in ("OPENROUTER_API_KEY", "OPENAI_API_KEY", "VIDEO_API_BASE", "VIDEO_API_KEY", "VIDEO_MODEL", "~google/gemini-flash-latest"):
        assert tok in h
    empty = TMP / "empty.mp4"; empty.write_bytes(b"")
    base_e = clean_env(OPENROUTER_API_KEY=None, OPENAI_API_KEY=None, VIDEO_API_KEY=None, VIDEO_API_BASE=None)
    for extra, args, tok in (
        ({}, ["/no/vid.mp4"], "file not found"),
        ({}, [str(empty)], "VIDEO_API_KEY"),
        ({"VIDEO_API_KEY": "k"}, [str(empty), "--max-mb", "-1"], "--max-mb"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "http://192.0.2.1:8080/v1"}, [str(empty)], "http://192.0.2.1"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "https://evil.example/openrouter.ai/v1"}, [str(empty)], "https://evil.example"),
        ({"OPENAI_API_KEY": "oa"}, [str(empty)], "OPENROUTER_API_KEY"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "https://api.openai.com/v1"}, [str(empty)], "OPENAI_API_KEY"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "http://openrouter.ai/api/v1"}, [str(empty)], "http://openrouter.ai"),
        ({"OPENAI_API_KEY": "oa", "VIDEO_API_BASE": "http://api.openai.com/v1"}, [str(empty)], "http://api.openai.com"),
    ):
        r = run(av + args, env={**base_e, **extra}); assert r.returncode != 0 and tok in r.stderr, (extra, r.stderr)

    # Loopback HTTP server: keyless loopback (no ambient cloud key leak!), explicit key, JPEG keyframes + timestamps, 400/422 hint, reasoning_content
    seen_auth: list[str | None] = []
    seen_bodies: list[dict] = []
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_POST(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            seen_auth.append(self.headers.get("Authorization"))
            try: seen_bodies.append(json.loads(raw.decode("utf-8")))
            except Exception: seen_bodies.append({})
            if self.path.startswith("/redir/"):
                self.send_response(302); self.send_header("Location", "/ok/v1/chat/completions"); self.send_header("Content-Length", "0")
                self.end_headers(); return
            if self.path.startswith("/http400/"):
                body = b'{"error":"video unsupported"}'
                self.send_response(400); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body)))
                self.end_headers(); self.wfile.write(body); return
            routes = {
                "/ok/": ("application/json", json.dumps({"choices": [{"message": {"content": "ok-vid"}}]}).encode()),
                "/errnull/": ("application/json", json.dumps({"error": None, "choices": [{"message": {"content": "null-err-ok"}}]}).encode()),
                "/errreal/": ("application/json", json.dumps({"error": {"message": "bad req"}}).encode()),
                "/html/": ("text/html", b"<html>502</html>"),
                "/nullmsg/": ("application/json", json.dumps({"choices": [{"message": None}]}).encode()),
                "/reason/": ("application/json", json.dumps({"choices": [{"message": {"content": "", "reasoning_content": "thinking..."}}]}).encode()),
            }
            ctype, body = next((v for k, v in routes.items() if self.path.startswith(k)), ("text/plain", b""))
            self.send_response(200); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(body)))
            self.end_headers(); self.wfile.write(body)
    srv = http.server.HTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        port = srv.server_address[1]
        def call(route: str, extra_args: list[str] | None = None, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
            env = {**base_e, "VIDEO_API_BASE": f"http://127.0.0.1:{port}/{route}/v1", **(extra_env or {})}
            return run(av + [str(empty), *(extra_args or [])], env=env)
        # Keyless loopback succeeds WITHOUT VIDEO_API_KEY and NEVER leaks ambient OPENROUTER/OPENAI keys
        r = call("ok", extra_env={"OPENROUTER_API_KEY": "secret-or", "OPENAI_API_KEY": "secret-oa"})
        assert r.returncode == 0 and r.stdout.strip() == "ok-vid" and seen_auth[-1] is None
        r = call("ok", extra_env={"VIDEO_API_KEY": "local-k"})
        assert r.returncode == 0 and r.stdout.strip() == "ok-vid" and seen_auth[-1] == "Bearer local-k"
        r = call("errnull"); assert r.returncode == 0 and r.stdout.strip() == "null-err-ok"
        r = call("errreal"); assert r.returncode != 0 and "API error: bad req" in r.stderr and "Traceback" not in r.stderr
        r = call("http400"); assert r.returncode != 0 and "--keyframes 8" in r.stderr
        prev_n = len(seen_auth)
        r = call("redir", extra_env={"VIDEO_API_KEY": "secret-redir"})
        assert r.returncode != 0 and "302" in r.stderr and len(seen_auth) == prev_n + 1, (r.stderr, len(seen_auth) - prev_n)
        r = call("reason"); assert r.returncode != 0 and "reasoning_content" in r.stderr
        for bad_r in ("html", "nullmsg"):
            r = call(bad_r); assert r.returncode != 0 and "Error:" in r.stderr and "Traceback" not in r.stderr
        # Keyframes mode: 1080p-capped JPEG + extracted timestamps prepended to prompt
        kf_bin = TMP / "avkf"; kf_log = TMP / "avkf.log"
        write_exec(kf_bin / "ffprobe", "#!/usr/bin/env bash\necho 100.0\n")
        write_exec(kf_bin / "ffmpeg", f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "{kf_log}"\nprintf "\\xff\\xd8\\xff\\xd9" > "${{@: -1}}"\n')
        r = call("ok", extra_args=["--keyframes", "2", "--prompt", "Check slides"],
                 extra_env={"PATH": f"{kf_bin}:{os.environ['PATH']}"})
        assert r.returncode == 0, r.stderr
        parts = seen_bodies[-1]["messages"][0]["content"]
        assert len(parts) == 3 and all(p["image_url"]["url"].startswith("data:image/jpeg;base64,") for p in parts[:2])
        assert parts[2]["text"].startswith("Keyframes extracted at: 1=00:25, 2=01:15\n\nCheck slides")
        assert "scale=-2:'min(1080,ih)'" in kf_log.read_text() and "-q:v 2" in kf_log.read_text()
    finally:
        srv.shutdown(); srv.server_close()

    # Compress failure reporting & unit check on default model / hostname / loopback / key priority
    avm = TMP / "avm"; avm_log = TMP / "avm.log"
    write_exec(avm / "ffmpeg", f'#!/usr/bin/env bash\n[[ "${{2:-}}" == "-encoders" ]] && {{ echo libx264; exit 0; }}\nprintf "%s\\n" "$*" >> "{avm_log}"\necho "mock decode err" >&2; exit 1\n')
    big = TMP / "big.mp4"; big.write_bytes(b"\0" * 20480)
    r = run(av + [str(big), "--max-mb", "0.001", "--compress"], env={**base_e, "VIDEO_API_KEY": "k", "PATH": f"{avm}:{os.environ['PATH']}"})
    assert r.returncode != 0 and "mock decode err" in r.stderr and "(0.0 MB)" not in r.stderr
    assert "scale=-2:'min(720,trunc(ih/2)*2)'" in avm_log.read_text()
    spec = importlib.util.spec_from_file_location("av", str(REPO / "scripts/analyze-video.py"))
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)  # type: ignore[union-attr]
    assert mod.DEFAULT_MODEL == "~google/gemini-flash-latest"
    assert mod.endpoint_hostname("https://OPENROUTER.AI/api/v1") == "openrouter.ai"
    assert mod.endpoint_hostname("https://evil.example/openrouter.ai/v1") == "evil.example"
    orig = dict(os.environ)
    try:
        for k in ("VIDEO_API_BASE", "VIDEO_API_KEY", "OPENROUTER_API_KEY", "OPENAI_API_KEY"): os.environ.pop(k, None)
        os.environ.update({"OPENROUTER_API_KEY": "or-k", "OPENAI_API_KEY": "oa-k", "VIDEO_API_BASE": "https://OPENROUTER.AI/api/v1"})
        assert mod.resolve_endpoint()[1] == "or-k"
        os.environ["VIDEO_API_BASE"] = "https://api.openai.com/v1"; assert mod.resolve_endpoint()[1] == "oa-k"
        for lb in ("http://127.0.0.1:18010/v1", "http://localhost:8080/v1", "http://[::1]:18010/v1"):
            os.environ["VIDEO_API_BASE"] = lb; assert mod.resolve_endpoint()[1] == ""
        os.environ["VIDEO_API_KEY"] = "ov-k"; assert mod.resolve_endpoint()[1] == "ov-k"
    finally:
        os.environ.clear(); os.environ.update(orig)
    ok("analyze-video.py: Gemini 4 default, keyless loopback (no cloud leak), JPEG keyframes+ts, 400/reasoning hints")


def test_transcribe() -> None:
    tr = str(REPO / "scripts/transcribe")
    help_out = run([tr, "--help"]).stdout
    assert "--download-model" in help_out and "--denoise" in help_out
    wav = TMP / "s.wav"; wav.write_bytes(b"")
    assert "File not found" in run([tr, "/no/a.mp3"]).stderr
    assert "Invalid --format" in run([tr, str(wav), "--format", "bogus"]).stderr
    assert "Invalid --threads" in run([tr, str(wav), "--threads", "0"]).stderr

    def mkbin(name: str, with_ffmpeg: bool = False, with_python: bool = False) -> Path:
        b = TMP / f"trbin-{name}"; b.mkdir(parents=True, exist_ok=True)
        for tool in ("bash", "env", "dirname", "basename", "mkdir", "mktemp", "rm", "mv", "cat", "printf", "uname", "sleep"):
            if p := shutil.which(tool): os.symlink(p, b / tool)
        if with_python:
            os.symlink(sys.executable, b / "python3")
        if with_ffmpeg:
            if shutil.which("ffmpeg") and shutil.which("ffprobe"):
                os.symlink(shutil.which("ffmpeg"), b / "ffmpeg"); os.symlink(shutil.which("ffprobe"), b / "ffprobe")  # type: ignore[arg-type]
            else:
                write_exec(b / "ffmpeg", '#!/usr/bin/env bash\nprintf RIFFmock > "${@: -1}"\n')
        return b

    # No implicit nix fallback when WHISPER_NIX_FLAKE unset
    b_nix = mkbin("nix"); write_exec(b_nix / "nix", '#!/usr/bin/env bash\necho NIX_RAN >&2; exit 99\n')
    r = run([tr, str(wav)], env=clean_env(WHISPER_NIX_FLAKE=None, PATH=str(b_nix)))
    assert r.returncode != 0 and "No Whisper backend found" in r.stderr and "NIX_RAN" not in r.stderr

    mp4 = TMP / "my-lecture.mp4"
    if shutil.which("ffmpeg"):
        run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=black:s=64x64:d=1",
             "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono", "-t", "1", "-c:v", "mpeg4", "-c:a", "aac", str(mp4)])
    else:
        mp4.write_text("mp4\n")
    model = TMP / "ggml-tiny.bin"; model.write_text("m\n")

    # Inline Python faster_whisper backend (stubbed in $TMP): all formats, options, fail-fast guards, media-notes.py fuse compatibility!
    fw_stub = TMP / "fw_stub"; fw_stub.mkdir()
    fw_rec = TMP / "fw_rec.json"
    (fw_stub / "faster_whisper.py").write_text(f"""
import json
from types import SimpleNamespace
class WhisperModel:
    def __init__(self, model_name, device="cpu", compute_type="int8", cpu_threads=4):
        self.init = dict(model_name=model_name, device=device, compute_type=compute_type, cpu_threads=cpu_threads)
    def transcribe(self, audio, **kwargs):
        open({str(fw_rec)!r}, "w").write(json.dumps(dict(init=self.init, audio=audio, kwargs=kwargs)))
        segs = [SimpleNamespace(start=0.5, end=2.0, text=" Hello world. "),
                SimpleNamespace(start=2.1, end=2.4, text="   "),
                SimpleNamespace(start=2.5, end=5.0, text="Second line.")]
        return iter(segs), SimpleNamespace(language=kwargs.get("language") or "en")
""", encoding="utf-8")
    b_fw, t_fw, o_fw = mkbin("fw", with_ffmpeg=True, with_python=True), TMP / "tfw", TMP / "ofw"; t_fw.mkdir(); o_fw.mkdir()
    env_fw = clean_env(TMPDIR=str(t_fw), PATH=str(b_fw), PYTHONPATH=str(fw_stub))
    r = run([tr, "-m", "large-v3-turbo", "-l", "en", "-f", "all", "-t", "4", "--prompt", "Euler Lagrange", "--denoise",
             "-o", str(o_fw), str(mp4)], env=env_fw)
    assert r.returncode == 0, r.stderr
    assert not list(t_fw.iterdir())
    rec = json.loads(fw_rec.read_text())
    assert rec["init"]["model_name"] == "large-v3-turbo" and rec["init"]["cpu_threads"] == 4
    assert rec["init"]["compute_type"] in ("int8", "float16") and rec["kwargs"]["language"] == "en"
    assert rec["kwargs"]["initial_prompt"] == "Euler Lagrange"
    srt_txt = (o_fw / "my-lecture.srt").read_text()
    assert "1\n00:00:00,500 --> 00:00:02,000\nHello world.\n\n2\n00:00:02,500 --> 00:00:05,000\nSecond line.\n" == srt_txt
    assert (o_fw / "my-lecture.vtt").read_text().startswith("WEBVTT\n\n00:00:00.500 --> 00:00:02.000\nHello world.")
    assert (o_fw / "my-lecture.txt").read_text() == "Hello world.\nSecond line.\n"
    jout = json.loads((o_fw / "my-lecture.json").read_text())
    assert jout["language"] == "en" and len(jout["segments"]) == 2 and jout["segments"][1]["id"] == 2
    # media-notes.py fuse cleanly parses faster_whisper SRT/VTT/JSON outputs without --scenes
    fw_segs = o_fw / "segs.json"; fw_segs.write_text('{"metadata":{"title":"FW"},"sections":[{"section_id":1,"start_seconds":0,"end_seconds":6}]}')
    for ext in ("srt", "vtt", "json"):
        assert run([sys.executable, "-B", str(REPO / "scripts/media-notes.py"), "fuse", "--transcript", str(o_fw / f"my-lecture.{ext}"),
                    "--segments", str(fw_segs), "--out", str(o_fw / f"fused-{ext}.json")]).returncode == 0
        ex = json.loads((o_fw / f"fused-{ext}.json").read_text())["segments"][0]["transcript_excerpt"]
        assert "Hello world." in ex and "Second line." in ex, (ext, ex)
    # Fail-fast guards on py-faster-whisper: .bin model and -- extra args rejected
    assert "not whisper.cpp .bin" in run([tr, "-m", str(model), "-o", str(o_fw), str(mp4)], env=env_fw).stderr
    assert "not supported" in run([tr, "-o", str(o_fw), str(mp4), "--", "--extra"], env=env_fw).stderr
    # --denoise forces ffmpeg voice filter even on already 16kHz mono WAV
    b_dn, dn_log = mkbin("dn"), TMP / "dn.log"
    write_exec(b_dn / "ffprobe", "#!/usr/bin/env bash\necho pcm_s16le,16000,1\n")
    write_exec(b_dn / "ffmpeg", f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" > "{dn_log}"\nprintf RIFF > "${{@: -1}}"\n')
    write_exec(b_dn / "whisper-cli", "#!/usr/bin/env bash\nexit 0\n")
    assert run([tr, "--denoise", "-m", str(model), "-o", str(o_fw), str(wav)], env=clean_env(PATH=str(b_dn))).returncode == 0
    assert "highpass=f=200,lowpass=f=3000,afftdn" in dn_log.read_text()

    # Mock whisper-cli + mock python whisper CLI (basename preservation & zero temp leaks)
    b_cpp, t_cpp, o_cpp = mkbin("cpp", True), TMP / "tcpp", TMP / "ocpp"; t_cpp.mkdir(); o_cpp.mkdir()
    write_exec(b_cpp / "whisper-cli", '#!/usr/bin/env bash\nset -euo pipefail\nof="" a=""\nwhile [[ $# -gt 0 ]]; do case "$1" in -of) of="$2"; shift 2;; -f) a="$2"; shift 2;; *) shift;; esac; done\n[[ -f "$a" ]]; printf "1\\n00:00:00,000 --> 00:00:01,000\\nhi\\n" > "${of}.srt"\n')
    assert run([tr, "-m", str(model), "-o", str(o_cpp), "-f", "srt", str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_cpp))).returncode == 0
    assert (o_cpp / "my-lecture.srt").is_file() and not list(t_cpp.iterdir())

    b_py, t_py, o_py = mkbin("py", True), TMP / "tpy", TMP / "opy"; t_py.mkdir(); o_py.mkdir()
    write_exec(b_py / "whisper", '#!/usr/bin/env bash\nset -euo pipefail\na="$1"; shift; od=. fmt=srt\nwhile [[ $# -gt 0 ]]; do case "$1" in --output_dir) od="$2"; shift 2;; --output_format) fmt="$2"; shift 2;; *) shift;; esac; done\ns="$(basename "$a")"; printf "ok\\n" > "${od}/${s%.*}.${fmt}"\n')
    assert run([tr, "-o", str(o_py), "-f", "srt", str(mp4)], env=clean_env(TMPDIR=str(t_py), PATH=str(b_py))).returncode == 0
    assert (o_py / "my-lecture.srt").is_file() and not list(t_py.iterdir())

    # Failed download cleans TMP_MODEL & TMP_DIR; slash-guard fails fast before ffmpeg
    b_dl, t_dl, xdg = mkbin("dl", True), TMP / "tdl", TMP / "xdg"; t_dl.mkdir(); xdg.mkdir()
    write_exec(b_dl / "whisper-cli", "#!/usr/bin/env bash\nexit 0\n")
    write_exec(b_dl / "curl", '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-o" ]] && { printf partial > "$2"; shift 2; } || shift; done; exit 22\n')
    r = run([tr, "--download-model", "-m", "tiny", "-o", str(o_cpp), str(mp4)], env=clean_env(TMPDIR=str(t_dl), XDG_DATA_HOME=str(xdg), PATH=str(b_dl)))
    assert r.returncode == 22 and not list(t_dl.iterdir()) and not list(xdg.rglob("*.tmp.*"))

    b_ff, t_ff = mkbin("ff"), TMP / "tff"; t_ff.mkdir()
    write_exec(b_ff / "whisper-cli", "#!/usr/bin/env bash\nexit 0\n")
    write_exec(b_ff / "ffmpeg", '#!/usr/bin/env bash\necho FFMPEG_RAN >&2; exit 99\n')
    r = run([tr, "--model", "/bad/path/model.bin", "-o", str(o_cpp), str(mp4)], env=clean_env(TMPDIR=str(t_ff), PATH=str(b_ff)))
    assert r.returncode != 0 and "Whisper model file not found" in r.stderr and "FFMPEG_RAN" not in r.stderr and not list(t_ff.iterdir())

    # SIGTERM signal cleanup cleans TMP_DIR cleanly
    b_sig, t_sig = mkbin("sig", True), TMP / "tsig"; t_sig.mkdir()
    marker = TMP / "sig-started"
    write_exec(b_sig / "whisper-cli", f'#!/usr/bin/env bash\necho ok > "{marker}"\nexec sleep 30\n')
    proc = subprocess.Popen([tr, "-m", str(model), "-o", str(o_cpp), str(mp4)],
                            env=clean_env(TMPDIR=str(t_sig), PATH=str(b_sig)), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        if marker.exists(): break
        time.sleep(0.05)
    assert marker.exists(), "mock whisper-cli never started"
    proc.send_signal(signal.SIGTERM)
    proc.wait(timeout=10)
    assert not list(t_sig.iterdir()), f"SIGTERM leaked temp dir: {list(t_sig.iterdir())}"

    # detect_vulkan_icd returns 0 under set -euo pipefail when GPU vendor matches but no ICD exists
    tr_src = (REPO / "scripts/transcribe").read_text(encoding="utf-8")
    m_vk = re.search(r"detect_vulkan_icd\(\) \{.*?\n\}", tr_src, re.S)
    assert m_vk, "detect_vulkan_icd not found in scripts/transcribe"
    vk_root = TMP / "vk"; (vk_root / "sys/class/drm/card0/device").mkdir(parents=True)
    (vk_root / "sys/bus/pci/devices/0000:00:02.0").mkdir(parents=True)
    (vk_root / "icd").mkdir(parents=True)
    (vk_root / "sys/class/drm/card0/device/vendor").write_text("0x8086\n")
    (vk_root / "sys/bus/pci/devices/0000:00:02.0/class").write_text("0x030000\n")
    (vk_root / "sys/bus/pci/devices/0000:00:02.0/vendor").write_text("0x8086\n")
    vk_fn = (m_vk.group(0)
             .replace("/sys/class/drm", f"{vk_root}/sys/class/drm")
             .replace("/sys/bus/pci", f"{vk_root}/sys/bus/pci")
             .replace("/usr/share/vulkan/icd.d", f"{vk_root}/icd"))
    r_vk = run(["bash", "-c", f"set -euo pipefail\n{vk_fn}\nunset VK_ICD_FILENAMES\ndetect_vulkan_icd\nprintf 'OK:%s\\n' \"${{VK_ICD_FILENAMES:-}}\""])
    assert r_vk.returncode == 0 and r_vk.stdout.strip() == "OK:", (r_vk.returncode, r_vk.stdout, r_vk.stderr)
    (vk_root / "icd/intel_icd.json").write_text("{}\n")
    r_vk2 = run(["bash", "-c", f"set -euo pipefail\n{vk_fn}\nunset VK_ICD_FILENAMES\ndetect_vulkan_icd\nprintf 'OK:%s\\n' \"${{VK_ICD_FILENAMES:-}}\""])
    assert r_vk2.returncode == 0 and r_vk2.stdout.strip() == f"OK:{vk_root}/icd/intel_icd.json", (r_vk2.returncode, r_vk2.stdout, r_vk2.stderr)

    # SIGINT terminates run_fg child without orphaning it and cleans TMP_DIR cleanly
    b_int, t_int = mkbin("int", True), TMP / "tint"; t_int.mkdir()
    pid_file = TMP / "int-child.pid"
    write_exec(b_int / "whisper-cli", f'#!/usr/bin/env bash\nprintf "%s\\n" "$$" > "{pid_file}.tmp"\nmv -f "{pid_file}.tmp" "{pid_file}"\nexec sleep 30\n')
    proc_int = subprocess.Popen([tr, "-m", str(model), "-o", str(o_cpp), str(mp4)],
                                env=clean_env(TMPDIR=str(t_int), PATH=str(b_int)), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    child_pid: int | None = None
    try:
        for _ in range(100):
            if pid_file.exists(): break
            time.sleep(0.05)
        assert pid_file.exists(), "mock whisper-cli never started for SIGINT test"
        child_pid = int(pid_file.read_text().strip())
        proc_int.send_signal(signal.SIGINT)
        rc_int = proc_int.wait(timeout=10)
        assert rc_int == -signal.SIGINT, f"expected -SIGINT, got {rc_int}"
        assert not list(t_int.iterdir()), f"SIGINT leaked temp dir: {list(t_int.iterdir())}"
        alive = True
        for _ in range(40):
            try: os.kill(child_pid, 0)
            except ProcessLookupError: alive = False; break
            time.sleep(0.05)
        assert not alive, f"SIGINT orphaned run_fg child PID {child_pid}"
    finally:
        if child_pid is not None:
            try: os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError: pass
    ok("transcribe: validation, faster_whisper inline backend, --denoise, no implicit nix, fast-fail, cpp/py, vulkan ICD, download & SIGTERM/SIGINT cleanup")


def test_repo_hygiene() -> None:
    assert (REPO / "skills/take-notes/SKILL.md").is_file() and not (REPO / "skills/lecture-notes").exists()
    assert (REPO / "scripts/media-notes.py").is_file() and not (REPO / "scripts/lecture-media.py").exists()
    for sk_dir in sorted((REPO / "skills").iterdir()):
        sm = sk_dir / "SKILL.md"
        txt = sm.read_text(encoding="utf-8")
        assert txt.startswith("---\n") and re.search(rf"^name:\s*{re.escape(sk_dir.name)}\s*$", txt, re.M), sm
        assert "Use when" in txt and "Do not use" in txt, sm
    personal_path = re.compile(r"/(?:home|Users)/[A-Za-z0-9._-]+")
    private_host = re.compile(r"bt-lab-|ts\.bin\.tl")
    for p in REPO.rglob("*"):
        if ".git" in p.parts: continue
        assert p.name != "__pycache__" and p.suffix != ".pyc", f"bytecode in repo: {p}"
        if p.is_file():
            content = p.read_text(encoding="utf-8", errors="ignore")
            assert not personal_path.search(content), f"hardcoded home path in {p}"
            if p != REPO / "tests/test-all.sh":
                assert not private_host.search(content), f"private host leak in {p}"
                assert "lecture-media.py" not in content, f"stale lecture-media.py ref in {p}"
    ok("repo hygiene: take-notes/media-notes present, skill frontmatter valid, zero leaks/stale refs/__pycache__")


def main() -> int:
    print(f"occams-agentic v2.1 hermetic tests — sandbox: {TMP}")
    try:
        test_bootstrap()
        test_project_init()
        test_wiki_lint()
        test_media_notes()
        test_analyze_video()
        test_transcribe()
        test_repo_hygiene()
        print(f"\nALL {CASES} CASES PASSED")
        return 0
    finally:
        shutil.rmtree(TMP, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
PY
