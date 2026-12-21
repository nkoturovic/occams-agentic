#!/usr/bin/env bash
# tests/test-all.sh — hermetic test suite for occams-agentic v2.0
#
# Tests:
#   1. bin/bootstrap.sh (all manifest-v2 lifecycle, security, symlink, FIFO,
#      backup rotation, overlap-guard, and native --uninstall cases)
#   2. scripts/project-init.py (guards, --dry-run, minimal .agents/, --no-local, idempotency)
#   3. scripts/wiki-lint.py (dotted slugs, raw-link isolation, orphans, frontmatter,
#      invalid type:, unexpected root junk dirs, stale project pages, --json)
#   4. scripts/lecture-media.py (--help on all subcommands + SRT/VTT/JSON fuse unit test)
#   5. scripts/analyze-video.py (--help + argument/env validation)
#   6. scripts/transcribe (bash -n + --help + arg validation)
#
# Fully hermetic: never touches real $HOME or ~/.agents/, zero network calls.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOOTSTRAP="$REPO_ROOT/bin/bootstrap.sh"
[[ -f "$BOOTSTRAP" ]] || { echo "ERROR: $BOOTSTRAP not found" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 required" >&2; exit 1; }

TMP="$(mktemp -d /tmp/occams-agentic-test.XXXXXX)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

CASES=0
say() { printf '%s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok()  { CASES=$((CASES + 1)); say "ok $CASES - $1"; }

# --- Helpers ---------------------------------------------------------------
build_fixture_repo() {
  local dst="$1"
  mkdir -p "$dst/bin" "$dst/skills/alpha/nested" "$dst/skills/beta" \
           "$dst/scripts" "$dst/conventions" "$dst/wiki-template"
  cp "$BOOTSTRAP" "$dst/bin/bootstrap.sh"
  chmod +x "$dst/bin/bootstrap.sh"
  printf '9.9.9-test\n'             > "$dst/VERSION"
  printf 'fixture AGENTS.md v1\n'   > "$dst/AGENTS.md"
  printf 'alpha skill\n'            > "$dst/skills/alpha/SKILL.md"
  printf 'hidden=true\n'            > "$dst/skills/alpha/.hiddenrc"
  printf 'deep doc\n'               > "$dst/skills/alpha/nested/deep.md"
  printf 'beta skill\n'             > "$dst/skills/beta/SKILL.md"
  printf '#!/bin/sh\necho tool-a\n' > "$dst/scripts/tool-a.sh"; chmod +x "$dst/scripts/tool-a.sh"
  printf 'tool-b\n'                 > "$dst/scripts/tool-b.sh"
  printf 'principles v1\n'          > "$dst/conventions/principles.md"
  printf '# fixture wiki\n'         > "$dst/wiki-template/index.md"
}

new_case() {
  CASE="$TMP/$1"; SRC="$CASE/repo"; HOME_DIR="$CASE/home"; AH="$HOME_DIR/.agents"
  mkdir -p "$HOME_DIR"
  build_fixture_repo "$SRC"
}

run_bs() { HOME="$HOME_DIR" AGENTS_HOME="$AH" bash "$SRC/bin/bootstrap.sh" "$@" 2>&1; }
run_bs_or_die() { OUT="$(run_bs "$@")" || { printf '%s\n' "$OUT" >&2; die "bootstrap failed ($*)"; }; }
run_bs_expect_fail() {
  set +e; OUT="$(run_bs "$@")"; RC=$?; set -e
  [[ $RC -ne 0 ]] || { printf '%s\n' "$OUT" >&2; die "bootstrap unexpectedly succeeded ($*)"; }
}

assert_contains()     { grep -qF -- "$2" <<< "$1" || die "expected [$2] in output:\n$1"; }
assert_not_contains() { ! grep -qF -- "$2" <<< "$1" || die "expected NOT [$2] in output:\n$1"; }
assert_files_eq()     { diff "$1" "$2" >/dev/null || die "files differ: $1 vs $2"; }

manifest_path()     { printf '%s' "$AH/.occams-agentic/manifest.json"; }
manifest_keys()     { python3 -c 'import json,sys; print("\n".join(sorted(json.load(open(sys.argv[1]))["managed"])))' "$(manifest_path)"; }
manifest_field()    { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$(manifest_path)" "$1"; }
manifest_hash_for() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["managed"].get(sys.argv[2],"<absent>"))' "$(manifest_path)" "$1"; }

snapshot_tree() {
  if [[ "${2:-}" == "nomanifest" ]]; then
    ( cd "$1" && {
        find . -path './.occams-agentic/manifest.json' -prune -o -printf '%y %m %p -> %l\n' | LC_ALL=C sort
        find . -path './.occams-agentic/manifest.json' -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
      } )
  else
    ( cd "$1" && {
        find . -printf '%y %m %p -> %l\n' | LC_ALL=C sort
        find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
      } )
  fi
}

EXPECTED_MANAGED='AGENTS.md
conventions/principles.md
scripts/tool-a.sh
scripts/tool-b.sh
skills/alpha/.hiddenrc
skills/alpha/SKILL.md
skills/alpha/nested/deep.md
skills/beta/SKILL.md'

say "occams-agentic v2.0 hermetic tests — sandbox: $TMP"

# ===========================================================================
# 1. BOOTSTRAP LIFECYCLE & SECURITY TESTS
# ===========================================================================

new_case fresh
run_bs_or_die
assert_files_eq "$SRC/AGENTS.md" "$AH/AGENTS.md"
assert_files_eq "$SRC/skills/alpha/SKILL.md" "$AH/skills/alpha/SKILL.md"
[[ -f "$AH/skills/alpha/.hiddenrc" ]]        || die "dotfile not installed"
[[ -f "$AH/skills/alpha/nested/deep.md" ]]   || die "nested skill file not installed"
[[ -x "$AH/scripts/tool-a.sh" ]]             || die "exec bit lost on tool-a.sh"
[[ ! -x "$AH/scripts/tool-b.sh" ]]           || die "tool-b.sh should be non-exec"
[[ "$(manifest_field manifest_version)" == "2" ]]        || die "manifest_version != 2"
[[ "$(manifest_field version)" == "9.9.9-test" ]]        || die "manifest version wrong"
[[ "$(manifest_field source)" == "$SRC" ]]               || die "manifest source wrong"
[[ "$(manifest_keys)" == "$EXPECTED_MANAGED" ]]          || die "managed key set wrong"
[[ "$(manifest_hash_for AGENTS.md)" == "sha256:$(sha256sum "$AH/AGENTS.md" | cut -d' ' -f1)" ]] || die "hash mismatch"
[[ -z "$(find "$AH" -name '*.bak.*' -print -quit)" ]]    || die "legacy .bak.* created"
[[ ! -d "$AH/.occams-agentic/backups" ]]                 || die "backups dir created on clean install"
[[ -f "$AH/wiki/index.md" ]]                             || die "wiki template not installed"
[[ "$(manifest_hash_for wiki/index.md)" == "<absent>" ]] || die "wiki must not be in manifest"
[[ "$(stat -c '%a' "$AH/.occams-agentic")" == "700" ]]   || die ".occams-agentic not mode 700"
ok "bootstrap fresh install: v2 manifest, hashes, modes, dotfiles, wiki install-once, mode 700"

new_case idempotent
run_bs_or_die >/dev/null
inst1="$(manifest_field installed)"
printf 'legacy\n' > "$AH/scripts/tool-a.sh.bak.19990101000000"
snap1="$(snapshot_tree "$AH" nomanifest)"
run_bs_or_die --update
assert_not_contains "$OUT" "INSTALL:"
assert_not_contains "$OUT" "UPDATE:"
assert_not_contains "$OUT" "PRUNE:"
assert_not_contains "$OUT" "BACKUP:"
assert_contains "$OUT" "SKIP: AGENTS.md"
[[ "$(snapshot_tree "$AH" nomanifest)" == "$snap1" ]] || die "tree changed on idempotent rerun"
[[ "$(manifest_field installed)" == "$inst1" ]]       || die "installed ts not preserved"
[[ -f "$AH/scripts/tool-a.sh.bak.19990101000000" ]]   || die "legacy .bak deleted"
ok "bootstrap idempotent --update: tree stable, installed preserved, legacy .bak kept"

new_case customized
run_bs_or_die >/dev/null
printf 'user edit\n' >> "$AH/skills/beta/SKILL.md"
run_bs_or_die
assert_files_eq "$SRC/skills/beta/SKILL.md" "$AH/skills/beta/SKILL.md"
assert_contains "$OUT" "UPDATE: skills/beta/SKILL.md"
assert_contains "$OUT" "BACKUP: skills/beta/SKILL.md"
bak_file="$(find "$AH/.occams-agentic/backups" -type f -path '*/skills/beta/SKILL.md')"
[[ -n "$bak_file" ]] && grep -qF "user edit" "$bak_file" || die "backup missing user edit"
[[ "$(stat -c '%a' "$AH/.occams-agentic/backups")" == "700" ]] || die "backups dir not mode 700"
gen_dir="$(find "$AH/.occams-agentic/backups" -mindepth 1 -maxdepth 1 -type d)"
[[ "$(stat -c '%a' "$gen_dir")" == "700" ]] || die "backup gen dir not mode 700"
ok "bootstrap customized file: mode-700 UTC backup + atomic replace"

new_case unmanaged
mkdir -p "$AH/skills/user-skill" "$AH/skills/alpha"
printf 'mine\n' > "$AH/skills/user-skill/SKILL.md"
printf 'stray\n' > "$AH/skills/alpha/stray.txt"
run_bs_or_die >/dev/null; run_bs_or_die >/dev/null
[[ "$(cat "$AH/skills/user-skill/SKILL.md")" == "mine" ]] || die "unmanaged skill modified"
[[ "$(cat "$AH/skills/alpha/stray.txt")" == "stray" ]]    || die "stray file modified"
[[ "$(manifest_hash_for skills/user-skill/SKILL.md)" == "<absent>" ]] || die "unmanaged claimed"
ok "bootstrap unmanaged skill & stray files survive untouched"

new_case prune-clean
run_bs_or_die >/dev/null
printf 'keep\n' > "$AH/skills/beta/stray.txt"
rm "$SRC/skills/beta/SKILL.md"; rmdir "$SRC/skills/beta"
rm "$SRC/skills/alpha/nested/deep.md"; rmdir "$SRC/skills/alpha/nested"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
[[ ! -e "$AH/skills/beta/SKILL.md" && ! -e "$AH/scripts/tool-b.sh" ]] || die "dropped files not pruned"
[[ ! -e "$AH/skills/alpha/nested" ]]   || die "empty nested dir not rmdir'd"
[[ "$(cat "$AH/skills/beta/stray.txt")" == "keep" ]] || die "stray in pruned skill deleted"
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh (unmodified)"
assert_contains "$OUT" "WARN: retained skills/beta/"
[[ ! -d "$AH/.occams-agentic/backups" ]] || die "unmodified prune created backups"
ok "bootstrap unmodified prune: removed without backup, empty dirs rmdir'd, stray retained"

new_case prune-modified
run_bs_or_die >/dev/null
printf 'user mod\n' >> "$AH/scripts/tool-b.sh"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
[[ ! -e "$AH/scripts/tool-b.sh" ]] || die "modified dropped script not pruned"
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh (user-modified"
bak_file="$(find "$AH/.occams-agentic/backups" -type f -path '*/scripts/tool-b.sh')"
[[ -n "$bak_file" ]] && grep -qF "user mod" "$bak_file" || die "modified prune not backed up"
ok "bootstrap user-modified prune: backed up with content, then removed"

new_case v1-migration
run_bs_or_die >/dev/null
printf '{"version":"0.1.0","installed":"2024-01-01T00:00:00Z","files":{"skills":2}}\n' > "$(manifest_path)"
printf 'user edit\n' >> "$AH/conventions/principles.md"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
assert_contains "$OUT" "legacy v1 manifest"
assert_contains "$OUT" "Pruning disabled"
[[ -e "$AH/scripts/tool-b.sh" ]] || die "v1 run pruned unexpectedly"
bak_file="$(find "$AH/.occams-agentic/backups" -type f -path '*/conventions/principles.md')"
[[ -n "$bak_file" ]] && grep -qF "user edit" "$bak_file" || die "v1 run skipped divergent backup"
[[ "$(manifest_field manifest_version)" == "2" ]] || die "v2 manifest not written"
rm "$SRC/scripts/tool-a.sh"
run_bs_or_die
[[ ! -e "$AH/scripts/tool-a.sh" && -e "$AH/scripts/tool-b.sh" ]] || die "post-v1 prune wrong"
ok "bootstrap v1 manifest migration: no prune first run, divergent backup, prunes next run"

new_case corrupt
run_bs_or_die >/dev/null
printf 'NOT JSON{{{' > "$(manifest_path)"
printf 'user edit\n' >> "$AH/conventions/principles.md"
rm "$SRC/scripts/tool-a.sh"
run_bs_or_die
assert_contains "$OUT" "nothing will be pruned"
[[ -e "$AH/scripts/tool-a.sh" ]] || die "corrupt manifest run pruned"
[[ "$(manifest_field manifest_version)" == "2" ]] || die "manifest not repaired"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
[[ ! -e "$AH/scripts/tool-b.sh" ]] || die "prune broken after repair"
ok "bootstrap corrupt manifest: conservative no-prune + repair"

new_case dry-run
run_bs_or_die >/dev/null
printf 'user edit\n' >> "$AH/conventions/principles.md"
rm "$SRC/scripts/tool-b.sh"
mkdir -p "$SRC/skills/gamma"; printf 'gamma\n' > "$SRC/skills/gamma/SKILL.md"
printf '{"skills":["alpha"]}\n' > "$AH/skills/.skill-lock.json"
snap_before="$(snapshot_tree "$AH")"
run_bs_or_die --dry-run
assert_contains "$OUT" "INSTALL: skills/gamma/SKILL.md"
assert_contains "$OUT" "UPDATE: conventions/principles.md"
assert_contains "$OUT" "BACKUP: conventions/principles.md"
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh"
assert_contains "$OUT" "SKIP: AGENTS.md"
assert_contains "$OUT" "WARN: another manager appears to own skill 'alpha'"
[[ "$(snapshot_tree "$AH")" == "$snap_before" ]] || die "dry-run wrote to disk"
ok "bootstrap --dry-run: full plan + byte-identical tree"

new_case file-symlink
run_bs_or_die >/dev/null
printf 'TARGET\n' > "$CASE/target.txt"
rm "$AH/scripts/tool-b.sh"
ln -s "$CASE/target.txt" "$AH/scripts/tool-b.sh"
run_bs_or_die
[[ ! -L "$AH/scripts/tool-b.sh" ]] || die "file symlink not replaced"
assert_files_eq "$SRC/scripts/tool-b.sh" "$AH/scripts/tool-b.sh"
[[ "$(cat "$CASE/target.txt")" == "TARGET" ]] || die "symlink target modified"
bak_link="$(find "$AH/.occams-agentic/backups" -path '*/scripts/tool-b.sh')"
[[ -L "$bak_link" && "$(readlink "$bak_link")" == "$CASE/target.txt" ]] || die "backup not preserved as link"
ok "bootstrap managed-file symlink: backed up as link, replaced, target untouched"

new_case skill-root-symlink
run_bs_or_die >/dev/null
rm -rf "$AH/skills/beta"; mkdir -p "$CASE/elsewhere"; printf 'sentinel\n' > "$CASE/elsewhere/s.txt"
ln -s "$CASE/elsewhere" "$AH/skills/beta"
run_bs_or_die
assert_contains "$OUT" "WARN: skills/beta is a symlink — skipping this skill"
[[ -L "$AH/skills/beta" && ! -e "$CASE/elsewhere/SKILL.md" ]] || die "wrote through skill symlink"
[[ "$(manifest_hash_for skills/beta/SKILL.md)" == "<absent>" ]] || die "skipped skill claimed"
rm "$AH/skills/beta"
run_bs_or_die >/dev/null
assert_files_eq "$SRC/skills/beta/SKILL.md" "$AH/skills/beta/SKILL.md"
ok "bootstrap skill-root symlink: skipped, target untouched, installs after removal"

new_case prune-symlink-root
run_bs_or_die >/dev/null
rm "$SRC/skills/beta/SKILL.md"; rmdir "$SRC/skills/beta"
rm -rf "$AH/skills/beta"; mkdir -p "$CASE/elsewhere"; printf 'keep\n' > "$CASE/elsewhere/SKILL.md"
ln -s "$CASE/elsewhere" "$AH/skills/beta"
run_bs_or_die
assert_contains "$OUT" "PRUNE skipped: skills/beta/SKILL.md"
[[ -L "$AH/skills/beta" && "$(cat "$CASE/elsewhere/SKILL.md")" == "keep" ]] || die "prune traversed symlink"
ok "bootstrap prune under symlinked skill root: skipped, target intact"

new_case skill-lock
mkdir -p "$AH/skills"
printf '{"owner":"other","skills":["alpha"]}\n' > "$AH/skills/.skill-lock.json"
run_bs_or_die
assert_contains "$OUT" "WARN: another manager appears to own skill 'alpha'"
assert_not_contains "$OUT" "own skill 'beta'"
[[ "$(manifest_hash_for skills/.skill-lock.json)" == "<absent>" ]] || die "lock file claimed"
ok "bootstrap .skill-lock.json dual-manager warning"

new_case rotation
run_bs_or_die >/dev/null
for i in 1 2 3 4 5 6; do
  printf 'edit %d\n' "$i" >> "$AH/conventions/principles.md"
  run_bs_or_die >/dev/null
done
[[ "$(find "$AH/.occams-agentic/backups" -mindepth 1 -maxdepth 1 -type d | wc -l)" == "5" ]] || die "rotation count != 5"
grep -rqF "edit 6" "$AH/.occams-agentic/backups" || die "newest backup missing"
ok "bootstrap backup rotation: 6 runs -> newest 5 kept"

new_case rotation-mtime
run_bs_or_die >/dev/null
B="$AH/.occams-agentic/backups"; mkdir -p "$B"; chmod 700 "$B"
i=0
for n in 20240101T000000Z-2 20240101T000000Z-3 20240101T000000Z-4 20240101T000000Z-5 20240101T000000Z-6 20240101T000000Z-10; do
  mkdir -p "$B/$n"; printf 'g %s\n' "$n" > "$B/$n/m.txt"
  i=$((i + 1)); touch -d "2024-01-0$i 00:00:00" "$B/$n"
done
run_bs_or_die >/dev/null
[[ -d "$B/20240101T000000Z-10" && ! -d "$B/20240101T000000Z-2" ]] || die "mtime rotation order wrong"
ok "bootstrap backup rotation: mtime-ordered (-10 newest kept, -2 oldest dropped)"

new_case hostile-manifest
run_bs_or_die >/dev/null
printf 's1\n' > "$HOME_DIR/escape1"; printf 's2\n' > "$HOME_DIR/escape2"
rm "$SRC/scripts/tool-b.sh"
real_hash="sha256:$(sha256sum "$AH/scripts/tool-b.sh" | cut -d' ' -f1)"
for spec in '../escape1|VALID' 'skills/../../escape2|VALID' '/abs/path|VALID' $'scripts/a\tb|VALID' $'scripts/a\nb|VALID' 'scripts/c.sh|sha256:nothex' 'wiki/index.md|VALID' 'skills/alpha|VALID'; do
  hkey="${spec%|*}"; hval="${spec##*|}"
  python3 - "$hkey" "$hval" "$AH" "$real_hash" <<'PY'
import json, os, sys
k, v, ah, rh = sys.argv[1:5]
data = {"manifest_version": 2, "version": "9.9.9-test", "installed": "2024-01-01T00:00:00Z", "source": "/x",
        "managed": {"scripts/tool-b.sh": rh, k: (rh if v == "VALID" else v)}}
open(os.path.join(ah, ".occams-agentic", "manifest.json"), "w").write(json.dumps(data))
PY
  run_bs_or_die >/dev/null
  assert_contains "$OUT" "illegal managed entry"
  assert_contains "$OUT" "nothing will be pruned"
  assert_not_contains "$OUT" "PRUNE:"
  [[ "$(cat "$HOME_DIR/escape1")" == "s1" && "$(cat "$HOME_DIR/escape2")" == "s2" && -e "$AH/scripts/tool-b.sh" ]] || die "hostile entry honored"
done
ok "bootstrap hostile manifest entries: all-or-nothing corrupt, no prune, sentinels untouched"

new_case section-root-symlink
mkdir -p "$AH" "$CASE/elsewhere"; printf 's\n' > "$CASE/elsewhere/s.txt"
ln -s "$CASE/elsewhere" "$AH/skills"
run_bs_expect_fail
assert_contains "$OUT" "skills is a symlink"
[[ "$(cat "$CASE/elsewhere/s.txt")" == "s" ]] || die "section-root symlink target touched"
ok "bootstrap section-root symlink (skills): fatal pre-write"

new_case state-dir-symlink
mkdir -p "$AH/.occams-agentic" "$CASE/elsewhere"; printf 's\n' > "$CASE/elsewhere/s.txt"
ln -s "$CASE/elsewhere" "$AH/.occams-agentic/backups"
run_bs_expect_fail
assert_contains "$OUT" ".occams-agentic/backups is a symlink"
rm "$AH/.occams-agentic/backups"; rmdir "$AH/.occams-agentic"
ln -s "$CASE/elsewhere" "$AH/.occams-agentic"
run_bs_expect_fail
assert_contains "$OUT" ".occams-agentic is a symlink"
ok "bootstrap state-dir symlinks (.occams-agentic, backups): fatal pre-write"

new_case nested-ancestor
mkdir -p "$AH/skills/alpha" "$CASE/elsewhere"; printf 's\n' > "$CASE/elsewhere/s.txt"
ln -s "$CASE/elsewhere" "$AH/skills/alpha/nested"
run_bs_or_die
assert_contains "$OUT" "ancestor 'skills/alpha/nested' is a symlink"
[[ ! -e "$CASE/elsewhere/deep.md" && -L "$AH/skills/alpha/nested" ]] || die "wrote through nested symlink"
[[ "$(manifest_hash_for skills/alpha/nested/deep.md)" == "<absent>" ]] || die "nested file claimed"
assert_files_eq "$SRC/skills/alpha/SKILL.md" "$AH/skills/alpha/SKILL.md"
ok "bootstrap nested symlinked ancestor: skipped, siblings still install"

new_case overlap-guards
snap_before="$(snapshot_tree "$SRC")"
set +e; OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$SRC" bash "$SRC/bin/bootstrap.sh" 2>&1)"; RC=$?; set -e
[[ $RC -ne 0 ]] || die "AGENTS_HOME == source succeeded"
assert_contains "$OUT" "must not equal the source repo"
[[ "$(snapshot_tree "$SRC")" == "$snap_before" ]] || die "source modified"
# Non-existent tail traversal gone/../repo refused pre-write:
set +e; OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$CASE/gone/../repo" bash "$SRC/bin/bootstrap.sh" 2>&1)"; RC=$?; set -e
[[ $RC -ne 0 ]] || die "gone/../repo overlap bypass succeeded"
assert_contains "$OUT" "must not equal the source repo"
# Clone inside $AGENTS_HOME/repos/ is explicitly allowed:
CLONE_IN="$AH/repos/occams-agentic"
build_fixture_repo "$CLONE_IN"
OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$AH" bash "$CLONE_IN/bin/bootstrap.sh" 2>&1)" || { printf '%s\n' "$OUT" >&2; die "clone in repos/ rejected"; }
assert_files_eq "$CLONE_IN/AGENTS.md" "$AH/AGENTS.md"
ok "bootstrap AGENTS_HOME overlap guards (refuses repo/gone..repo; allows clone under repos/)"

new_case installed-shape
run_bs_or_die >/dev/null
rm "$SRC/scripts/tool-b.sh"
real_hash="sha256:$(sha256sum "$AH/scripts/tool-b.sh" | cut -d' ' -f1)"
for kind in newline null false number list; do
  python3 - "$kind" "$AH" "$real_hash" <<'PY'
import json, os, sys
kind, ah, rh = sys.argv[1:4]
vals = {"newline": "2024-01-01T00:00:00Z\nscripts/tool-b.sh\t" + rh, "null": None, "false": False, "number": 123, "list": ["x"]}
data = {"manifest_version": 2, "version": "9.9.9-test", "installed": vals[kind], "source": "/x", "managed": {"scripts/tool-b.sh": rh}}
open(os.path.join(ah, ".occams-agentic", "manifest.json"), "w").write(json.dumps(data))
PY
  run_bs_or_die >/dev/null
  assert_contains "$OUT" "nothing will be pruned"
  [[ -e "$AH/scripts/tool-b.sh" ]] || die "bad installed ($kind) allowed prune"
done
# Absent installed is allowed and prunes normally:
python3 - "$AH" "$real_hash" <<'PY'
import json, os, sys
ah, rh = sys.argv[1:3]
data = {"manifest_version": 2, "version": "9.9.9-test", "source": "/x", "managed": {"scripts/tool-b.sh": rh}}
open(os.path.join(ah, ".occams-agentic", "manifest.json"), "w").write(json.dumps(data))
PY
run_bs_or_die
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh"
[[ ! -e "$AH/scripts/tool-b.sh" ]] || die "absent installed failed to prune"
ok "bootstrap installed field validation: control-byte/non-string -> corrupt; absent allowed"

new_case temp-litter
run_bs_or_die >/dev/null
printf 'victim\n' > "$CASE/victim.txt"
printf 'top-junk\n' > "$AH/.occams-bootstrap-tmp.planted.0"
ln -s "$CASE/victim.txt" "$AH/scripts/.occams-bootstrap-tmp.planted.1"
ln -s "$CASE/victim.txt" "$AH/skills/alpha/.occams-bootstrap-tmp.planted.2"
printf 'junk\n' > "$AH/conventions/.occams-bootstrap-tmp.planted.3"
ln -s "$CASE/victim.txt" "$AH/scripts/keep-me-link"
printf 'keep-scratch\n' > "$AH/scratch/.occams-bootstrap-tmp.user-data"
printf 'keep-wiki\n' > "$AH/wiki/.occams-bootstrap-tmp.user-data"
printf 'keep-repos\n' > "$AH/repos/.occams-bootstrap-tmp.user-data"
run_bs_or_die >/dev/null
[[ "$(cat "$CASE/victim.txt")" == "victim" ]] || die "victim touched"
[[ ! -e "$AH/.occams-bootstrap-tmp.planted.0" && ! -L "$AH/scripts/.occams-bootstrap-tmp.planted.1" && ! -L "$AH/skills/alpha/.occams-bootstrap-tmp.planted.2" && ! -e "$AH/conventions/.occams-bootstrap-tmp.planted.3" ]] || die "temp litter remained"
[[ -L "$AH/scripts/keep-me-link" ]] || die "unmanaged symlink removed"
[[ "$(cat "$AH/scratch/.occams-bootstrap-tmp.user-data")" == "keep-scratch" ]] || die "scratch temp file touched"
[[ "$(cat "$AH/wiki/.occams-bootstrap-tmp.user-data")" == "keep-wiki" ]] || die "wiki temp file touched"
[[ "$(cat "$AH/repos/.occams-bootstrap-tmp.user-data")" == "keep-repos" ]] || die "repos temp file touched"
ok "bootstrap reserved-temp litter cleanup: managed roots cleaned; scratch/wiki/repos untouched"

new_case section-root-nondir
mkdir -p "$AH"
printf 'not a dir\n' > "$AH/.occams-agentic"
run_bs_expect_fail
assert_contains "$OUT" "not a directory"
assert_not_contains "$OUT" "Traceback"
rm "$AH/.occams-agentic"
printf 'not a dir\n' > "$AH/skills"
run_bs_expect_fail
assert_contains "$OUT" "not a directory"
assert_not_contains "$OUT" "Traceback"
rm "$AH/skills"
mkdir -p "$AH/skills"
printf 'not a dir\n' > "$AH/skills/alpha"
run_bs_or_die
assert_contains "$OUT" "not a directory"
assert_not_contains "$OUT" "Traceback"
ok "bootstrap non-directory section roots & skill ancestors fail/warn cleanly without traceback"

new_case tilde-mode-unsupported
OUT="$(HOME="$HOME_DIR" AGENTS_HOME="~/.agents" bash "$SRC/bin/bootstrap.sh" 2>&1)" || { printf '%s\n' "$OUT" >&2; die "tilde AGENTS_HOME failed"; }
[[ -f "$AH/AGENTS.md" ]] || die "tilde AGENTS_HOME did not expand to HOME/.agents"
chmod 644 "$AH/scripts/tool-a.sh"
[[ ! -x "$AH/scripts/tool-a.sh" ]] || die "failed to drop exec bit for mode-drift test"
run_bs_or_die
assert_contains "$OUT" "UPDATE: scripts/tool-a.sh (mode"
[[ -x "$AH/scripts/tool-a.sh" ]] || die "exec mode drift not restored"
rm "$SRC/scripts/tool-b.sh"
printf '{"manifest_version":3,"version":"9.9.9","managed":{}}\n' > "$(manifest_path)"
run_bs_or_die
assert_contains "$OUT" "unsupported manifest_version"
assert_not_contains "$OUT" "legacy v1 manifest"
assert_contains "$OUT" "Pruning disabled"
[[ -e "$AH/scripts/tool-b.sh" ]] || die "unsupported manifest_version pruned unexpectedly"
ok "bootstrap tilde expansion, mode-drift restoration, and unsupported manifest_version handling"

new_case mode-invariant
run_bs_or_die >/dev/null
mkdir -p "$AH/.occams-agentic/backups/20240101T000000Z" "$AH/.occams-agentic/backups/random-dir"
chmod 755 "$AH/.occams-agentic" "$AH/.occams-agentic/backups" "$AH/.occams-agentic/backups/20240101T000000Z" "$AH/.occams-agentic/backups/random-dir"
run_bs_or_die >/dev/null
[[ "$(stat -c '%a' "$AH/.occams-agentic")" == "700" && "$(stat -c '%a' "$AH/.occams-agentic/backups")" == "700" && "$(stat -c '%a' "$AH/.occams-agentic/backups/20240101T000000Z")" == "700" && "$(stat -c '%a' "$AH/.occams-agentic/backups/random-dir")" == "755" ]] || die "mode invariant failed"
ok "bootstrap mode-700 invariant re-enforced on controlled dirs only"

new_case fifo-install
run_bs_or_die >/dev/null
rm "$AH/scripts/tool-b.sh"; mkfifo "$AH/scripts/tool-b.sh"
OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$AH" timeout 30 bash "$SRC/bin/bootstrap.sh" 2>&1)" || { printf '%s\n' "$OUT" >&2; die "fifo install failed"; }
assert_contains "$OUT" "special file"
[[ -p "$AH/scripts/tool-b.sh" && "$(manifest_hash_for scripts/tool-b.sh)" == "<absent>" ]] || die "fifo install wrong"
ok "bootstrap FIFO at install path: warned, retained, not claimed, no hang"

new_case fifo-prune
run_bs_or_die >/dev/null
rm "$SRC/scripts/tool-b.sh"; rm "$AH/scripts/tool-b.sh"; mkfifo "$AH/scripts/tool-b.sh"
OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$AH" timeout 30 bash "$SRC/bin/bootstrap.sh" 2>&1)" || { printf '%s\n' "$OUT" >&2; die "fifo prune failed"; }
assert_contains "$OUT" "PRUNE skipped: scripts/tool-b.sh"
[[ -p "$AH/scripts/tool-b.sh" ]] || die "fifo removed during prune"
ok "bootstrap FIFO at prune path: warned, retained, never hashed, no hang"

new_case uninstall-normal
run_bs_or_die >/dev/null
mkdir -p "$AH/skills/user-own"; printf 'keep\n' > "$AH/skills/user-own/SKILL.md"
snap_pre="$(snapshot_tree "$AH")"
run_bs_or_die --uninstall --dry-run
assert_contains "$OUT" "REMOVE: file AGENTS.md"
[[ "$(snapshot_tree "$AH")" == "$snap_pre" ]] || die "--uninstall --dry-run modified disk"
run_bs_or_die --uninstall
assert_contains "$OUT" "removed file AGENTS.md"
[[ ! -e "$AH/AGENTS.md" && ! -e "$AH/skills/alpha/SKILL.md" && ! -e "$AH/scripts/tool-a.sh" && ! -d "$AH/.occams-agentic" ]] || die "managed files/state survived uninstall"
[[ -f "$AH/wiki/index.md" && -d "$AH/repos" && -d "$AH/scratch" && -f "$AH/skills/user-own/SKILL.md" ]] || die "user data removed by uninstall"
ok "bootstrap native --uninstall (--dry-run + real): managed removed, wiki/repos/scratch/user-skills preserved"

new_case uninstall-hostile
run_bs_or_die >/dev/null
printf 'edit\n' >> "$AH/conventions/principles.md"
run_bs_or_die >/dev/null
mkdir -p "$CASE/outside"; printf 'victim\n' > "$CASE/victim.txt"
ln -s "$CASE/victim.txt" "$CASE/outside/file"
ln -s "$CASE/outside" "$AH/skills/x"
python3 - "$AH" <<'PY'
import json, os, sys
mp = os.path.join(sys.argv[1], ".occams-agentic", "manifest.json")
d = json.load(open(mp)); d["managed"]["skills/x/file"] = "sha256:" + "0"*64
open(mp, "w").write(json.dumps(d))
PY
run_bs_expect_fail --uninstall
assert_contains "$OUT" "escapes home"
[[ -L "$CASE/outside/file" && "$(cat "$CASE/victim.txt")" == "victim" && -L "$AH/skills/x" ]] || die "outside touched on hostile uninstall"
[[ -f "$AH/AGENTS.md" && -f "$(manifest_path)" && -d "$AH/.occams-agentic/backups" ]] || die "partial deletion despite all-or-nothing refusal"
ok "bootstrap native --uninstall hostile escaping parent: refused all-or-nothing"

# ===========================================================================
# 2. PROJECT-INIT.PY TESTS
# ===========================================================================

PI_CASE="$TMP/project-init"
PI_HOME="$PI_CASE/home"; PI_AH="$PI_HOME/.agents"; PI_PROJ="$PI_CASE/my-app"
mkdir -p "$PI_HOME" "$PI_PROJ"
git -C "$PI_PROJ" init --quiet
# Install real wiki-template into PI_AH via real bootstrap
HOME="$PI_HOME" AGENTS_HOME="$PI_AH" bash "$REPO_ROOT/bin/bootstrap.sh" >/dev/null

# Guard against $HOME and /
set +e
OUT="$(HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 "$REPO_ROOT/scripts/project-init.py" --project-path "$PI_HOME" 2>&1)"; RC1=$?
OUT2="$(HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 "$REPO_ROOT/scripts/project-init.py" --project-path "/" 2>&1)"; RC2=$?
set -e
[[ $RC1 -ne 0 && $RC2 -ne 0 ]] || die "project-init failed to guard HOME or /"

# --dry-run writes nothing
OUT="$(HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 "$REPO_ROOT/scripts/project-init.py" --project-path "$PI_PROJ" --dry-run 2>&1)"
assert_contains "$OUT" "[DRY-RUN]"
[[ ! -e "$PI_PROJ/AGENTS.md" && ! -e "$PI_PROJ/.agents" && ! -e "$PI_AH/wiki/projects/my-app.md" ]] || die "project-init --dry-run wrote files"

# Full init creates minimal .agents/ + global wiki entry and passes wiki-lint 0/0
HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 "$REPO_ROOT/scripts/project-init.py" --project-path "$PI_PROJ" >/dev/null
[[ -f "$PI_PROJ/AGENTS.md" && -f "$PI_PROJ/.agents/wiki/index.md" && -f "$PI_PROJ/.agents/wiki/log.md" ]] || die "missing minimal local files"
[[ -L "$PI_PROJ/.agents/wiki/raw/repos" && "$(readlink "$PI_PROJ/.agents/wiki/raw/repos")" == "../../repos" ]] || die "raw/repos symlink missing"
[[ ! -e "$PI_PROJ/.agents/wiki/AGENTS.md" && ! -e "$PI_PROJ/.agents/wiki/comparisons" ]] || die "bloated dirs/AGENTS.md created"
grep -qF ".agents/" "$PI_PROJ/.gitignore" || die ".gitignore not updated"
[[ -f "$PI_AH/wiki/projects/my-app.md" ]] && grep -qF "[[my-app]]" "$PI_AH/wiki/index.md" || die "global wiki not updated"
head -n 10 "$PI_AH/wiki/log.md" | grep -qF "init-project | my-app" || die "log.md not prepended newest-first"
# Lint check: 0 errors, 0 warnings!
LINT_JSON="$(HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 "$REPO_ROOT/scripts/wiki-lint.py" --json)"
python3 -c 'import json,sys; c=json.loads(sys.argv[1])["counts"]; assert c["error"]==0 and c["warning"]==0, c' "$LINT_JSON"

# --no-local creates global wiki only
PI_NOLOCAL="$PI_CASE/remote-app"; mkdir -p "$PI_NOLOCAL"
HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 -B "$REPO_ROOT/scripts/project-init.py" --project-path "$PI_NOLOCAL" --no-local --quiet
[[ ! -e "$PI_NOLOCAL/AGENTS.md" && ! -e "$PI_NOLOCAL/.agents" && -f "$PI_AH/wiki/projects/remote-app.md" ]] || die "--no-local failed"
# Aliased link [[slug|Label]] already in index.md must not produce a duplicate entry:
PI_ALIAS="$PI_CASE/aliased-app"; mkdir -p "$PI_ALIAS"
printf '\n- [[aliased-app|Aliased App]] — existing\n' >> "$PI_AH/wiki/index.md"
HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 -B "$REPO_ROOT/scripts/project-init.py" --project-path "$PI_ALIAS" --no-local --quiet
[[ "$(grep -c "aliased-app" "$PI_AH/wiki/index.md")" == "1" ]] || die "aliased link caused duplicate index entry"
# Root-anchored /.agents/ and /.agents in .gitignore must not be duplicated:
for gi_pat in "/.agents/" "/.agents"; do
  PI_GI="$PI_CASE/gi-${gi_pat//\//_}"; mkdir -p "$PI_GI"
  git -C "$PI_GI" init --quiet
  printf '%s\n' "$gi_pat" > "$PI_GI/.gitignore"
  HOME="$PI_HOME" AGENTS_HOME="$PI_AH" python3 -B "$REPO_ROOT/scripts/project-init.py" --project-path "$PI_GI" --quiet
  [[ "$(cat "$PI_GI/.gitignore")" == "$gi_pat" ]] || die "project-init duplicated gitignore entry for $gi_pat"
done
ok "project-init.py: guards, --dry-run, minimal .agents/, --no-local, aliased-link dedup, root-anchored gitignore, passes wiki-lint 0/0"

# ===========================================================================
# 3. WIKI-LINT.PY TESTS
# ===========================================================================

WL="$TMP/wiki-lint/wiki"
WL_REPO="$TMP/wiki-lint/proj-repo"
mkdir -p "$WL/concepts" "$WL/projects" "$WL/raw/articles" "$WL_REPO"
git -C "$WL_REPO" init --quiet
GIT_AUTHOR_DATE="2026-06-15T12:00:00Z" GIT_COMMITTER_DATE="2026-06-15T12:00:00Z" \
  git -C "$WL_REPO" -c user.name=Test -c user.email=t@e.com commit --allow-empty -m init --quiet
printf '# Raw README\n' > "$WL/raw/README.md"
printf '# Raw Doc\n' > "$WL/raw/articles/raw-doc.md"
printf '# Log\n' > "$WL/log.md"
printf '# Overview\n' > "$WL/overview.md"
cat > "$WL/index.md" <<'MD'
# Index
- [[overview]]
- [[foo.v2]]
- [[demo-proj]]
- [[raw/README]]
- [[raw/articles/raw-doc]]
- [[log]]
MD
cat > "$WL/concepts/foo.v2.md" <<'MD'
---
summary: "Dotted slug test"
type: concept
related:
  - overview
sources: [raw/articles/raw-doc.md, https://example.com/raw/not-local, session notes]
created: 2026-01-01
updated: 2026-06-20
---
# Foo v2
See [[overview]], [[raw/articles/raw-doc]], and [[log]].
Ignore `[[inline-fake]]` and:
```
[[fenced-fake]]
```
MD
cat > "$WL/projects/demo-proj.md" <<MD
---
summary: "Demo project"
type: project
created: 2026-01-01
updated: 2026-06-20
---
- Path: \`$WL_REPO\`
## References
- [ref: session 2026-06-20]
MD

CLEAN_OUT="$(python3 "$REPO_ROOT/scripts/wiki-lint.py" --wiki-dir "$WL" --json)"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["counts"]["error"]==0 and d["counts"]["warning"]==0, d' "$CLEAN_OUT"

# Now inject EVERY error/warning condition and verify each is caught:
mkdir -p "$WL/Clippings" "$WL/Untitled"
cat > "$WL/concepts/bad.md" <<'MD'
---
summary: "Broken page"
type: bogus-type
---
Bare raw link must NOT resolve: [[raw-doc]] and dead link: [[nope]].
MD
cat > "$WL/projects/stale.md" <<MD
---
summary: "Stale + missing"
type: project
created: 2026-01-01
updated: 2026-01-02
---
- Path: \`$WL_REPO\`
MD
cat > "$WL/projects/gone.md" <<'MD'
---
summary: "Missing path"
type: project
created: 2026-01-01
updated: 2026-06-20
---
- Path: `/nonexistent/occams-test-path-xyz`
MD
cat > "$WL/concepts/bad-dates-and-related.md" <<'MD'
---
summary: "Bad ISO dates and non-list related"
type: concept
related: overview
created: 2026-02-30
updated: YYYY-MM-DD
---
See [[overview]].
MD
cat > "$WL/concepts/broken-related.md" <<'MD'
---
summary: "Unresolved related slugs"
type: concept
related: [overview, no-such-page, raw/README]
created: 2026-01-01
updated: 2026-06-20
---
See [[overview]].
MD
mkdir -p "$WL/patterns"
cat > "$WL/concepts/dup.md" <<'MD'
---
summary: "Dup in concepts"
type: concept
sources: [raw/missing.md, https://example.com/ok, plain note]
created: 2026-01-01
updated: 2026-06-20
---
See [[overview]] and qualified [[patterns/dup]].
MD
cat > "$WL/patterns/dup.md" <<'MD'
---
summary: "Dup in patterns"
type: pattern
sources: [raw/articles/raw-doc.md]
created: 2026-01-01
updated: 2026-06-20
---
Ambiguous bare link: [[dup]].
MD
BAD_OUT="$(python3 -B "$REPO_ROOT/scripts/wiki-lint.py" --wiki-dir "$WL" --json)"
python3 -B - "$BAD_OUT" <<'PY'
import json, sys
findings = json.loads(sys.argv[1])["findings"]
cats = {f["category"] for f in findings}
msgs = "\n".join(f["message"] for f in findings)
for req in (
    "unexpected-dir", "dead-link", "ambiguous-link", "orphan", "frontmatter", "frontmatter-type",
    "frontmatter-date", "frontmatter-related", "broken-related-slug", "broken-source",
    "stale-project-page", "project-path",
):
    assert req in cats, f"missing category {req} in {cats}"
assert "[[raw-doc]]" in msgs, "bare raw-doc link should be flagged dead"
assert "Clippings/" in msgs and "Untitled/" in msgs, "junk dirs not caught"
assert "inline-fake" not in msgs and "fenced-fake" not in msgs, "code blocks not stripped"
assert "YYYY-MM-DD" in msgs and "2026-02-30" in msgs, "invalid/placeholder dates not caught"
assert "related: must be a YAML list" in msgs, "non-list related not caught"
assert "no-such-page" in msgs and "raw/README" in msgs, "broken related slugs not caught"
broken_srcs = [f["message"] for f in findings if f["category"] == "broken-source"]
assert any("raw/missing.md" in m for m in broken_srcs), broken_srcs
assert not any("example.com" in m or "plain note" in m for m in broken_srcs), broken_srcs
ambig = [f["message"] for f in findings if f["category"] == "ambiguous-link"]
assert any("[[dup]]" in m and "concepts/dup.md" in m and "patterns/dup.md" in m for m in ambig), ambig
assert not any("[[patterns/dup]]" in m for m in ambig), ambig
PY
# Missing index.md returns exit code 1 with error:
set +e
ERR_OUT="$(python3 -B "$REPO_ROOT/scripts/wiki-lint.py" --wiki-dir "$TMP/empty-wiki" --json 2>&1)"; RC_ERR=$?
set -e
[[ $RC_ERR -eq 1 ]] || die "missing index.md should exit 1, got $RC_ERR"
assert_contains "$ERR_OUT" "Missing index file"
ok "wiki-lint.py: dotted slugs, raw isolation, code-strip, orphans, types, ISO dates, related/sources, ambiguous links, junk dirs, staleness, --json"

# ===========================================================================
# 4. LECTURE-MEDIA.PY TESTS
# ===========================================================================

python3 "$REPO_ROOT/scripts/lecture-media.py" --help >/dev/null
python3 "$REPO_ROOT/scripts/lecture-media.py" scenes --help >/dev/null
python3 "$REPO_ROOT/scripts/lecture-media.py" fuse --help >/dev/null
python3 "$REPO_ROOT/scripts/lecture-media.py" clips --help >/dev/null

LM="$TMP/lecture-media"; mkdir -p "$LM"
cat > "$LM/talk.srt" <<'SRT'
1
00:00:02,000 --> 00:00:10,000
Welcome to the lecture on calculus.

2
00:00:55,000 --> 00:01:10,000
Transition sentence before section two.

3
00:01:15,000 --> 00:01:40,000
Core theorem proof details.
SRT
cat > "$LM/talk.vtt" <<'VTT'
WEBVTT

00:02.000 --> 00:10.000
Welcome to VTT.

01:15.000 --> 01:40.000
VTT theorem details.
VTT
cat > "$LM/talk.json" <<'JSON'
{"segments":[{"start":2.0,"end":10.0,"text":"JSON welcome"},{"start":75.0,"end":100.0,"text":"JSON proof"}]}
JSON
cat > "$LM/scenes.json" <<'JSON'
{
  "video": "/nonexistent/offline-test.mp4",
  "duration_seconds": 180.0,
  "scenes": [
    {"scene_id": 1, "start_seconds": 0.0, "end_seconds": 65.0, "midpoint_seconds": 32.5, "keyframe": "keyframes/frame_001.jpg"},
    {"scene_id": 2, "start_seconds": 65.0, "end_seconds": 120.0, "midpoint_seconds": 92.5, "keyframe": "keyframes/frame_002.jpg"}
  ]
}
JSON
cat > "$LM/segments.json" <<'JSON'
{
  "lecture": {"title": "Calc 101", "language": "en"},
  "sections": [
    {"section_id": 1, "title": "Intro", "start_seconds": 0, "end_seconds": 60},
    {"section_id": 2, "title": "Theorem", "start_seconds": 60, "end_seconds": 120},
    {"section_id": 3, "title": "Q&A (No Visual)", "start_seconds": 125, "end_seconds": 170}
  ]
}
JSON

python3 "$REPO_ROOT/scripts/lecture-media.py" fuse \
  --transcript "$LM/talk.srt" --scenes "$LM/scenes.json" --segments "$LM/segments.json" --out "$LM/fused-srt.json" 2>/dev/null
python3 "$REPO_ROOT/scripts/lecture-media.py" fuse \
  --transcript "$LM/talk.vtt" --scenes "$LM/scenes.json" --segments "$LM/segments.json" --out "$LM/fused-vtt.json" 2>/dev/null
python3 "$REPO_ROOT/scripts/lecture-media.py" fuse \
  --transcript "$LM/talk.json" --scenes "$LM/scenes.json" --segments "$LM/segments.json" --out "$LM/fused-json.json" 2>/dev/null

python3 -B - "$LM/fused-srt.json" "$LM/fused-vtt.json" "$LM/fused-json.json" <<'PY'
import json, os, sys
srt = json.load(open(sys.argv[1]))
assert srt["total_segments"] == 3
s1, s2, s3 = srt["segments"]
assert s1["scene"]["scene_id"] == 1 and s1["has_visual"] is True
assert s1["keyframe"] and os.path.isabs(s1["keyframe"]), s1
assert s2["scene"]["scene_id"] == 2 and s2["has_visual"] is True
# 15s backward padding on section 2 (starts 60s) must capture cue at 55s:
assert "Transition sentence" in s2["transcript_excerpt"] and "Core theorem" in s2["transcript_excerpt"]
assert s3["scene"] is None and s3["has_visual"] is False
vtt = json.load(open(sys.argv[2]))
assert "Welcome to VTT." in vtt["segments"][0]["transcript_excerpt"]
js = json.load(open(sys.argv[3]))
assert "JSON proof" in js["segments"][1]["transcript_excerpt"]
PY
# Input validation regression tests (no ZeroDivisionError or uncaught traceback):
touch "$LM/dummy.mp4"
set +e
LM_OUT1="$(python3 -B "$REPO_ROOT/scripts/lecture-media.py" scenes "$LM/dummy.mp4" --out "$LM/sc_bad" --max-frames 0 2>&1)"; LM_RC1=$?
LM_OUT2="$(python3 -B "$REPO_ROOT/scripts/lecture-media.py" clips "$LM/dummy.mp4" --segments "$LM/fused-srt.json" --out "$LM/cl_bad" --max-mb 0 2>&1)"; LM_RC2=$?
cat > "$LM/bad_seg.json" <<'JSON'
{"sections":[{"section_id":1,"title":"Reversed","start_seconds":30,"end_seconds":10}]}
JSON
LM_OUT3="$(python3 -B "$REPO_ROOT/scripts/lecture-media.py" fuse --transcript "$LM/talk.srt" --scenes "$LM/scenes.json" --segments "$LM/bad_seg.json" --out "$LM/bad_fused.json" 2>&1)"; LM_RC3=$?
set -e
[[ $LM_RC1 -ne 0 && $LM_RC2 -ne 0 && $LM_RC3 -ne 0 ]] || die "lecture-media validation failed ($LM_RC1/$LM_RC2/$LM_RC3)"
assert_contains "$LM_OUT1" "--max-frames"
assert_not_contains "$LM_OUT1" "ZeroDivisionError"
assert_not_contains "$LM_OUT1" "Traceback"
assert_contains "$LM_OUT2" "--max-mb"
assert_contains "$LM_OUT3" "invalid time range"
# Mock ffmpeg failure when all keyframe extractions fail -> scenes returns non-zero:
LM_MOCK="$LM/mock_fail_bin"; mkdir -p "$LM_MOCK"
cat > "$LM_MOCK/ffprobe" <<'SH'
#!/usr/bin/env bash
echo "10.0"
SH
cat > "$LM_MOCK/ffmpeg" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "$arg" == "-frames:v" ]]; then exit 1; fi
done
echo "pts_time:0.0" >&2
exit 0
SH
chmod +x "$LM_MOCK/ffprobe" "$LM_MOCK/ffmpeg"
set +e
LM_OUT4="$(PATH="$LM_MOCK:$PATH" python3 -B "$REPO_ROOT/scripts/lecture-media.py" scenes "$LM/dummy.mp4" --out "$LM/sc_fail_kf" --max-frames 2 2>&1)"; LM_RC4=$?
set -e
[[ $LM_RC4 -ne 0 ]] || die "lecture-media scenes succeeded despite all keyframes failing"
assert_contains "$LM_OUT4" "all keyframe extractions failed"
# Mock ffmpeg failure in detect_scene_ts slices stderr tail (not head banner) & passes -hide_banner:
LM_MOCK_TAIL="$LM/mock_tail_bin"; mkdir -p "$LM_MOCK_TAIL"
cat > "$LM_MOCK_TAIL/ffprobe" <<'SH'
#!/usr/bin/env bash
echo "10.0"
SH
cat > "$LM_MOCK_TAIL/ffmpeg" <<'SH'
#!/usr/bin/env bash
[[ "$1" == "-hide_banner" ]] || { echo "MISSING_HIDE_BANNER" >&2; exit 2; }
printf '%0.sX' {1..400} >&2
printf '\nTAIL_SCENE_ERROR_MARKER\n' >&2
exit 1
SH
chmod +x "$LM_MOCK_TAIL/ffprobe" "$LM_MOCK_TAIL/ffmpeg"
set +e
LM_OUT5="$(PATH="$LM_MOCK_TAIL:$PATH" python3 -B "$REPO_ROOT/scripts/lecture-media.py" scenes "$LM/dummy.mp4" --out "$LM/sc_fail_tail" --max-frames 2 2>&1)"; LM_RC5=$?
set -e
[[ $LM_RC5 -ne 0 ]] || die "lecture-media scenes succeeded despite scene detect failure"
assert_contains "$LM_OUT5" "TAIL_SCENE_ERROR_MARKER"
assert_not_contains "$LM_OUT5" "MISSING_HIDE_BANNER"
# Mock ffmpeg final pass failing after writing > max_bytes returns "error" (not "oversize") and unlinks partial file:
LM_MOCK_CLIP="$LM/mock_clip_fail_bin"; mkdir -p "$LM_MOCK_CLIP"
cat > "$LM_MOCK_CLIP/ffmpeg" <<'SH'
#!/usr/bin/env bash
if [[ "${2:-}" == "-encoders" ]]; then echo "libx264"; exit 0; fi
out="${@: -1}"
dd if=/dev/zero of="$out" bs=1024 count=4 2>/dev/null
exit 1
SH
chmod +x "$LM_MOCK_CLIP/ffmpeg"
cat > "$LM/clip_fail_fused.json" <<'JSON'
{"segments":[{"segment_id":1,"has_visual":true,"section":{"start_seconds":0,"end_seconds":2}}]}
JSON
PATH="$LM_MOCK_CLIP:$PATH" python3 -B "$REPO_ROOT/scripts/lecture-media.py" clips "$LM/dummy.mp4" \
  --segments "$LM/clip_fail_fused.json" --out "$LM/clips_fail_out" --max-mb 0.001 2>/dev/null
python3 -B - "$LM/clip_fail_fused.json" "$LM/clips_fail_out" <<'PY'
import json, os, sys
seg = json.load(open(sys.argv[1]))["segments"][0]
assert seg["clip_status"] == "error", seg
assert seg["clip_path"] is None, seg
assert not os.listdir(sys.argv[2]), os.listdir(sys.argv[2])
PY
# Real ffmpeg smoke test on a tiny 2s synthetic video (when ffmpeg is installed):
if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
  ffmpeg -y -v error -f lavfi -i color=c=navy:s=160x120:d=2 -f lavfi -i anullsrc=r=16000:cl=mono -t 2 \
    -c:v mpeg4 -c:a aac "$LM/tiny.mp4"
  python3 -B "$REPO_ROOT/scripts/lecture-media.py" scenes "$LM/tiny.mp4" --out "$LM/sc_out" --max-frames 4 2>/dev/null
  [[ -f "$LM/sc_out/scenes.json" ]] || die "scenes.json not created"
  cat > "$LM/tiny_seg.json" <<'JSON'
{"sections":[{"section_id":1,"title":"Part 1","start_seconds":0,"end_seconds":2}]}
JSON
  python3 -B "$REPO_ROOT/scripts/lecture-media.py" fuse \
    --transcript "$LM/talk.srt" --scenes "$LM/sc_out/scenes.json" --segments "$LM/tiny_seg.json" \
    --out "$LM/tiny_fused.json" --no-refine 2>/dev/null
  python3 -B "$REPO_ROOT/scripts/lecture-media.py" clips "$LM/tiny.mp4" \
    --segments "$LM/tiny_fused.json" --out "$LM/clips_out" --max-mb 10 2>/dev/null
  python3 -B - "$LM/tiny_fused.json" <<'PY'
import json, os, sys
seg = json.load(open(sys.argv[1]))["segments"][0]
assert seg["clip_status"] in ("ok", "re_encoded"), seg
assert seg["clip_path"] and os.path.isabs(seg["clip_path"]) and os.path.isfile(seg["clip_path"]), seg
PY
fi
ok "lecture-media.py: --help, SRT/VTT/JSON fuse, input validation, all-fail non-zero, resolved paths, ffmpeg smoke"

# ===========================================================================
# 5. ANALYZE-VIDEO.PY TESTS
# ===========================================================================

AV_HELP="$(python3 -B "$REPO_ROOT/scripts/analyze-video.py" --help 2>&1)"
assert_contains "$AV_HELP" "Environment:"
assert_contains "$AV_HELP" "OPENROUTER_API_KEY"
assert_contains "$AV_HELP" "OPENAI_API_KEY"
assert_contains "$AV_HELP" "VIDEO_API_BASE"
assert_contains "$AV_HELP" "VIDEO_API_KEY"
assert_contains "$AV_HELP" "VIDEO_MODEL"
set +e
OUT="$(python3 -B "$REPO_ROOT/scripts/analyze-video.py" /nonexistent/file.mp4 2>&1)"; RC1=$?
touch "$TMP/empty.mp4"
OUT2="$(env -u OPENROUTER_API_KEY -u VIDEO_API_KEY -u OPENAI_API_KEY -u VIDEO_API_BASE python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" 2>&1)"; RC2=$?
OUT3="$(VIDEO_API_KEY=dummy python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" --max-mb -1 2>&1)"; RC3=$?
# Cross-host & scheme key isolation tests (must fail without sending wrong provider's key or over http://):
OUT4="$(env -u VIDEO_API_KEY -u OPENAI_API_KEY OPENROUTER_API_KEY=or-secret VIDEO_API_BASE=http://127.0.0.1:1/v1 python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" 2>&1)"; RC4=$?
OUT5="$(env -u VIDEO_API_KEY -u OPENAI_API_KEY OPENROUTER_API_KEY=or-secret VIDEO_API_BASE=https://evil.example/openrouter.ai/v1 python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" 2>&1)"; RC5=$?
OUT6="$(env -u VIDEO_API_KEY -u OPENROUTER_API_KEY -u VIDEO_API_BASE OPENAI_API_KEY=oai-secret python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" 2>&1)"; RC6=$?
OUT7="$(env -u VIDEO_API_KEY -u OPENAI_API_KEY OPENROUTER_API_KEY=or-secret VIDEO_API_BASE=https://api.openai.com/v1 python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" 2>&1)"; RC7=$?
OUT_HTTP_OR="$(env -u VIDEO_API_KEY -u OPENAI_API_KEY OPENROUTER_API_KEY=or-secret VIDEO_API_BASE=http://openrouter.ai/api/v1 python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" 2>&1)"; RC_HTTP_OR=$?
OUT_HTTP_OAI="$(env -u VIDEO_API_KEY -u OPENROUTER_API_KEY OPENAI_API_KEY=oai-secret VIDEO_API_BASE=http://api.openai.com/v1 python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" 2>&1)"; RC_HTTP_OAI=$?
set -e
[[ $RC1 -ne 0 && $RC2 -ne 0 && $RC3 -ne 0 && $RC4 -ne 0 && $RC5 -ne 0 && $RC6 -ne 0 && $RC7 -ne 0 && $RC_HTTP_OR -ne 0 && $RC_HTTP_OAI -ne 0 ]] || die "analyze-video.py validation failed ($RC1/$RC2/$RC3/$RC4/$RC5/$RC6/$RC7/$RC_HTTP_OR/$RC_HTTP_OAI)"
assert_contains "$OUT" "file not found"
assert_contains "$OUT2" "VIDEO_API_KEY"
assert_contains "$OUT3" "--max-mb"
assert_contains "$OUT4" "http://127.0.0.1"
assert_contains "$OUT5" "https://evil.example"
assert_contains "$OUT6" "OPENROUTER_API_KEY"
assert_contains "$OUT7" "OPENAI_API_KEY"
assert_contains "$OUT_HTTP_OR" "VIDEO_API_KEY"
assert_contains "$OUT_HTTP_OR" "http://openrouter.ai"
assert_contains "$OUT_HTTP_OAI" "VIDEO_API_KEY"
assert_contains "$OUT_HTTP_OAI" "http://api.openai.com"
# Local loopback HTTP server tests: explicit VIDEO_API_KEY works on http://127.0.0.1,
# and non-JSON HTTP-200 / message:null fail cleanly with Error: and zero traceback:
python3 -B - "$REPO_ROOT/scripts/analyze-video.py" "$TMP/empty.mp4" <<'PY'
import http.server, json, os, subprocess, sys, threading

script, video = sys.argv[1:3]
seen_auth = []

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        if n:
            self.rfile.read(n)
        seen_auth.append(self.headers.get("Authorization"))
        if self.path.startswith("/ok/"):
            body = json.dumps({"choices": [{"message": {"content": "loopback video ok"}}]}).encode()
            ctype = "application/json"
        elif self.path.startswith("/html/"):
            body = b"<html><body>502 proxy page with 200 status</body></html>"
            ctype = "text/html"
        elif self.path.startswith("/nullmsg/"):
            body = json.dumps({"choices": [{"message": None}]}).encode()
            ctype = "application/json"
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
try:
    base_env = {k: v for k, v in os.environ.items() if k not in ("OPENROUTER_API_KEY", "OPENAI_API_KEY", "VIDEO_API_KEY", "VIDEO_API_BASE")}
    env_ok = {**base_env, "VIDEO_API_BASE": f"http://127.0.0.1:{port}/ok/v1", "VIDEO_API_KEY": "explicit-local-key"}
    r_ok = subprocess.run([sys.executable, "-B", script, video], env=env_ok, capture_output=True, text=True)
    assert r_ok.returncode == 0, f"expected ok, got {r_ok.returncode}: {r_ok.stderr}"
    assert r_ok.stdout.strip() == "loopback video ok", r_ok.stdout
    assert seen_auth[-1] == "Bearer explicit-local-key", seen_auth

    env_html = {**base_env, "VIDEO_API_BASE": f"http://127.0.0.1:{port}/html/v1", "VIDEO_API_KEY": "explicit-local-key"}
    r_html = subprocess.run([sys.executable, "-B", script, video], env=env_html, capture_output=True, text=True)
    assert r_html.returncode != 0, "expected non-JSON HTTP-200 failure"
    assert "Error:" in r_html.stderr and "Traceback" not in r_html.stderr, r_html.stderr

    env_null = {**base_env, "VIDEO_API_BASE": f"http://127.0.0.1:{port}/nullmsg/v1", "VIDEO_API_KEY": "explicit-local-key"}
    r_null = subprocess.run([sys.executable, "-B", script, video], env=env_null, capture_output=True, text=True)
    assert r_null.returncode != 0, "expected message:null failure"
    assert "Error:" in r_null.stderr and "Traceback" not in r_null.stderr, r_null.stderr
finally:
    srv.shutdown()
    srv.server_close()
PY
# Compress failure error reporting (no misleading 0.0 MB when all ffmpeg passes fail):
AV_MOCK="$TMP/av_mock"; mkdir -p "$AV_MOCK"
cat > "$AV_MOCK/ffmpeg" <<'SH'
#!/usr/bin/env bash
if [[ "${2:-}" == "-encoders" ]]; then echo "libx264"; exit 0; fi
echo "mock ffmpeg decode error" >&2
exit 1
SH
chmod +x "$AV_MOCK/ffmpeg"
dd if=/dev/zero of="$TMP/big.mp4" bs=1024 count=20 2>/dev/null
set +e
OUT8="$(PATH="$AV_MOCK:$PATH" VIDEO_API_KEY=dummy python3 -B "$REPO_ROOT/scripts/analyze-video.py" "$TMP/big.mp4" --max-mb 0.001 --compress 2>&1)"; RC8=$?
set -e
[[ $RC8 -ne 0 ]] || die "analyze-video.py --compress succeeded despite failing ffmpeg"
assert_contains "$OUT8" "mock ffmpeg decode error"
assert_not_contains "$OUT8" "(0.0 MB)"
# Positive/negative hostname parsing & key-priority unit checks (stdlib, zero network):
python3 -B - "$REPO_ROOT/scripts/analyze-video.py" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("av", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
assert mod.endpoint_hostname("https://OPENROUTER.AI/api/v1/chat/completions") == "openrouter.ai"
assert mod.endpoint_hostname("https://evil.example/openrouter.ai/v1/chat/completions") == "evil.example"
orig = dict(os.environ)
try:
    for k in ("VIDEO_API_BASE", "VIDEO_API_KEY", "OPENROUTER_API_KEY", "OPENAI_API_KEY"):
        os.environ.pop(k, None)
    os.environ["OPENROUTER_API_KEY"] = "or-key"
    os.environ["OPENAI_API_KEY"] = "oai-key"
    os.environ["VIDEO_API_BASE"] = "https://OPENROUTER.AI/api/v1"
    ep, key = mod.resolve_endpoint()
    assert key == "or-key" and ep.endswith("/chat/completions")
    os.environ["VIDEO_API_BASE"] = "https://api.openai.com/v1"
    _, key = mod.resolve_endpoint()
    assert key == "oai-key"
    os.environ["VIDEO_API_KEY"] = "override-key"
    _, key = mod.resolve_endpoint()
    assert key == "override-key"
finally:
    os.environ.clear()
    os.environ.update(orig)
PY
ok "analyze-video.py: --help, validation, cross-host key isolation, compress error reporting"

# ===========================================================================
# 6. TRANSCRIBE TESTS
# ===========================================================================

bash -n "$REPO_ROOT/scripts/transcribe"
bash -n "$REPO_ROOT/bin/bootstrap.sh"
OUT="$("$REPO_ROOT/scripts/transcribe" --help 2>&1)"
assert_contains "$OUT" "--download-model"
assert_contains "$OUT" "WHISPER_NIX_FLAKE"
set +e
OUT2="$("$REPO_ROOT/scripts/transcribe" /nonexistent/audio.mp3 2>&1)"; RC1=$?
touch "$TMP/sample.wav"
OUT3="$("$REPO_ROOT/scripts/transcribe" "$TMP/sample.wav" --format bogus 2>&1)"; RC2=$?
set -e
[[ $RC1 -ne 0 && $RC2 -ne 0 ]] || die "transcribe validation failed ($RC1/$RC2)"
assert_contains "$OUT2" "File not found"
assert_contains "$OUT3" "Invalid --format"
# Verify backend priority & zero implicit nix fallback when WHISPER_NIX_FLAKE is unset:
MOCKBIN="$TMP/mockbin"; mkdir -p "$MOCKBIN"
for tool in bash env dirname basename mkdir mktemp rm mv cat printf uname; do
  ln -s "$(command -v "$tool")" "$MOCKBIN/$tool"
done
printf '#!/usr/bin/env bash\necho "NIX_SHOULD_NOT_RUN" >&2; exit 99\n' > "$MOCKBIN/nix"
chmod +x "$MOCKBIN/nix"
set +e
OUT4="$(env -u WHISPER_NIX_FLAKE PATH="$MOCKBIN" "$REPO_ROOT/scripts/transcribe" "$TMP/sample.wav" 2>&1)"; RC3=$?
set -e
[[ $RC3 -ne 0 ]] || die "transcribe succeeded with no backend and unset WHISPER_NIX_FLAKE"
assert_not_contains "$OUT4" "NIX_SHOULD_NOT_RUN"
assert_contains "$OUT4" "No Whisper backend found"

# Regression tests: mock whisper-cli & mock Python whisper on synthetic .mp4
TR_DIR="$TMP/transcribe-e2e"; mkdir -p "$TR_DIR/out-cpp" "$TR_DIR/out-py" "$TR_DIR/tmp-cpp" "$TR_DIR/tmp-py" "$TR_DIR/tmp-fail" "$TR_DIR/bin-cpp" "$TR_DIR/bin-py" "$TR_DIR/bin-dl" "$TR_DIR/xdg"
TR_MP4="$TR_DIR/my-lecture.mp4"
if command -v ffmpeg >/dev/null 2>&1; then
  ffmpeg -y -v error -f lavfi -i color=c=black:s=64x64:d=1 -f lavfi -i anullsrc=r=16000:cl=mono -t 1 \
    -c:v mpeg4 -c:a aac "$TR_MP4"
else
  printf 'synthetic mp4\n' > "$TR_MP4"
fi
TR_MODEL="$TR_DIR/ggml-tiny.bin"; printf 'fake-model\n' > "$TR_MODEL"

for bdir in "$TR_DIR/bin-cpp" "$TR_DIR/bin-py" "$TR_DIR/bin-dl"; do
  for tool in bash env dirname basename mkdir mktemp rm mv cat printf uname; do
    ln -s "$(command -v "$tool")" "$bdir/$tool"
  done
  if command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; then
    ln -s "$(command -v ffmpeg)" "$bdir/ffmpeg"
    ln -s "$(command -v ffprobe)" "$bdir/ffprobe"
  else
    cat > "$bdir/ffmpeg" <<'SH'
#!/usr/bin/env bash
out="${@: -1}"
printf 'RIFFmockwav' > "$out"
SH
    chmod +x "$bdir/ffmpeg"
  fi
done

# 6a. Mock whisper-cli: writes ${BASENAME}.srt and cleans $TMPDIR
cat > "$TR_DIR/bin-cpp/whisper-cli" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
of=""
audio=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -of) of="$2"; shift 2 ;;
    -f) audio="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ -f "$audio" ]] || { echo "missing audio $audio" >&2; exit 2; }
printf '1\n00:00:00,000 --> 00:00:01,000\nhello cpp\n' > "${of}.srt"
SH
chmod +x "$TR_DIR/bin-cpp/whisper-cli"
TMPDIR="$TR_DIR/tmp-cpp" PATH="$TR_DIR/bin-cpp" \
  "$REPO_ROOT/scripts/transcribe" -m "$TR_MODEL" -o "$TR_DIR/out-cpp" -f srt "$TR_MP4" 2>/dev/null
[[ -f "$TR_DIR/out-cpp/my-lecture.srt" ]] || die "whisper-cli did not produce my-lecture.srt"
[[ -z "$(find "$TR_DIR/tmp-cpp" -mindepth 1 -print -quit)" ]] || die "transcribe whisper-cli leaked temp files in TMPDIR"

# 6b. Mock Python whisper: derives stem from input WAV path -> must write my-lecture.srt & clean $TMPDIR
cat > "$TR_DIR/bin-py/whisper" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
audio="$1"; shift
out_dir="."; fmt="srt"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output_dir) out_dir="$2"; shift 2 ;;
    --output_format) fmt="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[[ -f "$audio" ]] || { echo "missing audio $audio" >&2; exit 2; }
stem="$(basename "$audio")"; stem="${stem%.*}"
printf '1\n00:00:00,000 --> 00:00:01,000\nhello py\n' > "${out_dir}/${stem}.${fmt}"
SH
chmod +x "$TR_DIR/bin-py/whisper"
TMPDIR="$TR_DIR/tmp-py" PATH="$TR_DIR/bin-py" \
  "$REPO_ROOT/scripts/transcribe" -o "$TR_DIR/out-py" -f srt "$TR_MP4" 2>/dev/null
[[ -f "$TR_DIR/out-py/my-lecture.srt" ]] || die "python whisper did not produce my-lecture.srt (got: $(ls "$TR_DIR/out-py"))"
[[ -z "$(find "$TR_DIR/tmp-py" -mindepth 1 -print -quit)" ]] || die "transcribe python whisper leaked temp files in TMPDIR"

# 6c. Failing model download cleans up partial TMP_MODEL and TMP_DIR in parent shell
cat > "$TR_DIR/bin-dl/whisper-cli" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$TR_DIR/bin-dl/curl" <<'SH'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; else shift; fi
done
printf 'partial-bytes' > "$out"
exit 22
SH
chmod +x "$TR_DIR/bin-dl/whisper-cli" "$TR_DIR/bin-dl/curl"
set +e
TMPDIR="$TR_DIR/tmp-fail" XDG_DATA_HOME="$TR_DIR/xdg" PATH="$TR_DIR/bin-dl" \
  "$REPO_ROOT/scripts/transcribe" --download-model -m tiny -o "$TR_DIR/out-cpp" "$TR_MP4" >/dev/null 2>&1
RC_DL=$?
set -e
[[ $RC_DL -eq 22 ]] || die "failed download should preserve curl exit 22, got $RC_DL"
[[ -z "$(find "$TR_DIR/tmp-fail" -mindepth 1 -print -quit)" ]] || die "failed download leaked TMP_DIR"
[[ -z "$(find "$TR_DIR/xdg" -name '*.tmp.*' -print -quit)" ]] || die "failed download leaked partial TMP_MODEL"

# 6d. Nonexistent --model /bad/path/model.bin fails fast before ffmpeg conversion
TR_FASTFAIL="$TR_DIR/bin-fastfail"; mkdir -p "$TR_FASTFAIL" "$TR_DIR/tmp-fastfail"
for tool in bash env dirname basename mkdir mktemp rm mv cat printf uname; do
  ln -s "$(command -v "$tool")" "$TR_FASTFAIL/$tool"
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$TR_FASTFAIL/whisper-cli"
printf '#!/usr/bin/env bash\necho "FFMPEG_SHOULD_NOT_RUN" >&2; exit 99\n' > "$TR_FASTFAIL/ffmpeg"
chmod +x "$TR_FASTFAIL/whisper-cli" "$TR_FASTFAIL/ffmpeg"
set +e
OUT_BADM="$(TMPDIR="$TR_DIR/tmp-fastfail" PATH="$TR_FASTFAIL" "$REPO_ROOT/scripts/transcribe" --model /bad/path/model.bin -o "$TR_DIR/out-cpp" "$TR_MP4" 2>&1)"
RC_BADM=$?
set -e
[[ $RC_BADM -ne 0 ]] || die "transcribe succeeded with nonexistent --model /bad/path/model.bin"
assert_contains "$OUT_BADM" "Whisper model file not found"
assert_not_contains "$OUT_BADM" "FFMPEG_SHOULD_NOT_RUN"
[[ -z "$(find "$TR_DIR/tmp-fastfail" -mindepth 1 -print -quit)" ]] || die "fast-fail model path leaked TMP_DIR"
ok "transcribe: bash -n, --help, arg validation, no implicit nix, fast-fail bad model path, whisper-cli & py-whisper basenames + zero temp/model leaks"

say ""
say "ALL $CASES CASES PASSED"
