#!/usr/bin/env bash
# tests/test-all.sh — hermetic test suite for occams-agentic
# Fully hermetic: never touches real $HOME or ~/.agents/, zero external network calls.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 required" >&2; exit 1; }
bash -n "$REPO_ROOT/bin/bootstrap.sh"
for f in "$REPO_ROOT"/skills/*/scripts/transcribe; do bash -n "$f"; done

exec python3 -B - "$REPO_ROOT" <<'PY'
from __future__ import annotations

import contextlib, hashlib, http.server, importlib.util, io, json, os, re, shutil, signal, stat, subprocess, sys, tempfile, textwrap, threading, time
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
            if skip_manifest and rel.endswith(".occams-agentic/manifest.json"):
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
    shutil.copy2(REPO / "harnesses.json", dst / "harnesses.json")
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
    out = bs(src, home, ah)
    assert "NOTICE" not in out and "Pruning" not in out and "WARN" not in out, out  # nothing to be alarmed about on a first install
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
    assert "NOTICE: no manifest found" in bs(src, home, ah)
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
    with (ah / "conventions/principles.md").open("a") as fh: fh.write("my rule\n")  # edited since install: the user's now
    snap_pre = snapshot(ah)
    plan = bs(src, home, ah, "--uninstall", "--dry-run")
    assert "REMOVE: file AGENTS.md" in plan and "KEEP: conventions/principles.md" in plan and "REMOVE: file conventions/principles.md" not in plan
    assert snapshot(ah) == snap_pre
    out = bs(src, home, ah, "--uninstall")
    assert "removed file AGENTS.md" in out and "KEEP: conventions/principles.md" in out
    assert not (ah / "AGENTS.md").exists() and not (ah / ".occams-agentic").exists() and not (ah / "scripts").exists()
    assert (ah / "wiki/index.md").is_file() and (ah / "skills/user-own/SKILL.md").is_file()
    assert (ah / "conventions/principles.md").read_text() == "principles v1\nmy rule\n"
    case, src, home, ah = new_case("uninstall-hostile")
    bs(src, home, ah)
    out_dir = case / "outside"; out_dir.mkdir(); (case / "v.txt").write_text("v\n")
    os.symlink(case / "v.txt", out_dir / "file"); os.symlink(out_dir, ah / "skills/x")
    mf = manifest(ah); mf["managed"]["skills/x/file"] = "sha256:" + "0" * 64
    (ah / ".occams-agentic/manifest.json").write_text(json.dumps(mf))
    assert "escapes home" in bs(src, home, ah, "--uninstall", expect_ok=False)
    assert (ah / "AGENTS.md").is_file() and (out_dir / "file").is_symlink() and (case / "v.txt").read_text() == "v\n"
    ok("bootstrap --uninstall: dry-run, real (preserves user data and edited files), hostile all-or-nothing refusal")

    # 12. Multi-harness wiring, --no-wiki, --no-harness, --claude, --force, Octet O_NOFOLLOW!
    case, src, home, ah = new_case("harnesses")
    for d in (".gemini", ".codex", ".copilot", ".pi/agent", ".octet", ".claude"):
        (home / d).mkdir(parents=True)
    # --no-wiki + --no-harness create neither wiki nor harness files
    bs(src, home, ah, "--no-wiki", "--no-harness")
    assert not (ah / "wiki").exists() and not (home / ".gemini/GEMINI.md").exists() and not (home / ".octet/AGENTS.md").exists()
    # Custom AGENTS_HOME != $HOME/.agents skips $HOME harness wiring automatically!
    out = bs(src, home, case / "custom-agents", "--no-wiki")
    assert "skipping harness wiring" in out and not (home / ".gemini/GEMINI.md").exists()
    # Real wiring: Antigravity/Gemini CLI, Codex, Pi symlinked; Octet regular file; Claude untouched!
    out = bs(src, home, ah)
    for rel in (".gemini/GEMINI.md", ".codex/AGENTS.md", ".copilot/copilot-instructions.md", ".pi/agent/AGENTS.md"):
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
    baks = list((ah / ".occams-agentic/backups").rglob("harness/octet/instructions/AGENTS.md"))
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
    assert any("custom gemini" in p.read_text() for p in (ah / ".occams-agentic/backups").rglob("harness/gemini/instructions/GEMINI.md"))
    assert any("custom octet" in p.read_text() for p in (ah / ".occams-agentic/backups").rglob("harness/octet/instructions/AGENTS.md"))
    # Octet FIFO & symlinked ~/.octet dir guarded safely (no hang, no follow)
    octet_md.unlink(); os.mkfifo(octet_md)
    assert "special file — skipped" in bs(src, home, ah) and stat.S_ISFIFO(os.lstat(octet_md).st_mode)
    shutil.rmtree(home / ".octet"); ext_o = case / "ext-octet"; ext_o.mkdir(); os.symlink(ext_o, home / ".octet")
    assert "not a real directory — skipped" in bs(src, home, ah) and not (ext_o / "AGENTS.md").exists()
    ok("bootstrap multi-harness wiring: Gemini/Codex/Copilot/Pi, Octet O_NOFOLLOW/symlink/FIFO/dir guards, opt-in --claude, --force, --no-wiki/--no-harness")

    # 13. Custom AGENTS_HOME --uninstall NEVER touches default $HOME harnesses (copy-mode ~/.octet/ or symlinks)
    c_cu, s_cu, h_cu, ah_def = new_case("custom-uninstall")
    (h_cu / ".octet").mkdir(); (h_cu / ".gemini").mkdir()
    bs(s_cu, h_cu, ah_def, "--no-wiki")
    assert (h_cu / ".octet/AGENTS.md").is_file() and (h_cu / ".gemini/GEMINI.md").is_symlink()
    ah_cust = c_cu / "custom-agents"
    bs(s_cu, h_cu, ah_cust, "--no-wiki")
    plan_cu = bs(s_cu, h_cu, ah_cust, "--uninstall", "--dry-run")
    assert "skipping harness unwiring" in plan_cu and ".octet" not in plan_cu and ".gemini" not in plan_cu
    out_cu = bs(s_cu, h_cu, ah_cust, "--uninstall")
    assert "skipping harness unwiring" in out_cu and not (ah_cust / "AGENTS.md").exists()
    assert (h_cu / ".octet/AGENTS.md").is_file() and (h_cu / ".octet/AGENTS.md").read_text() == (s_cu / "AGENTS.md").read_text()
    assert (h_cu / ".gemini/GEMINI.md").is_symlink() and os.path.realpath(h_cu / ".gemini/GEMINI.md") == str(ah_def / "AGENTS.md")
    ok("bootstrap custom AGENTS_HOME --uninstall: skips default harness unwiring, preserves default ~/.octet/ and ~/.gemini/")

    # 14. Backup collision-free harness keys (x + y-Z vs x-y + Z) + backup() symlink & existing-path defenses
    c_bc, s_bc, h_bc, ah_bc = new_case("backup-collision")
    (h_bc / ".x").mkdir(); (h_bc / ".xy").mkdir(); ah_bc.mkdir()
    (ah_bc / "harnesses.json").write_text(json.dumps({
        "x": {"dir": ".x", "instructions": "y-Z"},
        "x-y": {"dir": ".xy", "instructions": "Z"},
    }))
    (h_bc / ".x/y-Z").write_text("from x\n")
    (h_bc / ".xy/Z").write_text("from x-y\n")
    bs(s_bc, h_bc, ah_bc, "--force", "--no-wiki")
    bx = list((ah_bc / ".occams-agentic/backups").rglob("harness/x/instructions/y-Z"))
    bxy = list((ah_bc / ".occams-agentic/backups").rglob("harness/x-y/instructions/Z"))
    assert len(bx) == 1 and bx[0].read_text() == "from x\n" and len(bxy) == 1 and bxy[0].read_text() == "from x-y\n"
    # Direct unit test of Bootstrap.backup(): symlinked ancestor refused, existing target/symlink gets unique suffix, .. refused
    bs_code = re.search(r"<<'PY'\n(.*)\nPY\s*\Z", BOOTSTRAP.read_text(encoding="utf-8"), re.S).group(1)  # type: ignore[union-attr]
    bs_ns: dict = {"__name__": "bootstrap_mod"}
    exec(compile(bs_code, str(BOOTSTRAP), "exec"), bs_ns)
    import argparse as _ap
    b_case = TMP / "backup-unit"; b_ah = b_case / ".agents"; b_bdir = b_ah / ".occams-agentic/backups"
    b_stamp = b_bdir / "20260101T000000Z"; b_stamp.mkdir(parents=True)
    b_src = b_case / "orig.txt"; b_src.write_text("NEW BACKUP\n")
    b_args = _ap.Namespace(dry_run=False, no_harness=True, no_wiki=True, force=False, with_=[], claude=False)
    inst = bs_ns["Bootstrap"](s_bc, "9.9.9", b_ah, b_ah / ".occams-agentic", b_ah / ".occams-agentic/manifest.json", b_bdir, b_args)
    inst.backup_stamp = "20260101T000000Z"
    # Existing file and existing symlink at bpath -> never overwritten/followed; unique .2/.3 suffix used instead
    ext_tgt = b_case / "ext-target.txt"; ext_tgt.write_text("UNTOUCHED\n")
    (b_stamp / "AGENTS.md").write_text("FIRST\n")
    os.symlink(ext_tgt, b_stamp / "AGENTS.md.2")
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        inst.backup("AGENTS.md", b_src)
    assert (b_stamp / "AGENTS.md").read_text() == "FIRST\n" and ext_tgt.read_text() == "UNTOUCHED\n"
    assert (b_stamp / "AGENTS.md.2").is_symlink() and (b_stamp / "AGENTS.md.3").read_text() == "NEW BACKUP\n"
    # Symlinked ancestor inside stamp_dir -> fatal refusal, external dir untouched
    ext_dir = b_case / "ext-dir"; ext_dir.mkdir()
    os.symlink(ext_dir, b_stamp / "harness")
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            inst.backup("harness/foo/instructions/AGENTS.md", b_src)
        assert False, "expected backup through symlinked ancestor to fail"
    except SystemExit as e:
        assert e.code != 0 and list(ext_dir.iterdir()) == []
    # Path traversal key refused
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            inst.backup("../escape.txt", b_src)
        assert False, "expected traversal backup key to fail"
    except SystemExit as e:
        assert e.code != 0 and not (b_bdir / "escape.txt").exists()
    ok("bootstrap backup safety: collision-free nested harness keys (x/y-Z vs x-y/Z), unique suffix on existing/symlink target, symlink-ancestor & traversal refusal")

    # 15. Safe wiki bootstrap: pre-existing wiki/ lacking index.md preserves user file, user symlink, skips symlinked dir
    c_wk, s_wk, h_wk, ah_wk = new_case("wiki-safe")
    (s_wk / "wiki-template/overview.md").write_text("template overview\n")
    (s_wk / "wiki-template/log.md").write_text("template log\n")
    (s_wk / "wiki-template/raw").mkdir(parents=True)
    (s_wk / "wiki-template/raw/README.md").write_text("template raw readme\n")
    (s_wk / "wiki-template/sources").mkdir(parents=True)
    (s_wk / "wiki-template/sources/tpl.md").write_text("template source\n")
    os.symlink("overview.md", s_wk / "wiki-template/tpl-link.md")
    wdir = ah_wk / "wiki"; wdir.mkdir(parents=True)
    (wdir / "overview.md").write_text("USER OVERVIEW\n")
    ext_log = c_wk / "ext-log.md"; ext_log.write_text("EXT LOG\n")
    os.symlink(ext_log, wdir / "log.md")
    ext_raw = c_wk / "ext-raw"; ext_raw.mkdir()
    os.symlink(ext_raw, wdir / "raw")
    out_wk = bs(s_wk, h_wk, ah_wk, "--no-harness")
    assert "wiki/raw: exists and is not a real directory — skipped" in out_wk
    assert (wdir / "index.md").read_text() == "# fixture wiki\n"
    assert (wdir / "sources/tpl.md").read_text() == "template source\n"
    assert (wdir / "tpl-link.md").is_symlink() and os.readlink(wdir / "tpl-link.md") == "overview.md"
    assert (wdir / "overview.md").read_text() == "USER OVERVIEW\n"
    assert (wdir / "log.md").is_symlink() and os.readlink(wdir / "log.md") == str(ext_log) and ext_log.read_text() == "EXT LOG\n"
    assert (wdir / "raw").is_symlink() and list(ext_raw.iterdir()) == []
    ok("bootstrap wiki safe walker: pre-existing wiki/ without index.md preserves user files/symlinks, skips symlinked dirs, preserves template symlinks")


def test_prompts() -> None:
    case, src, home, ah = new_case("prompts-wiring")
    (src / "prompts").mkdir()
    notes_v1 = "---\ndescription: Take notes\n---\nBody notes v1\n"
    wiki_v1 = "---\ndescription: Show wiki\n---\nBody wiki v1\n"
    (src / "prompts/notes.md").write_text(notes_v1)
    (src / "prompts/wiki.md").write_text(wiki_v1)
    for d in (".config/opencode/commands", ".pi/agent/prompts", ".octet/prompts", ".claude"):
        (home / d).mkdir(parents=True)
    # Pre-existing identical files in OpenCode + Octet; customized files in Pi + Octet
    (home / ".config/opencode/commands/notes.md").write_text(notes_v1)
    (home / ".octet/prompts/notes.md").write_text(notes_v1)
    (home / ".pi/agent/prompts/notes.md").write_text("custom pi notes\n")
    (home / ".octet/prompts/wiki.md").write_text("custom octet wiki\n")

    # --dry-run makes zero filesystem changes
    snap_pre = snapshot(home)
    out = bs(src, home, ah, "--dry-run", "--no-wiki")
    for tok in ("INSTALL: prompts/notes.md", "INSTALL: prompts/wiki.md", "replacing identical file",
                "LINK: OpenCode prompt", "LINK: Pi prompt", "SKIP: Octet prompt",
                "existing file — skipped", "customized regular file — skipped"):
        assert tok in out, f"missing {tok} in:\n{out}"
    assert snapshot(home) == snap_pre

    # Real run without --force: prompts installed & recorded in manifest v2; identical upgraded/kept silently; customized skipped; ~/.claude untouched
    out = bs(src, home, ah, "--no-wiki")
    mf = manifest(ah)
    assert (ah / "prompts/notes.md").read_text() == notes_v1 and mf["managed"]["prompts/notes.md"] == sha256(src / "prompts/notes.md")
    assert (ah / "prompts/wiki.md").read_text() == wiki_v1 and mf["managed"]["prompts/wiki.md"] == sha256(src / "prompts/wiki.md")
    oc_notes, oc_wiki = home / ".config/opencode/commands/notes.md", home / ".config/opencode/commands/wiki.md"
    pi_notes, pi_wiki = home / ".pi/agent/prompts/notes.md", home / ".pi/agent/prompts/wiki.md"
    ox_notes, ox_wiki = home / ".octet/prompts/notes.md", home / ".octet/prompts/wiki.md"
    assert oc_notes.is_symlink() and os.path.realpath(oc_notes) == str(ah / "prompts/notes.md")
    assert oc_wiki.is_symlink() and os.path.realpath(oc_wiki) == str(ah / "prompts/wiki.md")
    assert pi_wiki.is_symlink() and os.path.realpath(pi_wiki) == str(ah / "prompts/wiki.md")
    assert not pi_notes.is_symlink() and pi_notes.read_text() == "custom pi notes\n"
    assert ox_notes.is_file() and not ox_notes.is_symlink() and ox_notes.read_text() == notes_v1
    assert ox_wiki.is_file() and not ox_wiki.is_symlink() and ox_wiki.read_text() == "custom octet wiki\n"
    assert not (ah / ".occams-agentic/backups").exists()  # identical file upgrade creates no backup
    assert list((home / ".claude").iterdir()) == []  # Firewall A: ~/.claude untouched

    # --force backs up & replaces customized files; opt-in --claude wires CLAUDE.md, commands/*.md, and per-skill links
    bs(src, home, ah, "--force", "--claude", "--no-wiki")
    assert pi_notes.is_symlink() and os.path.realpath(pi_notes) == str(ah / "prompts/notes.md")
    assert ox_wiki.is_file() and not ox_wiki.is_symlink() and ox_wiki.read_text() == wiki_v1
    assert any("custom pi notes" in p.read_text() for p in (ah / ".occams-agentic/backups").rglob("harness/pi/prompts/notes.md"))
    assert any("custom octet wiki" in p.read_text() for p in (ah / ".occams-agentic/backups").rglob("harness/octet/prompts/wiki.md"))
    assert sorted(p.name for p in (home / ".claude").iterdir()) == ["CLAUDE.md", "commands", "skills"]
    assert os.path.realpath(home / ".claude/commands/notes.md") == str(ah / "prompts/notes.md")
    assert os.path.realpath(home / ".claude/skills/alpha") == str(ah / "skills/alpha")

    # Idempotent re-run: zero installs, updates, backups, warnings
    snap_home = snapshot(home, skip_manifest=True)
    out = bs(src, home, ah, "--update", "--no-wiki")
    assert all(tok not in out for tok in ("INSTALL:", "LINK:", "UPDATE:", "BACKUP:", "WARN:")), out
    assert "SKIP: OpenCode prompt" in out and "SKIP: Pi prompt" in out and "SKIP: Octet prompt" in out
    assert snapshot(home, skip_manifest=True) == snap_home

    # Octet O_NOFOLLOW symlink replacement + unmodified source upgrade + symlinked prompt dir guard
    sentinel = case / "octet-prompt-sentinel.md"; sentinel.write_text("KEEP SENTINEL\n")
    ox_notes.unlink(); os.symlink(sentinel, ox_notes)
    out = bs(src, home, ah, "--no-wiki")
    assert "replacing symlink with regular-file copy" in out
    assert ox_notes.is_file() and not ox_notes.is_symlink() and ox_notes.read_text() == notes_v1
    assert sentinel.read_text() == "KEEP SENTINEL\n"
    notes_v2 = "---\ndescription: Take notes v2\n---\nBody notes v2\n"
    (src / "prompts/notes.md").write_text(notes_v2)
    bs(src, home, ah, "--update", "--no-wiki")
    assert ox_notes.read_text() == notes_v2 and not ox_notes.is_symlink()
    assert oc_notes.read_text() == notes_v2 and pi_notes.read_text() == notes_v2

    # Missing ~/.octet/ (no early-return!) + auto-creating missing commands/ & prompts/ subdirs + dry-run zero writes
    c2, s2, h2, a2 = new_case("prompts-no-octet")
    (s2 / "prompts").mkdir(); (s2 / "prompts/notes.md").write_text(notes_v1)
    (h2 / ".config/opencode").mkdir(parents=True); (h2 / ".pi/agent").mkdir(parents=True)
    snap2 = snapshot(h2)
    bs(s2, h2, a2, "--dry-run", "--no-wiki")
    assert snapshot(h2) == snap2
    bs(s2, h2, a2, "--no-wiki")
    assert not (h2 / ".octet").exists()
    assert (h2 / ".config/opencode/commands/notes.md").is_symlink()
    assert (h2 / ".pi/agent/prompts/notes.md").is_symlink()
    # Symlinked prompt subdir refused safely; prompt section root symlink refused fatally
    ext_p = c2 / "ext-p"; ext_p.mkdir()
    shutil.rmtree(h2 / ".pi/agent/prompts"); os.symlink(ext_p, h2 / ".pi/agent/prompts")
    assert "not a real directory — skipped" in bs(s2, h2, a2, "--no-wiki") and not (ext_p / "notes.md").exists()
    c3, s3, h3, a3 = new_case("prompts-secroot")
    a3.mkdir(parents=True); (c3 / "ext").mkdir(); os.symlink(c3 / "ext", a3 / "prompts")
    assert "prompts is a symlink" in bs(s3, h3, a3, expect_ok=False)
    # Prune dropped prompt & uninstall managed prompts
    (s2 / "prompts/notes.md").unlink()
    assert "PRUNE: prompts/notes.md (unmodified)" in bs(s2, h2, a2, "--no-wiki") and not (a2 / "prompts/notes.md").exists()
    (s2 / "prompts/wiki.md").write_text(wiki_v1); bs(s2, h2, a2, "--no-wiki")
    assert "removed file prompts/wiki.md" in bs(s2, h2, a2, "--uninstall") and not (a2 / "prompts/wiki.md").exists()
    ok("bootstrap prompts: manifest v2, OpenCode/Pi symlinks, Octet O_NOFOLLOW copies, identical/custom/--force/idempotent/dry-run/Firewall A/no-early-return")


def test_harness_registry() -> None:
    """Harness support is data, not code: the shipped harnesses.json merged with the user's ~/.agents/harnesses.json."""
    shipped = json.loads((REPO / "harnesses.json").read_text())
    assert sorted(shipped) == ["claude", "codex", "copilot", "gemini", "octet", "opencode", "pi"]
    readme = (REPO / "README.md").read_text(encoding="utf-8")
    assert "(harnesses.json)" in readme and not any(f"`~/{h['dir']}`" in readme for h in shipped.values())  # the registry is the only list
    case, src, home, ah = new_case("registry")
    (src / "prompts").mkdir(); (src / "prompts/notes.md").write_text("---\ndescription: n\n---\nbody\n")
    for d in (".acme/agent", ".codex", ".zed", ".copybox"): (home / d).mkdir(parents=True)
    ah.mkdir()
    user = ah / "harnesses.json"
    user.write_text(json.dumps({
        "acme": {"label": "Acme", "dir": ".acme/agent", "instructions": "RULES.md", "prompts": "cmds", "skills": "skills"},
        "zed": {"dir": ".zed", "instructions": "AGENTS.md", "opt_in": True},
        "copybox": {"dir": ".copybox", "instructions": "AGENTS.md", "skills": "skills", "copy": True},
        "codex": None,
    }))
    snap = snapshot(home)
    out = bs(src, home, ah, "--dry-run", "--no-wiki")
    assert snapshot(home) == snap and all(tok in out for tok in ("LINK: Acme (", "LINK: Acme prompt (", "LINK: Acme skill ("))
    out = bs(src, home, ah, "--no-wiki")
    acme = home / ".acme/agent"
    # A harness nobody coded for: instructions, prompts, and skills arrive through three lines of JSON
    assert os.path.realpath(acme / "RULES.md") == str(ah / "AGENTS.md") and os.path.realpath(acme / "cmds/notes.md") == str(ah / "prompts/notes.md")
    assert sorted(p.name for p in (acme / "skills").iterdir()) == ["alpha", "beta"] and (acme / "skills/alpha").is_symlink()
    assert (acme / "skills/alpha/SKILL.md").read_text() == "alpha skill\n" and (acme / "skills/alpha/nested/deep.md").is_file()
    assert not (home / ".codex/AGENTS.md").exists()  # a shipped default removed with null
    assert not (home / ".zed/AGENTS.md").exists()  # opt-in entries wait for --with
    assert (home / ".copybox/AGENTS.md").is_file() and not (home / ".copybox/AGENTS.md").is_symlink()  # copy mode writes regular files
    assert "copy-mode harnesses cannot take skill links" in out and not (home / ".copybox/skills").exists()
    assert "harnesses.json" not in manifest(ah)["managed"] and user.is_file()  # the user's registry is theirs: never managed
    out = bs(src, home, ah, "--no-wiki", "--with", "zed")
    assert (home / ".zed/AGENTS.md").is_symlink() and all(tok in out for tok in ("SKIP: Acme (", "SKIP: Acme prompt (", "SKIP: Acme skill ("))
    assert "unknown harness nope" in bs(src, home, ah, "--no-wiki", "--with", "nope", expect_ok=False)
    assert "WARN: Claude Code: " in bs(src, home, ah, "--no-wiki", "--with", "claude") and not (home / ".claude").exists()  # asked for, but not there
    # Whatever already sits where a skill link would go is never replaced, even with --force
    (acme / "skills/beta").unlink(); (acme / "skills/beta").mkdir(); (acme / "skills/beta/mine.md").write_text("mine\n")
    out = bs(src, home, ah, "--no-wiki", "--force")
    assert "is not a link to" in out and (acme / "skills/beta/mine.md").read_text() == "mine\n"
    # --uninstall takes back what install wired and nothing else: links that resolve into AGENTS_HOME and copy-mode files
    # still identical to the managed one go; the user's own files and links, an edited copy, and the registry stay
    _, src2, home2, ah2 = new_case("unwire")
    (src2 / "prompts").mkdir(); (src2 / "prompts/notes.md").write_text("---\ndescription: n\n---\nbody\n")
    for d in (".acme", ".copybox", ".copyedit", ".codex"): (home2 / d).mkdir()
    ah2.mkdir()
    (ah2 / "harnesses.json").write_text(json.dumps({
        "acme": {"dir": ".acme", "instructions": "RULES.md", "prompts": "cmds", "skills": "skills"},
        "copybox": {"dir": ".copybox", "instructions": "AGENTS.md", "prompts": "p", "copy": True},
        "copyedit": {"dir": ".copyedit", "instructions": "AGENTS.md", "copy": True}}))
    bs(src2, home2, ah2, "--no-wiki")
    acme2 = home2 / ".acme"
    (home2 / "elsewhere.md").write_text("x\n"); (acme2 / "cmds/mine.md").write_text("mine\n")
    os.symlink(home2 / "elsewhere.md", acme2 / "cmds/foreign.md"); os.symlink(home2 / "elsewhere.md", acme2 / "skills/own")
    with (home2 / ".copyedit/AGENTS.md").open("a") as fh: fh.write("my edit\n")
    theirs = [acme2 / "RULES.md", acme2 / "cmds/notes.md", acme2 / "skills/alpha", acme2 / "skills/beta", home2 / ".codex/AGENTS.md"]
    copies = [home2 / ".copybox/AGENTS.md", home2 / ".copybox/p/notes.md"]
    snap = snapshot(home2)
    plan = bs(src2, home2, ah2, "--uninstall", "--dry-run")
    assert snapshot(home2) == snap and all(f"REMOVE: link {p}" in plan for p in theirs) and all(f"REMOVE: copy {p}" in plan for p in copies), plan
    assert not any(tok in plan for tok in ("mine.md", "foreign.md", ".copyedit", "skills/own"))
    out = bs(src2, home2, ah2, "--uninstall")
    assert not [p for p in theirs + copies if os.path.lexists(p)] and f"removed harness link {acme2}/RULES.md" in out
    assert (acme2 / "cmds/mine.md").read_text() == "mine\n" and (acme2 / "cmds/foreign.md").is_symlink() and (acme2 / "skills/own").is_symlink()
    assert (home2 / ".copyedit/AGENTS.md").read_text().endswith("my edit\n") and (ah2 / "harnesses.json").is_file() and not (ah2 / "AGENTS.md").exists()
    _, src3, home3, ah3 = new_case("unwire-keep"); (home3 / ".codex").mkdir()  # --no-harness leaves harness directories alone
    bs(src3, home3, ah3, "--no-wiki"); bs(src3, home3, ah3, "--uninstall", "--no-harness")
    assert (home3 / ".codex/AGENTS.md").is_symlink() and not (ah3 / "AGENTS.md").exists()
    # A prompt or skill dropped from the source takes its harness links and unedited copies along, in opt-in harnesses too;
    # an edited copy and the user's own links stay, and a skill with subdirectories goes without a false "retained" warning
    _, src4, home4, ah4 = new_case("dropped")
    (src4 / "prompts").mkdir()
    for name in ("gone", "edited", "kept"): (src4 / f"prompts/{name}.md").write_text(f"---\ndescription: {name}\n---\nbody\n")
    for d in (".claude", ".octet"): (home4 / d).mkdir()
    bs(src4, home4, ah4, "--no-wiki", "--with", "claude")
    cl4, ox4 = home4 / ".claude", home4 / ".octet/prompts"
    with (ox4 / "edited.md").open("a") as fh: fh.write("mine\n")
    os.symlink(home4 / "nowhere", cl4 / "skills/own")
    shutil.rmtree(src4 / "skills/alpha"); (src4 / "prompts/gone.md").unlink(); (src4 / "prompts/edited.md").unlink()
    dropped = [cl4 / "skills/alpha", cl4 / "commands/gone.md", cl4 / "commands/edited.md", ox4 / "gone.md"]
    snap = snapshot(home4)
    plan = bs(src4, home4, ah4, "--no-wiki", "--dry-run")
    assert snapshot(home4) == snap and all(f"PRUNE: harness {'copy' if p.parent == ox4 else 'link'} {p}" in plan for p in dropped), plan
    out = bs(src4, home4, ah4, "--no-wiki")
    assert not [p for p in dropped if os.path.lexists(p)] and not (ah4 / "skills/alpha").exists() and "retained" not in out, out
    assert (cl4 / "skills/own").is_symlink() and (ox4 / "edited.md").read_text().endswith("mine\n")
    assert all((cl4 / rel).is_symlink() for rel in ("CLAUDE.md", "commands/kept.md", "skills/beta")) and (ox4 / "kept.md").is_file()
    # Opt-in Claude Code (--claude): wires CLAUDE.md, commands/*.md, and per-skill links without touching existing-skill;
    # --uninstall removes only links into AGENTS_HOME (even without --claude) while preserving unmanaged skills & commands
    _, src_c, home_c, ah_c = new_case("claude-optin")
    (src_c / "prompts").mkdir(); (src_c / "prompts/notes.md").write_text("---\ndescription: n\n---\nbody\n")
    cl = home_c / ".claude"
    (cl / "skills/existing-skill").mkdir(parents=True); (cl / "skills/existing-skill/SKILL.md").write_text("existing\n")
    (cl / "commands").mkdir(parents=True); (cl / "commands/custom.md").write_text("custom\n")
    bs(src_c, home_c, ah_c, "--no-wiki")
    assert not (cl / "CLAUDE.md").exists() and not (cl / "commands/notes.md").exists()
    assert sorted(p.name for p in (cl / "skills").iterdir()) == ["existing-skill"]
    bs(src_c, home_c, ah_c, "--claude", "--no-wiki")
    assert (cl / "CLAUDE.md").is_symlink() and os.path.realpath(cl / "CLAUDE.md") == str(ah_c / "AGENTS.md")
    assert (cl / "commands/notes.md").is_symlink() and os.path.realpath(cl / "commands/notes.md") == str(ah_c / "prompts/notes.md")
    assert sorted(p.name for p in (cl / "skills").iterdir()) == ["alpha", "beta", "existing-skill"]
    assert all((cl / "skills" / s).is_symlink() and os.path.realpath(cl / "skills" / s) == str(ah_c / "skills" / s) for s in ("alpha", "beta"))
    assert not (cl / "skills/existing-skill").is_symlink() and (cl / "skills/existing-skill/SKILL.md").read_text() == "existing\n"
    assert (cl / "commands/custom.md").read_text() == "custom\n"
    assert "REMOVE: link" in bs(src_c, home_c, ah_c, "--uninstall", "--claude", "--dry-run")
    bs(src_c, home_c, ah_c, "--uninstall")
    assert not any(os.path.lexists(p) for p in (cl / "CLAUDE.md", cl / "commands/notes.md", cl / "skills/alpha", cl / "skills/beta"))
    assert (cl / "skills/existing-skill/SKILL.md").read_text() == "existing\n" and (cl / "commands/custom.md").read_text() == "custom\n"
    # A broken registry stops the run before anything is written; --no-harness never reads it
    with (src / "AGENTS.md").open("a") as fh: fh.write("pending change\n")
    for bad in ({"x": {"dir": "../escape"}}, {"x": {"dir": "/abs"}}, {"x": {"dir": ".x", "instructions": "a/b"}}, {"x": {"dir": ".x", "bogus": 1}},
                {"x": {"dir": ".x", "copy": "yes"}}, {"x": {}}, {"x": "text"}, {"bad name": {"dir": ".x"}}, ["list"]):
        user.write_text(json.dumps(bad))
        out = bs(src, home, ah, "--no-wiki", expect_ok=False)
        assert ("invalid harness entry" in out or "expected an object" in out) and "Traceback" not in out, (bad, out)
    user.write_text("{not json")
    assert "invalid JSON" in bs(src, home, ah, "--no-wiki", expect_ok=False) and "pending change" not in (ah / "AGENTS.md").read_text()
    assert "UPDATE: AGENTS.md" in bs(src, home, ah, "--no-wiki", "--no-harness") and "pending change" in (ah / "AGENTS.md").read_text()
    ok("bootstrap harness registry: user-defined harness (instructions, prompts, skill links), null/opt-in/copy, safe failures, uninstall and dropped files unwire only their own")


def wired(ah: Path, home: Path) -> dict[str, str]:
    """The manifest's harness record, its absolute paths shortened to start below the home directory."""
    root = os.path.realpath(home) + "/"
    record = manifest(ah)["wired"]
    assert all(path.startswith(root) for path in record), record
    return {path.removeprefix(root): made for path, made in record.items()}


def prompt(name: str) -> str:
    return f"---\ndescription: {name}\n---\nbody\n"


def harness_case(name: str, prompts: tuple[str, ...] = ("gone", "kept"), dirs: tuple[str, ...] = (".claude/commands", ".claude/skills", ".octet/prompts", ".codex")):
    case, src, home, ah = new_case(name)
    (src / "prompts").mkdir()
    for p in prompts: (src / f"prompts/{p}.md").write_text(prompt(p))
    for d in dirs: (home / d).mkdir(parents=True)
    return case, src, home, ah


def drop(src: Path) -> None:
    (src / "prompts/gone.md").unlink(); shutil.rmtree(src / "skills/alpha")


def removal_plan(out: str) -> list[str]:
    """The lines of a run that say what it removes, backs up, keeps, or warns about, and its totals; backup stamps blanked."""
    return [re.sub(r"\d{8}T\d{6}Z(-\d+)?", "STAMP", ln) for ln in out.splitlines() if ln.startswith(("PRUNE", "BACKUP", "  rmdir", "KEEP", "WARN", "Planned"))]


def test_harness_ownership() -> None:
    """Only what the manifest records bootstrap placing in a harness is ever taken back."""
    # Links made by hand in an opt-in harness, and copies that were there before bootstrap and reported as SKIP, outlive both
    # an update that drops their source and --uninstall, --with claude or not; what bootstrap placed beside them goes
    _, src, home, ah = harness_case("own-manual", ("gone", "kept", "wired"))
    cl, ox = home / ".claude", home / ".octet"
    (ox / "prompts/gone.md").write_text(prompt("gone")); shutil.copy2(src / "AGENTS.md", ox / "AGENTS.md")
    assert "SKIP: Octet prompt" in bs(src, home, ah, "--no-wiki")
    by_hand = {cl / "CLAUDE.md": ah / "AGENTS.md", cl / "commands/gone.md": ah / "prompts/gone.md", cl / "skills/alpha": ah / "skills/alpha"}
    for link, aim in by_hand.items(): os.symlink(aim, link)
    assert "SKIP: Claude Code" in bs(src, home, ah, "--no-wiki", "--with", "claude")
    assert wired(ah, home) == {
        ".claude/commands/kept.md": "link:prompts/kept.md", ".claude/commands/wired.md": "link:prompts/wired.md", ".claude/skills/beta": "link:skills/beta",
        ".codex/AGENTS.md": "link:AGENTS.md", ".octet/prompts/kept.md": "copy:prompts/kept.md", ".octet/prompts/wired.md": "copy:prompts/wired.md"}
    drop(src); (src / "prompts/wired.md").unlink()
    snap = snapshot(home)
    plan = bs(src, home, ah, "--no-wiki", "--dry-run")
    assert snapshot(home) == snap
    out = bs(src, home, ah, "--no-wiki")
    assert removal_plan(plan) == removal_plan(out), (removal_plan(plan), removal_plan(out))
    assert sorted(ln for ln in out.splitlines() if ln.startswith("PRUNE: harness")) == [f"PRUNE: harness copy {ox}/prompts/wired.md", f"PRUNE: harness link {cl}/commands/wired.md"], out
    assert all(link.is_symlink() for link in by_hand) and (ox / "prompts/gone.md").read_text() == prompt("gone")
    assert all(f"KEEP: harness {kind} {p} (" in out for kind, p in (("link", cl / "commands/gone.md"), ("link", cl / "skills/alpha"), ("copy", ox / "prompts/gone.md"))), out
    (src / "AGENTS.md").write_text("fixture AGENTS.md v2\n")  # an update refreshes the unedited copy in place, which does not make it bootstrap's
    bs(src, home, ah, "--no-wiki")
    assert (ox / "AGENTS.md").read_text() == "fixture AGENTS.md v2\n" and ".octet/AGENTS.md" not in wired(ah, home)
    plan = bs(src, home, ah, "--uninstall", "--claude", "--dry-run")
    assert f"KEEP: harness link {cl}/CLAUDE.md (" in plan and f"KEEP: harness copy {ox}/AGENTS.md (" in plan and f"REMOVE: link {cl}/CLAUDE.md" not in plan, plan
    bs(src, home, ah, "--uninstall", "--claude")
    assert all(link.is_symlink() for link in by_hand) and (ox / "AGENTS.md").is_file() and (ox / "prompts/gone.md").is_file()
    assert not any(os.path.lexists(p) for p in (cl / "commands/kept.md", cl / "skills/beta", home / ".codex/AGENTS.md", ox / "prompts/kept.md"))

    # A manifest older than the record proves nothing: a dropped file and --uninstall leave every harness entry, and say so
    _, src, home, ah = harness_case("own-legacy")
    bs(src, home, ah, "--no-wiki", "--with", "claude")
    entries = [home / rel for rel in wired(ah, home)]
    mf = manifest(ah); del mf["wired"]; (ah / ".occams-agentic/manifest.json").write_text(json.dumps(mf))
    drop(src)
    out = bs(src, home, ah, "--no-wiki")
    assert "NOTICE" not in out and "PRUNE: prompts/gone.md" in out and "PRUNE: harness" not in out, out
    assert manifest(ah)["wired"] == {} and all(os.path.lexists(p) for p in entries) and f"KEEP: harness link {home}/.claude/commands/gone.md (" in out
    out = bs(src, home, ah, "--uninstall")
    assert "removed harness" not in out and all(os.path.lexists(p) for p in entries) and f"KEEP: harness link {home}/.codex/AGENTS.md (" in out

    # The record survives runs that do not touch the harness, and lapses for an entry somebody removed or replaced in between
    _, src, home, ah = harness_case("own-lapse", ("gone", "kept", "relinked", "retyped"))
    bs(src, home, ah, "--no-wiki", "--with", "claude")
    cmds = home / ".claude/commands"
    (cmds / "relinked.md").unlink()
    (cmds / "retyped.md").unlink(); (cmds / "retyped.md").write_text(prompt("retyped"))  # a regular file now, though identical
    bs(src, home, ah, "--no-wiki", "--no-harness"); bs(src, home, ah, "--no-wiki")
    assert ".claude/commands/gone.md" in wired(ah, home) and not {".claude/commands/relinked.md", ".claude/commands/retyped.md"} & set(wired(ah, home))
    os.symlink(ah / "prompts/relinked.md", cmds / "relinked.md")
    drop(src); (src / "prompts/relinked.md").unlink(); (src / "prompts/retyped.md").unlink()
    bs(src, home, ah, "--no-wiki")
    assert not os.path.lexists(cmds / "gone.md") and (cmds / "relinked.md").is_symlink() and (cmds / "retyped.md").read_text() == prompt("retyped")

    # A link somebody made in place of bootstrap's is theirs, also when it leads to the same file: relative, or by another way
    for update_first in (True, False):
        _, src, home, ah = harness_case(f"own-text-{update_first}", ("gone", "kept", "chained"))
        bs(src, home, ah, "--no-wiki", "--with", "claude")
        os.symlink(ah, home / "alias"); os.symlink(ah / "prompts/chained.md", home / "note.md"); os.symlink("note.md", home / "note2.md")
        theirs = {home / ".claude/commands/gone.md": "../../.agents/prompts/gone.md", home / ".claude/skills/alpha": "../../.agents/skills/alpha",
                  home / ".claude/commands/kept.md": str(home / "alias/prompts/kept.md"),
                  home / ".claude/commands/chained.md": str(home / "note2.md"), home / ".claude/skills/beta": f"{ah}/skills/beta/", home / ".codex/AGENTS.md": "../.agents/AGENTS.md"}
        for link, text in theirs.items(): link.unlink(); os.symlink(text, link)
        kept_line = lambda link: f"KEEP: harness link {link} (no record"
        if update_first:
            assert "WARN" not in bs(src, home, ah, "--no-wiki", "--with", "claude", "--dry-run")  # each still counts as wired
            drop(src); (src / "prompts/chained.md").unlink()
            plan, out = bs(src, home, ah, "--no-wiki", "--dry-run"), bs(src, home, ah, "--no-wiki")
            assert "PRUNE: harness link" not in out and removal_plan(plan) == removal_plan(out)
            assert {link for link in theirs if kept_line(link) in out} == {home / ".claude" / rel for rel in ("commands/gone.md", "commands/chained.md", "skills/alpha")}, out
        plan, out = bs(src, home, ah, "--uninstall", "--dry-run"), bs(src, home, ah, "--uninstall")
        left = {link for link in theirs if not update_first or link.name in ("kept.md", "beta", "AGENTS.md")}
        assert all({link for link in theirs if kept_line(link) in text} == left for text in (plan, out)), out
        assert {link: os.readlink(link) for link in theirs} == theirs and not os.path.lexists(home / ".claude/CLAUDE.md")
    os.symlink("loop.md", home / "loop.md"); (home / ".codex/AGENTS.md").unlink(); os.symlink(home / "loop.md", home / ".codex/AGENTS.md")
    assert "existing symlink — skipped" in bs(src, home, ah, "--no-wiki")  # a link that leads nowhere is no reason to hang

    ok("bootstrap harness ownership: manual, relinked, and pre-existing entries kept, legacy record, lapsed entries")


def test_harness_record() -> None:
    """The record is validated, survives unreadable harnesses, and gives the same plan to a dry run and a real one."""
    # A record is a list of paths to delete, so one that bootstrap could not have written voids the manifest: nothing is pruned,
    # --uninstall refuses, and links made by hand stay, whichever way the record names them
    _, src, home, ah = harness_case("own-hostile")
    bs(src, home, ah, "--no-wiki")
    good, mp, base = manifest(ah), ah / ".occams-agentic/manifest.json", os.path.realpath(home)
    hand = {home / "outside": ah / "AGENTS.md", home / ".claude/skills/up": f"{ah}/skills/..", home / ".claude/commands/dot": f"{ah}/prompts/.", home / ".claude/skills/alpha": ah / "skills/alpha"}
    for link, aim in hand.items(): os.symlink(aim, link)
    os.symlink(ah / "prompts/gone.md", home / ".claude/gone.md"); os.symlink(ah / "skills/alpha", home / "alpha")
    manual = [home / "manual.txt", home / "Documents/my notes/manual.txt", home / ".octet/my copy.md"]  # identical to the managed file, and not bootstrap's
    for path in manual: path.parent.mkdir(parents=True, exist_ok=True); shutil.copy2(src / "AGENTS.md", path)
    drop(src)
    codex, cmds, skills = f"{base}/.codex/AGENTS.md", f"{base}/.claude/commands", f"{base}/.claude/skills"
    for bad in ({f"{base}/.codex/../outside": "link:AGENTS.md"}, {"outside": "link:AGENTS.md"}, {".codex/AGENTS.md": "link:AGENTS.md"}, {f"/{codex}": "link:AGENTS.md"},
                {codex.replace("/.codex", "//.codex"): "link:AGENTS.md"}, {f"{base}/./.codex/AGENTS.md": "link:AGENTS.md"}, {f"{codex}/": "link:AGENTS.md"}, {f"{codex}\n": "link:AGENTS.md"},
                {f"{codex}\x7f": "link:AGENTS.md"}, {"": "link:AGENTS.md"}, {f"{skills}/up": "link:skills/.."}, {f"{cmds}/dot": "link:prompts/."}, {f"{skills}/..": "link:skills/.."},
                {f"{skills}/alpha": "copy:skills/alpha"}, {f"{skills}/alpha": "link:skills/alpha/"}, {f"{skills}/alpha": "link:skills//alpha"}, {f"{skills}/deep.md": "link:skills/alpha/nested/deep.md"},
                {f"{skills}/alpha": "link:skills/beta"}, {f"{skills}/a\tb": "link:skills/a\tb"}, {f"{cmds}/gone.md": "link:prompts/kept.md"}, {f"{cmds}/x": "link:prompts/x"}, {f"{cmds}/é.md": "link:prompts/é.md"},
                {codex: "AGENTS.md"}, {codex: "link:"}, {codex: "move:AGENTS.md"}, {codex: "link:wiki/index.md"}, {codex: "link:scripts/tool-a.sh"}, {codex: "link:AGENTS.md\n"}, {codex: None}, {codex: ["link"]},
                {f"{base}/manual.txt": "copy:AGENTS.md"}, {f"{base}/outside": "link:AGENTS.md"}, {f"{base}/Documents/my notes/manual.txt": "copy:AGENTS.md"}, {f"{base}/.octet/my copy.md": "copy:AGENTS.md"},
                {f"{base}/.claude/gone.md": "link:prompts/gone.md"}, {f"{base}/gone.md": "link:prompts/gone.md"}, {f"{base}/alpha": "link:skills/alpha"}, {base: "link:AGENTS.md"},
                {f"{base}/.codex/\ud800.md": "link:AGENTS.md"}, {f"{base}/\ud800/x.md": "link:AGENTS.md"}, {"/\ud800/.codex/AGENTS.md": "link:AGENTS.md"}, {codex: "link:prompts/\ud800.md"},
                [codex], "x", None):
        mp.write_text(json.dumps({**good, "wired": bad}))
        assert "manifest is corrupt" in bs(src, home, ah, "--uninstall", expect_ok=False), bad
        out = bs(src, home, ah, "--no-wiki")
        assert "nothing will be pruned" in out and "PRUNE:" not in out and all(link.is_symlink() for link in (*hand, home / ".codex/AGENTS.md")), (bad, out)
        assert "Traceback" not in out and all(path.is_file() for path in manual) and os.path.lexists(home / "alpha") and os.path.lexists(home / ".claude/gone.md"), bad
    # A well-formed path that is not below this home is somebody else's: left alone, and no reason to distrust the rest
    os.symlink(ah / "AGENTS.md", TMP / "elsewhere.md")
    mp.write_text(json.dumps({**good, "wired": {**good["wired"], os.path.realpath(TMP) + "/elsewhere.md": "link:AGENTS.md"}}))
    out = bs(src, home, ah, "--uninstall")
    assert (TMP / "elsewhere.md").is_symlink() and not os.path.lexists(home / ".codex/AGENTS.md") and all(link.is_symlink() for link in hand), out
    # What bootstrap writes itself always passes, a home directory in any script included
    case, src, _, _ = harness_case("own-script", dirs=())
    home, ah = case / "Мој дом", case / "Мој дом/.agents"; (home / ".codex").mkdir(parents=True)
    bs(src, home, ah, "--no-wiki")
    assert "NOTICE" not in bs(src, home, ah, "--no-wiki") and wired(ah, home) == {".codex/AGENTS.md": "link:AGENTS.md"}
    assert "removed harness link" in bs(src, home, ah, "--uninstall")
    home, ah = case / "bell\x07", case / "bell\x07/.agents"; (home / ".codex").mkdir(parents=True)  # a path the record cannot hold is left out of it
    bs(src, home, ah, "--no-wiki")
    assert "NOTICE" not in bs(src, home, ah, "--no-wiki") and manifest(ah)["wired"] == {} and "KEEP: harness link" in bs(src, home, ah, "--uninstall")

    # --no-harness looks at nothing in the harnesses, so what it may not read cannot stop it, and the record is carried over;
    # otherwise a file or directory that cannot be read or written costs a warning and its own entry, nothing else
    if os.geteuid() != 0:  # root reads everything
        for i, (blocked, recorded, kept) in enumerate((  # what cannot be read, with a record or without, and the entries reported for it
                ("AGENTS.md", True, ["copy AGENTS.md"]), ("prompts/kept.md", True, ["copy prompts/kept.md"]), ("prompts", True, ["copy prompts/gone.md", "copy prompts/kept.md"]),
                (".", True, ["copy AGENTS.md", "copy prompts/gone.md", "copy prompts/kept.md"]),
                ("AGENTS.md", False, ["copy AGENTS.md", "copy prompts/gone.md", "copy prompts/kept.md"]), ("prompts", False, ["copy AGENTS.md", "directory prompts"]), (".", False, ["directory ."]))):
            _, src, home, ah = harness_case(f"own-unreadable-{i}", dirs=(".octet/prompts", ".codex", ".pi/agent"))
            bs(src, home, ah, "--no-wiki")
            record, octet = wired(ah, home), home / ".octet"
            path, old_mode = octet / blocked, stat.S_IMODE(os.stat(octet / blocked).st_mode)
            (home / ".codex/AGENTS.md").unlink()
            if not recorded: mf = manifest(ah); del mf["wired"]; (ah / ".occams-agentic/manifest.json").write_text(json.dumps(mf))
            os.chmod(path, 0o000)
            try:
                for args in (["--no-harness"], ["--no-harness", "--dry-run"], ["--no-harness", "--uninstall", "--dry-run"]):
                    if recorded: assert "WARN" not in bs(src, home, ah, "--no-wiki", *args) and wired(ah, home) == record, (blocked, args)
                out = bs(src, home, ah, "--no-wiki", "--dry-run")
                assert "Traceback" not in out and "WARN: " in out and f"LINK: Codex ({home}/.codex/AGENTS.md" in out, (blocked, out)
                # --uninstall names what it could not check, and why, in a dry run and for real, and does the rest
                for args in (["--dry-run"], []):
                    out = bs(src, home, ah, "--uninstall", *args)
                    lines = [ln for ln in out.splitlines() if ln.startswith("KEEP: ") and f" {octet}" in ln]
                    names = [(kind, octet if name == "." else octet / name) for kind, name in (entry.split(" ", 1) for entry in kept)]
                    assert [ln.split(" (")[0] for ln in lines] == [f"KEEP: harness {kind} {dest}" for kind, dest in names], (blocked, recorded, out)
                    unread = [dest for _, dest in names if dest == path or path in dest.parents]
                    assert unread and all(f"WARN: {dest} cannot be read: Permission denied — left in place" in out for dest in unread) and out.count("WARN: ") == len(unread), (blocked, out)
                    assert sum("cannot be read: Permission denied" in ln for ln in lines) == len(unread) and "Traceback" not in out and str(home / ".pi/agent/AGENTS.md") in out, out
                assert os.path.lexists(home / ".pi/agent/AGENTS.md") != recorded and not (ah / "AGENTS.md").exists()
            finally: os.chmod(path, old_mode)
            assert all((octet / rel).is_file() == (not recorded or f"copy {rel}" in kept) for rel in ("AGENTS.md", "prompts/gone.md", "prompts/kept.md")), blocked
        # A dropped prompt whose copy cannot be read is reported by the update as well
        _, src, home, ah = harness_case("own-unreadable", dirs=(".octet/prompts", ".codex", ".pi/agent"))
        bs(src, home, ah, "--no-wiki")
        octet = home / ".octet"; drop(src); os.chmod(octet / "prompts/gone.md", 0o000); (home / ".codex/AGENTS.md").unlink()
        plan, out = bs(src, home, ah, "--no-wiki", "--dry-run"), bs(src, home, ah, "--no-wiki")
        assert removal_plan(plan) == removal_plan(out) and f"KEEP: harness copy {octet}/prompts/gone.md (cannot be read" in out and f"PRUNE: harness link {home}/.pi/agent/prompts/gone.md" in out, out
        (home / ".codex/AGENTS.md").unlink()
        os.chmod(octet / "AGENTS.md", 0o000)
        out = bs(src, home, ah, "--no-wiki", "--force")  # nothing is replaced that cannot be backed up
        os.chmod(octet / "AGENTS.md", 0o644)
        assert "the rest of this harness is skipped" in out and (home / ".codex/AGENTS.md").is_symlink() and (octet / "AGENTS.md").read_text() == (src / "AGENTS.md").read_text(), out
        _, src, home, ah = harness_case("own-unwritable", dirs=(".pi/agent",))
        bs(src, home, ah, "--no-wiki"); drop(src)
        pdir = home / ".pi/agent/prompts"; os.chmod(pdir, 0o555)
        out = bs(src, home, ah, "--no-wiki"); os.chmod(pdir, 0o755)
        assert f"WARN: could not remove {pdir}/gone.md" in out and not (ah / "prompts/gone.md").exists() and ".pi/agent/prompts/gone.md" in wired(ah, home), out
        assert f"removed harness link {pdir}/gone.md" in bs(src, home, ah, "--uninstall")

    # A dry run foresees every removal, also when a managed file was replaced with a symlink before it was dropped
    case, src, home, ah = harness_case("own-parity", ("gone", "kept", "edited"), (".claude", ".octet", ".pi/agent"))
    (src / "skills/beta/sub").mkdir(); (src / "skills/beta/sub/x.md").write_text("x\n")
    bs(src, home, ah, "--no-wiki", "--with", "claude")
    (case / "mine.md").write_text("mine\n")
    for p in ("gone", "kept"): (ah / f"prompts/{p}.md").unlink(); os.symlink(case / "mine.md", ah / f"prompts/{p}.md")
    with (ah / "prompts/edited.md").open("a") as fh: fh.write("edit\n")
    (ah / "skills/beta/sub/stray.txt").write_text("stray\n")
    drop(src); (src / "prompts/edited.md").unlink(); shutil.rmtree(src / "skills/beta/sub")
    before = snapshot(home)
    plan = bs(src, home, ah, "--no-wiki", "--dry-run")
    assert snapshot(home) == before
    links = {p for p in home.rglob("*") if p.is_symlink() and ah not in p.parents}
    out = bs(src, home, ah, "--no-wiki")
    assert removal_plan(plan) == removal_plan(out), "\n".join([*removal_plan(plan), "--- real:", *removal_plan(out)])
    assert "PRUNE: prompts/gone.md (symlink; link removed, target untouched)" in plan and "  rmdir: skills/alpha/nested/ (empty)" in plan and "WARN: retained skills/beta/sub/" in plan
    went = {p for p in links if not os.path.lexists(p)}
    assert went == {home / rel for rel in (".claude/commands/gone.md", ".claude/commands/edited.md", ".claude/skills/alpha", ".pi/agent/prompts/gone.md", ".pi/agent/prompts/edited.md")}
    assert all(f"PRUNE: harness link {p}" in plan for p in went) and (case / "mine.md").read_text() == "mine\n"

    # Two registry entries that share a directory: each entry in it is planned, and removed, once
    for legacy in (False, True):
        _, src, home, ah = harness_case(f"own-shared-{legacy}", dirs=(".shared",)); ah.mkdir()
        entry = {"dir": ".shared", "instructions": "RULES.md", "prompts": "cmds", "skills": "skills"}
        (ah / "harnesses.json").write_text(json.dumps({"one": entry, "two": entry}))
        bs(src, home, ah, "--no-wiki")
        if legacy: mf = manifest(ah); del mf["wired"]; (ah / ".occams-agentic/manifest.json").write_text(json.dumps(mf))
        drop(src)
        plan = bs(src, home, ah, "--no-wiki", "--dry-run")
        out = bs(src, home, ah, "--no-wiki")
        verb = "KEEP" if legacy else "PRUNE"
        assert removal_plan(plan) == removal_plan(out) and all(out.count(f"{verb}: harness link {home}/.shared/{rel}") == 1 for rel in ("cmds/gone.md", "skills/alpha")), out
        assert os.path.lexists(home / ".shared/skills/alpha") == legacy
        plan = bs(src, home, ah, "--uninstall", "--dry-run")
        assert all(plan.count(f"{home}/.shared/{rel}") == 1 for rel in ("RULES.md", "cmds/kept.md", "skills/beta")), plan
        assert "WARNING" not in bs(src, home, ah, "--uninstall") and os.path.lexists(home / ".shared/RULES.md") == legacy
    ok("bootstrap harness record: hostile entries, any home directory, unreadable and unwritable harnesses, dry run equals real run, shared directories")


def test_symlinked_home() -> None:
    """A symlinked ~/.agents would let bootstrap and project-init.py write wherever it leads, such as into ~/.claude."""
    pi = [sys.executable, "-B", str(REPO / "scripts/project-init.py"), "--project-path"]
    case, src, home, ah = new_case("symlinked-home")
    cl, proj = home / ".claude", case / "proj"; proj.mkdir()
    (cl / "skills/alpha").mkdir(parents=True); (cl / "skills/alpha/SKILL.md").write_text("theirs\n"); (cl / "AGENTS.md").write_text("theirs\n")
    os.symlink(cl, ah)
    os.symlink(cl, home / "via"); os.symlink(cl / "skills", home / "via-skills")
    os.symlink(home, TMP / "alias-home"); os.symlink(cl, TMP / "custom-link")
    before = snapshot(case)
    for where in (ah, f"{ah}/", "~/.agents", home / "via/agents", home / "via-skills/../agents", f"/{home}/via/agents", f"/{ah}", f"//{home}/via/agents", f"{home}/./via//agents/",
                  f"{home}/gone/../via/agents", f"{case}/../{case.name}/{home.name}/via/agents", TMP / "alias-home/via/agents", TMP / "alias-home/.agents", TMP / "custom-link", f"/{TMP}/custom-link"):
        for args in ([], ["--dry-run"], ["--force", "--claude"], ["--uninstall"]):
            out = bs(src, home, where, *args, expect_ok=False)
            assert "is a symlink or is reached through one" in out and "Traceback" not in out, (where, args, out)
        r = run(pi + [str(proj)], env=clean_env(HOME=str(home), AGENTS_HOME=str(where)))
        assert r.returncode != 0 and "is a symlink or is reached through one" in r.stderr, (where, r.stderr)
    for spelt in (home, f"/{home}", f"{home}/", f"{home}/../{home.name}", TMP / "alias-home"):  # and however $HOME is spelt
        for where in (None, str(home / "via/agents")):
            env = clean_env(HOME=str(spelt), AGENTS_HOME=where)
            for cmd in (["bash", str(src / "bin/bootstrap.sh")], pi + [str(proj)]):
                r = run(cmd, env=env)
                assert r.returncode != 0 and "is a symlink" in r.stderr and snapshot(case) == before, (spelt, where, cmd, r.stderr)
    ah.unlink(); os.symlink(case / "nowhere", ah)
    assert "is a symlink" in bs(src, home, ah, expect_ok=False) and not (case / "nowhere").exists()
    # Links above the home directory or a custom location belong to the system (/var on macOS, /home elsewhere): not refused
    ah.unlink(); (home / ".codex").mkdir()
    os.symlink(case, TMP / "alias")
    via = TMP / "alias/home"
    bs(src, via, via / ".agents", "--no-wiki"); bs(src, via, ah, "--no-wiki"); bs(src, home, TMP / "alias/custom", "--no-wiki")
    assert os.path.realpath(home / ".codex/AGENTS.md") == str(ah / "AGENTS.md") and (case / "custom/AGENTS.md").is_file()
    assert run(pi + [str(proj), "--no-local"], env=clean_env(HOME=str(via), AGENTS_HOME=None)).returncode == 0 and (ah / "wiki/projects/proj.md").is_file()
    assert "SKIP: Codex" in bs(src, f"/{home}", f"/{home}/./.agents/", "--no-wiki") and wired(ah, home) == {".codex/AGENTS.md": "link:AGENTS.md"}  # one record, however $HOME is spelt
    assert "removed harness link" in bs(src, via, via / ".agents", "--uninstall") and not os.path.lexists(home / ".codex/AGENTS.md")
    # Inside the vault too: a symlinked wiki, projects directory, or page is refused before anything is read or written
    ext = case / "ext"; (ext / "projects").mkdir(parents=True); (ext / "projects/proj.md").write_text(f"- Path: `{proj}`\n")
    env = clean_env(HOME=str(home), AGENTS_HOME=str(ah))
    for link, aim in ((ah / "wiki", ext), (ah / "wiki/projects", ext / "projects"), (ah / "wiki/projects/proj.md", ext / "projects/proj.md")):
        shutil.rmtree(ah / "wiki", ignore_errors=True); link.parent.mkdir(parents=True, exist_ok=True); os.symlink(aim, link)
        before = snapshot(case)
        r = run(pi + [str(proj)], env=env)
        assert r.returncode != 0 and str(link) in r.stderr and "symlink" in r.stderr and snapshot(case) == before, (link, r.stderr)
        link.unlink()
    ok("symlinked roots: ~/.agents, a link below $HOME, the wiki, projects/, or a page is refused with nothing written; links above them are fine")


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
    # --name escaping & control-char rejection
    qproj = case / "quoted-app"; qproj.mkdir()
    assert run(pi + ["--project-path", str(qproj), "--name", 'Quoted "App"', "--no-local", "--quiet"], env=env).returncode == 0
    assert 'summary: "Working memory for Quoted \\"App\\""' in (ah / "wiki/projects/quoted-app.md").read_text()
    assert run(pi + ["--project-path", str(qproj), "--name", "Bad\nName", "--no-local"], env=env).returncode != 0
    assert run(pi + ["--project-path", str(qproj), "--name", "   ", "--no-local"], env=env).returncode != 0
    # A page belongs to one project: a second one of the same name is refused before anything is written, and --name gives it
    # its own page
    twin = case / "elsewhere/my-app"; twin.mkdir(parents=True)
    r_twin = run(pi + ["--project-path", str(twin)], env=env)
    assert r_twin.returncode != 0 and str(proj) in r_twin.stderr and "--name" in r_twin.stderr and list(twin.iterdir()) == []
    assert run(pi + ["--project-path", str(twin), "--name", "My App Two", "--quiet"], env=env).returncode == 0
    assert "projects/my-app-two.md" in (twin / "AGENTS.md").read_text() and f"- Path: `{twin}`" in (ah / "wiki/projects/my-app-two.md").read_text()
    # That holds when the recorded project is gone, moved or on another machine: only its owner can tell, by correcting the
    # Path line, however it is written
    moved = case / "moved/quoted-app"; moved.mkdir(parents=True); shutil.rmtree(qproj)
    qpage = ah / "wiki/projects/quoted-app.md"
    for line in (f"- Path: `{qproj}`", f"- **Path:** `{qproj}`", f"- Path: {qproj}", f"- Path: `{qproj}` (main checkout)", f"- Path: `{moved}`x`"):
        qpage.write_text(re.sub(r"^- .*Path.*$", lambda _: line, qpage.read_text(), count=1, flags=re.M))
        before = snapshot(case)
        r = run(pi + ["--project-path", str(moved)], env=env)
        assert r.returncode != 0 and "--name" in r.stderr and "Path line" in r.stderr and "Traceback" not in r.stderr and snapshot(case) == before, (line, r.stderr)
    for line in (f"- Path: {moved}", f"- Path: `{moved}` (main checkout)", f"- Path: `{moved}`"):
        qpage.write_text(re.sub(r"^- .*Path.*$", lambda _: line, qpage.read_text(), count=1, flags=re.M))
        assert run(pi + ["--project-path", str(moved), "--no-local", "--quiet"], env=env).returncode == 0, line
    # A page that does not say whose it is belongs to nobody who asks: refused as well, until its Path line names the project
    vague = case / "vague-app"; vague.mkdir()
    vpage = ah / "wiki/projects/vague-app.md"
    for body in ("", "# Vague\n\nNotes.\n", "# Vague\n\n- Path:\n- Purpose: x\n", "# Vague\n\n- Path: ``\n", "# Vague\n\n- Path: [fill in]\n", "# Vague\n\n- Pathology: `x`\n",
                 *(f"# Vague\n\n- Path:\n\n{fence}\n- Path: `{vague}`\n{end}\n" for fence, end in (("```markdown", "```"), ("~~~", "~~~"), ("````", "```\n````"), ("  ```", "  ```"), ("```", "")))):
        vpage.write_text(body)
        before = snapshot(case)
        for extra in ([], ["--no-local"]):
            r = run(pi + ["--project-path", str(vague), *extra], env=env)
            assert r.returncode != 0 and "--name" in r.stderr and f"- Path: `{vague}`" in r.stderr and "Traceback" not in r.stderr and snapshot(case) == before, (body, r.stderr)
    vpage.write_text(f"# Vague\n\n```\n- Path: `{proj}`\n```\n\n- Path: `{vague}`\n")  # and an example does not hide the line that counts
    assert run(pi + ["--project-path", str(vague), "--no-local", "--quiet"], env=env).returncode == 0 and "[[vague-app]]" in (ah / "wiki/index.md").read_text()
    vpage.write_text((ah / "wiki/projects/my-app.md").read_text().replace(str(proj), str(vague)))
    # A path that a one-line Markdown entry cannot hold is refused before anything is written
    odd = [case / name for name in ("back`tick", "new\nline", "bell\x07", "next\u0085line", "line\u2028sep")]
    with contextlib.suppress(OSError): os.mkdir(os.fsencode(case) + b"/latin-\xe9"); odd.append(Path(os.fsdecode(os.fsencode(case) + b"/latin-\xe9")))
    for p in odd: p.mkdir(exist_ok=True)
    before = snapshot(ah)
    for p in odd:
        for extra in ([], ["--no-local"], ["--name", "plain"]):
            r = subprocess.run([*pi, "--project-path", os.fsencode(p), *extra], env=env, capture_output=True, text=True, errors="replace")
            assert r.returncode != 0 and "cannot record this path" in r.stderr and "Traceback" not in r.stderr and not os.listdir(p), (p, extra, r.stderr)
    assert snapshot(ah) == before
    for p in odd: p.rmdir()
    # Names in any script keep their letters, so two of them never share a page
    for pname, slug in (("Мој пројекат", "мој-пројекат"), ("数据 工具", "数据-工具"), ("U\u0308berblick_2", "überblick-2")):
        (case / pname).mkdir()
        assert run(pi + ["--project-path", str(case / pname), "--no-local", "--quiet"], env=env).returncode == 0
        assert (ah / f"wiki/projects/{slug}.md").is_file() and f"[[{slug}]]" in (ah / "wiki/index.md").read_text(encoding="utf-8"), slug
    # A project that an earlier version filed under another name keeps that page: no second one, no second index line
    han = case / "数据"; han.mkdir()
    assert run(pi + ["--project-path", str(han), "--name", "project", "--quiet"], env=env).returncode == 0  # what "数据" used to collapse to
    before = snapshot(ah / "wiki"), (han / "AGENTS.md").read_text()
    for extra in ([], ["--name", "Data"]):
        r = run(pi + ["--project-path", str(han), *extra], env=env)
        assert r.returncode == 0 and "Nothing to change" in r.stdout and "(project)" in r.stdout, r.stdout + r.stderr
    assert (snapshot(ah / "wiki"), (han / "AGENTS.md").read_text()) == before and not (ah / "wiki/projects/数据.md").exists() and "projects/project.md" in before[1]
    shutil.rmtree(han / ".agents"); (han / "AGENTS.md").unlink()  # local files that are made again point to the page in use
    assert run(pi + ["--project-path", str(han), "--quiet"], env=env).returncode == 0 and "projects/project.md" in (han / "AGENTS.md").read_text()
    # A name that the vault already uses in another place would make its [[link]] ambiguous
    (ah / "wiki/concepts").mkdir(exist_ok=True)
    (ah / "wiki/concepts/Shared-Topic.md").write_text("---\ntype: concept\ncreated: 2026-01-01\nupdated: 2026-01-01\n---\n# T\n\n## Related\n- [[overview]]\n")
    with (ah / "wiki/index.md").open("a") as fh: fh.write("\n- [[Shared-Topic]] — t\n")
    lint_now = lambda: json.loads(run([sys.executable, "-B", str(REPO / "scripts/wiki-lint.py"), "--json"], env=env).stdout)["findings"]
    lint_before = lint_now()
    for taken, where in (("overview", "overview.md"), ("index", "index.md"), ("log", "log.md"), ("Agents", "AGENTS.md"), ("shared topic", "concepts/Shared-Topic.md")):
        clash = case / "clash" / taken; clash.mkdir(parents=True)
        before = snapshot(case)
        r = run(pi + ["--project-path", str(clash)], env=env)
        assert r.returncode != 0 and where in r.stderr and "--name" in r.stderr and snapshot(case) == before, (taken, r.stderr)
        assert run(pi + ["--project-path", str(clash), "--name", f"{taken} app", "--quiet"], env=env).returncode == 0, taken
    assert not [f for f in lint_now() if f not in lint_before], lint_now()
    bare = clean_env(HOME=str(home), AGENTS_HOME=str(case / "no-vault"))  # the root pages of a vault that has yet to be made count as well
    assert run(pi + ["--project-path", str(case / "clash/log"), "--no-local"], env=bare).returncode != 0 and not (case / "no-vault").exists()
    # What the tool writes follows the schema it installs: the log operation is a listed one, the page ends as pages must
    schema = (REPO / "wiki-template/AGENTS.md").read_text(encoding="utf-8")
    ops = set(re.findall(r"^## \[[^\]]*\] (\S+) \|", (ah / "wiki/log.md").read_text(encoding="utf-8"), re.M))
    assert ops and all(f"`{op}`" in schema for op in ops), ops
    for page in (ah / "wiki/projects/my-app.md", REPO / "wiki-template/sources/_template-source-summary.md"):
        assert re.findall(r"^## (.+)$", page.read_text(encoding="utf-8"), re.M)[-2:] == ["References", "Related"], page
    # update_index(): exact `## Projects` heading only (ignore `### Projects` / `## Projects Archive`) & preserve earlier `(none yet)`
    idx_case = case / "idx-case"; idx_ah = idx_case / ".agents"; idx_proj = idx_case / "idx-proj"; idx_proj.mkdir(parents=True)
    (idx_ah / "wiki").mkdir(parents=True)
    (idx_ah / "wiki/index.md").write_text("# Index\n\n## Overview\n(none yet)\n\n### Projects\n- note\n\n## Projects Archive\n- [[old]]\n\n## Projects\n(none yet)\n\n## Concepts\n- [[c]]\n")
    env_idx = clean_env(HOME=str(home), AGENTS_HOME=str(idx_ah))
    assert run(pi + ["--project-path", str(idx_proj), "--no-local", "--quiet"], env=env_idx).returncode == 0
    idx_txt = (idx_ah / "wiki/index.md").read_text()
    assert "## Overview\n(none yet)\n" in idx_txt and "## Projects\n- [[idx-proj]] — idx-proj\n\n## Concepts\n" in idx_txt
    assert "### Projects\n- note\n" in idx_txt and "## Projects Archive\n- [[old]]\n" in idx_txt
    # update_index(): ignore inline backtick code & fenced code blocks; recognize Markdown links without duplicating
    code_proj, fence_proj, mdlink_proj = case / "code-app", case / "fence-app", case / "link-app"
    for p in (code_proj, fence_proj, mdlink_proj): p.mkdir()
    (idx_ah / "wiki/index.md").write_text(
        "# Index\n\nExample: `[[code-app]]` and `[Link](projects/code-app.md)`.\n```\n- [[fence-app]]\n```\n\n"
        "## Projects\n- [Link App](projects/link-app.md) — already linked\n"
    )
    for p in (code_proj, fence_proj, mdlink_proj):
        assert run(pi + ["--project-path", str(p), "--no-local", "--quiet"], env=env_idx).returncode == 0
    idx_txt2 = (idx_ah / "wiki/index.md").read_text()
    assert "- [[code-app]] — code-app\n" in idx_txt2 and "- [[fence-app]] — fence-app\n" in idx_txt2
    assert "[[link-app]]" not in idx_txt2 and idx_txt2.count("link-app") == 1
    # Symlink / non-dir / dangling-symlink refusal with zero partial mutation to global wiki
    ext_dir = case / "ext-target"; ext_dir.mkdir(); dangling_tgt = case / "never-created.txt"
    for cname, setup in (
        ("sym-agents", lambda d: os.symlink(ext_dir, d / ".agents")),
        ("file-agents", lambda d: (d / ".agents").write_text("not a dir\n")),
        ("dangling-md", lambda d: os.symlink(dangling_tgt, d / "AGENTS.md")),
        ("sym-gi", lambda d: (run(["git", "-C", str(d), "init", "--quiet"]), os.symlink(dangling_tgt, d / ".gitignore"))),
    ):
        bp = case / cname; bp.mkdir(); setup(bp)
        assert run(pi + ["--project-path", str(bp)], env=env).returncode != 0, cname
        assert not (ah / f"wiki/projects/{cname}.md").exists() and not dangling_tgt.exists(), cname
    assert list(ext_dir.iterdir()) == []
    dangling_page = ah / "wiki/projects/dangling-page.md"
    os.symlink(dangling_tgt, dangling_page)
    dp_proj = case / "dangling-page"; dp_proj.mkdir()
    assert run(pi + ["--project-path", str(dp_proj), "--no-local"], env=env).returncode != 0 and not dangling_tgt.exists()
    dangling_page.unlink()
    ok("project-init.py: guards, legacy-frozen & git-tracked refusal, --dry-run, --no-local, dedup, escaping, one page per project (moved, renamed, or refused), unrecordable paths, taken names, names in any script, index regex, symlink refusal, wiki-lint 0/0")


def test_wiki_lint() -> None:
    wl, repo = TMP / "wl/wiki", TMP / "wl/proj"
    for d in ("concepts", "projects", "raw/articles"): (wl / d).mkdir(parents=True)
    repo.mkdir(parents=True); run(["git", "-C", str(repo), "init", "--quiet"])
    run(["git", "-C", str(repo), "-c", "user.name=T", "-c", "user.email=t@e", "commit", "--allow-empty", "-m", "i", "--quiet"],
        env=clean_env(GIT_AUTHOR_DATE="2026-06-15T12:00:00Z", GIT_COMMITTER_DATE="2026-06-15T12:00:00Z"))
    (wl / "raw/README.md").write_text("# Raw\n"); (wl / "raw/articles/raw-doc.md").write_text("# Doc\n")
    (wl / "raw/articles/comma, doc.md").write_text("# Comma Doc\n")
    (wl / "log.md").write_text("# Log\n"); (wl / "overview.md").write_text("# Overview\n")
    (wl / "index.md").write_text("# Index\n- [[overview]]\n- [[foo.v2]]\n- [[demo]]\n- [[raw/README]]\n- [[raw/articles/raw-doc]]\n- [[log]]\n")
    (wl / "concepts/foo.v2.md").write_text(
        "---\nsummary: \"C# ok\" # trailing comment\ntype: concept # note\ntags: [a, \"b, c\", 'd, ''e''']\nmeta:\n  type: bogus\nrelated:\n  - overview # item comment\nsources: [raw/articles/raw-doc.md, \"raw/articles/comma, doc.md\", \"Smith, Jane\", https://example.com/raw/x, notes] # src\n"
        "created: 2026-01-01 # c\nupdated: 2026-06-20 # u\n---\nSee [[overview]], [[raw/articles/raw-doc]], [[log]], `[[in]]`, `` ``` ``,\n"
        "```\n[[blk]]\n```\n````markdown\n```\n[[blk4]]\n```\n````\n~~~\n[[blktilde]]\n~~~\n"
    )
    (wl / "projects/demo.md").write_text(f"---\nsummary: d\ntype: project\ncreated: 2026-01-01\nupdated: 2026-06-20\n---\n- Path: `{repo}`\n## References\n")
    wl_cmd = [sys.executable, "-B", str(REPO / "scripts/wiki-lint.py")]
    clean = json.loads(run(wl_cmd + ["--wiki-dir", str(wl), "--json"]).stdout)
    assert clean["counts"]["error"] == 0 and clean["counts"]["warning"] == 0, clean
    # Quote-aware YAML inline array splitting preserves quoted commas intact
    wl_spec = importlib.util.spec_from_file_location("wiki_lint_mod", str(REPO / "scripts/wiki-lint.py"))
    wl_mod = importlib.util.module_from_spec(wl_spec)  # type: ignore[arg-type]
    sys.modules["wiki_lint_mod"] = wl_mod
    wl_spec.loader.exec_module(wl_mod)  # type: ignore[union-attr]
    fm_q = wl_mod.parse_frontmatter((wl / "concepts/foo.v2.md").read_text())
    assert fm_q["tags"] == ["a", "b, c", "d, 'e'"], fm_q["tags"]
    assert fm_q["sources"][1:3] == ["raw/articles/comma, doc.md", "Smith, Jane"], fm_q["sources"]
    (wl / "Clippings").mkdir(); (wl / "Untitled").mkdir(); (wl / "patterns").mkdir()
    (wl / "concepts/bad.md").write_text("---\nsummary: b\ntype: bogus\n---\nUse `` ``` `` then [[raw-doc]] [[nope]]\n```\n[[blk-after]]\n```\n")
    (wl / "concepts/empty-fm.md").write_text("---\n---\ntype: concept\ncreated: 2026-01-01\nupdated: 2026-06-20\n---\n[[overview]]\n")
    os.symlink(wl / "concepts/no-such-target.md", wl / "concepts/dangling.md")
    os.mkfifo(wl / "concepts/pipe.md")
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
                "frontmatter-date", "frontmatter-related", "broken-related-slug", "broken-source", "stale-project-page", "project-path", "non-regular-file"):
        assert req in cats, f"missing {req} in {cats}"
    assert "[[raw-doc]]" in msgs and "[[nope]]" in msgs and "Clippings/" in msgs
    assert all(tok not in msgs for tok in ("[[in]]", "[[blk]]", "[[blk4]]", "[[blktilde]]", "[[blk-after]]"))
    assert any("empty-fm.md" in f["message"] for f in findings if f["category"] == "frontmatter")
    assert any("concepts/dangling.md" in f["message"] for f in findings if f["category"] == "non-regular-file")
    assert any("concepts/pipe.md" in f["message"] for f in findings if f["category"] == "non-regular-file")
    assert any("raw/missing.md" in f["message"] for f in findings if f["category"] == "broken-source")
    assert not any("example.com" in f["message"] for f in findings if f["category"] == "broken-source")
    assert any("[[dup]]" in f["message"] for f in findings if f["category"] == "ambiguous-link")
    assert not any("[[patterns/dup]]" in f["message"] for f in findings if f["category"] == "ambiguous-link")
    r_err = run(wl_cmd + ["--wiki-dir", str(TMP / "no-wiki"), "--json"])
    assert r_err.returncode == 1 and "Missing index file" in r_err.stdout
    ok("wiki-lint.py: dotted slugs, raw isolation, code-strip, all 13 warning checks, missing index error")

SKILLS = REPO / "skills"
MEDIA_PY = SKILLS / "video-analysis/scripts/media.py"
TRANSCRIBE = SKILLS / "audio-analysis/scripts/transcribe"
SUBS_PY = SKILLS / "translate-media/scripts/subs.py"
MEDIA_SKILLS = ("audio-analysis", "video-analysis", "take-notes", "translate-media")
MP = [sys.executable, "-B", str(MEDIA_PY)]
SP = [sys.executable, "-B", str(SUBS_PY)]


def score_lines(duration: float, cuts: dict[float, float] | None = None, base: float = 0.0) -> str:
    """What ffmpeg's metadata=print emits at 2 fps: `base` on every frame, the given score at each cut time."""
    cuts = cuts or {}
    return "".join(f"frame:{i} pts:{i} pts_time:{i / 2:g}\nlavfi.scene_score={cuts.get(i / 2, base):.6f}\n" for i in range(int(duration * 2)))


def mock_media_bin(d: Path, duration: float, scores: str = "", fail_ss: str = "") -> Path:
    """Mock ffprobe + ffmpeg: probes report `duration`, the scoring pass prints `scores`, frame grabs write a JPEG
    (failing at `-ss <fail_ss>`, or always for "all"), anything else writes its last argument. Calls land in ffmpeg.log."""
    d.mkdir(parents=True, exist_ok=True)
    (d / "scores.txt").write_text(scores)
    write_exec(d / "ffprobe", f"#!/usr/bin/env bash\necho '{{\"format\":{{\"duration\":\"{duration}\"}},\"streams\":[{{\"codec_type\":\"video\",\"width\":1280,\"height\":720}}]}}'\n")
    write_exec(d / "ffmpeg", f'''#!/usr/bin/env bash
args="$*"; printf '%s\\n' "$args" >> "{d}/ffmpeg.log"
case "$args" in
  *"-encoders"*) echo libx264 ;;
  *"-frames:v"*)
    [[ "{fail_ss}" == "all" || ( -n "{fail_ss}" && "$args" == *"-ss {fail_ss} "* ) ]] && exit 1
    printf '\\xff\\xd8\\xff\\xd9' > "${{@: -1}}" ;;
  *"gte(scene"*) cat "{d}/scores.txt" ;;
  *) printf 'mockdata' > "${{@: -1}}" ;;
esac
''')
    return d


def with_bin(b: Path, **extra: str | None) -> dict[str, str]:
    return clean_env(PATH=f"{b}:{os.environ['PATH']}", **extra)


def load_media_module():
    spec = importlib.util.spec_from_file_location("media_tool", str(MEDIA_PY))
    mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)  # type: ignore[union-attr]
    return mod


class ApiServer:
    """Loopback OpenAI-compatible endpoint: records each request's Authorization header and JSON body."""

    def __enter__(self) -> "ApiServer":
        self.auth, self.bodies = [], []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                outer.auth.append(self.headers.get("Authorization"))
                try: outer.bodies.append(json.loads(raw.decode("utf-8")))
                except Exception: outer.bodies.append({})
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

        self.srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *exc) -> None:
        self.srv.shutdown(); self.srv.server_close()

    def base(self, route: str = "ok") -> str:
        return f"http://127.0.0.1:{self.port}/{route}/v1"


def test_media_probe() -> None:
    for sub in ([], ["probe"], ["scenes"], ["clip"], ["fuse"], ["mux"], ["check"], ["analyze"]):
        assert run(MP + sub + ["--help"]).returncode == 0
    d = TMP / "probe"; vault = d / "my-vault"; (vault / ".obsidian").mkdir(parents=True)
    lec = vault / "Courses/lec.mp4"; lec.parent.mkdir(); lec.write_bytes(b"0" * 2048)
    for side in ("lec.srt", "lec.en.vtt", "lecture2.srt", "lec.txt"): (lec.parent / side).write_text("x")
    b = d / "bin"
    write_exec(b / "ffprobe", '#!/usr/bin/env bash\ncase "${@: -1}" in\n'
               '*lec.mp4) echo \'{"format":{"duration":"125.4","size":"2097152"},"streams":[{"codec_type":"video","width":1280,"height":720,"disposition":{"attached_pic":0}},{"codec_type":"audio"},{"codec_type":"subtitle","codec_name":"subrip","tags":{"language":"eng"}}]}\' ;;\n'
               '*pod.mp3) echo \'{"format":{"duration":"60.0","size":"1048576"},"streams":[{"codec_type":"video","width":500,"height":500,"disposition":{"attached_pic":1}},{"codec_type":"audio"}]}\' ;;\n'
               '*silent.mp4) echo \'{"format":{"duration":"3725.0","size":"524288"},"streams":[{"codec_type":"video","width":1920,"height":1080,"disposition":{"attached_pic":0}}]}\' ;;\n'
               '*na.mp4) echo \'{"format":{"duration":"15.0","size":"N/A"},"streams":[{"codec_type":"video","width":640,"height":480}]}\' ;;\n'
               '*nodur.mp4) echo \'{"format":{"duration":"N/A"},"streams":[]}\' ;;\n'
               '*hevc.mp4) echo \'{"format":{"duration":"10.0","size":"1024"},"streams":[{"codec_type":"video","codec_name":"hevc","width":640,"height":480}]}\' ;;\n'
               '*) echo "moov atom not found" >&2; exit 1 ;;\nesac\n')
    write_exec(b / "ffmpeg", f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "{d}/ffmpeg.log"\nprintf "\\xff\\xd8\\xff\\xd9" > "${{@: -1}}"\n')
    env = with_bin(b)
    pr = run(MP + ["probe", str(lec), "--frames", "2", "--out", str(d / "samples")], env=env, cwd=d)
    assert pr.returncode == 0, pr.stderr
    pd = json.loads(pr.stdout)
    assert pd["path"] == str(lec.resolve()) and pd["duration_seconds"] == 125.4 and pd["duration"] == "02:05" and pd["size_mb"] == 2.0
    assert pd["has_video"] is True and pd["has_audio"] is True and pd["resolution"] == "1280x720"
    assert pd["obsidian_vault"] == str(vault.resolve())
    assert pd["subtitles"] == {"sidecar": [str(lec.parent / "lec.en.vtt"), str(lec.parent / "lec.srt")], "embedded": ["eng:subrip"]}
    assert [f["time"] for f in pd["sample_frames"]] == ["00:31", "01:34"] and all(Path(f["path"]).is_file() for f in pd["sample_frames"])
    assert "scale=-2:'min(720,ih)'" in (d / "ffmpeg.log").read_text()
    # MP3 cover art is not video; no vault outside one; hours render as H:MM:SS; unknown size falls back to stat
    pod = d / "pod.mp3"; pod.write_bytes(b"0" * 1024)
    pd2 = json.loads(run(MP + ["probe", str(pod)], env=env, cwd=d).stdout)
    assert pd2["has_video"] is False and pd2["has_audio"] is True and pd2["resolution"] is None
    assert pd2["obsidian_vault"] is None and pd2["sample_frames"] == [] and pd2["subtitles"] == {"sidecar": [], "embedded": []}
    sil = d / "silent.mp4"; sil.write_bytes(b"0" * 1024)
    pd3 = json.loads(run(MP + ["probe", str(sil)], env=env, cwd=d).stdout)
    assert pd3["has_video"] is True and pd3["has_audio"] is False and pd3["resolution"] == "1920x1080" and pd3["duration"] == "1:02:05"
    na = d / "na.mp4"; na.write_bytes(b"0" * 524288)
    pd4 = json.loads(run(MP + ["probe", str(na)], env=env, cwd=d).stdout)
    assert pd4["size_mb"] == 0.5 and pd4["duration_seconds"] == 15.0
    # Frames asked for but none decodable (a codec this ffmpeg lacks): the report still comes, with a warning that names the codec
    b_bad = d / "bin-bad"; b_bad.mkdir(); os.symlink(b / "ffprobe", b_bad / "ffprobe"); write_exec(b_bad / "ffmpeg", "#!/usr/bin/env bash\nexit 1\n")
    hevc = d / "hevc.mp4"; hevc.write_bytes(b"0")
    r = run(MP + ["probe", str(hevc), "--frames", "2", "--out", str(d / "none")], env=with_bin(b_bad), cwd=d)
    assert r.returncode == 0 and json.loads(r.stdout)["sample_frames"] == [] and "no frame could be extracted" in r.stderr and "(hevc)" in r.stderr
    # --out alone still drives vault detection (a note folder that does not exist yet, inside the vault)
    pd5 = json.loads(run(MP + ["probe", str(pod), "--out", str(vault / "Notes/pod-notes/.work/probe")], env=env, cwd=d).stdout)
    assert pd5["obsidian_vault"] == str(vault.resolve())
    for name, args, tok in (("silent.mp4", ["--frames", "-1"], "--frames"), ("silent.mp4", ["--frames", "2"], "--out"),
                            ("nodur.mp4", [], "no duration"), ("nodur.mp4", [], "-c copy"), ("bad.mp4", [], "moov atom not found"), ("missing.mp4", [], "not found")):
        if name != "missing.mp4": (d / name).write_bytes(b"0")
        r = run(MP + ["probe", str(d / name), *args], env=env, cwd=d)
        assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr, (name, r.stderr)
    ok("media.py probe: streams, attached_pic, subtitles (sidecar + embedded), Obsidian vault, sample frames, clean errors")


def run_scenes(name: str, duration: float, scores: str, *args: str, fail_ss: str = "") -> tuple[subprocess.CompletedProcess[str], dict | None, Path]:
    d = TMP / "scenes" / name
    b = mock_media_bin(d / "bin", duration, scores, fail_ss)
    vid = d / "v.mp4"; vid.write_bytes(b"0")
    r = run(MP + ["scenes", str(vid), "--out", str(d / "out dir"), *args], env=with_bin(b))
    sj = d / "out dir/scenes.json"
    return r, (json.loads(sj.read_text()) if sj.is_file() else None), d


def test_media_scenes() -> None:
    starts = lambda doc: [s["start_seconds"] for s in doc["scenes"]]
    kf_log = lambda d: [ln for ln in (d / "bin/ffmpeg.log").read_text().splitlines() if "-frames:v" in ln]

    # Text-only slide changes move ~3% of the picture and builds under 1%: all found, in one scoring pass, on a static baseline
    (TMP / "scenes/slides/out dir/keyframes").mkdir(parents=True); (TMP / "scenes/slides/out dir/keyframes/frame_999.jpg").write_text("stale")
    r, doc, d = run_scenes("slides", 600, score_lines(600, {60: 0.03, 150: 0.03, 200: 0.006, 300: 0.03, 480: 0.03}))
    assert r.returncode == 0, r.stderr
    assert starts(doc) == [0, 60, 150, 200, 300, 480] and [s["cut_score"] for s in doc["scenes"]] == [None, 0.03, 0.03, 0.006, 0.03, 0.03]
    assert [s["keyframe_seconds"] for s in doc["scenes"]] == [58, 148, 198, 298, 478, 598]  # 2 s before each change: builds are complete
    assert [s["end_time"] for s in doc["scenes"]] == ["01:00", "02:30", "03:20", "05:00", "08:00", "10:00"]
    assert (doc["threshold"], doc["min_interval"], doc["max_gap"], doc["duration_seconds"]) == (0.003, 5.0, 50.0, 600.0)
    log = (d / "bin/ffmpeg.log").read_text()
    assert log.count("gte(scene") == 1 and "-ss 58.000 " in log and "scale=-2:'min(1080,ih)'" in log and "-q:v 2" in log
    kdir = d / "out dir/keyframes"
    assert sorted(p.name for p in kdir.iterdir()) == [f"frame_{i:03d}.jpg" for i in range(1, 7)]  # stale frame_999 removed
    assert all(s["keyframe"] == str(kdir / f"frame_{s['scene_id']:03d}.jpg") for s in doc["scenes"])
    assert r.stdout.strip() == str(d / "out dir/scenes.json") and "scenes: 6 (cuts: 5, periodic: 0), keyframes failed: 0" in r.stderr

    # Moving footage: bursts up to 6x the local motion level are not cuts, a real cut is; a busy picture gets periodic frames
    r, doc, _ = run_scenes("motion", 600, score_lines(600, {100: 0.05, 250: 0.09, 400: 0.12, 300: 0.4}, base=0.02))
    assert r.returncode == 0 and [s["start_seconds"] for s in doc["scenes"] if s["cut_score"]] == [300]
    assert starts(doc) == [i * 50 for i in range(12)] and doc["max_gap"] == 50.0

    # Budget: too many cuts widen the spacing instead of dropping the tail; the strongest change in each neighbourhood wins
    r, doc, _ = run_scenes("budget", 3600, score_lines(3600, {i * 23: 0.9 for i in range(1, 151)}), "--max-frames", "120")
    assert r.returncode == 0 and len(doc["scenes"]) == 76 and doc["min_interval"] == 23.84
    assert doc["scenes"][0]["start_seconds"] == 0 and doc["scenes"][-1]["end_seconds"] == 3600
    weak = {t: 0.01 for t in (60, 80, 120, 140, 230, 270, 380, 420, 530, 570)}
    r, doc, _ = run_scenes("strongest", 600, score_lines(600, {**weak, 100: 0.9, 250: 0.9, 400: 0.9, 550: 0.9}), "--max-frames", "5")
    assert r.returncode == 0 and starts(doc) == [0, 100, 250, 400, 550] and doc["min_interval"] == 46.57

    # Static picture: one scene, no blind periodic frames; --max-gap forces a cadence; gradual change is sampled automatically
    r, doc, _ = run_scenes("static", 40, score_lines(40))
    assert r.returncode == 0 and starts(doc) == [0] and doc["scenes"][0]["keyframe_seconds"] == 38
    r, doc, _ = run_scenes("forced", 40, score_lines(40), "--max-gap", "10")
    assert starts(doc) == [0, 10, 20, 30] and [s["keyframe_seconds"] for s in doc["scenes"]] == [8, 18, 28, 38]
    r, doc, _ = run_scenes("gradual", 240, score_lines(240, base=0.001))
    assert starts(doc) == [i * 30 for i in range(8)] and not any(s["cut_score"] for s in doc["scenes"])
    r, doc, _ = run_scenes("capped", 240, score_lines(240, base=0.001), "--max-frames", "3")
    assert len(doc["scenes"]) == 3 and doc["scenes"][-1]["end_seconds"] == 240

    # A failed end-of-scene grab falls back to the midpoint; when every grab fails the run fails and records null keyframes
    r, doc, d = run_scenes("fallback", 10, score_lines(10), fail_ss="8.000")
    assert r.returncode == 0 and doc["scenes"][0]["keyframe"] and [("-ss 8.000 " in ln, "-ss 5.000 " in ln) for ln in kf_log(d)] == [(True, False), (False, True)]
    r, doc, _ = run_scenes("allfail", 10, score_lines(10), fail_ss="all")
    assert r.returncode != 0 and "all keyframe extractions failed" in r.stderr and doc["scenes"][0]["keyframe"] is None
    r, doc, _ = run_scenes("noframes", 10, "")
    assert r.returncode != 0 and "no video frames decoded" in r.stderr and doc is None
    r, doc, _ = run_scenes("short-container", 100, score_lines(150, {120: 0.03}))  # the container reports less than the stream holds
    assert r.returncode == 0 and starts(doc) == [0, 120] and doc["scenes"][-1]["end_seconds"] == doc["duration_seconds"] == 150.0
    b = mock_media_bin(TMP / "scenes/audio/bin", 60)
    write_exec(b / "ffprobe", "#!/usr/bin/env bash\necho '{\"format\":{\"duration\":\"60\"},\"streams\":[{\"codec_type\":\"audio\"}]}'\n")
    pod = TMP / "scenes/audio/pod.mp3"; pod.write_bytes(b"0")
    r = run(MP + ["scenes", str(pod), "--out", str(TMP / "scenes/audio/out")], env=with_bin(b))
    assert r.returncode != 0 and "no video stream" in r.stderr and not (b / "ffmpeg.log").exists()

    for args, tok in ((["--max-frames", "0"], "--max-frames"), (["--min-interval", "0"], "--min-interval"), (["--threshold", "0"], "--threshold"),
                      (["--threshold", "1"], "--threshold"), (["--max-gap", "0"], "--max-gap"), (["--height", "-1"], "--height")):
        r, _, _ = run_scenes("invalid", 10, score_lines(10), *args)
        assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr, (args, r.stderr)
    b = TMP / "scenes/scorefail/bin"; mock_media_bin(b, 10)
    write_exec(b / "ffmpeg", '#!/usr/bin/env bash\n[[ "$1" == "-hide_banner" ]] || { echo NO_HIDE >&2; exit 2; }\nprintf "%0.sX" {1..400} >&2; printf "\\nTAIL_ERR\\n" >&2; exit 1\n')
    vid = TMP / "scenes/scorefail/v.mp4"; vid.write_bytes(b"0")
    r = run(MP + ["scenes", str(vid), "--out", str(TMP / "scenes/scorefail/out")], env=with_bin(b))
    assert r.returncode != 0 and "TAIL_ERR" in r.stderr and "NO_HIDE" not in r.stderr and "Traceback" not in r.stderr
    ok("media.py scenes: low-contrast cuts, motion-relative noise floor, spacing budget, activity-gated cadence, end-of-scene keyframes, failures")


def test_media_clip() -> None:
    d = TMP / "clip"; b = mock_media_bin(d / "bin", 600)
    vid = d / "v.mp4"; vid.write_bytes(b"0")
    r = run(MP + ["clip", str(vid), "--start", "1:10", "--end", "0:02:40.5", "--out", str(d / "out/part one.mp4")], env=with_bin(b))
    assert r.returncode == 0 and r.stdout.strip() == str(d / "out/part one.mp4") and "stream copy" in r.stderr and "01:10-02:40" in r.stderr
    log = (b / "ffmpeg.log").read_text()
    assert "-ss 70.000 -to 160.500 -i" in log and "-c copy -avoid_negative_ts make_zero" in log and "-encoders" not in log
    # Oversize stream copy -> re-encode ladder; nothing fits -> clean failure, no leftover file
    write_exec(b / "ffmpeg", f'#!/usr/bin/env bash\nargs="$*"; printf "%s\\n" "$args" >> "{b}/ffmpeg.log"\n'
               '[[ "$args" == *"-encoders"* ]] && { echo libx264; exit 0; }\n'
               'if [[ "$args" == *"-c copy"* || "$args" == *"min(720,"* ]]; then head -c 4096 /dev/zero > "${@: -1}"; else printf small > "${@: -1}"; fi\n')
    r = run(MP + ["clip", str(vid), "--start", "0", "--end", "30", "--out", str(d / "re.mp4"), "--max-mb", "0.002"], env=with_bin(b))
    assert r.returncode == 0 and "re-encoded" in r.stderr and (d / "re.mp4").read_bytes() == b"small"
    log = (b / "ffmpeg.log").read_text()
    assert "scale=-2:'min(720,trunc(ih/2)*2)'" in log and "fps=0.5,scale=-2:'min(640,trunc(ih/2)*2)'" in log and "-c:v libx264 -crf 28" in log
    write_exec(b / "ffmpeg", '#!/usr/bin/env bash\n[[ "$*" == *"-encoders"* ]] && { echo libx264; exit 0; }\nhead -c 4096 /dev/zero > "${@: -1}"; echo "mock encode err" >&2; exit 1\n')
    r = run(MP + ["clip", str(vid), "--start", "0", "--end", "2", "--out", str(d / "bad.mp4"), "--max-mb", "0.001"], env=with_bin(b))
    assert r.returncode != 0 and "cannot fit 00:00-00:02 into 0.001 MB" in r.stderr and "mock encode err" in r.stderr and not (d / "bad.mp4").exists()
    # Data-loss defenses: clip --out aliasing input (direct, symlink, hardlink) refused untouched; failed clip preserves pre-existing output
    vid.write_bytes(b"ORIGINAL_VIDEO")
    vid_sym, vid_hl = d / "vid-sym.mp4", d / "vid-hl.mp4"
    os.symlink(vid, vid_sym); os.link(vid, vid_hl)
    for alias in (vid, vid_sym, vid_hl):
        r = run(MP + ["clip", str(vid), "--start", "0", "--end", "2", "--out", str(alias)], env=with_bin(b))
        assert r.returncode != 0 and "must differ" in r.stderr and vid.read_bytes() == b"ORIGINAL_VIDEO", (alias, r.stderr)
    keep_clip = d / "keep-clip.mp4"; keep_clip.write_bytes(b"KEEP_OLD_CLIP")
    r = run(MP + ["clip", str(vid), "--start", "0", "--end", "2", "--out", str(keep_clip), "--max-mb", "0.001"], env=with_bin(b))
    assert r.returncode != 0 and keep_clip.read_bytes() == b"KEEP_OLD_CLIP" and not list(d.glob("*.tmp.*"))
    for args, tok in ((["--start", "30", "--end", "10"], "--end must be after --start"), (["--start", "0", "--end", "5", "--max-mb", "0"], "--max-mb"),
                      (["--start", "abc", "--end", "5"], "invalid seconds value"), (["--start", "-5", "--end", "5"], "invalid seconds value")):
        r = run(MP + ["clip", str(vid), "--out", str(d / "x.mp4"), *args], env=with_bin(b))
        assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr, (args, r.stderr)

    if shutil.which("ffmpeg") and shutil.which("ffprobe"):  # real ffmpeg: two small on-screen changes (5% and 8% of the picture)
        tiny = d / "tiny.mp4"
        boxes = "drawbox=x=20:y=20:w=120:h=30:color=black:t=fill:enable='gte(t,4)',drawbox=x=20:y=80:w=200:h=30:color=black:t=fill:enable='gte(t,8)'"
        mk = run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=white:s=320x240:d=12:r=10", "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono",
                  "-vf", boxes, "-t", "12", "-c:v", "mpeg4", "-c:a", "aac", str(tiny)])
        assert mk.returncode == 0, mk.stderr
        rp = json.loads(run(MP + ["probe", str(tiny), "--frames", "2", "--out", str(d / "real/probe")], cwd=d).stdout)
        assert rp["has_video"] and rp["has_audio"] and rp["resolution"] == "320x240" and len(rp["sample_frames"]) == 2
        r = run(MP + ["scenes", str(tiny), "--out", str(d / "real"), "--min-interval", "2"])
        assert r.returncode == 0, r.stderr
        real = json.loads((d / "real/scenes.json").read_text())["scenes"]
        assert [round(s["start_seconds"]) for s in real] == [0, 4, 8] and all(Path(s["keyframe"]).stat().st_size > 0 for s in real)
        r = run(MP + ["clip", str(tiny), "--start", "0", "--end", "2", "--out", str(d / "real/clip.mp4")])
        assert r.returncode == 0 and (d / "real/clip.mp4").stat().st_size > 0, r.stderr
        (d / "real/tiny.srt").write_text("1\n00:00:01,000 --> 00:00:03,000\nhello there\n")
        (d / "real/index.json").write_text(json.dumps({"sections": [{"title": "One", "start": 0, "end": 4}, {"title": "Two = 2; #2", "start": 4, "end": 12}]}))
        for ext, codec, lang_tag in (("mkv", "subrip", "th"), ("mp4", "mov_text", "tha")):
            r = run(MP + ["mux", str(tiny), "--subtitles", f"th={d / 'real/tiny.srt'}", "--chapters", str(d / "real/index.json"),
                          "--out", str(d / f"real/packed.{ext}")])
            assert r.returncode == 0, r.stderr
            info = json.loads(run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_type,codec_name:stream_disposition=default:stream_tags=language:chapter_tags=title",
                                   "-of", "json", str(d / f"real/packed.{ext}")]).stdout)
            subs = [s for s in info["streams"] if s["codec_type"] == "subtitle"]
            assert [s["codec_name"] for s in subs] == [codec] and subs[0]["disposition"]["default"] == 1 and (subs[0].get("tags") or {}).get("language") == lang_tag, (ext, info)
            assert {s["codec_type"] for s in info["streams"]} >= {"video", "audio"} and [c["tags"]["title"] for c in info["chapters"]] == ["One", "Two = 2; #2"]
    ok("media.py clip & mux: time parsing, stream copy, re-encode ladder, subtitle track + chapters, clean failures; real-ffmpeg smoke")


def test_media_mux() -> None:
    d = TMP / "mux"; b = d / "bin"
    write_exec(b / "ffmpeg", f'''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{d}/ffmpeg.log"
for a in "$@"; do [[ "$a" == *chapters.ffmeta ]] && cat "$a" > "{d}/chapters.captured"; done
[[ "$*" == *refuse* ]] && {{ echo "mock mux err" >&2; exit 1; }}
printf muxed > "${{@: -1}}"
''')
    vid, srt, idx = d / "lec.mp4", d / "lec.srt", d / "index.json"
    vid.write_bytes(b"0"); srt.write_text("1\n00:00:00,000 --> 00:00:01,000\nhi\n")
    idx.write_text(json.dumps({"sections": [{"title": "Intro = start; #1 \\ a\nb", "start": 0, "end": 67.5}, {"title": "Proof", "start": 67.5, "end": 180}]}))
    mux = lambda *a: run(MP + ["mux", str(vid), *a], env=with_bin(b))
    r = mux("--subtitles", f"en={srt}", "--chapters", str(idx), "--out", str(d / "out dir/lec.mkv"))
    assert r.returncode == 0 and r.stdout.strip() == str(d / "out dir/lec.mkv") and "subtitle tracks: 1, extra audio tracks: 0, chapters: 2" in r.stderr, r.stderr
    log = (d / "ffmpeg.log").read_text()
    assert f"-i {vid} -i {srt} -f ffmetadata -i " in log  # streams are copied; only the subtitle track is converted to the container's text codec
    assert "-map 0:v? -map 0:a? -c copy -map 1:0 -metadata:s:s:0 language=en -c:s srt -disposition:s:0 default -map_chapters 2 " in log
    assert (d / "chapters.captured").read_text() == (";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=67500\ntitle=Intro \\= start\\; \\#1 \\\\ a\\\nb\n"
                                                     "[CHAPTER]\nTIMEBASE=1/1000\nSTART=67500\nEND=180000\ntitle=Proof\n")
    (d / "ffmpeg.log").unlink()
    assert mux("--subtitles", str(srt), "--out", str(d / "s.mp4")).returncode == 0 and mux("--chapters", str(idx), "--out", str(d / "c.mov")).returncode == 0
    sub_only, chap_only = (d / "ffmpeg.log").read_text().splitlines()
    assert "-c:s mov_text -disposition:s:0 default" in sub_only and "language=" not in sub_only and "-map_chapters" not in sub_only
    assert "-map_chapters 1 " in chap_only and "-c:s" not in chap_only and "-map 1:0" not in chap_only
    # Like a film: several subtitle languages and an extra audio track, tagged by prefix or by file name; the original audio stays the default
    sr, dub = d / "lec.sr.srt", d / "lec.sr.m4a"
    sr.write_text(srt.read_text()); dub.write_bytes(b"0"); (d / "ffmpeg.log").unlink()
    assert mux("--audio", str(dub), "--subtitles", f"en={srt}", "--subtitles", str(sr), "--out", str(d / "multi.mkv")).returncode == 0
    multi = (d / "ffmpeg.log").read_text()
    assert f"-i {vid} -i {dub} -i {srt} -i {sr} " in multi
    assert ("-map 0:v? -map 0:a? -map 1:a:0 -disposition:a:1 0 -metadata:s:a:1 language=sr -c copy -map 2:0 -metadata:s:s:0 language=en "
            "-map 3:0 -metadata:s:s:1 language=sr -c:s srt -disposition:s:0 default ") in multi
    r = mux("--subtitles", str(srt), "--out", str(d / "refuse.mp4"))
    assert r.returncode != 0 and "mock mux err" in r.stderr and "an .mkv output holds any codec" in r.stderr and not (d / "refuse.mp4").exists()
    # Failed mux preserves pre-existing output file & leaves zero temp files; aliasing any input (e.g. dub/hardlink) refused
    existing_out = d / "refuse-keep.mp4"; existing_out.write_bytes(b"PREEXISTING_MUX")
    r = mux("--subtitles", str(srt), "--out", str(existing_out))
    assert r.returncode != 0 and existing_out.read_bytes() == b"PREEXISTING_MUX" and not list(d.glob("*.tmp.*"))
    dub_mp4 = d / "dub.mp4"; dub_mp4.write_bytes(b"DUB_DATA")
    r = mux("--audio", str(dub_mp4), "--out", str(dub_mp4))
    assert r.returncode != 0 and "must be a new .mkv" in r.stderr and dub_mp4.read_bytes() == b"DUB_DATA"
    vid_hl = d / "vid-hardlink.mp4"; os.link(vid, vid_hl)
    r = mux("--subtitles", str(srt), "--out", str(vid_hl))
    assert r.returncode != 0 and "must be a new .mkv" in r.stderr
    # Audio stream count from ffprobe (0, 1, 2 original streams) + ISO-639-1 -> ISO-639-2 language mapping on .mp4/.m4v/.mov
    for count, want_a in (
        (0, "-map 1:a:0 -metadata:s:a:0 language=srp -map 2:a:0 -disposition:a:1 0 -metadata:s:a:1 language=deu "),
        (1, "-map 1:a:0 -disposition:a:1 0 -metadata:s:a:1 language=srp -map 2:a:0 -disposition:a:2 0 -metadata:s:a:2 language=deu "),
        (2, "-map 1:a:0 -disposition:a:2 0 -metadata:s:a:2 language=srp -map 2:a:0 -disposition:a:3 0 -metadata:s:a:3 language=deu "),
    ):
        streams_json = json.dumps({"streams": [{"codec_type": "video"}, *({"codec_type": "audio"} for _ in range(count))]})
        write_exec(b / "ffprobe", f"#!/usr/bin/env bash\necho '{streams_json}'\n")
        (d / "ffmpeg.log").unlink(missing_ok=True)
        de_dub = d / "lec.de.m4a"; de_dub.write_bytes(b"0")
        r = mux("--audio", f"sr-Latn={dub}", "--audio", str(de_dub), "--subtitles", f"th={srt}", "--subtitles", f"xx={sr}", "--out", str(d / f"cnt{count}.mp4"))
        assert r.returncode == 0, r.stderr
        cmd_log = (d / "ffmpeg.log").read_text()
        assert want_a in cmd_log, (count, cmd_log)
        assert "-metadata:s:s:0 language=tha -map 4:0 -metadata:s:s:1 language=xx " in cmd_log, cmd_log
    (b / "ffprobe").unlink()
    mod = load_media_module()
    assert len(mod.ISO639_2) >= 184
    for raw_lang, mp4_want, mkv_want in (("th", "tha", "th"), ("th-TH", "tha", "th-TH"), ("bo", "bod", "bo"), ("zh-Hans", "zho", "zh-Hans"), ("zu", "zul", "zu"), ("xx", "xx", "xx")):
        assert mod.mux_lang(raw_lang, ".mp4") == mp4_want and mod.mux_lang(raw_lang, ".mkv") == mkv_want, raw_lang
    (d / "outline.json").write_text('{"sections": [{"title": "A", "start": "00:00"}]}')
    for args, tok in (([], "--subtitles, --audio, --chapters"), (["--subtitles", str(srt), "--out", str(d / "x.avi")], "must be a new .mkv"),
                      (["--subtitles", str(srt), "--out", str(vid)], "must be a new .mkv"), (["--subtitles", str(d / "no.srt"), "--out", str(d / "x.mkv")], "subtitles file not found"),
                      (["--chapters", str(d / "outline.json"), "--out", str(d / "x.mkv")], "not an index.json written by fuse")):
        r = mux(*args, *([] if "--out" in args else ["--out", str(d / "x.mkv")]))
        assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr, (args, r.stderr)
    ok("media.py mux: stream copy, subtitle and audio tracks per language, escaped chapters from the fuse index, clean failures")


def test_media_fuse() -> None:
    d = TMP / "fuse"; d.mkdir()
    (d / "t.srt").write_text("1\n00:00:02,000 --> 00:00:10,000\nWelcome <i>everyone</i>.\n\n2\n00:00:55,000 --> 00:01:06,000\n{\\an8}Transition now.\n\n"
                             "3\n00:01:15,000 --> 00:01:40,000\nThe proof is\nby induction.\n\n4\n00:02:10,000 --> 00:02:50,000\nAny questions?\n")
    (d / "scenes.json").write_text(json.dumps({"video": "/media/lec.mp4", "duration_seconds": 180.0, "scenes": [
        {"scene_id": 1, "start_seconds": 0.0, "end_seconds": 65.0, "keyframe": "keyframes/frame_001.jpg"},
        {"scene_id": 2, "start_seconds": 65.0, "end_seconds": 120.0, "keyframe": str(d / "keyframes/frame_002.jpg")},
        {"scene_id": 3, "start_seconds": 120.0, "end_seconds": 180.0, "keyframe": None},
    ]}))
    outline = {"title": "Induction", "speakers": ["Prof"], "tags": ["logic"], "sections": [
        {"title": "Intro", "summary": "Opening.", "quotes": ["welcome, EVERYONE"], "id": 99, "end": 1},
        {"title": "Proof", "start": "01:07", "quotes": [{"text": "The proof is by induction", "speaker": "Prof"}], "difficulty": "hard"},
        {"title": "Q&A", "start": 125},
    ]}
    (d / "outline.json").write_text(json.dumps(outline))
    (d / "sections").mkdir(); (d / "sections/09.json").write_text("stale"); (d / "sections/notes.txt").write_text("keep")
    fuse = lambda *a: run(MP + ["fuse", *a])
    r = fuse("--outline", str(d / "outline.json"), "--transcript", str(d / "t.srt"), "--scenes", str(d / "scenes.json"), "--out", str(d / "sections"))
    assert r.returncode == 0, r.stderr
    assert sorted(p.name for p in (d / "sections").iterdir()) == ["01.json", "02.json", "03.json", "index.json", "notes.txt"]
    s1, s2, s3 = (json.loads((d / f"sections/0{i}.json").read_text()) for i in (1, 2, 3))
    # Sections tile the recording: each ends where the next starts; computed fields win over stray outline keys
    assert [(s["id"], s["start"], s["end"], s["start_time"], s["end_time"]) for s in (s1, s2, s3)] == [
        (1, 0.0, 67.0, "00:00", "01:07"), (2, 67.0, 125.0, "01:07", "02:05"), (3, 125.0, 180.0, "02:05", "03:00")]
    assert s1["summary"] == "Opening." and s2["difficulty"] == "hard"
    # Quotes are verified against the section's own words (case, punctuation, line breaks ignored) and get their timestamp
    assert s1["quotes"] == [{"text": "welcome, EVERYONE", "time": "00:02"}]
    assert s2["quotes"] == [{"text": "The proof is by induction", "speaker": "Prof", "time": "01:15"}] and s3["quotes"] == []
    # Timeline: scene 2's 2 s sliver stays out of section 1; section 2 inherits it as a continued scene; failed keyframes are skipped
    assert s1["timeline"] == [{"time": "00:00", "start": 0.0, "end": 67.0, "keyframe": str(d / "keyframes/frame_001.jpg"), "continued": False,
                               "lines": ["[00:02] Welcome everyone.", "[00:55] Transition now."]}]
    assert s2["timeline"] == [{"time": "01:07", "start": 67.0, "end": 125.0, "keyframe": str(d / "keyframes/frame_002.jpg"), "continued": True,
                               "lines": ["[01:15] The proof is by induction."]}]
    assert s3["timeline"] == [{"time": "02:05", "start": 125.0, "end": 180.0, "keyframe": None, "continued": False, "lines": ["[02:10] Any questions?"]}]
    idx = json.loads((d / "sections/index.json").read_text())
    assert (idx["title"], idx["speakers"], idx["tags"], idx["media"], idx["duration_seconds"]) == ("Induction", ["Prof"], ["logic"], "/media/lec.mp4", 180.0)
    assert [(s["id"], s["title"], s["start"], s["end"], s["frames"], s["lines"], Path(s["file"]).name) for s in idx["sections"]] == [
        (1, "Intro", 0.0, 67.0, 1, 2, "01.json"), (2, "Proof", 67.0, 125.0, 1, 1, "02.json"), (3, "Q&A", 125.0, 180.0, 0, 1, "03.json")]
    assert r.stdout.splitlines() == ["01.json  00:00-01:07  frames=1  lines=2  Intro", "02.json  01:07-02:05  frames=1  lines=1  Proof",
                                     "03.json  02:05-03:00  frames=0  lines=1  Q&A"]

    # Several scenes inside one section become consecutive spans, each with the lines spoken over it
    (d / "one.json").write_text(json.dumps([{"title": "All"}]))
    r = fuse("--outline", str(d / "one.json"), "--transcript", str(d / "t.srt"), "--scenes", str(d / "scenes.json"), "--out", str(d / "one"))
    tl = json.loads((d / "one/01.json").read_text())["timeline"]
    assert [(sp["start"], sp["end"], Path(sp["keyframe"]).name, len(sp["lines"])) for sp in tl] == [(0.0, 65.0, "frame_001.jpg", 2), (65.0, 180.0, "frame_002.jpg", 2)]

    # Audio-only (no scenes), silent (no transcript), and the other transcript formats
    r = fuse("--outline", str(d / "outline.json"), "--transcript", str(d / "t.srt"), "--out", str(d / "audio"))
    assert r.returncode == 0, r.stderr
    a_idx = json.loads((d / "audio/index.json").read_text())
    assert a_idx["media"] is None and a_idx["duration_seconds"] == 170.0 and [s["frames"] for s in a_idx["sections"]] == [0, 0, 0]
    (d / "silent.json").write_text(json.dumps({"sections": [{"title": "Board 1"}, {"title": "Board 2", "start": "1:05"}]}))
    r = fuse("--outline", str(d / "silent.json"), "--scenes", str(d / "scenes.json"), "--out", str(d / "silent"))
    assert r.returncode == 0 and "Warning" not in r.stderr, r.stderr
    assert [(s["frames"], s["lines"]) for s in json.loads((d / "silent/index.json").read_text())["sections"]] == [(1, 0), (1, 0)]
    (d / "yt.vtt").write_text("WEBVTT\nKind: captions\n\n00:00:01.000 --> 00:00:03.000 align:start position:0%\nhello<00:00:01.500><c> world</c>\n\n"
                              "00:00:03.000 --> 00:00:03.010 align:start position:0%\nhello world\n\n"
                              "00:00:03.010 --> 00:00:05.000 align:start position:0%\nhello world\nthis<00:00:03.500><c> is</c><00:00:04.000><c> new</c>\n\n"
                              "00:00:04.000 --> 00:00:05.000 align:start position:0%\nthis is new\n\n"
                              "00:01:05.000 --> 00:01:07.000 align:start position:0%\nthis is new\n")
    (d / "dlg.srt").write_text("1\n00:00:01,000 --> 00:00:03,000\nAre you sure?\n\n"
                               "2\n00:00:03,000 --> 00:00:05,000\nYes.\n\n"
                               "3\n00:00:05,000 --> 00:00:07,000\nAre you sure?\nYes.\n\n"
                               "4\n00:00:07,000 --> 00:00:09,000\nYes.\n\n"
                               "5\n00:00:09,000 --> 00:00:11,000\nReally?\nYes.\n\n"
                               "6\n00:00:11,000 --> 00:00:13,000\nYes.\n\n"
                               "7\n00:00:13,000 --> 00:00:15,000\nYes.\n\n"
                               "8\n00:00:15,000 --> 00:00:17,000\nAre you sure?\n\n"
                               "9\n00:00:17,000 --> 00:00:19,000\nAre you sure?\nYes.\n")
    (d / "fw.json").write_text(json.dumps({"segments": [{"start": 1.0, "end": 3.0, "text": " JSON one "}, {"start": 4.0, "end": 5.0, "text": ""}]}))
    (d / "cpp.json").write_text(json.dumps({"transcription": [{"timestamps": {"from": "00:00:02,000", "to": "00:00:04,000"}, "offsets": {"from": 2000, "to": 4000}, "text": " cpp one"}]}))
    for name, want in (
        ("yt.vtt", ["[00:01] hello world", "[00:03] this is new", "[01:05] this is new"]),
        ("dlg.srt", ["[00:01] Are you sure?", "[00:03] Yes.", "[00:05] Are you sure? Yes.", "[00:07] Yes.",
                     "[00:09] Really? Yes.", "[00:11] Yes.", "[00:13] Yes.", "[00:15] Are you sure?", "[00:17] Yes."]),
        ("fw.json", ["[00:01] JSON one"]),
        ("cpp.json", ["[00:02] cpp one"]),
    ):
        r = fuse("--outline", str(d / "one.json"), "--transcript", str(d / name), "--out", str(d / f"fmt-{name}"))
        assert r.returncode == 0, (name, r.stderr)
        assert json.loads((d / f"fmt-{name}/01.json").read_text())["timeline"][0]["lines"] == want, name

    # Rejected outlines and quotes: every problem is named, nothing is written, no tracebacks
    def bad(doc: object, *tokens: str, transcript: str | None = "t.srt", scenes: str | None = "scenes.json") -> None:
        (d / "bad.json").write_text(doc if isinstance(doc, str) else json.dumps(doc))
        args = ["--outline", str(d / "bad.json"), "--out", str(d / "bad-out")]
        if transcript: args += ["--transcript", str(d / transcript)]
        if scenes: args += ["--scenes", str(d / scenes)]
        res = fuse(*args)
        assert res.returncode != 0 and "Traceback" not in res.stderr and all(t in res.stderr for t in tokens), (tokens, res.stderr)
        assert not list((d / "bad-out").glob("[0-9]*.json"))

    bad({"sections": [{"title": "A"}, {"title": "B", "start": "01:00"}, {"title": "", "start": "00:30"}, {"title": "D", "start": "oops"}]},
        "section 3: missing title", "section 3: start 00:30 is not after the previous section", "section 4: missing or invalid start 'oops'")
    bad({"sections": [{"title": "A"}, {"title": "B"}]}, "section 2: missing or invalid start None")
    bad({"sections": [{"title": "A"}, {"title": "B", "start": "nan"}, {"title": "C", "start": -5}]}, "invalid start 'nan'", "invalid start -5")
    bad({"sections": [{"title": "A"}, {"title": "B", "start": "59:00"}]}, "section 2: start 59:00 is past the end of the recording (03:00)")
    bad({"sections": [{"title": "A", "quotes": ["Any questions?"]}, {"title": "B", "start": "01:07", "quotes": ["we never said this"]}]},
        "section 1: quote not verbatim in this section (it is spoken at 02:10): 'Any questions?'",
        "section 2: quote not verbatim in this section (it is nowhere in the transcript): 'we never said this'")
    bad({"sections": [{"title": "A", "quotes": ["?!"]}]}, "section 1: quote not verbatim")
    bad({"sections": []}, "non-empty"); bad({"sections": ["x"]}, "non-empty"); bad("NOT JSON{", "cannot read outline")
    bad({"sections": [{"title": "A"}]}, "--transcript, --scenes, or both", transcript=None, scenes=None)
    (d / "empty.srt").write_text("WEBVTT\n"); (d / "junk.json").write_text('{"segments": [{"text": "no times"}]}')
    bad({"sections": [{"title": "A"}]}, "no timing found", transcript="empty.srt", scenes=None)
    bad({"sections": [{"title": "A"}]}, "unsupported transcript JSON", transcript="junk.json", scenes=None)
    bad({"sections": [{"title": "A"}]}, "transcript not found", transcript="missing.srt", scenes=None)
    (d / "broken-scenes.json").write_text('{"duration_seconds": 60, "scenes": [{"keyframe": "k.jpg"}]}')
    bad({"sections": [{"title": "A"}]}, "unsupported scenes file", scenes="broken-scenes.json")
    r = fuse("--outline", str(d / "one.json"), "--transcript", str(d / "empty.srt"), "--scenes", str(d / "scenes.json"), "--out", str(d / "nocues"))
    assert r.returncode == 0 and "Warning: no cues found" in r.stderr and "section 1 has no transcript lines" not in r.stderr
    ok("media.py fuse: tiled sections, verified time-stamped quotes, scene timelines, SRT/VTT/JSON, audio-only & silent, rejected outlines")


def test_media_check() -> None:
    """A finished note is checked mechanically: the Obsidian skeleton passes in a vault that holds its files; each defect is named."""
    good = re.search(r"^```markdown\n(.*?)^```", (SKILLS / "take-notes/references/obsidian.md").read_text(encoding="utf-8"), re.S | re.M).group(1)  # type: ignore[union-attr]
    d = TMP / "check"; vault = d / "vault"; folder = vault / "courses/Lecture 10-notes"; note = folder / "Numerical differentiation.md"
    (vault / ".obsidian").mkdir(parents=True); (folder / "slides").mkdir(parents=True); (vault / "media").mkdir()
    for f in (vault / "media/Lecture 10.mp4", vault / "media/Lecture 10.srt", folder / "slides/frame_004.jpg", vault / "Slides 10.pdf"):
        f.write_bytes(b"0")  # found by bare name anywhere in the vault, by path from the note, and by path from the vault root
    env = with_bin(write_exec(d / "bin/ffprobe", "#!/usr/bin/env bash\necho 7722.0\n").parent)  # 2:08:42, the duration the skeleton states

    def check(body: str, path: Path = note) -> subprocess.CompletedProcess[str]:
        path.write_text(body, encoding="utf-8")
        return run(MP + ["check", str(path)], env=env, cwd=d)

    # A clip embed may carry a range; a link in a table escapes its |; note names with dots are not files; code is never read as a link
    r = check(good + "\n![[Lecture 10.mp4#t=12:40,13:25|400]]\n\n| [[Lecture 10.mp4#t=00:10\\|00:10]] | intro |\n\n[[#^forward-difference]] · [[Lecture 09.2]]\n\n"
              "```text\n[[missing.mp4#t=99:99|x]] ^forward-difference\n```\n\nInline `[[gone.jpg]]` stays code.\n")
    assert r.returncode == 0 and r.stdout.strip().endswith("9 time links, 15 files, 1 block IDs, 0 problems"), r.stdout + r.stderr
    for mutate, token in (
            (lambda t: t.replace("#t=03:42|03:42", "#t=03:42|03:24"), "the label says 03:24 but the link goes to 03:42"),
            (lambda t: t.replace("#t=02:10|\u25b6 02:10", "#t=2:10|\u25b6 2:10"), "#t=2:10: write the time as MM:SS, H:MM:SS, or seconds"),
            (lambda t: t.replace("\u25b6 15:17 \u2013 1:02:40", "\u25b6 15:17 \u2013 14:00"), "the range 15:17 \u2013 14:00 ends before it starts"),
            (lambda t: t.replace("#t=09:48|09:48", "#t=2:09:48|2:09:48"), "2:09:48 is past the end of Lecture 10.mp4 (2:08:42)"),
            (lambda t: t.replace("#t=02:10|\u25b6 02:10", "#t=02:10,02:30|\u25b6 02:10"), "link the start only"),
            (lambda t: t.replace("frame_004.jpg", "frame_999.jpg"), "slides/frame_999.jpg is neither beside the note nor in the vault"),
            (lambda t: t.replace("[[#Central difference]]", "[[#Central differences]]"), "no heading 'Central differences' in this note"),
            (lambda t: t + "\n^forward-difference\n", "block ID ^forward-difference is already used on line"),
            (lambda t: t.replace("\n\n^forward-difference\n", "\n^forward-difference\n"), "^forward-difference needs a blank line before and after it"),
            (lambda t: t + "\n[[#^nowhere]]\n", "no block ^nowhere in this note"),
            (lambda t: t + "\n```python\nprint(1)\n", "this code fence is never closed"),
            (lambda t: t + "\n$$x^2\n", "display math `$$` is never closed"),
            (lambda t: t.split("\n", 1)[1], "the frontmatter is missing or never closed")):
        assert mutate(good) != good, token
        r = check(mutate(good))
        assert r.returncode == 1 and f"{note.name}:" in r.stderr and token in r.stderr and "Traceback" not in r.stderr, (token, r.stderr)
    # A plain Markdown note: relative images must exist, web links are left alone, ranges are held to the stated duration
    md = d / "plain/Talk.md"; (md.parent / "slides").mkdir(parents=True); (md.parent / "slides/frame_017.jpg").write_bytes(b"0")
    plain = ('---\ntitle: "Talk"\nduration: "21:05"\n---\n\n## Intro\n\n\u25b6 00:00 \u2013 12:40\n\n![Fourier coefficients](slides/frame_017.jpg)\n\n'
             "See [the talk](https://youtu.be/abc?t=760) and [the docs](https://example.org/a.html).\n\n## Next\n\n\u25b6 12:40 \u2013 21:05\n")
    r = check(plain, md)
    assert r.returncode == 0 and "0 time links, 1 files, 0 block IDs, 0 problems" in r.stdout, r.stdout + r.stderr
    for mutate, token in ((lambda t: t.replace("frame_017", "frame_018"), "slides/frame_018.jpg does not exist beside the note"),
                          (lambda t: t.replace("12:40 \u2013 21:05", "12:40 \u2013 10:05"), "the range 12:40 \u2013 10:05 ends before it starts"),
                          (lambda t: t.replace("12:40 \u2013 21:05", "12:40 \u2013 25:00"), "after the stated duration (21:05)")):
        r = check(mutate(plain), md)
        assert r.returncode == 1 and token in r.stderr, (token, r.stderr)
    # Several notes in one call; a missing one is a clean error
    check(good); check(plain, md)
    r = run(MP + ["check", str(note), str(md)], env=env, cwd=d)
    assert r.returncode == 0 and len(r.stdout.splitlines()) == 2, r.stdout + r.stderr
    r = run(MP + ["check", str(note), str(d / "none.md")], env=env, cwd=d)
    assert r.returncode != 0 and "note not found" in r.stderr and "Traceback" not in r.stderr
    ok("media.py check: time links (grammar, label, range, length), files as Obsidian resolves them, block IDs, headings, fences; Markdown notes")


def test_media_analyze() -> None:
    h = run(MP + ["analyze", "--help"]).stdout
    for tok in ("OPENROUTER_API_KEY", "OPENAI_API_KEY", "VIDEO_API_BASE", "VIDEO_API_KEY", "VIDEO_MODEL", "~google/gemini-flash-latest"):
        assert tok in h
    d = TMP / "analyze"; d.mkdir()
    empty = d / "empty.mp4"; empty.write_bytes(b"")
    img1, img2 = d / "a.jpg", d / "b.png"; img1.write_bytes(b"\xff\xd8\xff\xd9"); img2.write_bytes(b"\x89PNG")
    base_e = clean_env(OPENROUTER_API_KEY=None, OPENAI_API_KEY=None, VIDEO_API_KEY=None, VIDEO_API_BASE=None, VIDEO_MODEL=None)
    for extra, args, tok in (
        ({}, ["/no/vid.mp4"], "file not found"),
        ({}, [str(empty)], "VIDEO_API_KEY"),
        ({"VIDEO_API_KEY": "k"}, [str(empty), "--max-mb", "-1"], "--max-mb"),
        ({"VIDEO_API_KEY": "k"}, [str(empty), "--frames", "-1"], "--frames"),
        ({"VIDEO_API_KEY": "k"}, [str(empty), str(img1)], "one video or one or more images"),
        ({"VIDEO_API_KEY": "k"}, [str(empty), str(empty)], "one video or one or more images"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "http://192.0.2.1:8080/v1"}, [str(empty)], "http://192.0.2.1"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "https://evil.example/openrouter.ai/v1"}, [str(empty)], "https://evil.example"),
        ({"OPENAI_API_KEY": "oa"}, [str(empty)], "OPENROUTER_API_KEY"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "https://api.openai.com/v1"}, [str(empty)], "OPENAI_API_KEY"),
        ({"OPENROUTER_API_KEY": "or", "VIDEO_API_BASE": "http://openrouter.ai/api/v1"}, [str(empty)], "http://openrouter.ai"),
        ({"OPENAI_API_KEY": "oa", "VIDEO_API_BASE": "http://api.openai.com/v1"}, [str(empty)], "http://api.openai.com"),
        ({"VIDEO_API_KEY": "k", "VIDEO_API_BASE": "ftp://example.com/v1"}, [str(empty)], "invalid VIDEO_API_BASE"),
    ):
        r = run(MP + ["analyze", *args], env={**base_e, **extra})
        assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr, (extra, r.stderr)

    with ApiServer() as api:
        def call(route: str, *args: str, files: tuple[Path, ...] = (empty,), **env: str) -> subprocess.CompletedProcess[str]:
            return run(MP + ["analyze", *map(str, files), *args], env={**base_e, "VIDEO_API_BASE": api.base(route), **env})
        # Keyless loopback works without VIDEO_API_KEY and never leaks ambient cloud keys; an explicit key is sent
        r = call("ok", OPENROUTER_API_KEY="secret-or", OPENAI_API_KEY="secret-oa")
        assert r.returncode == 0 and r.stdout.strip() == "ok-vid" and api.auth[-1] is None
        assert api.bodies[-1]["model"] == "~google/gemini-flash-latest"
        video_part, text_part = api.bodies[-1]["messages"][0]["content"]
        assert video_part["video_url"]["url"].startswith("data:video/mp4;base64,") and text_part["text"] == "Describe in detail what is shown."
        r = call("ok", "--model", "local/vision", VIDEO_API_KEY="local-k")
        assert r.returncode == 0 and api.auth[-1] == "Bearer local-k" and api.bodies[-1]["model"] == "local/vision"
        assert call("ok", VIDEO_MODEL="env/model").returncode == 0 and api.bodies[-1]["model"] == "env/model"
        r = call("errnull"); assert r.returncode == 0 and r.stdout.strip() == "null-err-ok"
        r = call("errreal"); assert r.returncode != 0 and "API error: bad req" in r.stderr and "Traceback" not in r.stderr
        r = call("http400"); assert r.returncode != 0 and "--frames 8" in r.stderr
        seen = len(api.auth)
        r = call("redir", VIDEO_API_KEY="secret-redir")  # a redirect is refused, so the key and the media go nowhere else
        assert r.returncode != 0 and "302" in r.stderr and len(api.auth) == seen + 1, r.stderr
        r = call("reason"); assert r.returncode != 0 and "reasoning_content" in r.stderr
        for route in ("html", "nullmsg"):
            r = call(route); assert r.returncode != 0 and "Error:" in r.stderr and "Traceback" not in r.stderr
        # --frames: timestamped 1080p-capped JPEGs instead of the video
        b = mock_media_bin(d / "bin", 100.0)
        r = call("ok", "--frames", "2", "--prompt", "Check slides", PATH=f"{b}:{os.environ['PATH']}")
        assert r.returncode == 0, r.stderr
        parts = api.bodies[-1]["messages"][0]["content"]
        assert len(parts) == 3 and all(p["image_url"]["url"].startswith("data:image/jpeg;base64,") for p in parts[:2])
        assert parts[2]["text"] == "Frames at: 1=00:25, 2=01:15\n\nCheck slides" and "scale=-2:'min(1080,ih)'" in (b / "ffmpeg.log").read_text()
        # Images: several stills in one request, labelled by file name; --json wraps the answer
        r = call("ok", "--prompt", "Transcribe", "--json", files=(img1, img2))
        assert r.returncode == 0, r.stderr
        parts = api.bodies[-1]["messages"][0]["content"]
        assert [p["image_url"]["url"].split(";")[0] for p in parts[:2]] == ["data:image/jpeg", "data:image/png"]
        assert parts[2]["text"] == "Images in order: 1=a.jpg, 2=b.png\n\nTranscribe"
        assert json.loads(r.stdout) == {"model": "~google/gemini-flash-latest", "mode": "images", "files": [str(img1), str(img2)], "content": "ok-vid"}

    # Oversize video: refused without --compress; a failed compression reports ffmpeg's error, not a fake size
    big = d / "big.mp4"; big.write_bytes(b"\0" * 20480)
    r = run(MP + ["analyze", str(big), "--max-mb", "0.001"], env={**base_e, "VIDEO_API_KEY": "k"})
    assert r.returncode != 0 and "--compress or --frames N" in r.stderr
    bf = d / "failbin"
    write_exec(bf / "ffmpeg", f'#!/usr/bin/env bash\n[[ "$*" == *"-encoders"* ]] && {{ echo libx264; exit 0; }}\nprintf "%s\\n" "$*" >> "{bf}/ffmpeg.log"\necho "mock decode err" >&2; exit 1\n')
    r = run(MP + ["analyze", str(big), "--max-mb", "0.001", "--compress"], env={**base_e, "VIDEO_API_KEY": "k", "PATH": f"{bf}:{os.environ['PATH']}"})
    assert r.returncode != 0 and "mock decode err" in r.stderr and "0.0 MB" not in r.stderr and "Traceback" not in r.stderr
    assert "scale=-2:'min(720,trunc(ih/2)*2)'" in (bf / "ffmpeg.log").read_text()

    mod = load_media_module()
    assert mod.DEFAULT_MODEL == "~google/gemini-flash-latest"
    orig = dict(os.environ)
    try:
        for k in ("VIDEO_API_BASE", "VIDEO_API_KEY", "OPENROUTER_API_KEY", "OPENAI_API_KEY"): os.environ.pop(k, None)
        os.environ.update({"OPENROUTER_API_KEY": "or-k", "OPENAI_API_KEY": "oa-k", "VIDEO_API_BASE": "https://OPENROUTER.AI/api/v1"})
        assert mod.resolve_endpoint() == ("https://OPENROUTER.AI/api/v1/chat/completions", "or-k")
        os.environ["VIDEO_API_BASE"] = "https://api.openai.com/v1/chat/completions"
        assert mod.resolve_endpoint() == ("https://api.openai.com/v1/chat/completions", "oa-k")
        for lb in ("http://127.0.0.1:18010/v1", "http://localhost:8080/v1", "http://[::1]:18010/v1"):
            os.environ["VIDEO_API_BASE"] = lb; assert mod.resolve_endpoint()[1] == ""
        os.environ["VIDEO_API_KEY"] = "ov-k"; assert mod.resolve_endpoint()[1] == "ov-k"
    finally:
        os.environ.clear(); os.environ.update(orig)
    assert (mod.seconds(90), mod.seconds("1:30"), mod.seconds("0:01:30,500"), mod.seconds(" 7.25 ")) == (90.0, 90.0, 90.5, 7.25)
    assert (mod.clock(59.9), mod.clock(3599), mod.clock(3600), mod.clock(-3)) == ("00:59", "59:59", "1:00:00", "00:00")
    assert mod.squash("Ça va — «très» BIEN!\nﬁn") == "çavatrèsbienfin"
    ok("media.py analyze: keyless loopback (no cloud-key leak), https-only ambient keys, no redirects, video/frames/images modes, clean errors")


def test_transcribe() -> None:
    tr = str(TRANSCRIBE)
    help_out = run([tr, "--help"]).stdout
    assert all(tok in help_out for tok in ("--download-model", "--denoise", "--check", "WHISPER_MODEL_DIR", "stdout"))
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

    # Mock whisper.cpp: indents text lines by one space like the real one, echoes the transcript on stdout, writes every -o* format asked for
    CPP = ('#!/usr/bin/env bash\nset -euo pipefail\nof="" a="" fmts=()\n'
           'while [[ $# -gt 0 ]]; do case "$1" in -of) of="$2"; shift 2;; -f) a="$2"; shift 2;; -otxt) fmts+=(txt); shift;; -osrt) fmts+=(srt); shift;;'
           ' -ovtt) fmts+=(vtt); shift;; -oj) fmts+=(json); shift;; *) shift;; esac; done\n[[ -f "$a" ]]\necho "TRANSCRIPT ECHO"\n'
           'for f in "${fmts[@]}"; do case "$f" in\n'
           '  txt) printf " hi there\\n  two spaces\\n" > "$of.txt" ;;\n'
           '  srt) printf "1\\n00:00:00,000 --> 00:00:01,000\\n hi there\\n\\n2\\n00:00:01,000 --> 00:00:02,000\\n  two spaces" > "$of.srt" ;;\n'
           '  vtt) printf "WEBVTT\\n\\n00:00:00.000 --> 00:00:01.000\\n hi there\\n" > "$of.vtt" ;;\n'
           '  json) printf "{\\n \\"transcription\\": []\\n}\\n" > "$of.json" ;;\nesac; done\n')

    # No implicit nix fallback when WHISPER_NIX_FLAKE unset
    b_nix = mkbin("nix"); write_exec(b_nix / "nix", '#!/usr/bin/env bash\necho NIX_RAN >&2; exit 99\n')
    r = run([tr, str(wav)], env=clean_env(WHISPER_NIX_FLAKE=None, PATH=str(b_nix)))
    assert r.returncode != 0 and "No Whisper backend found" in r.stderr and "NIX_RAN" not in r.stderr

    mp4 = TMP / "my lecture.mp4"
    if shutil.which("ffmpeg"):
        run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=black:s=64x64:d=1",
             "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono", "-t", "1", "-c:v", "mpeg4", "-c:a", "aac", str(mp4)])
    else:
        mp4.write_text("mp4\n")
    model = TMP / "ggml-tiny.bin"; model.write_text("m\n")

    # Inline Python faster_whisper backend (stubbed in $TMP): all formats, options, fail-fast guards, media.py fuse compatibility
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
    assert r.stdout.splitlines() == [str(o_fw / f"my lecture.{ext}") for ext in ("txt", "srt", "vtt", "json")]  # stdout: written paths only
    assert not list(t_fw.iterdir())
    rec = json.loads(fw_rec.read_text())
    assert rec["init"]["model_name"] == "large-v3-turbo" and rec["init"]["cpu_threads"] == 4
    assert rec["init"]["compute_type"] in ("int8", "float16") and rec["kwargs"]["language"] == "en"
    assert rec["kwargs"]["initial_prompt"] == "Euler Lagrange"
    srt_txt = (o_fw / "my lecture.srt").read_text()
    assert "1\n00:00:00,500 --> 00:00:02,000\nHello world.\n\n2\n00:00:02,500 --> 00:00:05,000\nSecond line.\n" == srt_txt
    assert (o_fw / "my lecture.vtt").read_text().startswith("WEBVTT\n\n00:00:00.500 --> 00:00:02.000\nHello world.")
    assert (o_fw / "my lecture.txt").read_text() == "Hello world.\nSecond line.\n"
    jout = json.loads((o_fw / "my lecture.json").read_text())
    assert jout["language"] == "en" and len(jout["segments"]) == 2 and jout["segments"][1]["id"] == 2
    # media.py fuse parses every transcript format this backend writes
    fw_out = o_fw / "outline.json"; fw_out.write_text('{"sections":[{"title":"FW","quotes":["hello world"]}]}')
    for ext in ("srt", "vtt", "json"):
        assert run(MP + ["fuse", "--outline", str(fw_out), "--transcript", str(o_fw / f"my lecture.{ext}"), "--out", str(o_fw / f"fused-{ext}")]).returncode == 0
        sec = json.loads((o_fw / f"fused-{ext}/01.json").read_text())
        assert sec["timeline"][0]["lines"] == ["[00:00] Hello world.", "[00:02] Second line."] and sec["quotes"][0]["time"] == "00:00", ext
    # Fail-fast guards on py-faster-whisper: .bin model and -- extra args rejected
    assert "not whisper.cpp .bin" in run([tr, "-m", str(model), "-o", str(o_fw), str(mp4)], env=env_fw).stderr
    assert "not supported" in run([tr, "-o", str(o_fw), str(mp4), "--", "--extra"], env=env_fw).stderr

    # --denoise forces ffmpeg voice filter even on already 16kHz mono WAV
    b_dn, dn_log, o_dn = mkbin("dn"), TMP / "dn.log", TMP / "odn"
    write_exec(b_dn / "ffprobe", "#!/usr/bin/env bash\necho pcm_s16le,16000,1\n")
    write_exec(b_dn / "ffmpeg", f'#!/usr/bin/env bash\nprintf "%s\\n" "$*" > "{dn_log}"\nprintf RIFF > "${{@: -1}}"\n')
    write_exec(b_dn / "whisper-cli", CPP)
    assert run([tr, "--denoise", "-m", str(model), "-o", str(o_dn), str(wav)], env=clean_env(PATH=str(b_dn))).returncode == 0
    assert "highpass=f=200,lowpass=f=3000,afftdn" in dn_log.read_text()
    dn_log.unlink()  # a 16 kHz mono WAV (any case of .WAV) is passed through untouched
    wav_up = TMP / "S2.WAV"; wav_up.write_bytes(b"")
    assert run([tr, "-m", str(model), "-o", str(o_dn), str(wav_up)], env=clean_env(PATH=str(b_dn))).returncode == 0 and not dn_log.exists()

    # whisper.cpp backend: basename kept (spaces included), one-space indent stripped, transcript echo kept off stdout, zero temp leaks
    b_cpp, t_cpp, o_cpp = mkbin("cpp", True), TMP / "tcpp", TMP / "ocpp"; t_cpp.mkdir()
    write_exec(b_cpp / "whisper-cli", CPP)
    r = run([tr, "-m", str(model), "-o", str(o_cpp), "-f", "all", str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_cpp)))
    assert r.returncode == 0, r.stderr
    assert r.stdout.splitlines() == [str(o_cpp / f"my lecture.{ext}") for ext in ("txt", "srt", "vtt", "json")] and "TRANSCRIPT ECHO" not in r.stdout + r.stderr
    assert (o_cpp / "my lecture.txt").read_text() == "hi there\n two spaces\n"
    assert (o_cpp / "my lecture.srt").read_text() == "1\n00:00:00,000 --> 00:00:01,000\nhi there\n\n2\n00:00:01,000 --> 00:00:02,000\n two spaces\n"
    assert (o_cpp / "my lecture.vtt").read_text() == "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nhi there\n"
    assert (o_cpp / "my lecture.json").read_text() == '{\n "transcription": []\n}\n' and not list(t_cpp.iterdir())
    # Relative --output-dir still prints absolute paths; models resolve by name through WHISPER_MODEL_DIR
    mdir = TMP / "models"; mdir.mkdir(); (mdir / "ggml-base.bin").write_text("m\n")
    rel_cwd = TMP / "relcwd"; rel_cwd.mkdir()
    r = run([tr, "-m", "base", "-o", "sub/dir", str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_cpp), WHISPER_MODEL_DIR=str(mdir)), cwd=rel_cwd)
    assert r.returncode == 0 and r.stdout.strip() == str(rel_cwd / "sub/dir/my lecture.srt"), r.stderr
    r = run([tr, "-m", "small", "-o", str(o_cpp), str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_cpp), WHISPER_MODEL_DIR=str(mdir)))
    assert r.returncode != 0 and f"Whisper model not found at {mdir}/ggml-small.bin" in r.stderr and "--download-model" in r.stderr
    # --check: what a run would use, without an input file; status 1 names what is missing
    env_ck = clean_env(PATH=str(b_cpp), WHISPER_MODEL_DIR=str(mdir))
    r = run([tr, "--check", "-m", "base"], env=env_ck)
    assert r.returncode == 0 and r.stdout.splitlines() == [f"ffmpeg   {b_cpp}/ffmpeg", f"backend  whisper.cpp: {b_cpp}/whisper-cli", f"model    {mdir}/ggml-base.bin"], r.stdout + r.stderr
    r = run([tr, "--check", "-m", "small"], env=env_ck)
    assert r.returncode == 1 and f"model    missing: {mdir}/ggml-small.bin" in r.stdout and "--download-model" in r.stdout
    r = run([tr, "--check"], env=env_fw)
    assert r.returncode == 0 and "backend  faster-whisper: python3 module" in r.stdout and "model    large-v3-turbo" in r.stdout
    r = run([tr, "--check"], env=clean_env(WHISPER_NIX_FLAKE=None, PATH=str(b_nix)))
    assert r.returncode == 1 and r.stdout.startswith("ffmpeg   missing") and "backend  missing: Install whisper-cli" in r.stdout and "NIX_RAN" not in r.stderr
    r = run([tr, "--check"], env=clean_env(WHISPER_NIX_FLAKE="example#whisper", WHISPER_MODEL_DIR=str(mdir), WHISPER_MODEL="base", PATH=str(b_nix)))
    assert r.returncode == 1 and "backend  whisper.cpp through nix run example#whisper" in r.stdout and f"model    {mdir}/ggml-base.bin" in r.stdout and "NIX_RAN" not in r.stderr
    # Cue timing: a recogniser stretches a cue across the pause around it. srt and vtt cues are moved onto the speech, json
    # keeps the raw times, a text line that merely contains "-->" is left alone, and an unfinished last pause is ignored.
    b_sn, o_sn = mkbin("snap"), TMP / "osnap"
    os.symlink(shutil.which("awk"), b_sn / "awk")  # type: ignore[arg-type]
    write_exec(b_sn / "ffprobe", "#!/usr/bin/env bash\necho pcm_s16le,16000,1\n")
    (TMP / "quiet.txt").write_text("".join(f"[silencedetect @ 0x1] silence_start: {lo}\n[silencedetect @ 0x1] silence_end: {hi} | silence_duration: 1\n"
                                           for lo, hi in ((5.5, 20.2), (26.6, 45.2), (54.03, 70.2))) + "[silencedetect @ 0x1] silence_start: 76.3\n")
    write_exec(b_sn / "ffmpeg", f'#!/usr/bin/env bash\n[[ "$*" == *silencedetect* ]] && cat "{TMP}/quiet.txt" >&2\nexit 0\n')
    raw = [("00:00:00,000", "00:00:08,000", "first"), ("00:00:08,000", "00:00:26,500", "second"),
           ("00:00:30,000", "00:00:54,040", "a --> b"), ("00:01:00,000", "00:01:16,000", "fourth")]
    want = [("00:00:00,000", "00:00:06,000"), ("00:00:20,100", "00:00:26,500"), ("00:00:45,100", "00:00:54,040"), ("00:01:10,100", "00:01:16,000")]
    (TMP / "raw.srt").write_text("".join(f"{i}\n{s} --> {e}\n {t}\n\n" for i, (s, e, t) in enumerate(raw, 1)))
    (TMP / "raw.vtt").write_text("WEBVTT\n\n" + "".join(f"{s.replace(',', '.')} --> {e.replace(',', '.')} align:start\n {t}\n\n" for s, e, t in raw))
    write_exec(b_sn / "whisper-cli", '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-of" ]] && of="$2"; shift; done\n'
               f'cat "{TMP}/raw.srt" > "$of.srt"; cat "{TMP}/raw.vtt" > "$of.vtt"; echo "{{}}" > "$of.json"; echo text > "$of.txt"\n')
    r = run([tr, "-m", str(model), "-f", "all", "-o", str(o_sn), str(wav)], env=clean_env(PATH=str(b_sn)))
    assert r.returncode == 0, r.stderr
    assert (o_sn / "s.srt").read_text() == "".join(f"{i}\n{s} --> {e}\n{t}\n\n" for i, ((s, e), (_, _, t)) in enumerate(zip(want, raw), 1))
    assert (o_sn / "s.vtt").read_text() == "WEBVTT\n\n" + "".join(f"{s.replace(',', '.')} --> {e.replace(',', '.')} align:start\n{t}\n\n" for (s, e), (_, _, t) in zip(want, raw))
    assert (o_sn / "s.json").read_text() == "{}\n" and (o_sn / "s.txt").read_text() == "text\n"
    # `subs.py join --media` applies the same rule: the same cues over the same pauses land on the same times
    w_sn, env_sn = TMP / "wsnap", clean_env(PATH=f"{b_sn}:{os.environ['PATH']}")
    (TMP / "clean.srt").write_text((TMP / "raw.srt").read_text().replace("\n ", "\n"))
    assert run(SP + ["split", str(TMP / "clean.srt"), "--out", str(w_sn)], env=env_sn).returncode == 0
    (w_sn / "01.xx.txt").write_text((w_sn / "01.txt").read_text())
    r = run(SP + ["join", str(TMP / "clean.srt"), "--from", str(w_sn), "--lang", "xx", "--media", str(wav), "--out", str(TMP / "joined.srt")], env=env_sn)
    assert r.returncode == 0 and re.findall(r"^(\d\S+) --> (\d\S+)$", (TMP / "joined.srt").read_text(), re.M) == want, r.stdout + r.stderr
    if shutil.which("ffmpeg") and shutil.which("ffprobe"):  # real ffmpeg: two tone bursts (2-4 s and 9-11 s) in 13 s of silence
        b_rs, o_rs, tone = mkbin("realsnap", with_ffmpeg=True), TMP / "orealsnap", TMP / "bursts.wav"
        os.symlink(shutil.which("awk"), b_rs / "awk")  # type: ignore[arg-type]
        run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "aevalsrc=0.5*sin(2*PI*440*t)*(between(t\\,2\\,4)+between(t\\,9\\,11)):d=13:s=16000",
             "-ac", "1", "-c:a", "pcm_s16le", str(tone)])
        write_exec(b_rs / "whisper-cli", '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-of" ]] && of="$2"; shift; done\n'
                   'printf "1\\n00:00:00,000 --> 00:00:04,200\\n one\\n\\n2\\n00:00:04,200 --> 00:00:11,200\\n two\\n" > "$of.srt"\n')
        r = run([tr, "-m", str(model), "-o", str(o_rs), str(tone)], env=clean_env(PATH=str(b_rs)))
        got = re.findall(r"^(\d\S+) --> (\d\S+)$", (o_rs / "bursts.srt").read_text(), re.M) if r.returncode == 0 else []
        secs = [[int(t[3:5]) * 60 + float(t[6:].replace(",", ".")) for t in pair] for pair in got]
        assert len(secs) == 2 and all(abs(a - b) < 0.05 for a, b in zip(secs[0] + secs[1], (1.9, 4.2, 8.9, 11.2))), (r.stderr, got)
    # A backend that exits 0 without writing is an error, never a phantom or stale pre-existing transcript; an empty transcript is flagged
    b_none = mkbin("none", True); write_exec(b_none / "whisper-cli", "#!/usr/bin/env bash\nexit 0\n")
    r = run([tr, "-m", str(model), "-o", str(TMP / "onone"), str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_none)))
    assert r.returncode != 0 and "wrote no srt output" in r.stderr and r.stdout == "" and not list(t_cpp.iterdir())
    stale_dir = TMP / "ostale"; stale_dir.mkdir()
    stale_srt = stale_dir / "my lecture.srt"
    stale_body = " 1\n00:00:00,000 --> 00:00:05,000\n stale line\n"
    stale_srt.write_text(stale_body)
    r = run([tr, "-m", str(model), "-o", str(stale_dir), str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_none)))
    assert r.returncode != 0 and "wrote no srt output" in r.stderr and r.stdout == "" and stale_srt.read_text() == stale_body
    # Partial --format all (backend writes only txt, omits srt): fails atomically without clobbering existing output dir
    write_exec(b_none / "whisper-cli", '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-of" ]] && echo " fresh" > "$2.txt"; shift; done\n')
    r = run([tr, "-m", str(model), "-f", "all", "-o", str(stale_dir), str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_none)))
    assert r.returncode != 0 and "wrote no srt output" in r.stderr and not (stale_dir / "my lecture.txt").exists() and stale_srt.read_text() == stale_body
    write_exec(b_none / "whisper-cli", '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-of" ]] && : > "$2.srt"; shift; done\n')
    r = run([tr, "-m", str(model), "-o", str(TMP / "onone"), str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_none)))
    assert r.returncode == 0 and "is empty" in r.stderr and r.stdout.strip() == str(TMP / "onone/my lecture.srt")

    # Destination preflight: refuse real directory, symlink-to-directory, symlink-to-file, dangling symlink (both startup & pre-publish) without writing ANY destination
    for kind in ("symdir", "realdir", "symfile", "dangling"):
        o_guard = TMP / f"oguard-{kind}"; o_guard.mkdir()
        target_dir = TMP / f"oguard-tgt-{kind}"; target_dir.mkdir()
        target_file = target_dir / "keep.txt"; target_file.write_text("UNTOUCHED\n")
        dest_srt = o_guard / "my lecture.srt"
        if kind == "symdir": os.symlink(target_dir, dest_srt)
        elif kind == "realdir": dest_srt.mkdir()
        elif kind == "symfile": os.symlink(target_file, dest_srt)
        else: os.symlink(target_dir / "never.srt", dest_srt)
        r = run([tr, "-m", str(model), "-f", "all", "-o", str(o_guard), str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_cpp)))
        assert r.returncode != 0 and "Refusing to overwrite directory or symlink" in r.stderr and r.stdout == "", (kind, r.stderr)
        assert not (o_guard / "my lecture.txt").exists() and sorted(p.name for p in target_dir.iterdir()) == ["keep.txt"], kind
        assert target_file.read_text() == "UNTOUCHED\n" and not list(t_cpp.iterdir()), kind
        if kind == "realdir": assert list(dest_srt.iterdir()) == []
    # Pre-publish preflight also catches a symlink-to-directory created during transcription before publishing any staged file
    o_race, race_tgt = TMP / "orace", TMP / "orace-tgt"; o_race.mkdir(); race_tgt.mkdir()
    b_race = mkbin("race", True)
    os.symlink(shutil.which("ln"), b_race / "ln")  # type: ignore[arg-type]
    write_exec(b_race / "whisper-cli", CPP + f'ln -s "{race_tgt}" "{o_race}/my lecture.srt"\n')
    r = run([tr, "-m", str(model), "-f", "all", "-o", str(o_race), str(mp4)], env=clean_env(TMPDIR=str(t_cpp), PATH=str(b_race)))
    assert r.returncode != 0 and "Refusing to overwrite directory or symlink" in r.stderr and r.stdout == "", r.stderr
    assert not (o_race / "my lecture.txt").exists() and list(race_tgt.iterdir()) == [] and not list(t_cpp.iterdir())

    b_py, t_py, o_py = mkbin("py", True), TMP / "tpy", TMP / "opy"; t_py.mkdir(); o_py.mkdir()
    write_exec(b_py / "whisper", '#!/usr/bin/env bash\nset -euo pipefail\na="$1"; shift; od=. fmt=srt\nwhile [[ $# -gt 0 ]]; do case "$1" in --output_dir) od="$2"; shift 2;; --output_format) fmt="$2"; shift 2;; *) shift;; esac; done\ns="$(basename "$a")"; printf " keep indent\\n" > "${od}/${s%.*}.${fmt}"\n')
    r = run([tr, "-o", str(o_py), "-f", "srt", str(mp4)], env=clean_env(TMPDIR=str(t_py), PATH=str(b_py)))
    assert r.returncode == 0 and r.stdout.strip() == str(o_py / "my lecture.srt") and not list(t_py.iterdir())
    assert (o_py / "my lecture.srt").read_text() == " keep indent\n"  # only whisper.cpp output is re-indented

    # Failed download cleans TMP_MODEL & TMP_DIR; slash-guard fails fast before ffmpeg
    b_dl, t_dl, xdg = mkbin("dl", True), TMP / "tdl", TMP / "xdg"; t_dl.mkdir(); xdg.mkdir()
    write_exec(b_dl / "whisper-cli", CPP)
    write_exec(b_dl / "curl", '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-o" ]] && { printf partial > "$2"; shift 2; } || shift; done; exit 22\n')
    r = run([tr, "--download-model", "-m", "tiny", "-o", str(o_cpp), str(mp4)], env=clean_env(TMPDIR=str(t_dl), XDG_DATA_HOME=str(xdg), WHISPER_MODEL_DIR=None, PATH=str(b_dl)))
    assert r.returncode == 22 and not list(t_dl.iterdir()) and not list(xdg.rglob("*.tmp.*"))
    assert f"Downloading https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin -> {xdg}/whisper.cpp/ggml-tiny.bin" in r.stderr

    b_ff, t_ff = mkbin("ff"), TMP / "tff"; t_ff.mkdir()
    write_exec(b_ff / "whisper-cli", CPP)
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
    tr_src = TRANSCRIBE.read_text(encoding="utf-8")
    m_vk = re.search(r"detect_vulkan_icd\(\) \{.*?\n\}", tr_src, re.S)
    assert m_vk, "detect_vulkan_icd not found in transcribe"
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
    ok("transcribe: paths-only stdout, whisper.cpp indent fix, missing/empty output, WHISPER_MODEL_DIR, faster_whisper, --denoise, --check, cue snap (parity with subs.py), no implicit nix, vulkan ICD, signal cleanup")


def test_subs() -> None:
    for sub in ([], ["split"], ["join"], ["translit"], ["script"], ["speak"]):
        assert run(SP + sub + ["--help"]).returncode == 0
    d = TMP / "subs"; w = d / "w"; w.mkdir(parents=True)
    src, brief = d / "lec.sr.srt", d / "brief.json"
    src.write_text("1\n00:00:01,000 --> 00:00:04,000\nDobar dan, danas radimo <i>numeričko diferenciranje</i>.\n\n"
                   "2\n00:00:04,200 --> 00:00:09,000\nKrećemo od Tejlorovog rada i izvodimo razliku u napred,\n\n"
                   "3\n00:00:09,000 --> 00:00:12,500\nčija je greška reda h, to jest red tačnosti je 1.\n\n"
                   "4\n00:00:14,000 --> 00:00:19,000\nU Octave-u to pišemo kao polfit_eval, pa ćemo videti.\n\n"
                   "5\n00:00:19,500 --> 00:00:31,000\nRekla sam vam prošli put da centralna razlika daje red veličine manju grešku, "
                   "zato što se članovi sa h na kvadrat potiru kada oduzmemo dva Tejlorova razvoja.\n", encoding="utf-8")
    brief.write_text(json.dumps({"source": "sr", "target": "en", "speakers": [{"name": "Lecturer", "gender": "female"}],
                                 "glossary": {"razlik* u napred": "forward difference", "red* tačnosti": ["order of accuracy", "accuracy order"], "Tejlorov* red*": "Taylor series"},
                                 "keep": ["polfit_eval", "Octave"], "corrections": {"Tejlorovog rada": "Tejlorovog reda"}}), encoding="utf-8")
    split = lambda *a: run(SP + ["split", str(src), *a])
    join = lambda *a, **k: run(SP + ["join", str(src), "--from", str(w), *a], **k)

    # split: passages cut at a pause, markup stripped, the brief's corrections applied, context lines from the passage before
    (w / "07.txt").write_text("stale"); (w / "09.de.txt").write_text("someone's translation")
    r = split("--out", str(w), "--cues", "3", "--brief", str(brief))
    assert r.returncode == 0 and r.stdout.splitlines() == ["01.txt  00:01-00:12  cues 1-3", "02.txt  00:14-00:31  cues 4-5"], r.stdout + r.stderr
    p1, p2 = ((w / n).read_text(encoding="utf-8").splitlines() for n in ("01.txt", "02.txt"))
    assert p1[:3] == ["# Passage 1 of 2 · 00:01–00:12", "1| Dobar dan, danas radimo numeričko diferenciranje.", "2| Krećemo od Tejlorovog reda i izvodimo razliku u napred,"]
    assert [ln[:3] for ln in p2[1:5]] == ["~1|", "~2|", "~3|", "4| "] and len(p2) == 6
    index = json.loads((w / "index.json").read_text())
    assert index["cues"] == 5 and [(p["file"], p["first"], p["last"]) for p in index["passages"]] == [("01.txt", 1, 3), ("02.txt", 4, 5)]
    assert not (w / "07.txt").exists() and (w / "09.de.txt").exists()
    (d / "outline.json").write_text(json.dumps({"sections": [{"title": "Uvod"}, {"title": "Centralna razlika", "start": "00:19"}, {"title": "Past the end", "start": 540}]}))
    r = split("--out", str(d / "by-section"), "--outline", str(d / "outline.json"))
    assert r.stdout.splitlines() == ["01.txt  00:01-00:19  cues 1-4  Uvod", "02.txt  00:19-00:31  cues 5-5  Centralna razlika"], r.stdout + r.stderr
    # Identical dialogue & replies keep every separate cue, while genuine rolling captions deduplicate cleanly
    rep = d / "rep.vtt"
    rep.write_text("WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nYes.\n\n00:00:03.000 --> 00:00:03.020\nYes.\n\n"
                   "00:00:03.020 --> 00:00:05.000\nYes.\nNext line.\n\n00:00:04.000 --> 00:00:05.000\nNext line.\n\n"
                   "00:01:05.000 --> 00:01:07.000\nNext line.\n\n"
                   "00:01:10.000 --> 00:01:12.000\nAre you sure?\n\n00:01:12.000 --> 00:01:14.000\nYes.\n\n"
                   "00:01:14.000 --> 00:01:16.000\nAre you sure?\nYes.\n\n00:01:16.000 --> 00:01:18.000\nYes.\n\n"
                   "00:01:18.000 --> 00:01:20.000\nAre you sure?\n\n00:01:20.000 --> 00:01:22.000\nAre you sure?\nYes.\n")
    assert run(SP + ["split", str(rep), "--out", str(d / "rep-out")]).returncode == 0
    assert (d / "rep-out/01.txt").read_text().splitlines()[1:] == [
        "1| Yes.", "2| Next line.", "3| Next line.",
        "4| Are you sure?", "5| Yes.", "6| Are you sure? Yes.", "7| Yes.", "8| Are you sure?", "9| Yes.",
    ]

    # join: source timings kept, a word may sit in the neighbouring cue, a long line becomes timed two-line cues, [?] is collected
    (w / "01.en.txt").write_text("# a header is ignored\n1| Good afternoon. Today we cover numerical differentiation.\n2| We start from the Taylor series and derive the\n"
                                 "3| forward difference; its error is of order h: order of accuracy 1.\n")
    (w / "02.en.txt").write_text("~3| context is ignored\n4| In Octave we write this as polfit_eval, and we will see.\n"
                                 "5| I told you last time that the central difference gives an error an order of magnitude smaller, "
                                 "because the terms with h squared cancel when we subtract the two Taylor expansions. [?]\n")
    r = join("--lang", "en", "--brief", str(brief))
    out = d / "lec.en.srt"
    assert r.returncode == 0 and r.stdout.splitlines()[:2] == [str(out), "cues: 7 written from 5 (0 left blank), to review: 1"], r.stdout + r.stderr
    assert r.stdout.splitlines()[2].startswith("  00:19 #5 doubt: I told you last time")
    srt = out.read_text(encoding="utf-8")
    assert srt.startswith("1\n00:00:01,000 --> 00:00:04,000\nGood afternoon. Today we cover\nnumerical differentiation.\n\n2\n00:00:04,200 --> 00:00:09,000\n")
    times = re.findall(r"(\S+) --> (\S+)", srt)
    assert times[3] == ("00:00:14,000", "00:00:19,000") and times[4][0] == "00:00:19,500" and times[6][1] == "00:00:31,000"
    assert times[4][1] == times[5][0] and times[5][1] == times[6][0] and "[?]" not in srt and all(len(ln) <= 42 for ln in srt.splitlines())

    # join reports: glossary (wildcards, alternatives), kept strings, numbers, untranslated lines, reading speed, blanks
    (w / "01.en.txt").write_text("1| Dobar dan, danas radimo numeričko diferenciranje.\n2| We start from the Taylor row and derive the difference forward,\n"
                                 "3| whose error is of order h, so the accuracy order is one.\n")
    (w / "02.en.txt").write_text("4|\n5| " + "word " * 80 + "\n")
    r = join("--lang", "en", "--brief", str(brief), "--out", str(d / "bad.srt"))
    assert r.returncode == 0 and "(1 left blank)" in r.stdout and "\n4\n" not in (d / "bad.srt").read_text().split("-->")[4], r.stdout
    for tok in ("#1 untranslated:", "#2 glossary: 'razlik* u napred' should be 'forward difference'", "#2 glossary: 'Tejlorov* red*' should be 'Taylor series'",
                "#3 number: 1 is missing", "#4 keep: 'polfit_eval' must stay as written", "#4 keep: 'Octave' must stay as written", "#5 fast: 34 characters per second"):
        assert tok in r.stdout, (tok, r.stdout)
    assert "red* tačnosti" not in r.stdout  # the alternative rendering was accepted

    # join refuses a translation that does not line up, and writes nothing
    (w / "03.en.txt").write_text("1| again\n9| nowhere\nnot a line\n")
    r = join("--lang", "en", "--out", str(d / "never.srt"))
    assert r.returncode != 0 and not (d / "never.srt").exists() and "Traceback" not in r.stderr
    assert all(tok in r.stderr for tok in ("cue 1 is translated twice", "there is no cue 9", "not a `<id>| <text>` line")), r.stderr
    (w / "03.en.txt").unlink(); (w / "02.en.txt").write_text("4| only four\n")
    assert "1 cues have no line, starting at 5 (00:19)" in join("--lang", "en").stderr
    (w / "02.en.txt").write_text("4| four\n5| five\n")
    (d / "bad-brief.json").write_text('{"glossary": ["not", "a", "map"]}')
    for args, tok in ((["--lang", "english!"], "--lang must be"), (["--lang", "fr"], "no translated passages"), (["--lang", "en", "--out", str(src)], "must differ"),
                      (["--lang", "en", "--brief", str(d / "bad-brief.json")], "the brief needs"), (["--lang", "en", "--media", str(d / "none.mp4")], "media file not found")):
        r = join(*args)
        assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr, (args, r.stderr)

    # join --media: cues that start or end inside a silence are moved onto the speech
    b = d / "bin"
    write_exec(b / "ffmpeg", '#!/usr/bin/env bash\nfor t in "silence_start: 2.0" "silence_end: 9.0 | silence_duration: 7.0" "silence_start: 12.0" "silence_end: 20.0 | silence_duration: 8.0"; do '
               'echo "[silencedetect @ 0x1] $t" >&2; done\n')
    gap, gw = d / "gap.vtt", d / "gw"; gw.mkdir()
    gap.write_text("WEBVTT\n\n00:00.000 --> 00:03.000\nPrva.\n\n00:03.000 --> 00:16.000\nDruga posle pauze.\n"); (gw / "01.en.txt").write_text("1| First.\n2| Second, after the pause.\n")
    r = run(SP + ["join", str(gap), "--from", str(gw), "--lang", "en", "--media", str(src)], env=with_bin(b))
    assert r.returncode == 0 and re.findall(r"(\S+) --> (\S+)", (d / "gap.en.srt").read_text()) == [("00:00:00,000", "00:00:02,500"), ("00:00:08,900", "00:00:12,500")], r.stdout + r.stderr

    # translit: Serbian Cyrillic <-> Latin, digraphs and capitals included, digits and timestamps untouched
    cyr = "Љубав и њен џеп. ЉУБАВ, Њујорк, ЗЕМЉА; Ђорђе жури.\n00:00:01,000 --> 00:00:02,000\n"
    (d / "cyr.srt").write_text(cyr, encoding="utf-8")
    assert run(SP + ["translit", str(d / "cyr.srt"), "--to", "latin", "--out", str(d / "lat.srt")]).returncode == 0
    assert (d / "lat.srt").read_text(encoding="utf-8") == "Ljubav i njen džep. LJUBAV, Njujork, ZEMLJA; Đorđe žuri.\n00:00:01,000 --> 00:00:02,000\n"
    assert run(SP + ["translit", str(d / "lat.srt"), "--to", "cyrillic", "--out", str(d / "back.srt")]).returncode == 0 and (d / "back.srt").read_text(encoding="utf-8") == cyr
    assert "must differ" in run(SP + ["translit", str(d / "lat.srt"), "--to", "latin", "--out", str(d / "lat.srt")]).stderr

    # script: a sentence cut across cues becomes one line to speak; a sentence end, a pause, or --max-chars ends it
    sc = d / "sc.srt"
    sc.write_text("1\n00:00:00,000 --> 00:00:02,000\nThis sentence is cut\n\n2\n00:00:02,000 --> 00:00:04,000\nacross two cues.\n\n"
                  "3\n00:00:04,100 --> 00:00:06,000\nA new one\n\n4\n00:00:08,000 --> 00:00:09,000\nafter a pause.\n")
    assert run(SP + ["script", str(sc), "--out", str(d / "voice.srt")]).returncode == 0
    assert (d / "voice.srt").read_text() == ("1\n00:00:00,000 --> 00:00:04,000\nThis sentence is cut across two cues.\n\n2\n00:00:04,100 --> 00:00:06,000\nA new one\n\n"
                                             "3\n00:00:08,000 --> 00:00:09,000\nafter a pause.\n\n")
    assert run(SP + ["script", str(sc), "--out", str(d / "voice2.srt"), "--max-chars", "10"]).returncode == 0 and (d / "voice2.srt").read_text().count("-->") == 4
    # A sentence ends at the full stop of any script, with or without a closing quote; split and script agree on it
    ends = ("こんにちは。", "« Vraiment ? »", "„Gut.“", 'He said "no."', "كيف حالك؟", "ठीक है।", "（完了。）", "（结束！）", "समाप्त॥", "ရပြီ။", "【終わり。】", "《完。》", "「『はい。』」",
            "“‘No.’”", "»Gut.«", "［完了？］")
    said = (*ends, "no stop here", "so it goes on.")
    (d / "stops.srt").write_text("".join(f"{i}\n00:00:{2 * i:02d},000 --> 00:00:{2 * i + 2:02d},000\n{t}\n\n" for i, t in enumerate(said, 1)), encoding="utf-8")
    assert run(SP + ["script", str(d / "stops.srt"), "--out", str(d / "stops.voice.srt")]).returncode == 0
    assert re.findall(r"-->.*\n(.+)\n", (d / "stops.voice.srt").read_text(encoding="utf-8")) == [*ends, "no stop here so it goes on."]
    r = run(SP + ["split", str(d / "stops.srt"), "--out", str(d / "stops"), "--cues", "1"])
    assert [ln.split("cues ")[1].strip() for ln in r.stdout.splitlines()] == [*(f"{i}-{i}" for i in range(1, len(ends) + 1)), f"{len(ends) + 1}-{len(said)}"], r.stdout + r.stderr
    # No command writes through a link: an output that is a symlink, a directory, or another name of an input is refused with
    # every file as it was, before any work is done
    g = d / "guard"; gw2 = g / "w"; gw2.mkdir(parents=True)
    gs, ran = g / "talk.srt", g / "tts-ran"
    gs.write_text(sc.read_text()); (g / "brief.json").write_text("{}"); (g / "other.srt").write_text("other\n"); (g / "a-dir").mkdir()
    (gw2 / "01.en.txt").write_text("".join(f"{i}| line {i}\n" for i in range(1, 5)))
    os.symlink(gs, g / "sym.srt"); os.symlink(g / "other.srt", g / "sym-other.srt"); os.symlink(g / "never.srt", g / "dangling.srt"); os.link(gs, g / "hard.srt")
    os.link(g / "brief.json", g / "hard-brief.json"); os.link(gw2 / "01.en.txt", g / "hard-passage.txt")
    commands = {"join": ["join", str(gs), "--from", str(gw2), "--lang", "en"], "script": ["script", str(gs)], "translit": ["translit", str(gs), "--to", "latin"],
                "speak": ["speak", str(gs), "--tts", f"touch {ran} {{out}}"], "speak --media": ["speak", str(g / "other.srt"), "--media", str(gs), "--tts", f"touch {ran} {{out}}"]}
    (g / "other.srt").write_text(sc.read_text())
    before = snapshot(g)
    for name, args in commands.items():
        for out_name, tok in (("sym.srt", "symlink"), ("sym-other.srt", "symlink"), ("dangling.srt", "symlink"), ("a-dir", "directory"), ("hard.srt", "must differ"), ("talk.srt", "must differ")):
            r = run(SP + args + ["--out", str(g / out_name)], env=with_bin(b))
            assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr and snapshot(g) == before, (name, out_name, r.stderr)
    for args, out_name in ((commands["join"] + ["--brief", str(g / "brief.json")], "hard-brief.json"), (commands["script"] + ["--brief", str(g / "brief.json")], "hard-brief.json"),
                           (commands["join"], "hard-passage.txt")):
        r = run(SP + args + ["--out", str(g / out_name)])
        assert r.returncode != 0 and "must differ" in r.stderr and snapshot(g) == before, (args, r.stderr)
    os.symlink(gs, g / "talk.en.srt")  # the default name of join
    r = run(SP + commands["join"])
    assert r.returncode != 0 and "symlink" in r.stderr and gs.read_text() == sc.read_text()
    # split empties its directory of old passages first: every name it deletes or writes is checked before that
    for i, (name, make) in enumerate((("index.json", os.symlink), ("index.json", os.link), ("01.txt", os.symlink), ("01.txt", os.link), ("07.txt", os.link), ("index.json", lambda _, p: p.mkdir()))):
        folder = g / f"split-{i}"; folder.mkdir(); (folder / "00.txt").write_text("old\n"); make(gs, folder / name)
        before = snapshot(g)
        r = run(SP + ["split", str(gs), "--out", str(folder)])
        assert r.returncode != 0 and str(folder / name) in r.stderr and "Traceback" not in r.stderr and snapshot(g) == before, (i, name, r.stderr)
    shutil.copy2(gs, g / "split-0/02.txt"); (g / "split-0/index.json").unlink()
    before = snapshot(g)
    r = run(SP + ["split", str(g / "split-0/02.txt"), "--out", str(g / "split-0")])  # the source itself is named like a passage
    assert r.returncode != 0 and "must differ" in r.stderr and snapshot(g) == before
    assert "not a directory" in run(SP + ["split", str(gs), "--out", str(g / "other.srt")]).stderr
    # A path that steps back out of a directory that is not there names nothing, and must not end up naming an input; nor is
    # anything made through a dangling link
    os.symlink(g / "nowhere", g / "dangling-dir")
    before = snapshot(g)
    for name, args in commands.items():
        for out_name in ("missing/../talk.srt", "missing/x/../../talk.srt", "a-dir/missing/../../talk.srt", "missing/../sym.srt", "missing/..", "dangling-dir/new.srt", "dangling-dir/../talk.srt"):
            for where, cwd in ((str(g / out_name), None), (out_name, g))[: 2 if name == "translit" else 1]:
                r = run(SP + args + ["--out", where], env=with_bin(b), cwd=cwd)
                assert r.returncode != 0 and "Error: " in r.stderr and "Traceback" not in r.stderr and snapshot(g) == before, (name, where, r.stderr)
        r = run(SP + args + ["--out", str(g / "a-dir/../talk.srt")], env=with_bin(b))
        assert r.returncode != 0 and "must differ" in r.stderr and snapshot(g) == before, (name, r.stderr)
    # split writes into a directory, not through a link to one, dangling or not
    full = g / "full"; full.mkdir(); (full / "01.txt").write_text("theirs\n")
    os.symlink(full, g / "to-full"); os.symlink(g, g / "to-g")
    before = snapshot(g)
    for out_name in ("to-full", "to-full/", "dangling-dir", "dangling-dir/w", "missing/../to-full", "missing/../full"):
        r = run(SP + ["split", str(gs), "--out", f"{g}/{out_name}"])
        assert r.returncode != 0 and "Error: " in r.stderr and "Traceback" not in r.stderr and snapshot(g) == before, (out_name, r.stderr)
    assert run(SP + ["split", str(gs), "--out", str(g / "to-g/fresh")]).returncode == 0 and (g / "fresh/01.txt").is_file()  # a link further up (macOS: /var) is fine
    # When a write fails half-way, the passages and index of the last run are all still there
    (full / "01.txt").write_text("old 1\n"); (full / "02.txt").write_text("old 2\n"); (full / "03.txt").write_text("old 3\n"); (full / "index.json").write_text("{}\n")
    (g / "bad-title.json").write_text('{"sections": [{"title": "ok"}, {"title": "\\ud800", "start": 4}]}')  # no encoding for the second title
    (g / "long.srt").write_text("1\n00:00:00,000 --> 00:00:02,000\nShort.\n\n2\n00:00:04,000 --> 00:00:09,000\n" + "long " * 4000 + "\n")
    before = snapshot(g)
    limited = lambda *a: run(["bash", "-c", 'ulimit -f 8; exec "$@"', "_", *SP, *a])  # 8 KiB: as good as a full disk
    for r in (run(SP + ["split", str(gs), "--out", str(full), "--outline", str(g / "bad-title.json")]), limited("split", str(g / "long.srt"), "--out", str(full), "--cues", "1")):
        assert r.returncode != 0 and r.stderr.startswith("Error: ") and "Traceback" not in r.stderr and r.stdout == "" and snapshot(g) == before, r.stdout + r.stderr
    # Whichever rename fails, and however: the old files are all back, with nothing of the new ones among them
    (g / "faulty.py").write_text("import os, runpy, sys\nreal, left, until, how = os.replace, int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]\n"
                                 "def replace(a, b):\n    global left, until\n    left -= 1\n    if left < 0 and until:\n        until -= 1\n"
                                 "        raise {'os': OSError(5, 'Input/output error'), 'int': KeyboardInterrupt()}[how]\n    real(a, b)\n"
                                 "os.replace = replace\nsys.argv = sys.argv[4:]\nrunpy.run_path(sys.argv[0], run_name='__main__')\n")
    faulty = lambda *a: run([sys.executable, "-B", str(g / "faulty.py"), *map(str, a), str(SUBS_PY), "split", str(gs), "--out", str(full), "--cues", "1"])
    before, inodes = snapshot(g), {p.name: os.stat(p).st_ino for p in full.iterdir()}
    for how in ("os", "int"):
        for n in range(4 + 4):  # four old files to move aside, then three passages and an index to put in place
            r = faulty(n, 1, how)
            assert r.returncode != 0 and r.stdout == "" and snapshot(g) == before and {p.name: os.stat(p).st_ino for p in full.iterdir()} == inodes, (how, n, r.stderr)
            assert how == "int" or r.stderr == "Error: [Errno 5] Input/output error\n", r.stderr
    # Those that cannot be put back either, all of them or one, are kept, and the error says where
    for failures, stuck in ((99, 4), (2, 1)):
        r = faulty(6, failures, "os")
        assert r.returncode != 0 and "Traceback" not in r.stderr and "could not be put back: they are in " in r.stderr, r.stderr
        aside = Path(r.stderr.strip().split("they are in ")[1])
        assert len(list(aside.iterdir())) == stuck and len(list(full.iterdir())) == 4 - stuck + 1, (failures, r.stderr)
        for p in list(aside.iterdir()): p.rename(full / p.name)
        shutil.rmtree(aside.parent)
        assert snapshot(g) == before
    # A disk that ignores case (macOS, Windows) finds INDEX.JSON under index.json: as an input it is refused like any other, and
    # as an old output it is set aside and put back under its own name. The stand-in answers every lookup that way
    (g / "caseless.py").write_text("""import io, os, runpy, sys
lstat, listdir = os.lstat, os.listdir
def found(path):
    folder, name = os.path.split(os.fspath(path))
    try: lstat(path)
    except FileNotFoundError:
        try: return next((os.path.join(folder, n) for n in listdir(folder or ".") if n.lower() == name.lower()), path)
        except OSError: pass
    except OSError: pass
    return path
def caseless(real, paths):
    def call(*args, **kwargs):
        if any(isinstance(a, (int, bytes)) for a in args[:paths]) or kwargs.get("dir_fd") is not None: return real(*args, **kwargs)
        return real(*map(found, args[:paths]), *args[paths:], **kwargs)
    return call
for name, paths in (("stat", 1), ("lstat", 1), ("access", 1), ("chmod", 1), ("unlink", 1), ("remove", 1), ("open", 1), ("readlink", 1), ("replace", 2), ("rename", 2)):
    setattr(os, name, caseless(getattr(os, name), paths))
io.open = caseless(io.open, 1)
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
""")
    ci = g / "caseless"; ci.mkdir()
    ignores_case = (g / "CASELESS").exists()  # then this disk is the real thing, and the stand-in changes nothing
    split_ci = lambda *a, n=99: run([sys.executable, "-B", str(g / "caseless.py"), str(g / "faulty.py"), str(n), "1", "os", str(SUBS_PY), "split", *map(str, a), "--out", str(ci), "--cues", "1"])
    sections = json.dumps({"sections": [{"title": "One"}, {"title": "Two", "start": 4}]})
    for name, body, args in (("INDEX.JSON", sections, (gs, "--outline", ci / "INDEX.JSON")), ("Index.json", sections, (gs, "--outline", ci / "index.json")),
                             ("01.TXT", gs.read_text(), (ci / "01.TXT",)), ("02.Txt", "{}", (gs, "--brief", ci / "02.Txt"))):
        (ci / name).write_text(body); (ci / "03.txt").write_text("old 3\n")
        before = snapshot(g)
        r = split_ci(*args)
        assert r.returncode != 0 and "must differ" in r.stderr and str(ci / name) in r.stderr and snapshot(g) == before, (name, r.stdout + r.stderr)
        (ci / name).unlink()
    os.symlink(gs, ci / "INDEX.JSON")
    r = split_ci(gs)
    assert r.returncode != 0 and "symlink" in r.stderr and (ci / "INDEX.JSON").is_symlink() and gs.read_text() == sc.read_text(), r.stderr
    (ci / "INDEX.JSON").unlink()
    for name in ("01.TXT", "INDEX.JSON", "Notes.TXT", "07.TXT"): (ci / name).write_text(f"old {name}\n")
    os.chmod(ci / "INDEX.JSON", 0o600)
    before, inodes = snapshot(g), {p.name: os.stat(p).st_ino for p in ci.iterdir()}
    for n in range(3 + 4):  # 01.TXT, 03.txt, and INDEX.JSON step aside, three passages and, last, index.json come in
        r = split_ci(gs, n=n)
        assert r.returncode != 0 and r.stderr == "Error: [Errno 5] Input/output error\n" and snapshot(g) == before and {p.name: os.stat(p).st_ino for p in ci.iterdir()} == inodes, (n, r.stderr)
    assert split_ci(gs, n=7).returncode == 0
    assert sorted(p.name for p in ci.iterdir()) == ["01.txt", "02.txt", "03.txt", "07.TXT", "Notes.TXT", "index.json"] and stat.S_IMODE(os.stat(ci / "index.json").st_mode) == 0o600
    if not ignores_case:  # where case counts, those are other files, and stay
        for name in ("01.TXT", "INDEX.JSON"): (ci / name).write_text("mine\n")
        assert run(SP + ["split", str(gs), "--out", str(ci)]).returncode == 0
        assert sorted(p.name for p in ci.iterdir()) == ["01.TXT", "01.txt", "07.TXT", "INDEX.JSON", "Notes.TXT", "index.json"] and (ci / "01.TXT").read_text() == (ci / "INDEX.JSON").read_text() == "mine\n"
    shutil.rmtree(ci)
    before = snapshot(g)
    r = limited("script", str(g / "long.srt"), "--out", str(g / "other.srt"))
    assert r.returncode != 0 and r.stderr.startswith("Error: ") and snapshot(g) == before, r.stderr
    assert faulty(8, 1, "os").returncode == 0 and sorted(p.name for p in full.iterdir()) == ["01.txt", "02.txt", "03.txt", "index.json"]  # there is no ninth rename
    # A file that is replaced keeps its permissions, private or shared; a read-only one is not replaced
    perms = lambda p: stat.S_IMODE(os.stat(p).st_mode)
    (g / "mode.srt").write_text("old\n")
    for mode in (0o600, 0o664):
        os.chmod(g / "mode.srt", mode)
        for name in ("join", "script", "translit"):
            assert run(SP + commands[name] + ["--out", str(g / "mode.srt")]).returncode == 0 and perms(g / "mode.srt") == mode, (name, oct(mode))
        for name in ("01.txt", "index.json"): os.chmod(full / name, mode)
        assert run(SP + ["split", str(gs), "--out", str(full)]).returncode == 0 and perms(full / "01.txt") == perms(full / "index.json") == mode
    assert sorted(p.name for p in full.iterdir()) == ["01.txt", "index.json"] and "This sentence" in (full / "01.txt").read_text()
    if os.geteuid() != 0:
        os.chmod(g / "mode.srt", 0o444)
        r = run(SP + commands["script"] + ["--out", str(g / "mode.srt")])
        assert r.returncode != 0 and "read-only" in r.stderr and perms(g / "mode.srt") == 0o444
    # An ordinary file is replaced whole: another name of the old one keeps its content, and no temporary file stays behind
    (g / "old.srt").write_text("old\n"); os.link(g / "old.srt", g / "backup.srt")
    assert run(SP + commands["script"] + ["--out", str(g / "old.srt")]).returncode == 0
    assert "-->" in (g / "old.srt").read_text() and (g / "backup.srt").read_text() == "old\n" and stat.S_IMODE(os.stat(g / "old.srt").st_mode) == stat.S_IMODE(os.stat(g / "other.srt").st_mode)
    r = run(SP + ["speak", str(gs), "--media", str(g / "other.srt"), "--tts", f"cp {gs} {{out}}", "--out", str(g / "old.srt")], env=with_bin(b))
    assert r.returncode != 0 and "-->" in (g / "old.srt").read_text() and not ran.exists() and not [p for p in g.rglob("*") if ".tmp." in p.name]
    # Several speakers: a cue that opens with the name of a speaker in the brief ("Name: ...") starts a new line of the voice script
    cast = d / "cast.json"
    cast.write_text(json.dumps({"speakers": [{"name": "Ana", "gender": "female", "voice": "amy"}, {"name": "Marko", "voice": "joe"}, {"name": "Guest"}]}))
    duo = d / "duo.srt"
    duo.write_text("1\n00:00:00,000 --> 00:00:02,000\nAna: We continue\n\n2\n00:00:02,000 --> 00:00:04,000\nMarko: I disagree,\n\n"
                   "3\n00:00:04,000 --> 00:00:06,000\nand here is why.\n")
    assert run(SP + ["script", str(duo), "--out", str(d / "duo1.srt")]).returncode == 0 and (d / "duo1.srt").read_text().count("-->") == 1
    assert run(SP + ["script", str(duo), "--out", str(d / "duo2.srt"), "--brief", str(cast)]).returncode == 0
    assert re.findall(r"\n(\D.*)\n", (d / "duo2.srt").read_text()) == ["Ana: We continue", "Marko: I disagree, and here is why."]
    (d / "badcast.json").write_text('{"speakers": ["Ana"]}')
    r = run(SP + ["script", str(duo), "--out", str(d / "duo3.srt"), "--brief", str(d / "badcast.json")])
    assert r.returncode != 0 and '"speakers"' in r.stderr and "Traceback" not in r.stderr
    for args, tok in ((["speak", str(sc), "--tts", "say", "--out", str(d / "x.wav")], "--tts must contain {out}"),
                      (["speak", str(sc), "--tts", "say {out}", "--voice", "amy", "--out", str(d / "x.wav")], "--voice needs {voice}"),
                      (["speak", str(sc), "--tts", "say {out}", "--duck", "99", "--out", str(d / "x.wav")], "--duck"),
                      (["script", str(sc), "--out", str(sc)], "must differ")):
        r = run(SP + args)
        assert r.returncode != 0 and tok in r.stderr and "Traceback" not in r.stderr, (args, r.stderr)

    if shutil.which("ffmpeg") and shutil.which("ffprobe"):  # speak, with a stand-in TTS engine that takes 0.05 s per character
        tts = d / "tts.py"; tts.write_text(MOCK_TTS)
        engine = f"{sys.executable} -B {tts} {{out}}"
        vs = d / "v.srt"
        vs.write_text("1\n00:00:01,000 --> 00:00:03,000\n" + "a" * 20 + "\n\n2\n00:00:04,000 --> 00:00:05,000\n" + "b" * 70 + "\n\n"
                      "3\n00:00:05,500 --> 00:00:06,000\n" + "c" * 60 + "\n\n4\n00:00:12,000 --> 00:00:13,000\n...\n\n5\n00:00:20,000 --> 00:00:21,000\ndddd\n")
        r = run(SP + ["speak", str(vs), "--tts", engine, "--out", str(d / "voice.wav")], timeout=120)
        assert r.returncode == 0, r.stderr
        # line 2 is hurried by the 1.2x cap and still overruns; line 3 waits for it; the punctuation-only line is not spoken
        assert r.stdout.splitlines()[1:] == ["lines spoken: 4, hurried: 1, too long: 1 (voice only: pass --media to mix it over the original)",
                                             "  00:04 line 2 runs 1.4 s into the next: shorten it"], r.stdout
        import wave
        with wave.open(str(d / "voice.wav"), "rb") as wv:
            assert (wv.getframerate(), wv.getnchannels(), wv.getsampwidth()) == (24000, 1, 2)
            pcm = wv.readframes(wv.getnframes())
        loud = lambda sec: any(pcm[int(sec * 24000) * 2: int(sec * 24000) * 2 + 480])
        assert abs(len(pcm) / 48000 - 20.5) < 0.05  # the last line starts 0.3 s after its cue and lasts 0.2 s
        assert not loud(1.25) and loud(1.35) and loud(2.25) and not loud(2.4) and not loud(4.25) and loud(4.35)  # 0.3 s after each cue
        assert loud(7.1) and not loud(7.3) and loud(7.45) and loud(10.3) and not loud(10.5) and not loud(15.0) and loud(20.4)  # line 3 follows line 2 after a short gap
        assert run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "sine=f=300:d=22", str(d / "bed.wav")]).returncode == 0
        r = run(SP + ["speak", str(vs), "--tts", engine, "--media", str(d / "bed.wav"), "--out", str(d / "mix.m4a")], timeout=120)
        assert r.returncode == 0 and r.stdout.splitlines()[1] == "lines spoken: 4, hurried: 1, too long: 1", r.stdout + r.stderr
        assert abs(float(run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(d / "mix.m4a")]).stdout) - 22.0) < 0.3
        # A voice per speaker: the name picks the voice and is not spoken; a speaker without one, a label the brief does not
        # know, and an unlabelled line all get --voice; a line left without any voice stops the run before anything is spoken
        log, tts2 = d / "tts.log", d / "tts2.py"
        tts2.write_text(MOCK_TTS.replace("text = sys.stdin.read().strip()", f'text = sys.stdin.read().strip(); open({str(log)!r}, "a").write(sys.argv[2] + "|" + text + "\\n")'))
        (d / "cast.srt").write_text("1\n00:00:00,000 --> 00:00:01,000\nAna: Hello there.\n\n2\n00:00:02,000 --> 00:00:03,000\nMARKO:  Hi.\n\n"
                                    "3\n00:00:04,000 --> 00:00:05,000\nGuest: Me too.\n\n4\n00:00:06,000 --> 00:00:07,000\nNote: keep this.\n\n"
                                    "5\n00:00:08,000 --> 00:00:09,000\nPlain line.\n")
        engine2 = f"{sys.executable} -B {tts2} {{out}} {{voice}}"
        r = run(SP + ["speak", str(d / "cast.srt"), "--tts", engine2, "--brief", str(cast), "--out", str(d / "cast0.wav")], timeout=120)
        assert r.returncode != 0 and "line 3 (00:04) has no voice" in r.stderr and not log.exists()
        r = run(SP + ["speak", str(d / "cast.srt"), "--tts", engine2, "--brief", str(cast), "--voice", "dflt", "--out", str(d / "cast.wav")], timeout=120)
        assert r.returncode == 0 and r.stdout.splitlines()[1].startswith("lines spoken: 5, hurried: 0, too long: 0, voices: 3 "), r.stdout + r.stderr
        assert log.read_text().splitlines() == ["amy|Hello there.", "joe|Hi.", "dflt|Me too.", "dflt|Note: keep this.", "dflt|Plain line."]
        (d / "fail.srt").write_text("1\n00:00:01,000 --> 00:00:02,000\nFAIL here\n")
        r = run(SP + ["speak", str(d / "fail.srt"), "--tts", engine, "--out", str(d / "f.wav")])
        assert r.returncode != 0 and "the TTS command failed on line 1 (00:01)" in r.stderr and "engine down" in r.stderr and "Traceback" not in r.stderr
    ok("subs.py: passages with context, join on source timings (silence snap, split, wrap, glossary/keep/number/speed checks), translit, voice script and speak, a voice per speaker, sentence ends in many scripts, no output through a link")


MOCK_TTS = """import math, struct, sys, wave
text = sys.stdin.read().strip()
if "FAIL" in text: sys.exit("engine down")
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
    w.writeframes(b"".join(struct.pack("<h", int(9000 * math.sin(i / 8))) for i in range(int(16000 * 0.05 * len(text)))))
"""


def skill_blocks(name: str, lang: str = "bash") -> list[str]:
    text = (SKILLS / name / "SKILL.md").read_text(encoding="utf-8")
    return [textwrap.dedent(body) for _, body in re.findall(rf"^( *)```{lang}\n(.*?)^\1```", text, re.S | re.M)]


def test_standalone_skills() -> None:
    """Each media skill is copied ALONE into a sandbox (no repo, no ~/.agents, empty HOME, foreign cwd, minimal PATH)
    and every command its SKILL.md documents is executed from that copy."""
    root = TMP / "standalone"; home = root / "home"; home.mkdir(parents=True); (root / "tmp").mkdir()
    # Minimal PATH: coreutils, python3, mock ffmpeg/ffprobe; the Whisper backend is a stub faster_whisper module
    b = mock_media_bin(root / "bin", 1500, score_lines(1500, {t: 0.03 for t in (300, 600, 900, 1200)}))
    for tool in ("bash", "env", "dirname", "basename", "mkdir", "mktemp", "rm", "mv", "cat", "uname", "cp"):
        os.symlink(shutil.which(tool), b / tool)  # type: ignore[arg-type]
    os.symlink(sys.executable, b / "python3")
    stub = root / "pystub"; stub.mkdir()
    (stub / "faster_whisper.py").write_text(
        "from types import SimpleNamespace as NS\n"
        "class WhisperModel:\n"
        "    def __init__(self, *a, **k): pass\n"
        "    def transcribe(self, audio, **k):\n"
        "        return iter([NS(start=1.0, end=9.0, text='Words copied exactly from the transcript.'), NS(start=700.0, end=1490.0, text='And the rest.')]), NS(language='en')\n")

    def sandbox(name: str) -> tuple[Path, Path, dict[str, str]]:
        skill = root / f"only-{name}" / name
        shutil.copytree(SKILLS / name, skill)
        cwd = root / f"cwd-{name}"; cwd.mkdir()
        env = {"HOME": str(home), "PATH": str(b), "TMPDIR": str(root / "tmp"), "PYTHONPATH": str(stub), "PYTHONDONTWRITEBYTECODE": "1", "SKILL": str(skill)}
        return skill, cwd, env

    def documented(name: str) -> list[str]:
        """Inline code spans that invoke a bundled script (fenced blocks are executed separately)."""
        prose = re.sub(r"^ *```.*?^ *```", "", (SKILLS / name / "SKILL.md").read_text(encoding="utf-8"), flags=re.S | re.M)
        return [c for c in re.findall(r"`([^`\n]+)`", prose) if "$SKILL/scripts/" in c]

    def script(lines: list[str], env: dict[str, str], cwd: Path) -> subprocess.CompletedProcess[str]:
        res = run(["bash", "-c", "set -euo pipefail\n" + "\n".join(lines)], env=env, cwd=cwd, timeout=120)
        assert res.returncode == 0, f"documented commands failed:\n{res.stdout}\n{res.stderr}"
        return res

    # audio-analysis: the three documented transcribe invocations
    skill, cwd, env = sandbox("audio-analysis")
    for media in ("talk.mp4", "meeting.m4a", "lecture.mkv"): (cwd / media).write_bytes(b"0")
    blocks = skill_blocks("audio-analysis")
    assert len(blocks) == 1 and blocks[0].count("$SKILL/scripts/transcribe") == 3 and documented("audio-analysis") == ['"$SKILL/scripts/transcribe" --check']
    res = script(blocks, env, cwd)
    assert res.stdout.splitlines() == [str(cwd / "talk.srt"), str(cwd / "out/meeting.txt")] + [str(cwd / f"lecture.{e}") for e in ("txt", "srt", "vtt", "json")]
    assert script(documented("audio-analysis"), env, cwd).stdout.splitlines() == [  # the readiness check needs no input file
        f"ffmpeg   {b}/ffmpeg", "backend  faster-whisper: python3 module", "model    large-v3-turbo (the backend fetches it on first use)"]
    assert (cwd / "talk.srt").read_text().startswith("1\n00:00:01,000 --> 00:00:09,000\nWords copied exactly from the transcript.\n")

    # video-analysis: probe, scenes, dense ffmpeg sampling, clip, and all three analyze forms against a loopback endpoint
    skill, cwd, env = sandbox("video-analysis")
    (cwd / "demo.mp4").write_bytes(b"0")
    blocks = skill_blocks("video-analysis")
    assert [sum(f'media.py" {sub} ' in blk for blk in blocks) for sub in ("probe", "scenes", "clip", "analyze")] == [1, 1, 1, 1] and not documented("video-analysis")
    with ApiServer() as api:
        res = script(blocks, {**env, "OUT": str(cwd / "scratch"), "VIDEO_API_BASE": api.base()}, cwd)
        modes = [[next(k for k in p if k != "type") for p in body["messages"][0]["content"]] for body in api.bodies]
    assert modes == [["video_url", "text"], ["image_url"] * 8 + ["text"], ["image_url"] * 3 + ["text"]] and res.stdout.count("ok-vid") == 3
    assert json.loads(res.stdout[: res.stdout.index("\n}\n") + 2])["duration"] == "25:00"
    assert len(json.loads((cwd / "scratch/scenes.json").read_text())["scenes"]) == 5 and (cwd / "scratch/part.mp4").is_file()

    # take-notes: the whole documented pipeline, feeding fuse the outline example printed in the skill itself
    skill, cwd, env = sandbox("take-notes")
    media = root / "course" / "recording.mp4"; media.parent.mkdir(); media.write_bytes(b"0")
    blocks = [blk.replace("/abs/path/recording.mp4", str(media)) for blk in skill_blocks("take-notes")]
    steps = ("MEDIA=", 'media.py" probe', "scripts/transcribe", 'media.py" scenes', 'media.py" fuse')
    assert [next(i for i, tok in enumerate(steps) if tok in blk) for blk in blocks] == [0, 1, 2, 3, 4]
    example = skill_blocks("take-notes", "json")
    assert len(example) == 1
    (root / "outline-example.json").write_text(example[0])
    blocks.insert(4, f'cp "{root / "outline-example.json"}" "$WORK/outline.json"')
    inline = documented("take-notes")
    assert [sum(f"media.py\" {sub} " in c for c in inline) for sub in ("analyze", "clip", "check", "mux")] == [1, 1, 1, 1] and len(inline) == 4
    (media.parent / "recording-notes").mkdir()  # the note a model would have written by the time the step-5 gate runs `check`
    (media.parent / "recording-notes/Fourier Series.md").write_text("---\ntitle: Fourier Series\n---\n\n## Why decompose a signal?\n\n\u25b6 00:00 \u2013 25:00\n")
    with ApiServer() as api:
        script(blocks + inline, {**env, "VIDEO_API_BASE": api.base()}, cwd)
        assert [len(body["messages"][0]["content"]) for body in api.bodies] == [3]  # two keyframes + the prompt
    out = media.parent / "recording-notes"
    assert (media.parent / "recording.srt").is_file() and len(list((out / ".work/probe").glob("sample_*.jpg"))) == 6
    assert len(list((out / ".work/keyframes").glob("frame_*.jpg"))) == 5 and (out / ".work/clips/s03.mp4").is_file() and (out / "recording.mkv").is_file()
    sec = json.loads((out / ".work/sections/01.json").read_text())
    assert sec["title"] == "Why decompose a signal?" and sec["quotes"] == [{"text": "words copied exactly from the transcript", "time": "00:01"}]
    assert [Path(sp["keyframe"]).name for sp in sec["timeline"]] == [f"frame_{i:03d}.jpg" for i in range(1, 6)]
    assert sum(len(sp["lines"]) for sp in sec["timeline"]) == 2
    assert json.loads((out / ".work/sections/index.json").read_text())["title"] == "Fourier Series"

    # translate-media: source, brief (the example printed in the skill), split, join, one multi-language file, and the voice-over
    if shutil.which("ffmpeg") and shutil.which("ffprobe"):
        rb = root / "realbin"; rb.mkdir()
        for tool in ("bash", "env", "dirname", "basename", "mkdir", "mktemp", "rm", "mv", "cat", "uname", "cp", "sed", "ffmpeg", "ffprobe"):
            os.symlink(shutil.which(tool), rb / tool)  # type: ignore[arg-type]
        os.symlink(sys.executable, rb / "python3")
        (root / "tts.py").write_text(MOCK_TTS)
        write_exec(rb / "piper", f'#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-f" ]] && out="$2"; shift; done\nexec python3 -B "{root / "tts.py"}" "$out"\n')
        stub2 = root / "pystub-short"; stub2.mkdir()
        (stub2 / "faster_whisper.py").write_text(
            "from types import SimpleNamespace as NS\n"
            "class WhisperModel:\n"
            "    def __init__(self, *a, **k): pass\n"
            "    def transcribe(self, audio, **k):\n"
            "        return iter([NS(start=0.5, end=3.0, text='Hola a todos.'), NS(start=3.2, end=6.0, text='Hoy vemos las derivadas.')]), NS(language='es')\n")
        skill, cwd, env = sandbox("translate-media")
        env.update(PATH=str(rb), PYTHONPATH=str(stub2))
        rec = root / "films" / "recording.mp4"; rec.parent.mkdir()
        mk = run(["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "color=c=white:s=160x120:d=8:r=5", "-f", "lavfi", "-i", "sine=f=300:d=8",
                  "-c:v", "mpeg4", "-c:a", "aac", str(rec)])
        assert mk.returncode == 0, mk.stderr
        blocks = [blk.replace("/abs/path/recording.mp4", str(rec)) for blk in skill_blocks("translate-media")]
        steps = ("MEDIA=", "scripts/transcribe", 'subs.py" split', 'subs.py" join', 'subs.py" script', 'media.py" mux')
        assert [next(i for i, tok in enumerate(steps) if tok in blk) for blk in blocks] == [0, 1, 2, 3, 5, 4]  # ..., one file, then the voice-over
        example = skill_blocks("translate-media", "json")
        assert len(example) == 1
        (root / "brief-example.json").write_text(example[0])
        translate = 'for f in "$WORK"/[0-9]*.txt; do sed -E "s/^([0-9]+)\\\\| .*/\\\\1| Translated line number \\\\1./" "$f" > "${f%.txt}.$TO.txt"; done'
        inline = documented("translate-media")
        assert sorted(next(sub for sub in ("probe", "translit") if f" {sub} " in c) for c in inline) == ["probe", "translit"]
        script([blocks[0], 'mkdir -p "$WORK"', f'cp "{root / "brief-example.json"}" "$WORK/brief.json"', blocks[1], blocks[2], translate, *blocks[3:5], 'mv "$WORK/recording.mkv" "$WORK/subtitles-only.mkv"', *blocks[5:], *inline], env, cwd)
        assert (rec.parent / "recording.en.srt").read_text().count("Translated line number") == 2 and (rec.parent / "recording.en.m4a").stat().st_size > 0
        spoken = json.loads(example[0])["source"]
        for name, want in (("subtitles-only", ["video", "audio", f"subtitle,{spoken}", "subtitle,en"]), ("recording", ["video", "audio", "audio,en", "subtitle,en"])):
            streams = run(["ffprobe", "-v", "error", "-show_entries", "stream=codec_type:stream_tags=language", "-of", "csv=p=0",
                           str(rec.parent / f"recording-translation/{name}.mkv")]).stdout.split()
            assert streams == want, (name, streams)

    # Nothing reached outside the sandbox: HOME stayed empty (no ~/.agents, no caches) and no bytecode appeared in the copies
    assert list(home.iterdir()) == [] and not list(root.rglob("__pycache__")) and not list(root.rglob("*.pyc"))
    ok("standalone skills: audio-analysis, video-analysis, take-notes, translate-media each copied alone run every documented command (empty HOME, no ~/.agents)")


