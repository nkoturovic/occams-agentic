#!/usr/bin/env bash
# tests/bootstrap-lifecycle.sh — isolated lifecycle tests for bin/bootstrap.sh
#
# Fully hermetic: builds a minimal fixture source repo (bin/bootstrap.sh copied
# from the real repo) and a fixture AGENTS_HOME per case. HOME and AGENTS_HOME
# are always redirected into the temp sandbox — the real home is never touched.
# No network, no installs, no git commits.
#
# Portability: the PRODUCT (bin/bootstrap.sh) avoids GNU-only flags, but these
# TESTS require GNU coreutils/findutils on Linux (find -printf, stat -c,
# touch -d, sort -z are used in assertions/snapshots).
#
# Run: bash tests/bootstrap-lifecycle.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$REPO_ROOT/bin/bootstrap.sh"
[[ -f "$BOOTSTRAP" ]] || { echo "ERROR: $BOOTSTRAP not found" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 required for test assertions" >&2; exit 1; }

TMP="$(mktemp -d /tmp/occams-bootstrap-test.XXXXXX)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

CASES=0
say() { printf '%s\n' "$*"; }
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok()  { CASES=$((CASES + 1)); say "ok $CASES - $1"; }

# --- Fixture builders ------------------------------------------------------
build_fixture_repo() { # $1 = dest repo dir
  local dst="$1"
  mkdir -p "$dst/bin" "$dst/skills/alpha/nested" "$dst/skills/beta" \
           "$dst/scripts" "$dst/conventions" "$dst/wiki-template"
  cp "$BOOTSTRAP" "$dst/bin/bootstrap.sh"
  printf '9.9.9-test\n'            > "$dst/VERSION"
  printf 'fixture AGENTS.md v1\n'  > "$dst/AGENTS.md"
  printf 'alpha skill\n'           > "$dst/skills/alpha/SKILL.md"
  printf 'hidden=true\n'           > "$dst/skills/alpha/.hiddenrc"
  printf 'deep doc\n'              > "$dst/skills/alpha/nested/deep.md"
  printf 'beta skill\n'            > "$dst/skills/beta/SKILL.md"
  printf '#!/bin/sh\necho tool-a\n' > "$dst/scripts/tool-a.sh"; chmod +x "$dst/scripts/tool-a.sh"
  printf 'tool-b\n'                > "$dst/scripts/tool-b.sh"   # intentionally non-exec
  printf 'principles v1\n'         > "$dst/conventions/principles.md"
  printf '# fixture wiki\n'        > "$dst/wiki-template/index.md"
}

new_case() { # $1 = case name; sets CASE/SRC/HOME_DIR/AH
  CASE="$TMP/$1"; SRC="$CASE/repo"; HOME_DIR="$CASE/home"; AH="$HOME_DIR/.agents"
  mkdir -p "$HOME_DIR"
  build_fixture_repo "$SRC"
}

run_bs() { HOME="$HOME_DIR" AGENTS_HOME="$AH" bash "$SRC/bin/bootstrap.sh" "$@" 2>&1; }

run_bs_or_die() { # captures combined output into OUT
  OUT="$(run_bs "$@")" || { printf '%s\n' "$OUT" >&2; die "bootstrap exited non-zero (args: $*)"; }
}

run_bs_expect_fail() { # captures combined output into OUT, exit status into RC
  set +e
  OUT="$(run_bs "$@")"
  RC=$?
  set -e
  [[ $RC -ne 0 ]] || { printf '%s\n' "$OUT" >&2; die "bootstrap unexpectedly succeeded (args: $*)"; }
}

# --- Assertion helpers -----------------------------------------------------
assert_contains() {
  grep -qF -- "$2" <<< "$1" || die "expected output to contain [$2]
--- full output ---
$1"
}
assert_not_contains() {
  ! grep -qF -- "$2" <<< "$1" || die "expected output NOT to contain [$2]
--- full output ---
$1"
}
assert_files_eq() { diff "$1" "$2" >/dev/null || die "files differ: $1 vs $2"; }

manifest_path() { printf '%s' "$AH/.occams-agentic/manifest.json"; }
manifest_keys() {
  python3 - "$(manifest_path)" <<'PY'
import json, sys
print("\n".join(sorted(json.load(open(sys.argv[1]))["managed"].keys())))
PY
}
manifest_field() {
  python3 - "$(manifest_path)" "$1" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))[sys.argv[2]])
PY
}
manifest_hash_for() {
  python3 - "$(manifest_path)" "$1" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["managed"].get(sys.argv[2], "<absent>"))
PY
}