def test_skill_bundles() -> None:
    """Static contract of a self-contained skill, plus byte-identical vendoring of shared tools."""
    by_name: dict[str, list[Path]] = {}
    for sk in sorted(p for p in SKILLS.iterdir() if p.is_dir()):
        text = (sk / "SKILL.md").read_text(encoding="utf-8")
        bundled = sorted(p.name for p in (sk / "scripts").iterdir()) if (sk / "scripts").is_dir() else []
        for tool in bundled:
            p = sk / "scripts" / tool
            assert p.is_file() and not p.is_symlink() and os.access(p, os.X_OK), f"{p} must be a regular executable file"
            assert f"scripts/{tool}" in text, f"{sk.name}/SKILL.md never mentions its bundled scripts/{tool}"
            by_name.setdefault(tool, []).append(p)
        referenced = set(re.findall(r"scripts/([A-Za-z0-9._-]+)", text))
        assert referenced <= set(bundled), f"{sk.name}/SKILL.md references scripts it does not bundle: {referenced - set(bundled)}"
        extras = sorted(p.relative_to(sk).as_posix() for p in sk.rglob("*") if p.is_file() and p.name != "SKILL.md" and p.parent.name != "scripts")
        assert all(f"`{rel}`" in text for rel in extras), f"{sk.name} ships files its SKILL.md never points to: {extras}"
        assert set(re.findall(r"`(references/[A-Za-z0-9._/-]+)`", text)) <= set(extras), f"{sk.name}/SKILL.md points to a missing reference"
        for p in [sk / "SKILL.md", *(sk / "scripts" / t for t in bundled)]:  # nothing may reach outside the skill directory
            body = p.read_text(encoding="utf-8")
            for banned in ("~/.agents", "agents_home", "$home/.agents", "bootstrap.sh", "../", "occams"):  # generic skills name no framework
                assert banned not in body.lower(), f"{p} depends on {banned!r}"
    assert {t: sorted(p.parent.parent.name for p in ps) for t, ps in by_name.items()} == {
        "transcribe": ["audio-analysis", "take-notes", "translate-media"], "media.py": ["take-notes", "translate-media", "video-analysis"],
        "subs.py": ["translate-media"]}
    for tool, copies in by_name.items():
        assert len({sha256(p) for p in copies}) == 1 and len({stat.S_IMODE(os.stat(p).st_mode) for p in copies}) == 1, (
            f"vendored copies of {tool} drifted — edit one, then: cp -p {copies[0].relative_to(REPO)} {copies[1].relative_to(REPO)}")
    for tr in by_name["transcribe"]:
        assert run(["bash", "-n", str(tr)]).returncode == 0
    ok("skill bundles: every referenced script is bundled and executable, no outside dependencies, vendored copies byte-identical")