snapshot_tree() { # $1 dir; $2 optional "nomanifest"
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

# Extract the first ```bash fenced block under "## Uninstall" from INSTALL.md
# so the snippet is exercised verbatim (no drift between docs and test).
extract_uninstall_block() { # $1 = INSTALL.md path, $2 = dest file
  awk '
    /^## Uninstall/ { in_uninstall = 1 }
    in_uninstall && /^```bash/ && !in_block { in_block = 1; next }
    in_block && /^```/ { exit }
    in_block { print }
  ' "$1" > "$2"
  [[ -s "$2" ]] || die "failed to extract uninstall block from $1"
}

EXPECTED_MANAGED='AGENTS.md
conventions/principles.md
scripts/tool-a.sh
scripts/tool-b.sh
skills/alpha/.hiddenrc
skills/alpha/SKILL.md
skills/alpha/nested/deep.md
skills/beta/SKILL.md'

# ===========================================================================
say "bootstrap lifecycle tests — sandbox: $TMP"

# --- Case: fresh install ---------------------------------------------------
new_case fresh
run_bs_or_die
assert_files_eq "$SRC/AGENTS.md" "$AH/AGENTS.md"
assert_files_eq "$SRC/skills/alpha/SKILL.md" "$AH/skills/alpha/SKILL.md"
[[ -f "$AH/skills/alpha/.hiddenrc" ]]        || die "dotfile .hiddenrc not installed"
[[ -f "$AH/skills/alpha/nested/deep.md" ]]   || die "nested skill file not installed"
[[ -x "$AH/scripts/tool-a.sh" ]]             || die "exec bit lost on tool-a.sh"
[[ ! -x "$AH/scripts/tool-b.sh" ]]           || die "tool-b.sh should be non-exec"
[[ "$(manifest_field manifest_version)" == "2" ]]        || die "manifest_version != 2"
[[ "$(manifest_field version)" == "9.9.9-test" ]]        || die "manifest version field wrong"
[[ "$(manifest_field source)" == "$SRC" ]]               || die "manifest source field wrong"
[[ -n "$(manifest_field installed)" ]]                   || die "manifest missing installed ts"
[[ -n "$(manifest_field updated)" ]]                     || die "manifest missing updated ts"
[[ "$(manifest_keys)" == "$EXPECTED_MANAGED" ]]          || die "managed key set wrong:
$(manifest_keys)"
[[ "$(manifest_hash_for AGENTS.md)" == "sha256:$(sha256sum "$AH/AGENTS.md" | cut -d' ' -f1)" ]] \
  || die "manifest hash mismatch for AGENTS.md"
[[ -z "$(find "$AH" -name '*.bak.*' -print -quit)" ]]    || die "legacy .bak.* file created"
[[ ! -d "$AH/.occams-agentic/backups" ]]                 || die "backups dir created on clean install"
[[ -f "$AH/wiki/index.md" ]]                             || die "wiki template not installed"
[[ "$(manifest_hash_for wiki/index.md)" == "<absent>" ]] || die "wiki must not be in managed map"
[[ "$(stat -c '%a' "$AH/.occams-agentic")" == "700" ]]   || die ".occams-agentic not mode 700"
ok "fresh install: v2 manifest, hashes, exec bits, dotfiles, no legacy backups, state dir mode 700"

# --- Case: idempotent -------------------------------------------------------
new_case idempotent
run_bs_or_die >/dev/null
keys1="$(manifest_keys)"
inst1="$(manifest_field installed)"
printf 'legacy backup content\n' > "$AH/scripts/tool-a.sh.bak.19990101000000"
snap1="$(snapshot_tree "$AH" nomanifest)"
run_bs_or_die
assert_not_contains "$OUT" "INSTALL:"
assert_not_contains "$OUT" "UPDATE:"
assert_not_contains "$OUT" "PRUNE:"
assert_not_contains "$OUT" "BACKUP:"
assert_contains "$OUT" "SKIP: AGENTS.md"
[[ "$(snapshot_tree "$AH" nomanifest)" == "$snap1" ]] || die "tree changed on idempotent rerun"
[[ "$(manifest_keys)" == "$keys1" ]]                  || die "managed map changed on idempotent rerun"
[[ "$(manifest_field installed)" == "$inst1" ]]       || die "installed timestamp not preserved"
[[ -f "$AH/scripts/tool-a.sh.bak.19990101000000" ]]   || die "legacy .bak file was deleted"
[[ ! -d "$AH/.occams-agentic/backups" ]]              || die "backups dir created on idempotent run"
ok "idempotent rerun: no backups, tree stable, legacy .bak preserved"

# --- Case: customized managed skill -> backup + replace ---------------------
new_case customized
run_bs_or_die >/dev/null
printf 'user edit\n' >> "$AH/skills/beta/SKILL.md"
run_bs_or_die
assert_files_eq "$SRC/skills/beta/SKILL.md" "$AH/skills/beta/SKILL.md"
assert_contains "$OUT" "UPDATE: skills/beta/SKILL.md"
assert_contains "$OUT" "BACKUP: skills/beta/SKILL.md"
gen_count="$(find "$AH/.occams-agentic/backups" -mindepth 1 -maxdepth 1 -type d | wc -l)"
[[ "$gen_count" == "1" ]] || die "expected 1 backup generation, got $gen_count"
bak_file="$(find "$AH/.occams-agentic/backups" -type f -path '*/skills/beta/SKILL.md')"
[[ -n "$bak_file" ]] || die "backup of customized skill missing"
grep -qF "user edit" "$bak_file" || die "backup lost user content"
[[ "$(stat -c '%a' "$AH/.occams-agentic/backups")" == "700" ]] || die "backups dir not mode 700"
gen_dir="$(find "$AH/.occams-agentic/backups" -mindepth 1 -maxdepth 1 -type d)"
[[ "$(stat -c '%a' "$gen_dir")" == "700" ]] || die "backup generation dir not mode 700"
[[ "$(basename "$gen_dir")" =~ ^[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$ ]] || die "backup stamp not UTC-formatted: $gen_dir"
ok "customized managed skill: backed up (mode 700) and replaced"

# --- Case: unmanaged skill + stray in managed skill survive -----------------
new_case unmanaged
mkdir -p "$AH/skills/user-skill" "$AH/skills/alpha"
printf 'my own skill\n' > "$AH/skills/user-skill/SKILL.md"
printf 'stray note\n'    > "$AH/skills/alpha/stray.txt"
run_bs_or_die >/dev/null
run_bs_or_die
[[ "$(cat "$AH/skills/user-skill/SKILL.md")" == "my own skill" ]] || die "unmanaged skill modified"
[[ "$(cat "$AH/skills/alpha/stray.txt")" == "stray note" ]]       || die "stray file in managed skill modified"
[[ "$(manifest_hash_for skills/user-skill/SKILL.md)" == "<absent>" ]] || die "unmanaged skill claimed in manifest"
[[ "$(manifest_hash_for skills/alpha/stray.txt)" == "<absent>" ]]     || die "stray file claimed in manifest"
ok "unmanaged skill and stray-in-managed files survive untouched"

# --- Case: unmodified prune (no backup) + stray retain ----------------------
new_case prune-clean
run_bs_or_die >/dev/null
printf 'keep me\n' > "$AH/skills/beta/stray.txt"
rm "$SRC/skills/beta/SKILL.md"; rmdir "$SRC/skills/beta"
rm "$SRC/skills/alpha/nested/deep.md"; rmdir "$SRC/skills/alpha/nested"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
[[ ! -e "$AH/skills/beta/SKILL.md" ]]    || die "dropped skill file not pruned"
[[ ! -e "$AH/scripts/tool-b.sh" ]]       || die "dropped script not pruned"
[[ ! -e "$AH/skills/alpha/nested" ]]     || die "empty owned nested dir not rmdir'd"
[[ -f "$AH/skills/alpha/SKILL.md" ]]     || die "surviving skill file wrongly pruned"
[[ "$(cat "$AH/skills/beta/stray.txt")" == "keep me" ]] || die "stray file in pruned skill deleted"
[[ -d "$AH/skills/beta" ]]               || die "skill dir with unmanaged files not retained"
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh (unmodified)"
assert_contains "$OUT" "WARN: retained skills/beta/"
[[ ! -d "$AH/.occams-agentic/backups" ]] || die "unmodified prunes must not create backups"
[[ "$(manifest_hash_for scripts/tool-b.sh)" == "<absent>" ]]    || die "pruned script still in manifest"
[[ "$(manifest_hash_for skills/beta/SKILL.md)" == "<absent>" ]] || die "pruned skill still in manifest"
ok "unmodified prune: removed without backup, empty dirs rmdir'd, stray retained with warning"

# --- Case: user-modified prune -> backup ------------------------------------
new_case prune-modified
run_bs_or_die >/dev/null
printf 'user mod\n' >> "$AH/scripts/tool-b.sh"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
[[ ! -e "$AH/scripts/tool-b.sh" ]] || die "modified dropped script not pruned"
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh (user-modified"
bak_file="$(find "$AH/.occams-agentic/backups" -type f -path '*/scripts/tool-b.sh')"
[[ -n "$bak_file" ]] && grep -qF "user mod" "$bak_file" || die "user-modified prune not backed up with content"
ok "user-modified prune: backed up with user content, then removed"

# --- Case: v1 manifest -> no prune this run, v2 written, prune next run -----
new_case v1-migration
run_bs_or_die >/dev/null
cat > "$(manifest_path)" <<'JSON'
{
  "version": "0.1.0",
  "installed": "2024-01-01T00:00:00+00:00",
  "source": "/old/clone",
  "files": { "agents_md": "deadbeef", "skills": 2, "scripts": 2 }
}
JSON
printf 'user edit\n' >> "$AH/conventions/principles.md"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
assert_contains "$OUT" "legacy v1 manifest"
assert_contains "$OUT" "Pruning disabled"
[[ -e "$AH/scripts/tool-b.sh" ]] || die "v1 run must not prune (old manifest cannot enumerate)"
assert_files_eq "$SRC/conventions/principles.md" "$AH/conventions/principles.md"
bak_file="$(find "$AH/.occams-agentic/backups" -type f -path '*/conventions/principles.md')"
[[ -n "$bak_file" ]] && grep -qF "user edit" "$bak_file" || die "v1 run must still back up divergent destinations"
[[ "$(manifest_field manifest_version)" == "2" ]]              || die "v2 manifest not written after v1 run"
[[ "$(manifest_hash_for scripts/tool-b.sh)" == "<absent>" ]]   || die "v2 manifest must reflect current source only"
# Next v2 run: tool-b.sh is now unmanaged (never recorded) -> survives;
# a genuinely old-managed file (tool-a.sh) dropped from source -> pruned.
run_bs_or_die >/dev/null
[[ -e "$AH/scripts/tool-b.sh" ]] || die "file unmanaged after v1 migration must survive"
rm "$SRC/scripts/tool-a.sh"
run_bs_or_die
[[ ! -e "$AH/scripts/tool-a.sh" ]] || die "v2 run must prune old-managed-minus-current-source"
assert_contains "$OUT" "PRUNE: scripts/tool-a.sh"
ok "v1 manifest: no-prune notice, divergent backup, v2 written; pruning active from next run"

# --- Case: corrupt manifest -> no prune, repair ------------------------------
new_case corrupt
run_bs_or_die >/dev/null
printf 'NOT JSON{{{' > "$(manifest_path)"
printf 'user edit\n' >> "$AH/conventions/principles.md"
rm "$SRC/scripts/tool-a.sh"
run_bs_or_die
assert_contains "$OUT" "nothing will be pruned"
[[ -e "$AH/scripts/tool-a.sh" ]] || die "corrupt-manifest run must not prune"
bak_file="$(find "$AH/.occams-agentic/backups" -type f -path '*/conventions/principles.md')"
[[ -n "$bak_file" ]] && grep -qF "user edit" "$bak_file" || die "corrupt-manifest run must back up divergent destinations"
[[ "$(manifest_field manifest_version)" == "2" ]] || die "manifest not repaired to v2"
rm "$SRC/scripts/tool-b.sh"
run_bs_or_die
[[ ! -e "$AH/scripts/tool-b.sh" ]] || die "pruning must work again after repair"
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh"
ok "corrupt manifest: conservative no-prune, divergent backup, manifest repaired"

# --- Case: dry-run plan + byte-identical ------------------------------------
new_case dry-run
run_bs_or_die >/dev/null
printf 'user edit\n' >> "$AH/conventions/principles.md"   # -> UPDATE + BACKUP
rm "$SRC/scripts/tool-b.sh"                               # -> PRUNE
mkdir -p "$SRC/skills/gamma"
printf 'gamma skill\n' > "$SRC/skills/gamma/SKILL.md"     # -> INSTALL
printf '{"owner":"other-tool","skills":["alpha"]}\n' > "$AH/skills/.skill-lock.json"  # -> WARN
snap_before="$(snapshot_tree "$AH")"
run_bs_or_die --dry-run
assert_contains "$OUT" "dry-run"
assert_contains "$OUT" "INSTALL: skills/gamma/SKILL.md"
assert_contains "$OUT" "UPDATE: conventions/principles.md"
assert_contains "$OUT" "BACKUP: conventions/principles.md"
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh"
assert_contains "$OUT" "SKIP: AGENTS.md"
assert_contains "$OUT" "WARN: another manager appears to own skill 'alpha'"
snap_after="$(snapshot_tree "$AH")"
[[ "$snap_before" == "$snap_after" ]] || die "dry-run wrote to disk"
[[ ! -d "$AH/skills/gamma" ]]         || die "dry-run created directories"
ok "dry-run: full INSTALL/UPDATE/SKIP/PRUNE/BACKUP/WARN plan, byte-identical tree"

# --- Case: symlink at managed file path --------------------------------------
new_case file-symlink
run_bs_or_die >/dev/null
printf 'TARGET-CONTENT\n' > "$CASE/target.txt"
rm "$AH/scripts/tool-b.sh"
ln -s "$CASE/target.txt" "$AH/scripts/tool-b.sh"
run_bs_or_die
[[ ! -L "$AH/scripts/tool-b.sh" ]] || die "managed file symlink not replaced"
assert_files_eq "$SRC/scripts/tool-b.sh" "$AH/scripts/tool-b.sh"
[[ "$(cat "$CASE/target.txt")" == "TARGET-CONTENT" ]] || die "symlink target was modified"
bak_link="$(find "$AH/.occams-agentic/backups" -path '*/scripts/tool-b.sh')"
[[ -L "$bak_link" ]] || die "symlink not backed up as a link"
[[ "$(readlink "$bak_link")" == "$CASE/target.txt" ]] || die "backup link target wrong"
[[ "$(manifest_hash_for scripts/tool-b.sh)" == sha256:* ]] || die "replaced file not claimed in manifest"
ok "managed-file symlink: backed up as link, replaced by file, target untouched"

# --- Case: skill-root symlink skip -------------------------------------------
new_case skill-root-symlink
run_bs_or_die >/dev/null
rm -rf "$AH/skills/beta"
mkdir -p "$CASE/elsewhere"
printf 'sentinel\n' > "$CASE/elsewhere/sentinel.txt"
ln -s "$CASE/elsewhere" "$AH/skills/beta"
run_bs_or_die
assert_contains "$OUT" "WARN: skills/beta is a symlink — skipping this skill"
[[ -L "$AH/skills/beta" ]]                               || die "skill-root symlink was replaced"
[[ "$(cat "$CASE/elsewhere/sentinel.txt")" == "sentinel" ]] || die "symlink target content modified"
[[ ! -e "$CASE/elsewhere/SKILL.md" ]]                    || die "bootstrap wrote through symlinked skill root"
[[ "$(manifest_hash_for skills/beta/SKILL.md)" == "<absent>" ]] || die "skipped skill falsely claimed in manifest"
rm "$AH/skills/beta"
run_bs_or_die
assert_files_eq "$SRC/skills/beta/SKILL.md" "$AH/skills/beta/SKILL.md"
[[ "$(manifest_hash_for skills/beta/SKILL.md)" == sha256:* ]] || die "skill not installed after symlink removal"
ok "skill-root symlink: skipped with warning, target untouched, not claimed; installs after removal"

# --- Case: prune never traverses a symlinked skill root -----------------------
new_case prune-symlink-root
run_bs_or_die >/dev/null
rm "$SRC/skills/beta/SKILL.md"; rmdir "$SRC/skills/beta"   # dropped from source
rm -rf "$AH/skills/beta"
mkdir -p "$CASE/elsewhere"
printf 'sentinel\n' > "$CASE/elsewhere/SKILL.md"           # user content behind a link
ln -s "$CASE/elsewhere" "$AH/skills/beta"
run_bs_or_die
assert_contains "$OUT" "PRUNE skipped: skills/beta/SKILL.md"
[[ -L "$AH/skills/beta" ]] || die "symlink removed during prune"
[[ "$(cat "$CASE/elsewhere/SKILL.md")" == "sentinel" ]] || die "prune traversed symlink root"
ok "prune under symlinked skill root: skipped with warning, link and target intact"

# --- Case: .skill-lock.json dual-manager warning -------------------------------
new_case skill-lock
mkdir -p "$AH/skills"
printf '{"owner":"other-tool","skills":["alpha"]}\n' > "$AH/skills/.skill-lock.json"
run_bs_or_die
assert_contains "$OUT" "WARN: another manager appears to own skill 'alpha'"
assert_not_contains "$OUT" "own skill 'beta'"
assert_files_eq "$SRC/skills/alpha/SKILL.md" "$AH/skills/alpha/SKILL.md"
grep -qF "other-tool" "$AH/skills/.skill-lock.json" || die "lock file was modified"
[[ "$(manifest_hash_for skills/.skill-lock.json)" == "<absent>" ]] || die "lock file must stay unmanaged"
ok ".skill-lock.json: dual-manager warning, occams copy installed, lock file untouched"

# --- Case: backup rotation keeps newest 5 generations --------------------------
new_case rotation
run_bs_or_die >/dev/null
for i in 1 2 3 4 5 6; do
  printf 'edit %d\n' "$i" >> "$AH/conventions/principles.md"
  run_bs_or_die >/dev/null
done
gen_count="$(find "$AH/.occams-agentic/backups" -mindepth 1 -maxdepth 1 -type d | wc -l)"
[[ "$gen_count" == "5" ]] || die "expected 5 backup generations after 6 divergent runs, got $gen_count"
while IFS= read -r g; do
  [[ -f "$g/conventions/principles.md" ]] || die "backup generation $g missing its file"
done < <(find "$AH/.occams-agentic/backups" -mindepth 1 -maxdepth 1 -type d)
grep -rqF "edit 6" "$AH/.occams-agentic/backups" || die "newest backup content missing after rotation"
ok "backup rotation: 6 divergent runs -> newest 5 generations kept"

# --- Case: hostile manifest entries -> all-or-nothing corrupt, no prune -------
new_case hostile-manifest
run_bs_or_die >/dev/null
# Sibling sentinels outside AGENTS_HOME that hostile keys would resolve to.
printf 'sentinel-1\n' > "$HOME_DIR/escape1"
printf 'sentinel-2\n' > "$HOME_DIR/escape2"
# A file a HEALTHY manifest would prune (dropped from source, present on disk).
rm "$SRC/scripts/tool-b.sh"
real_hash="sha256:$(sha256sum "$AH/scripts/tool-b.sh" | cut -d' ' -f1)"
write_hostile_manifest() { # $1 = hostile key, $2 = hostile value (or "VALID")
  python3 - "$1" "$2" "$AH" "$real_hash" <<'PY'
import json, os, sys
key, value, ah, real_hash = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
managed = {"scripts/tool-b.sh": real_hash, key: (real_hash if value == "VALID" else value)}
data = {"manifest_version": 2, "version": "9.9.9-test",
        "installed": "2024-01-01T00:00:00Z", "source": "/x", "managed": managed}
with open(os.path.join(ah, ".occams-agentic", "manifest.json"), "w") as fh:
    json.dump(data, fh)
PY
}
for spec in '../escape1|VALID' 'skills/../../escape2|VALID' '/abs/path|VALID' 'scripts/a	b|VALID' 'scripts/a
b|VALID' 'scripts/tool-c.sh|sha256:nothex' 'wiki/index.md|VALID' 'skills/alpha|VALID'; do
  hkey="${spec%|*}"; hval="${spec##*|}"
  write_hostile_manifest "$hkey" "$hval"
  run_bs_or_die >/dev/null
  assert_contains "$OUT" "illegal managed entry"
  assert_contains "$OUT" "nothing will be pruned"
  assert_not_contains "$OUT" "PRUNE:"
  [[ "$(cat "$HOME_DIR/escape1")" == "sentinel-1" ]] || die "sibling sentinel escape1 touched (key: $(printf %q "$hkey"))"
  [[ "$(cat "$HOME_DIR/escape2")" == "sentinel-2" ]] || die "sibling sentinel escape2 touched (key: $(printf %q "$hkey"))"
  [[ -e "$AH/scripts/tool-b.sh" ]] || die "prune happened despite hostile manifest (key: $(printf %q "$hkey"))"
  [[ "$(manifest_field manifest_version)" == "2" ]] || die "manifest not repaired after hostile entry (key: $(printf %q "$hkey"))"
  [[ "$(manifest_hash_for scripts/tool-b.sh)" == "<absent>" ]] || die "repaired manifest must reflect current source only"
done
# Sanity: the repaired manifest reflects current source, so the dropped
# tool-b.sh is now unmanaged and survives; pruning still works for a file
# that IS in the repaired manifest and is then dropped from source.
run_bs_or_die >/dev/null
[[ -e "$AH/scripts/tool-b.sh" ]] || die "file unmanaged after corrupt-manifest repair must survive"
rm "$SRC/scripts/tool-a.sh"
run_bs_or_die
[[ ! -e "$AH/scripts/tool-a.sh" ]] || die "pruning must work with a clean v2 manifest"
assert_contains "$OUT" "PRUNE: scripts/tool-a.sh"
ok "hostile manifest: ../ / nested traversal / absolute / tab / newline / bad hash / out-of-allowlist -> corrupt, no prune, sentinels untouched"

# --- Case: section-root symlink is fatal --------------------------------------
new_case section-root-symlink
mkdir -p "$AH" "$CASE/elsewhere"
printf 'sentinel\n' > "$CASE/elsewhere/sentinel.txt"
ln -s "$CASE/elsewhere" "$AH/skills"
run_bs_expect_fail
assert_contains "$OUT" "skills is a symlink"
[[ "$(cat "$CASE/elsewhere/sentinel.txt")" == "sentinel" ]] || die "section-root symlink target modified"
[[ -z "$(find "$CASE/elsewhere" -mindepth 1 ! -name sentinel.txt -print -quit)" ]] || die "bootstrap wrote through symlinked section root"
ok "section-root symlink (skills): fatal, target unchanged"

# --- Case: backup-root / state-dir symlink is fatal ----------------------------
new_case state-dir-symlink
mkdir -p "$AH/.occams-agentic" "$CASE/elsewhere"
printf 'sentinel\n' > "$CASE/elsewhere/sentinel.txt"
ln -s "$CASE/elsewhere" "$AH/.occams-agentic/backups"
run_bs_expect_fail
assert_contains "$OUT" ".occams-agentic/backups is a symlink"
[[ "$(cat "$CASE/elsewhere/sentinel.txt")" == "sentinel" ]] || die "backups symlink target modified"
[[ -z "$(find "$CASE/elsewhere" -mindepth 1 ! -name sentinel.txt -print -quit)" ]] || die "bootstrap wrote through symlinked backups root"
rm "$AH/.occams-agentic/backups"; rmdir "$AH/.occams-agentic"
ln -s "$CASE/elsewhere" "$AH/.occams-agentic"
run_bs_expect_fail
assert_contains "$OUT" ".occams-agentic is a symlink"
[[ "$(cat "$CASE/elsewhere/sentinel.txt")" == "sentinel" ]] || die "state-dir symlink target modified"
ok "state-dir symlinks (.occams-agentic, backups): fatal, targets unchanged"

# --- Case: nested symlinked ancestor -> skip, not claimed -----------------------
new_case nested-ancestor
mkdir -p "$AH/skills/alpha" "$CASE/elsewhere"
printf 'sentinel\n' > "$CASE/elsewhere/sentinel.txt"
ln -s "$CASE/elsewhere" "$AH/skills/alpha/nested"
run_bs_or_die
assert_contains "$OUT" "ancestor 'skills/alpha/nested' is a symlink"
[[ ! -e "$CASE/elsewhere/deep.md" ]] || die "bootstrap wrote through nested symlink"
[[ "$(cat "$CASE/elsewhere/sentinel.txt")" == "sentinel" ]] || die "nested symlink target modified"
[[ -L "$AH/skills/alpha/nested" ]] || die "nested symlink was replaced"
[[ "$(manifest_hash_for skills/alpha/nested/deep.md)" == "<absent>" ]] || die "file under symlinked ancestor falsely claimed"
[[ "$(manifest_hash_for skills/alpha/SKILL.md)" == sha256:* ]] || die "sibling files of symlinked dir must still install"
assert_files_eq "$SRC/skills/alpha/SKILL.md" "$AH/skills/alpha/SKILL.md"
ok "nested symlinked ancestor: skipped with warning, not claimed, target untouched"

# --- Case: AGENTS_HOME == source repo is fatal, source untouched -----------------
new_case home-is-source
snap_before="$(snapshot_tree "$SRC")"
set +e
OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$SRC" bash "$SRC/bin/bootstrap.sh" 2>&1)"
RC=$?
set -e
[[ $RC -ne 0 ]] || die "bootstrap unexpectedly succeeded with AGENTS_HOME == source repo"
assert_contains "$OUT" "must not equal the source repo"
[[ "$(snapshot_tree "$SRC")" == "$snap_before" ]] || die "source repo was modified"
ok "AGENTS_HOME == source repo: fatal before any write, source byte-identical"

# --- Case: rotation orders by mtime, not name ------------------------------------
new_case rotation-mtime
run_bs_or_die >/dev/null
B="$AH/.occams-agentic/backups"
mkdir -p "$B"
chmod 700 "$B"
# Names chosen so lexicographic order disagrees with mtime order:
# "-10" sorts BEFORE "-2" lexicographically, but we make -10 the NEWEST by mtime
# and -2 the OLDEST. Correct rotation keeps -10 and drops -2.
i=0
for n in 20240101T000000Z-2 20240101T000000Z-3 20240101T000000Z-4 20240101T000000Z-5 20240101T000000Z-6 20240101T000000Z-10; do
  mkdir -p "$B/$n"
  printf 'generation %s\n' "$n" > "$B/$n/marker.txt"
  i=$((i + 1))
  touch -d "2024-01-0$i 00:00:00" "$B/$n"
done
run_bs_or_die >/dev/null   # nothing divergent -> no new backup; rotation still runs
[[ -d "$B/20240101T000000Z-10" ]] || die "newest-by-mtime generation rotated out (lexicographic -10 bug)"
[[ ! -d "$B/20240101T000000Z-2" ]] || die "oldest-by-mtime generation was kept"
[[ "$(find "$B" -mindepth 1 -maxdepth 1 -type d | wc -l)" == "5" ]] || die "expected 5 generations after rotation"
ok "backup rotation: mtime-ordered, keeps newest 5 even when names sort out of order"

# --- Case: line-protocol injection via `installed` -----------------------------
new_case proto-injection
run_bs_or_die >/dev/null
rm "$SRC/scripts/tool-b.sh"   # dropped from source: a forged managed entry would prune the dest
write_injected_manifest() {
  python3 - "$AH" <<'PY'
import hashlib, json, os, sys
ah = sys.argv[1]
with open(os.path.join(ah, "scripts", "tool-b.sh"), "rb") as fh:
    real = "sha256:" + hashlib.sha256(fh.read()).hexdigest()
# installed smuggles a newline + a fully valid "relpath<TAB>hash" line
injected = "2024-01-01T00:00:00Z\nscripts/tool-b.sh\t" + real
data = {"manifest_version": 2, "version": "9.9.9-test", "installed": injected,
        "source": "/x", "managed": {"AGENTS.md": real}}
with open(os.path.join(ah, ".occams-agentic", "manifest.json"), "w") as fh:
    json.dump(data, fh)
PY
}
write_injected_manifest
run_bs_or_die
assert_contains "$OUT" "nothing will be pruned"
assert_not_contains "$OUT" "PRUNE:"
[[ -e "$AH/scripts/tool-b.sh" ]] || die "injected managed entry was honored (file pruned)"
[[ "$(manifest_field manifest_version)" == "2" ]] || die "manifest not repaired after injection attempt"
# jq fallback parity: run with a PATH that has every needed tool except python3
if command -v jq >/dev/null 2>&1; then
  mkdir -p "$CASE/pathext"
  for tool in bash sh find grep cat cut sha256sum stat date mktemp cp mv rm chmod mkdir ls sort jq dirname basename readlink git; do
    ln -s "$(command -v "$tool")" "$CASE/pathext/$tool"
  done
  if (PATH="$CASE/pathext" command -v python3) >/dev/null 2>&1; then
    die "python3 exclusion ineffective"
  fi
  write_injected_manifest
  set +e
  OUT="$(PATH="$CASE/pathext" HOME="$HOME_DIR" AGENTS_HOME="$AH" bash "$SRC/bin/bootstrap.sh" 2>&1)"
  RC=$?
  set -e
  [[ $RC -eq 0 ]] || { printf '%s\n' "$OUT" >&2; die "bootstrap failed under jq parser path"; }
  assert_contains "$OUT" "nothing will be pruned"
  assert_not_contains "$OUT" "PRUNE:"
  [[ -e "$AH/scripts/tool-b.sh" ]] || die "injected entry honored under jq parser"
else
  say "  (jq not present — jq parity sub-check skipped)"
fi
ok "line-protocol injection via installed: corrupt + no prune (python3 and jq parsers)"

# --- Case: BSD canonicalize fallback normalizes .. in missing tail -------------
new_case canonical-fallback
snap_before="$(snapshot_tree "$SRC")"
mkdir -p "$CASE/shadowbin"
printf '#!/bin/sh\nexit 1\n' > "$CASE/shadowbin/readlink"   # probe fails -> fallback path
chmod +x "$CASE/shadowbin/readlink"
[[ "$(PATH="$CASE/shadowbin:$PATH" command -v readlink)" == "$CASE/shadowbin/readlink" ]] || die "readlink shadow ineffective"
set +e
OUT="$(PATH="$CASE/shadowbin:$PATH" HOME="$HOME_DIR" AGENTS_HOME="$CASE/gone/../repo" bash "$SRC/bin/bootstrap.sh" 2>&1)"
RC=$?
set -e
[[ $RC -ne 0 ]] || die "canonicalize fallback allowed 'gone/../repo' overlap bypass"
assert_contains "$OUT" "must not equal the source repo"
[[ "$(snapshot_tree "$SRC")" == "$snap_before" ]] || die "source repo was modified"
# Fallback still canonicalizes a normal path correctly:
set +e
OUT="$(PATH="$CASE/shadowbin:$PATH" HOME="$HOME_DIR" AGENTS_HOME="$AH" bash "$SRC/bin/bootstrap.sh" 2>&1)"
RC=$?
set -e
[[ $RC -eq 0 ]] || { printf '%s\n' "$OUT" >&2; die "fallback canonicalize broke a normal install"; }
assert_files_eq "$SRC/AGENTS.md" "$AH/AGENTS.md"
ok "canonicalize fallback: gone/../repo refused pre-write (source byte-identical), normal paths work"

# --- Case: planted reserved-temp symlinks never affect targets -----------------
new_case temp-litter-symlink
run_bs_or_die >/dev/null
printf 'victim\n' > "$CASE/victim.txt"
ln -s "$CASE/victim.txt" "$AH/scripts/.occams-bootstrap-tmp.planted.1"
ln -s "$CASE/victim.txt" "$AH/skills/alpha/.occams-bootstrap-tmp.planted.2"
printf 'junk\n' > "$AH/conventions/.occams-bootstrap-tmp.planted.3"
ln -s "$CASE/victim.txt" "$AH/scripts/keep-me-link"   # unmanaged, outside reserved prefix
run_bs_or_die
[[ "$(cat "$CASE/victim.txt")" == "victim" ]] || die "reserved-temp symlink target modified"
[[ ! -L "$AH/scripts/.occams-bootstrap-tmp.planted.1" && ! -e "$AH/scripts/.occams-bootstrap-tmp.planted.1" ]] || die "planted temp symlink not cleaned"
[[ ! -L "$AH/skills/alpha/.occams-bootstrap-tmp.planted.2" && ! -e "$AH/skills/alpha/.occams-bootstrap-tmp.planted.2" ]] || die "planted temp symlink in skill dir not cleaned"
[[ ! -e "$AH/conventions/.occams-bootstrap-tmp.planted.3" ]] || die "planted temp file not cleaned"
[[ -L "$AH/scripts/keep-me-link" ]] || die "unmanaged non-prefixed symlink was removed"
assert_contains "$OUT" "SKIP: AGENTS.md"
ok "reserved-temp litter: planted symlinks removed without touching targets, normal install succeeds"

# --- Case: mode-700 invariant enforced every real run --------------------------
new_case mode-invariant
run_bs_or_die >/dev/null
mkdir -p "$AH/.occams-agentic/backups/20240101T000000Z" "$AH/.occams-agentic/backups/random-dir"
printf 'x\n' > "$AH/.occams-agentic/backups/20240101T000000Z/f.txt"
chmod 755 "$AH/.occams-agentic" "$AH/.occams-agentic/backups" \
          "$AH/.occams-agentic/backups/20240101T000000Z" "$AH/.occams-agentic/backups/random-dir"
run_bs_or_die >/dev/null   # nothing divergent -> no new backup created
[[ "$(stat -c '%a' "$AH/.occams-agentic")" == "700" ]] || die ".occams-agentic not re-enforced to 700"
[[ "$(stat -c '%a' "$AH/.occams-agentic/backups")" == "700" ]] || die "backups root not re-enforced to 700"
[[ "$(stat -c '%a' "$AH/.occams-agentic/backups/20240101T000000Z")" == "700" ]] || die "controlled generation dir not re-enforced to 700"
[[ "$(stat -c '%a' "$AH/.occams-agentic/backups/random-dir")" == "755" ]] || die "non-controlled entry must be left alone"
ok "mode invariant: state dirs re-enforced to 700 with no new backup; foreign entries untouched"

# --- Case: FIFO at managed destination (install path, timeout-safe) ------------
new_case fifo-install
run_bs_or_die >/dev/null
rm "$AH/scripts/tool-b.sh"
mkfifo "$AH/scripts/tool-b.sh"
set +e
OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$AH" timeout 60 bash "$SRC/bin/bootstrap.sh" 2>&1)"
RC=$?
set -e
[[ $RC -eq 0 ]] || { printf '%s\n' "$OUT" >&2; die "bootstrap failed or hung (rc=$RC) with FIFO at managed path"; }
assert_contains "$OUT" "special file"
[[ -p "$AH/scripts/tool-b.sh" ]] || die "FIFO was replaced"
[[ "$(manifest_hash_for scripts/tool-b.sh)" == "<absent>" ]] || die "FIFO destination claimed in manifest"
ok "FIFO at managed destination: warned, retained, not claimed, no hang"

# --- Case: FIFO at prune path (timeout-safe) ------------------------------------
new_case fifo-prune
run_bs_or_die >/dev/null
rm "$SRC/scripts/tool-b.sh"          # dropped from source -> prune candidate
rm "$AH/scripts/tool-b.sh"
mkfifo "$AH/scripts/tool-b.sh"
set +e
OUT="$(HOME="$HOME_DIR" AGENTS_HOME="$AH" timeout 60 bash "$SRC/bin/bootstrap.sh" 2>&1)"
RC=$?
set -e
[[ $RC -eq 0 ]] || { printf '%s\n' "$OUT" >&2; die "bootstrap failed or hung (rc=$RC) with FIFO at prune path"; }
assert_contains "$OUT" "PRUNE skipped: scripts/tool-b.sh"
[[ -p "$AH/scripts/tool-b.sh" ]] || die "FIFO was removed during prune"
ok "FIFO at prune path: warned, retained, never hashed, no hang"

# --- Case: `installed` field shape -> corrupt (both parsers), no prune --------
# Absent `installed` is allowed as empty; an explicit null/bool/number/list or
# a string with control bytes must mark the manifest corrupt on BOTH parser
# paths (python3 and jq), with pruning disabled that run.
new_case installed-shape
run_bs_or_die >/dev/null
rm "$SRC/scripts/tool-b.sh"   # dropped from source: a healthy manifest would prune the dest
real_hash="sha256:$(sha256sum "$AH/scripts/tool-b.sh" | cut -d' ' -f1)"
write_installed_manifest() { # $1 = payload kind
  python3 - "$1" "$AH" "$real_hash" <<'PY'
import json, os, sys
kind, ah, real_hash = sys.argv[1], sys.argv[2], sys.argv[3]
payloads = {
    "newline": "2024-01-01T00:00:00Z\nforged-line",
    "null": None,
    "false": False,
    "number": 1700000000,
    "list": ["2024-01-01T00:00:00Z"],
}
data = {"manifest_version": 2, "version": "9.9.9-test",
        "installed": payloads[kind], "source": "/x",
        "managed": {"scripts/tool-b.sh": real_hash}}
with open(os.path.join(ah, ".occams-agentic", "manifest.json"), "w") as fh:
    json.dump(data, fh)
PY
}
write_absent_manifest() { # no "installed" key at all
  python3 - "$AH" <<'PY'
import hashlib, json, os, sys
ah = sys.argv[1]
with open(os.path.join(ah, "scripts", "tool-b.sh"), "rb") as fh:
    real = "sha256:" + hashlib.sha256(fh.read()).hexdigest()
data = {"manifest_version": 2, "version": "9.9.9-test", "source": "/x",
        "managed": {"scripts/tool-b.sh": real}}
with open(os.path.join(ah, ".occams-agentic", "manifest.json"), "w") as fh:
    json.dump(data, fh)
PY
}
mkdir -p "$CASE/pathext"
jq_parity=false
if command -v jq >/dev/null 2>&1; then
  for tool in bash sh find grep cat cut sha256sum stat date mktemp cp mv rm chmod mkdir ls sort jq dirname basename readlink git; do
    ln -s "$(command -v "$tool")" "$CASE/pathext/$tool"
  done
  if (PATH="$CASE/pathext" command -v python3) >/dev/null 2>&1; then
    die "python3 exclusion ineffective"
  fi
  jq_parity=true
else
  say "  (jq not present — jq installed-shape sub-checks skipped)"
fi
for parser in python3 jq; do
  [[ "$parser" == "jq" && "$jq_parity" == "false" ]] && continue
  for payload in newline null false number list; do
    write_installed_manifest "$payload"
    if [[ "$parser" == "jq" ]]; then
      set +e
      OUT="$(PATH="$CASE/pathext" HOME="$HOME_DIR" AGENTS_HOME="$AH" bash "$SRC/bin/bootstrap.sh" 2>&1)"
      RC=$?
      set -e
      [[ $RC -eq 0 ]] || { printf '%s\n' "$OUT" >&2; die "bootstrap failed under jq parser path (payload: $payload)"; }
    else
      run_bs_or_die >/dev/null
    fi
    assert_contains "$OUT" "nothing will be pruned"
    assert_not_contains "$OUT" "PRUNE:"
    [[ -e "$AH/scripts/tool-b.sh" ]] || die "installed payload '$payload' honored under $parser (file pruned)"
    [[ "$(manifest_field manifest_version)" == "2" ]] || die "manifest not repaired (payload: $payload, parser: $parser)"
  done
done
# Absent `installed` is allowed as empty: a clean manifest prunes normally.
write_absent_manifest
run_bs_or_die
assert_contains "$OUT" "PRUNE: scripts/tool-b.sh"
[[ ! -e "$AH/scripts/tool-b.sh" ]] || die "absent installed must be allowed as empty (prune refused, python3)"
if [[ "$jq_parity" == "true" ]]; then
  printf 'tool-b\n' > "$AH/scripts/tool-b.sh"   # recreate dest (currently unmanaged)
  write_absent_manifest
  set +e
  OUT="$(PATH="$CASE/pathext" HOME="$HOME_DIR" AGENTS_HOME="$AH" bash "$SRC/bin/bootstrap.sh" 2>&1)"
  RC=$?
  set -e
  [[ $RC -eq 0 ]] || { printf '%s\n' "$OUT" >&2; die "bootstrap failed under jq parser path (absent installed)"; }
  assert_contains "$OUT" "PRUNE: scripts/tool-b.sh"
  [[ ! -e "$AH/scripts/tool-b.sh" ]] || die "absent installed must be allowed as empty (prune refused, jq)"
fi
ok "installed field: newline/null/false/number/list corrupt + no prune (python3 + jq); absent allowed as empty"

# --- Case: verbatim INSTALL.md uninstall snippet (normal install) -------------
new_case uninstall-normal
run_bs_or_die >/dev/null
extract_uninstall_block "$REPO_ROOT/INSTALL.md" "$CASE/uninstall.sh"
set +e
OUT="$(HOME="$HOME_DIR" bash "$CASE/uninstall.sh" 2>&1)"
RC=$?
set -e
[[ $RC -eq 0 ]] || { printf '%s\n' "$OUT" >&2; die "verbatim uninstall failed on a normal install"; }
assert_contains "$OUT" "removed file AGENTS.md"
[[ ! -e "$AH/AGENTS.md" ]]                   || die "AGENTS.md not removed"
[[ ! -e "$AH/skills/alpha/SKILL.md" ]]       || die "managed skill file not removed"
[[ ! -e "$AH/skills/alpha/nested/deep.md" ]] || die "nested managed file not removed"
[[ ! -e "$AH/scripts/tool-a.sh" ]]           || die "managed script not removed"
[[ ! -e "$AH/conventions/principles.md" ]]   || die "managed convention not removed"
[[ ! -d "$AH/.occams-agentic" ]]             || die "manifest/backup store not removed"
[[ -f "$AH/wiki/index.md" ]]                 || die "wiki removed by uninstall"
[[ -d "$AH/repos" && -d "$AH/scratch" ]]     || die "user dirs removed by uninstall"
ok "verbatim uninstall (normal): managed files + manifest store removed, wiki/repos/scratch preserved"

# --- Case: verbatim uninstall vs final symlink under an escaping parent -------
# Manifest entry skills/x/file resolves through skills/x -> outside, where
# `file` is itself a symlink. The snippet must refuse all-or-nothing BEFORE
# any islink unlink handling: rc nonzero, outside link/target survive, and no
# managed file, the manifest, or the backup store is touched.
new_case uninstall-hostile
run_bs_or_die >/dev/null
printf 'user edit\n' >> "$AH/conventions/principles.md"
run_bs_or_die >/dev/null   # divergent run -> creates a backup generation
[[ -d "$AH/.occams-agentic/backups" ]] || die "fixture: no backup generation created"
mkdir -p "$CASE/outside"
printf 'victim\n' > "$CASE/victim.txt"
ln -s "$CASE/victim.txt" "$CASE/outside/file"
ln -s "$CASE/outside" "$AH/skills/x"
python3 - "$AH" <<'PY'
import json, os, sys
ah = sys.argv[1]
mpath = os.path.join(ah, ".occams-agentic", "manifest.json")
with open(mpath) as fh:
    data = json.load(fh)
data["managed"]["skills/x/file"] = "sha256:" + "0" * 64
with open(mpath, "w") as fh:
    json.dump(data, fh)
PY
extract_uninstall_block "$REPO_ROOT/INSTALL.md" "$CASE/uninstall.sh"
set +e
OUT="$(HOME="$HOME_DIR" bash "$CASE/uninstall.sh" 2>&1)"
RC=$?
set -e
[[ $RC -ne 0 ]] || die "verbatim uninstall succeeded despite final symlink under escaping parent"
assert_contains "$OUT" "escapes home"
[[ -L "$CASE/outside/file" ]] || die "outside symlink unlinked through escaping parent"
[[ "$(cat "$CASE/victim.txt")" == "victim" ]] || die "outside symlink target modified"
[[ -L "$AH/skills/x" ]] || die "escaping parent symlink was removed"
[[ -f "$AH/AGENTS.md" ]] || die "managed file deleted despite all-or-nothing refusal"
[[ -f "$AH/skills/alpha/nested/deep.md" ]] || die "managed skill file deleted despite refusal"
[[ -f "$(manifest_path)" ]] || die "manifest removed despite refusal"
[[ -d "$AH/.occams-agentic/backups" ]] || die "backup store removed despite refusal"
ok "verbatim uninstall (hostile): final symlink under escaping parent refused all-or-nothing; outside link/target, managed files, manifest, backups survive"

say ""
say "ALL $CASES CASES PASSED"