def test_obsidian_definition() -> None:
    """The Obsidian note definition obeys its own rules, and media.py prints times in the form the player accepts."""
    text = (SKILLS / "take-notes/references/obsidian.md").read_text(encoding="utf-8")
    examples = re.findall(r"^```markdown\n(.*?)^```", text, re.S | re.M)
    assert len(examples) == 1
    note = examples[0]
    fm = re.match(r"\A---\n(.*?)\n---\n", note, re.S)
    assert fm and re.findall(r"^([a-z]+):", fm.group(1), re.M) == ["title", "type", "date", "speakers", "duration", "language", "source", "transcript", "series", "episode", "tags"]
    props = dict(line.split(": ", 1) for line in fm.group(1).splitlines())
    assert all(re.fullmatch(r'\["\[\[[^\]]+\]\]"\]|"\[\[[^\]]+\]\]"', props[k]) for k in ("source", "transcript", "series"))  # quoted wikilinks
    assert all(re.fullmatch(r"[a-z0-9-]+(/[a-z0-9-]+)*", tag) for tag in props["tags"].strip("[]").split(", "))
    # Time links: one spelling of the recording, start-only fragments in the plugin's grammar, label starting with the same time
    player_time = re.compile(r"\d+(?:\.\d+)?|[0-5]\d:[0-5]\d|\d+:[0-5]\d:[0-5]\d")  # seconds | MM:SS | H:MM:SS, as Media Extended parses them
    links = re.findall(r"\[\[([^\]|#]+)#t=([^\]|]+)\|([^\]]+)\]\]", note)
    assert len(links) >= 6 and {target for target, _, _ in links} == {"Lecture 10.mp4"}
    for _, frag, label in links:
        assert player_time.fullmatch(frag) and label.removeprefix("\u25b6 ").startswith(frag), (frag, label)
    assert len(re.findall(r"^\[\[[^\]]+\|\u25b6 [\d:]+ \u2013 [\d:]+\]\]$", note, re.M)) == len(re.findall(r"^## (?!Summary|Related)", note, re.M))  # one range per section
    assert not re.search(r"\(\u2248?\d{1,2}:\d{2}\)", note)  # no plain-text times
    # Headings are clean; callouts come from the defined set; reusable statements carry a block ID on its own line
    assert not [h for h in re.findall(r"^#+ (.+)$", note, re.M) if re.match(r"[\d\u25b6]", h)]
    defined = re.findall(r"^\s+\| `\[!([a-z]+)\]-?` \|", text, re.M)
    assert len(defined) == len(set(defined)) == 10 and set(re.findall(r"^> \[!([a-z]+)\]", note, re.M)) <= set(defined)
    assert re.search(r"\n\n\^[a-z0-9-]+\n\n", note)
    # The series page is a Bases block over properties the skeleton defines, in episode order
    base = re.search(r"^ +```base\n(.*?)^ +```", text, re.S | re.M)
    assert base and "filters: 'series == this'" in base.group(1) and re.search(r"sort:\n +- property: episode\n +direction: ASC", base.group(1))
    order = re.findall(r"^ +- ([a-z.]+)$", base.group(1), re.M)
    assert order[0] == "episode" and "file.name" in order and set(order) - {"file.name"} <= set(props), order
    mod = load_media_module()
    assert all(player_time.fullmatch(mod.clock(t)) for t in (0, 9, 59, 60, 599, 3599, 3600, 45296, 86399))
    ok("Obsidian note definition: example obeys its own rules; series page from properties; clock() matches the player's time grammar")


def test_real_repo_install() -> None:
    """The real repo over a v2.1.0-style install: media tools leave ~/.agents/scripts/ (pruned), skills arrive self-contained."""
    case = TMP / "real-install"; home, ah = case / "home", case / "home/.agents"
    env = clean_env(HOME=str(home), AGENTS_HOME=str(ah))
    old = {"scripts/transcribe": "#!/bin/sh\necho old transcribe\n", "scripts/media-notes.py": "# old media-notes\n", "scripts/analyze-video.py": "# old analyze\n"}
    for rel, body in old.items(): write_exec(ah / rel, body)
    (ah / "scripts/my-own-tool").write_text("user file\n")
    (ah / ".occams-agentic").mkdir()
    (ah / ".occams-agentic/manifest.json").write_text(json.dumps({"manifest_version": 2, "version": "2.1.0", "installed": "2026-01-01T00:00:00Z",
                                                                  "source": "/x", "managed": {rel: sha256(ah / rel) for rel in old}}))
    with (ah / "scripts/analyze-video.py").open("a") as fh: fh.write("# user tweak\n")
    res = run(["bash", str(BOOTSTRAP), "--update", "--no-harness"], env=env)
    out = res.stdout + res.stderr
    assert res.returncode == 0, out
    assert "PRUNE: scripts/transcribe (unmodified)" in out and "PRUNE: scripts/media-notes.py (unmodified)" in out
    assert "PRUNE: scripts/analyze-video.py (user-modified — backed up first)" in out
    assert not any((ah / rel).exists() for rel in old) and (ah / "scripts/my-own-tool").read_text() == "user file\n"
    assert any("# user tweak" in p.read_text() for p in (ah / ".occams-agentic/backups").rglob("scripts/analyze-video.py"))
    managed = manifest(ah)["managed"]
    assert sorted(k for k in managed if k.startswith("scripts/")) == ["scripts/project-init.py", "scripts/wiki-lint.py"]
    bundled = ["skills/audio-analysis/scripts/transcribe", "skills/take-notes/scripts/media.py", "skills/take-notes/scripts/transcribe",
               "skills/translate-media/scripts/media.py", "skills/translate-media/scripts/subs.py", "skills/translate-media/scripts/transcribe",
               "skills/video-analysis/scripts/media.py"]
    assert sorted(k for k in managed if "/scripts/" in k and k.startswith("skills/")) == bundled
    for rel in bundled:  # installed byte-identical and executable
        assert sha256(ah / rel) == sha256(REPO / rel) == managed[rel] and stat.S_IMODE(os.stat(ah / rel).st_mode) == 0o755, rel
    # The README's managed-file count is the manifest's
    m_count = re.search(r"^(\d+) managed files", (REPO / "README.md").read_text(encoding="utf-8"), re.M)
    assert m_count and int(m_count.group(1)) == len(managed), (m_count and m_count.group(1), len(managed))
    # No installed file points at a pruned tool, and every managed ~/.agents/... path it names exists after install
    for rel in managed:
        if rel.endswith(".md"):
            body = (ah / rel).read_text(encoding="utf-8")
            assert not re.search(r"media-notes\.py|analyze-video\.py|\.agents/scripts/transcribe", body), f"stale tool reference in installed {rel}"
            for ref in re.findall(r"~/\.agents/((?:scripts|skills|prompts|conventions)/[A-Za-z0-9._/-]*[A-Za-z0-9])", body):
                assert (ah / ref).exists(), f"installed {rel} references missing ~/.agents/{ref}"
    # The installed copies run in place, from any cwd
    for rel, args in (("skills/take-notes/scripts/media.py", ["fuse", "--help"]), ("skills/video-analysis/scripts/media.py", ["--help"]),
                      ("skills/audio-analysis/scripts/transcribe", ["--help"]), ("skills/take-notes/scripts/transcribe", ["--help"])):
        assert run([str(ah / rel), *args], env=env, cwd=case).returncode == 0, rel
    again = run(["bash", str(BOOTSTRAP), "--update", "--no-harness"], env=env)
    assert again.returncode == 0 and not any(tok in again.stdout for tok in ("INSTALL:", "UPDATE:", "PRUNE:", "BACKUP:")), again.stdout
    assert run(["bash", str(BOOTSTRAP), "--uninstall"], env=env).returncode == 0
    assert not any((ah / "skills" / name).exists() for name in MEDIA_SKILLS) and (ah / "scripts/my-own-tool").is_file()
    ok("bootstrap real repo: v2.1.0 media scripts pruned (edited one backed up), skill-bundled tools installed 0755, no dangling references, clean uninstall")


def always_loaded(root: Path) -> int:
    """Bytes every session pays for: the rules, and one description per skill."""
    total = len((root / "AGENTS.md").read_bytes())
    for sm in sorted(root.glob("skills/*/SKILL.md")):
        raw_desc = re.search(r"^description:(.*?)(?=^[A-Za-z_-]+:|^---$|\Z)", sm.read_text(encoding="utf-8"), re.S | re.M).group(1)  # type: ignore[union-attr]
        total += len(" ".join(re.sub(r"^\s*>-\s*", "", raw_desc).split()).encode("utf-8"))
    return total


def test_repo_hygiene() -> None:
    sample = TMP / "budget"; (sample / "skills/x").mkdir(parents=True)
    (sample / "AGENTS.md").write_text("é\n", encoding="utf-8")
    (sample / "skills/x/SKILL.md").write_text("---\nname: x\ndescription: >-\n  Преводи\n  на 日本語 — да.\ncompatibility: y\n---\n# X\n", encoding="utf-8")
    assert always_loaded(sample) == 3 + len("Преводи на 日本語 — да.".encode("utf-8")) > 3 + len("Преводи на 日本語 — да.")  # bytes, not characters
    assert sorted(p.name for p in (REPO / "scripts").iterdir()) == ["project-init.py", "wiki-lint.py"]  # media tools live in their skills
    assert sorted(p.name for p in SKILLS.iterdir()) == ["audio-analysis", "take-notes", "translate-media", "video-analysis"]
    for pname in ("notes.md", "wiki.md", "remember.md", "wiki-lint.md"):
        assert (REPO / "prompts" / pname).is_file(), pname
    for pf in sorted((REPO / "prompts").glob("*.md")):
        ptxt = pf.read_text(encoding="utf-8")
        assert re.match(r"\A---\ndescription: .+\n---\n", ptxt), f"prompt frontmatter must be description-only: {pf}"
    for sk_dir in sorted(SKILLS.iterdir()):
        sm = sk_dir / "SKILL.md"
        txt = sm.read_text(encoding="utf-8")
        fm = re.match(r"\A---\n(.*?)\n---\n", txt, re.S)
        assert fm, f"missing frontmatter: {sm}"
        keys = re.findall(r"^([A-Za-z_-]+):", fm.group(1), re.M)
        assert keys[:2] == ["name", "description"] and set(keys) <= {"name", "description", "compatibility"}, (sm, keys)
        assert re.search(rf"^name:\s*{re.escape(sk_dir.name)}\s*$", fm.group(1), re.M), sm
        raw_desc = re.search(r"^description:(.*?)(?=^[A-Za-z_-]+:|\Z)", fm.group(1), re.S | re.M).group(1)  # type: ignore[union-attr]
        assert re.match(r"[ \t]*>-[ \t]*\n", raw_desc), f"{sm}: description must use YAML strip-chomping '>-' (no trailing newline)"
        desc = " ".join(re.sub(r"^\s*>-\s*", "", raw_desc).split())
        assert "Use when" in desc and "Do not use" in desc and len(desc) <= 200 and not desc.endswith("\n"), (sm, len(desc))
        assert len(txt.splitlines()) <= 160, f"{sm} exceeds the 160-line skill budget"
    assert (loaded := always_loaded(REPO)) <= 3200, f"AGENTS.md and the skill descriptions load into every session: {loaded} bytes, budget 3200"
    notes_skill = (SKILLS / "take-notes/SKILL.md").read_text(encoding="utf-8")
    assert "[no speech]" in notes_skill and "re-read it from disk" in notes_skill and "take-notes/SKILL.md" in (REPO / "prompts/notes.md").read_text(encoding="utf-8")
    routes = {"audio-analysis": ("video-analysis", "take-notes", "translate-media"), "video-analysis": ("audio-analysis", "take-notes"),
              "take-notes": ("audio-analysis", "video-analysis"), "translate-media": ("audio-analysis", "take-notes")}
    for name, others in routes.items():  # each media skill names its neighbours as the place for out-of-scope requests
        desc = (SKILLS / name / "SKILL.md").read_text(encoding="utf-8").split("---\n")[1]
        assert all(f"(use {other})" in " ".join(desc.split()) for other in others), name
    # Patterns are assembled from fragments so that this file passes its own (and any external) leak scan
    personal_path = re.compile(r"/(?:home|Users)/[A-Za-z0-9._-]+")
    private_host = re.compile("bt-" "lab-|ts" r"\.bin\.tl")
    stale_model = re.compile("gemini-" r"2\.5|gemini-" r"3\.5|gpt-" "4o|opus-" r"4\.8")
    stale_tool = re.compile(r"lecture-media\.py|media-notes\.py|analyze-video\.py|\.agents/scripts/transcribe")
    for p in REPO.rglob("*"):
        if ".git" in p.parts: continue
        assert p.name != "__pycache__" and p.suffix != ".pyc", f"bytecode in repo: {p}"
        if p.is_file():
            content = p.read_text(encoding="utf-8", errors="ignore")
            for label, pat in (("hardcoded home path", personal_path), ("private host", private_host), ("stale model", stale_model)):
                assert not pat.search(content), f"{label} in {p}: {pat.search(content).group(0)}"  # type: ignore[union-attr]
            if p != REPO / "tests/test-all.sh":  # the suite itself names the old tools to prove they are pruned
                assert not stale_tool.search(content), f"stale tool reference in {p}: {stale_tool.search(content).group(0)}"  # type: ignore[union-attr]
    ok("repo hygiene: prompts & skills valid (frontmatter, triggers, 160-line and always-loaded budgets), zero leaks/stale refs/__pycache__")


def test_readme() -> None:
    """What the README says about the command line, the harnesses, the prompts, the skills, and its own links stays true."""
    readme = (REPO / "README.md").read_text(encoding="utf-8")
    usage, setup = run(["bash", str(BOOTSTRAP), "--help"]).stdout, readme.split("\n## Skills\n")[0]
    flags = set(re.findall(r"`(--[a-z-]+)", setup)) | set(re.findall(r"bootstrap\.sh (--[a-z-]+)", setup))
    assert {"--with", "--dry-run", "--uninstall"} <= flags and all(flag in usage for flag in flags), flags
    labels = [name for h in json.loads((REPO / "harnesses.json").read_text()).values() for name in h["label"].split("/")]
    assert all(name in readme.split("\n## ")[0] for name in labels), labels
    assert all(f"\n/{p.stem} " in readme for p in (REPO / "prompts").glob("*.md")) and all(f"\n| `{p.name}` |" in readme for p in SKILLS.iterdir())
    assert all((REPO / target).exists() for target in re.findall(r"\]\((?![a-z]+:|#)([^)\s]+)\)", readme))
    ok("README: installer flags, harness names, prompts, skills, and relative links match the repository")


def main() -> int:
    print(f"occams-agentic {(REPO / 'VERSION').read_text().strip()} hermetic tests — sandbox: {TMP}")
    try:
        test_bootstrap()
        test_prompts()
        test_harness_registry()
        test_harness_ownership()
        test_harness_record()
        test_symlinked_home()
        test_project_init()
        test_wiki_lint()
        test_media_probe()
        test_media_scenes()
        test_media_clip()
        test_media_mux()
        test_media_fuse()
        test_media_check()
        test_media_analyze()
        test_transcribe()
        test_subs()
        test_standalone_skills()
        test_skill_bundles()
        test_obsidian_definition()
        test_real_repo_install()
        test_repo_hygiene()
        test_readme()
        print(f"\nALL {CASES} CASES PASSED")
        return 0
    finally:
        shutil.rmtree(TMP, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
PY
