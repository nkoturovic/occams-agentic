#!/usr/bin/env bash
# occams-agentic bootstrap — install/update managed framework files in ~/.agents/
#
# Managed-asset lifecycle (manifest v2):
#   - Every managed file is tracked as relpath -> "sha256:<hash>" in
#     $AGENTS_HOME/.occams-agentic/manifest.json. Manifest reads are strict
#     and all-or-nothing: only AGENTS.md, skills/<skill>/..., and top-level
#     scripts/ + conventions/ paths with exact sha256 values are legal; any
#     violation marks the manifest corrupt (no pruning that run).
#   - Installs/updates are per-file (same-dir mktemp O_EXCL temp + chmod +
#     atomic mv); skill directories are never swapped or recursively deleted.
#     Special nodes (FIFO/socket/device) at managed paths are warned about
#     and retained — never hashed (a FIFO read would block), never replaced.
#   - Divergent destinations and user-modified prunes are backed up to
#     .occams-agentic/backups/<UTC stamp>/<relpath> (cp -a); the newest 5
#     backup generations are kept (mtime-ordered rotation). .occams-agentic,
#     backups, and generation dirs are enforced to mode 700 on every real run.
#   - Files dropped from the source repo are pruned (old-manifest minus
#     current-source only); unmodified prunes need no backup. Empty owned
#     dirs are rmdir'd; unmanaged content is retained with a warning.
#   - Missing/corrupt/v1 manifest: divergent destinations are still backed
#     up, but NOTHING is pruned that run; a fresh v2 manifest is written last.
#   - Symlinks: AGENTS_HOME itself may be a symlink (canonicalized, read-only).
#     Managed section roots (skills/scripts/conventions/.occams-agentic/
#     backups) as symlinks are fatal. A symlink at a managed file path is
#     backed up and replaced (target untouched); any deeper symlinked
#     ancestor skips the file with a warning (never claimed, never
#     traversed — install or prune).
#   - Requires Bash >= 4. macOS-portable: BSD stat/readlink fallbacks; stock
#     macOS find supports -maxdepth/-mindepth/-print0/-delete (confirmed via
#     Apple shell_cmds sources) — no generic POSIX portability is claimed.
#
# Usage: ./bootstrap.sh [--dry-run] [--update] [--version]
set -euo pipefail

if (( BASH_VERSINFO[0] < 4 )); then
  printf 'ERROR: bootstrap requires Bash >= 4 (found Bash %s).\n' "${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}" >&2
  printf 'On macOS: brew install bash, then run with the newer bash (e.g. /opt/homebrew/bin/bash bin/bootstrap.sh).\n' >&2
  exit 1
fi

AGENTS_HOME_RAW="${AGENTS_HOME:-$HOME/.agents}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
VERSION="$(cat "$REPO_ROOT/VERSION")"
DRY_RUN=false
UPDATE=false
BACKUP_KEEP=5
TMP_PREFIX=".occams-bootstrap-tmp"

# --- Output helpers -------------------------------------------------------
say()    { printf '%s\n' "$*"; }
note()   { printf '  %s\n' "$*"; }
warn()   { WARNINGS=$((WARNINGS + 1)); printf 'WARN: %s\n' "$*" >&2; }
notice() { printf 'NOTICE: %s\n' "$*" >&2; }
die()    { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# --- State ----------------------------------------------------------------
WARNINGS=0
INSTALLS=0; UPDATES=0; SKIPS=0; PRUNES=0; BACKUPS=0
BACKUP_STAMP=""
MANIFEST_STATE="missing"   # ok | v1 | corrupt | missing
OLD_INSTALLED=""
declare -A OLD_MANAGED=()   # relpath -> sha256:<hash>   (from previous v2 manifest)
declare -A NEW_MANAGED=()   # relpath -> sha256:<hash>   (this run; written last)
declare -A SRC_PATH=()      # relpath -> absolute source file
declare -A SKILL_SKIPPED=() # skill name -> 1 (symlinked skill root)
declare -A RMDIR_WARNED=()  # dir relpath -> 1 (dedup retain warnings)
declare -A SKIP_ANCESTOR_WARNED=() # symlinked ancestor relpath -> 1 (dedup)
SHIPPED_SKILLS=()
TMP_FILES=()

on_exit() {
  local t
  if ((${#TMP_FILES[@]})); then
    for t in "${TMP_FILES[@]}"; do
      if [[ -e "$t" ]]; then rm -f "$t"; fi
    done
  fi
  return 0
}
trap on_exit EXIT

# --- Portability helpers ----------------------------------------------------
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    die "need sha256sum or shasum on PATH"
  fi
}

# Octal file mode: GNU `stat -c %a`, BSD `stat -f %Lp`.
mode_of() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

# Read-only path canonicalization (no writes; safe in dry-run). Resolves
# symlinks in the deepest existing ancestor; appends the not-yet-existing
# tail lexically. GNU readlink -m when available, POSIX cd -P fallback.
canonicalize() {
  local p="$1"
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  if readlink -m / >/dev/null 2>&1; then
    readlink -m "$p"
    return 0
  fi
  local rest="" base="$p"
  while [[ ! -d "$base" ]]; do
    rest="/${base##*/}$rest"
    base="${base%/*}"
    [[ -n "$base" ]] || base="/"
  done
  base="$(cd "$base" 2>/dev/null && pwd -P)" || return 1
  if [[ "$base" == "/" && -z "$rest" ]]; then
    printf '/\n'
    return 0
  fi
  # Normalize "." / ".." in the nonexistent lexical tail. The base is already
  # canonical (cd -P), so ".." may safely pop base segments too — a lexical
  # pop of a canonical path equals its physical parent. Without this, a tail
  # like "gone/../repo" would bypass the source-overlap guards.
  local -a stack=()
  local -a rsegs=()
  local s
  IFS='/' read -r -a rsegs <<< "${base#/}"
  for s in ${rsegs[@]+"${rsegs[@]}"}; do
    [[ -n "$s" ]] && stack+=("$s")
  done
  IFS='/' read -r -a rsegs <<< "$rest"
  for s in ${rsegs[@]+"${rsegs[@]}"}; do
    case "$s" in
      ""|.) ;;
      ..) if ((${#stack[@]})); then unset 'stack[${#stack[@]}-1]'; fi ;;
      *) stack+=("$s") ;;
    esac
  done
  local IFS='/'
  if ((${#stack[@]})); then
    printf '/%s\n' "${stack[*]}"
  else
    printf '/\n'
  fi
}

# --- Arg parsing ----------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) DRY_RUN=true; shift ;;
    --update) UPDATE=true; shift ;;
    --version) echo "occams-agentic $VERSION"; exit 0 ;;
    -h|--help)
      echo "Usage: bootstrap.sh [--dry-run] [--update] [--version]"
      echo "  --dry-run  Print the INSTALL/UPDATE/SKIP/PRUNE/BACKUP/WARN plan; write nothing"
      echo "  --update   Alias for a plain install run (install is idempotent and updates in place)"
      echo "  --version  Print version and exit"
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

# --- AGENTS_HOME canonicalization + sanity ---------------------------------
# A symlinked AGENTS_HOME is intentional and supported: resolve it once,
# read-only, then operate on the canonical path.
AGENTS_HOME="$(canonicalize "$AGENTS_HOME_RAW")"
MANIFEST_DIR="$AGENTS_HOME/.occams-agentic"
MANIFEST_FILE="$MANIFEST_DIR/manifest.json"
BACKUPS_DIR="$MANIFEST_DIR/backups"

[[ -n "$AGENTS_HOME" ]]  || die "AGENTS_HOME is empty"
[[ "$AGENTS_HOME" != "/" ]] || die "AGENTS_HOME must not be /"
if [[ -n "${HOME:-}" ]]; then
  HOME_CANON="$(canonicalize "$HOME")"
  [[ "$AGENTS_HOME" != "$HOME_CANON" ]] || die "AGENTS_HOME must not be your home directory"
fi
[[ "$AGENTS_HOME" != "$REPO_ROOT" ]] || die "AGENTS_HOME must not equal the source repo ($REPO_ROOT)"
# Refuse concrete overlaps that would put source files inside managed
# sections or our internal state. Repo clones under $AGENTS_HOME/repos are
# fine (source sections never align with managed ones there).
for section in skills scripts conventions; do
  managed_sec="$AGENTS_HOME/$section"
  source_sec="$REPO_ROOT/$section"
  case "$source_sec" in
    "$managed_sec"|"$managed_sec"/*) die "source $section/ ($source_sec) lies inside managed $section/ — refusing to run" ;;
  esac
  case "$managed_sec" in
    "$source_sec"|"$source_sec"/*) die "managed $section/ ($managed_sec) lies inside source $section/ — refusing to run" ;;
  esac
done
case "$MANIFEST_DIR" in
  "$REPO_ROOT"|"$REPO_ROOT"/*) die "internal state dir ($MANIFEST_DIR) would land inside the source repo — refusing to run" ;;
esac
case "$REPO_ROOT" in
  "$MANIFEST_DIR"/*) die "source repo lies inside the internal state dir — refusing to run" ;;
esac

say "occams-agentic v${VERSION} bootstrap"
say "Target: $AGENTS_HOME"
if [[ "$UPDATE" == "true" ]]; then
  say "Mode: update (--update is an alias for install; install is idempotent)"
fi
if [[ "$DRY_RUN" == "true" ]]; then
  say "Mode: dry-run — plan only; nothing will be written"
fi

# --- Safety checks ---------------------------------------------------------
[[ -d "$REPO_ROOT/skills" ]]    || die "cannot find skills/ in repo root — run from the occams-agentic repo"
[[ -f "$REPO_ROOT/AGENTS.md" ]] || die "cannot find AGENTS.md in repo root — run from the occams-agentic repo"

# Framework-owned section roots must be real directories. A symlinked
# AGENTS_HOME root is fine (canonicalized above); symlinked sections are not.
for sec in "$AGENTS_HOME/skills" "$AGENTS_HOME/scripts" "$AGENTS_HOME/conventions" "$MANIFEST_DIR" "$BACKUPS_DIR"; do
  [[ -L "$sec" ]] && die "${sec#"$AGENTS_HOME"/} is a symlink — managed section roots must be real directories (target left untouched)"
done

# --- Temp-litter cleanup (bootstrap-owned naming only) ----------------------
# Removes stale "$TMP_PREFIX.*" regular files AND symlinks (never followed)
# left by interrupted prior runs. Anything else is untouched. Dry-run: skip.
cleanup_temp_litter() {
  [[ "$DRY_RUN" == "false" && -d "$AGENTS_HOME" ]] || return 0
  find "$AGENTS_HOME" -maxdepth 4 \( -type f -o -type l \) -name "$TMP_PREFIX.*" -delete 2>/dev/null || true
}

# --- Manifest validation ----------------------------------------------------
# Legal managed keys: AGENTS.md | scripts/<file> | conventions/<file> |
# skills/<skill>/<path...>. No absolute paths, no empty/"." /".." segments
# (covers "//", leading/trailing "/"), no control/non-printable bytes.
valid_managed_key() {
  local k="$1" seg
  local LC_ALL=C
  local badchars='*[! -~]*'   # any byte outside printable ASCII + space
  [[ -n "$k" ]] || return 1
  case "$k" in
    $badchars) return 1 ;;   # reject control bytes / non-printables
  esac
  local -a segs=()
  IFS='/' read -r -a segs <<< "$k"
  for seg in "${segs[@]}"; do
    case "$seg" in ""|.|..) return 1 ;; esac
  done
  case "${segs[0]}" in
    AGENTS.md)             [[ ${#segs[@]} -eq 1 ]] ;;
    scripts|conventions)   [[ ${#segs[@]} -eq 2 ]] ;;
    skills)                [[ ${#segs[@]} -ge 3 ]] ;;
    *) return 1 ;;
  esac
}

valid_managed_value() {
  [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]
}

# --- Manifest read -----------------------------------------------------------
# Populates OLD_MANAGED / OLD_INSTALLED / MANIFEST_STATE. All-or-nothing:
# any structural or shape violation -> corrupt, OLD_MANAGED stays empty,
# no pruning this run.
read_manifest() {
  [[ -f "$MANIFEST_FILE" ]] || { MANIFEST_STATE="missing"; return 0; }
  local parser="" out rc
  if command -v python3 >/dev/null 2>&1; then
    parser=python3
  elif command -v jq >/dev/null 2>&1; then
    parser=jq
  else
    MANIFEST_STATE="corrupt"
    notice "no python3 or jq available to read the manifest — treating it as unreadable"
    return 0
  fi
  if [[ "$parser" == "python3" ]]; then
    out="$(python3 - "$MANIFEST_FILE" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
if data.get("manifest_version") != 2:
    sys.exit(3)
managed = data.get("managed")
if not isinstance(managed, dict):
    sys.exit(2)
for k, v in managed.items():
    if not isinstance(k, str) or not isinstance(v, str):
        sys.exit(2)
# Absent "installed" is allowed (treated as empty). If the key is present it
# must be a string: explicit null/bool/number/list/object is hostile.
if "installed" in data:
    inst = data["installed"]
    if not isinstance(inst, str):
        sys.exit(2)
else:
    inst = ""
# The line protocol is tab/newline delimited: an installed value smuggling
# control bytes could inject forged "relpath<TAB>hash" lines downstream.
if any(ord(c) < 0x20 or ord(c) == 0x7F for c in inst):
    sys.exit(2)
sys.stdout.write("@installed\t" + inst + "\n")
for k, v in managed.items():
    sys.stdout.write(k + "\t" + v + "\n")
PY
)" && rc=0 || rc=$?
  else
    if ! jq -e 'type == "object"' "$MANIFEST_FILE" >/dev/null 2>&1; then
      rc=2
    elif ! jq -e '.manifest_version == 2' "$MANIFEST_FILE" >/dev/null 2>&1; then
      rc=3
    elif ! jq -e '(.managed | type == "object") and ([.managed[] | type == "string"] | all) and ((has("installed") == false) or (((.installed | type) == "string") and ([.installed | explode[] | select(. < 32 or . == 127)] | length == 0)))' "$MANIFEST_FILE" >/dev/null 2>&1; then
      rc=2
    else
      out="$(jq -r '"@installed\t\(.installed // "")", (.managed | to_entries[] | "\(.key)\t\(.value)")' "$MANIFEST_FILE")" && rc=0 || rc=$?
    fi
  fi
  case $rc in
    0) MANIFEST_STATE="ok" ;;
    3) MANIFEST_STATE="v1" ;;
    *) MANIFEST_STATE="corrupt" ;;
  esac
  [[ "$MANIFEST_STATE" == "ok" ]] || return 0
  # Shape validation, all-or-nothing (single implementation for both parsers).
  local k v bad="" installed=""
  local -A parsed=()
  while IFS=$'\t' read -r k v; do
    [[ -n "$k" ]] || continue
    if [[ "$k" == "@installed" ]]; then
      installed="$v"
      continue
    fi
    if ! valid_managed_key "$k" || ! valid_managed_value "$v"; then
      bad="$k"
      break
    fi
    parsed["$k"]="$v"
  done <<< "$out"
  if [[ -n "$bad" ]]; then
    MANIFEST_STATE="corrupt"
    notice "manifest contains an illegal managed entry ('$bad') — treating the manifest as corrupt"
    return 0
  fi
  OLD_INSTALLED="$installed"
  if ((${#parsed[@]})); then
    for k in "${!parsed[@]}"; do
      OLD_MANAGED["$k"]="${parsed[$k]}"
    done
  fi
}

# --- Source enumeration ------------------------------------------------------
# Managed set = AGENTS.md + every regular file under shipped skills (dotfiles
# included, nested dirs included) + top-level regular scripts/conventions.
enumerate_source() {
  SRC_PATH["AGENTS.md"]="$REPO_ROOT/AGENTS.md"
  local d f rel skill section
  while IFS= read -r -d '' d; do
    skill="$(basename "$d")"
    SHIPPED_SKILLS+=("$skill")
    while IFS= read -r -d '' f; do
      rel="skills/$skill/${f#"$d"/}"
      SRC_PATH["$rel"]="$f"
    done < <(find "$d" -type f -print0)
  done < <(find "$REPO_ROOT/skills" -mindepth 1 -maxdepth 1 -type d -print0)
  for section in scripts conventions; do
    while IFS= read -r -d '' f; do
      SRC_PATH["$section/$(basename "$f")"]="$f"
    done < <(find "$REPO_ROOT/$section" -maxdepth 1 -type f -print0)
  done
}

# --- Dual-manager detection ---------------------------------------------------
# If another manager's .skill-lock.json merely mentions a shipped skill name,
# warn and continue (we still install our copy, backing up divergent files).
# Plain substring check — no schema parsing, no coupling to the other tool.
check_skill_locks() {
  local lock skill
  for lock in "$AGENTS_HOME/skills/.skill-lock.json" "$AGENTS_HOME/.skill-lock.json"; do
    [[ -f "$lock" ]] || continue
    if ((${#SHIPPED_SKILLS[@]})); then
      for skill in "${SHIPPED_SKILLS[@]}"; do
        if grep -qF -- "$skill" "$lock"; then
          warn "another manager appears to own skill '$skill' (mentioned in $lock); installing the occams copy anyway — divergent files will be backed up. Resolve by letting only one manager own this skill."
        fi
      done
    fi
  done
}

# --- Directory structure -------------------------------------------------------
create_dirs() {
  local d
  for d in "$AGENTS_HOME" "$AGENTS_HOME/skills" "$AGENTS_HOME/scripts" \
           "$AGENTS_HOME/conventions" "$AGENTS_HOME/repos" "$AGENTS_HOME/scratch" \
           "$AGENTS_HOME/wiki" "$MANIFEST_DIR"; do
    if [[ ! -d "$d" ]]; then
      if [[ "$DRY_RUN" == "true" ]]; then
        say "INSTALL: ${d#"$AGENTS_HOME"/}/ (directory)"
      else
        mkdir -p "$d"
        note "created dir: ${d#"$AGENTS_HOME"/}"
      fi
    fi
  done
}

# Enforce the mode-700 invariant on our internal state every real run, even
# when no new backup is created. Only controlled generation names are
# touched; symlinks and foreign entries are left alone. Dry-run: write-free.
enforce_state_modes() {
  [[ "$DRY_RUN" == "false" ]] || return 0
  chmod 700 "$MANIFEST_DIR"
  if [[ -d "$BACKUPS_DIR" && ! -L "$BACKUPS_DIR" ]]; then
    chmod 700 "$BACKUPS_DIR"
    local g
    for g in "$BACKUPS_DIR"/*; do
      if [[ -d "$g" && ! -L "$g" && "${g##*/}" =~ ^[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$ ]]; then
        chmod 700 "$g"
      fi
    done
  fi
}

# --- Backups ---------------------------------------------------------------------
ensure_backup_stamp() {
  [[ -n "$BACKUP_STAMP" ]] && return 0
  local base cand n
  base="$(date -u +%Y%m%dT%H%M%SZ)"
  cand="$base"; n=2
  while [[ -e "$BACKUPS_DIR/$cand" || -L "$BACKUPS_DIR/$cand" ]]; do
    cand="${base}-$n"; n=$((n + 1))
  done
  BACKUP_STAMP="$cand"
  if [[ "$DRY_RUN" == "false" ]]; then
    mkdir -p "$BACKUPS_DIR/$BACKUP_STAMP"
    chmod 700 "$BACKUPS_DIR" "$BACKUPS_DIR/$BACKUP_STAMP"
  fi
}

# Back up the file/symlink currently at $AGENTS_HOME/$1 (cp -a: symlinks are
# copied as links — targets are never followed).
do_backup() {
  local rel="$1" dest="$AGENTS_HOME/$1" bdir bpath
  ensure_backup_stamp
  bdir="$(dirname "$rel")"
  bpath="$BACKUPS_DIR/$BACKUP_STAMP/$rel"
  if [[ "$DRY_RUN" == "false" ]]; then
    [[ "$bdir" == "." ]] || mkdir -p "$BACKUPS_DIR/$BACKUP_STAMP/$bdir"
    cp -a "$dest" "$bpath"
  fi
  say "BACKUP: $rel -> .occams-agentic/backups/$BACKUP_STAMP/$rel"
  BACKUPS=$((BACKUPS + 1))
}

# Keep the newest BACKUP_KEEP generations, ordered by directory mtime (not
# name — a lexicographic sort misfires on "-10" vs "-2" suffixes). Only our
# controlled generation names are eligible; symlinks are never traversed.
rotate_backups() {
  [[ "$DRY_RUN" == "false" ]] || return 0
  [[ -d "$BACKUPS_DIR" && ! -L "$BACKUPS_DIR" ]] || return 0
  local newest_first=() g count i
  while IFS= read -r g; do
    [[ "$g" =~ ^[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$ ]] || continue
    [[ -d "$BACKUPS_DIR/$g" && ! -L "$BACKUPS_DIR/$g" ]] || continue
    newest_first+=("$g")
  done < <(ls -1t "$BACKUPS_DIR" 2>/dev/null)
  count=${#newest_first[@]}
  for ((i = BACKUP_KEEP; i < count; i++)); do
    rm -rf "${BACKUPS_DIR:?}/${newest_first[$i]}"
    note "rotated out old backup generation: ${newest_first[$i]}"
  done
}

# --- Atomic per-file write -------------------------------------------------------
# Unpredictable same-directory temp via mktemp (O_EXCL) + chmod (match source
# mode) + atomic mv. Never a dir swap.
write_atomic() {
  local src="$1" dest="$2" tmp mode
  tmp="$(mktemp "$(dirname "$dest")/$TMP_PREFIX.$(basename "$dest").XXXXXX")"
  TMP_FILES+=("$tmp")
  cp "$src" "$tmp"
  mode="$(mode_of "$src")"
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$dest"
}

# --- Symlink helpers ---------------------------------------------------------------
# Print the first symlinked ancestor of relpath below AGENTS_HOME, if any.
symlink_ancestor() {
  local rel="$1" prefix="" parts i
  IFS='/' read -r -a parts <<< "$rel"
  for ((i = 0; i < ${#parts[@]} - 1; i++)); do
    prefix="${prefix:+$prefix/}${parts[$i]}"
    if [[ -L "$AGENTS_HOME/$prefix" ]]; then
      printf '%s' "$prefix"
      return 0
    fi
  done
  return 1
}

# --- Install one managed file -------------------------------------------------------
install_file() {
  local rel="$1" src="$2" dest="$AGENTS_HOME/$1"
  local shash dhash sa
  shash="sha256:$(sha256_of "$src")"

  # Never install through a symlinked ancestor (e.g. skills/alpha/nested ->
  # elsewhere): warn, skip, and do not claim the file in the manifest.
  # The skill-root case is reported by the caller with a per-skill message;
  # this catches anything deeper. The final path itself MAY be a symlink —
  # that is replaced below, with the target untouched.
  sa=""
  sa="$(symlink_ancestor "$rel")" || true
  if [[ -n "$sa" ]]; then
    if [[ -z ${SKIP_ANCESTOR_WARNED[$sa]:-} ]]; then
      warn "$rel: ancestor '$sa' is a symlink — skipping (target untouched; not claimed in manifest)"
      SKIP_ANCESTOR_WARNED["$sa"]=1
    fi
    return 0
  fi

  if [[ -L "$dest" ]]; then
    # Symlink at a managed file path: back up the link, replace it with the
    # managed regular file. The link target is never read or modified.
    say "UPDATE: $rel (replaces symlink; target untouched)"
    do_backup "$rel"
    if [[ "$DRY_RUN" == "false" ]]; then
      mkdir -p "$(dirname "$dest")"
      write_atomic "$src" "$dest"
    fi
    UPDATES=$((UPDATES + 1))
    NEW_MANAGED["$rel"]="$shash"
    return 0
  fi

  if [[ -d "$dest" ]]; then
    warn "$rel: destination is a directory — skipped (not claimed in manifest)"
    return 0
  fi

  if [[ -f "$dest" ]]; then
    dhash="sha256:$(sha256_of "$dest")"
    if [[ "$dhash" == "$shash" ]]; then
      say "SKIP: $rel (identical)"
      SKIPS=$((SKIPS + 1))
      NEW_MANAGED["$rel"]="$shash"
      return 0
    fi
    say "UPDATE: $rel"
    do_backup "$rel"
    if [[ "$DRY_RUN" == "false" ]]; then
      write_atomic "$src" "$dest"
    fi
    UPDATES=$((UPDATES + 1))
    NEW_MANAGED["$rel"]="$shash"
    return 0
  fi

  if [[ -e "$dest" ]]; then
    # FIFO/socket/device/other special node: never hash (a FIFO read would
    # block), never overwrite — warn, retain, and do not claim.
    warn "$rel: destination is a special file (fifo/socket/device) — retained; not claimed in manifest"
    return 0
  fi

  say "INSTALL: $rel"
  if [[ "$DRY_RUN" == "false" ]]; then
    mkdir -p "$(dirname "$dest")"
    write_atomic "$src" "$dest"
  fi
  INSTALLS=$((INSTALLS + 1))
  NEW_MANAGED["$rel"]="$shash"
}

# --- Prune helpers --------------------------------------------------------------------
has_managed_under() {
  local prefix="$1/" k
  if ((${#NEW_MANAGED[@]})); then
    for k in "${!NEW_MANAGED[@]}"; do
      [[ "$k" == "$prefix"* ]] && return 0
    done
  fi
  return 1
}

# rmdir empty owned dirs left by a prune, bottom-up, stopping at the section
# roots (skills/scripts/conventions) and AGENTS_HOME. Warn + retain when
# unmanaged files remain.
prune_rmdir_walk() {
  [[ "$DRY_RUN" == "false" ]] || return 0
  local rel="$1" dir abs
  dir="$(dirname "$rel")"
  while [[ "$dir" != "." && "$dir" != "skills" && "$dir" != "scripts" && "$dir" != "conventions" ]]; do
    abs="$AGENTS_HOME/$dir"
    [[ -d "$abs" && ! -L "$abs" ]] || break
    if rmdir "$abs" 2>/dev/null; then
      note "rmdir: $dir/ (empty)"
    else
      if [[ -z ${RMDIR_WARNED[$dir]:-} ]] && ! has_managed_under "$dir"; then
        warn "retained $dir/ — unmanaged files remain (not touched)"
        RMDIR_WARNED["$dir"]=1
      fi
      break
    fi
    dir="$(dirname "$dir")"
  done
}

# Prune = old-manifest managed set minus current-source managed set.
# Only exact old-manifest file/symlink paths are removed; nothing is traversed.
prune_old_managed() {
  local rel dest dhash sa
  if ((${#OLD_MANAGED[@]})); then
    for rel in "${!OLD_MANAGED[@]}"; do
      [[ -z ${SRC_PATH[$rel]+x} ]] || continue   # still shipped -> still managed
      dest="$AGENTS_HOME/$rel"
      if [[ ! -e "$dest" && ! -L "$dest" ]]; then
        continue                               # already absent
      fi
      sa=""
      sa="$(symlink_ancestor "$rel")" || true
      if [[ -n "$sa" ]]; then
        warn "PRUNE skipped: $rel — ancestor '$sa' is a symlink; not traversing"
        continue
      fi
      if [[ -L "$dest" ]]; then
        say "PRUNE: $rel (symlink; link removed, target untouched)"
        do_backup "$rel"
        if [[ "$DRY_RUN" == "false" ]]; then rm -f "$dest"; fi
        PRUNES=$((PRUNES + 1))
        prune_rmdir_walk "$rel"
        continue
      fi
      if [[ -d "$dest" ]]; then
        warn "PRUNE skipped: $rel is a directory"
        continue
      fi
      if [[ ! -f "$dest" ]]; then
        # FIFO/socket/device: never hash (a FIFO read would block) — retain.
        warn "PRUNE skipped: $rel is a special file (fifo/socket/device) — retained"
        continue
      fi
      dhash="sha256:$(sha256_of "$dest")"
      if [[ "$dhash" == "${OLD_MANAGED[$rel]}" ]]; then
        say "PRUNE: $rel (unmodified)"
        if [[ "$DRY_RUN" == "false" ]]; then rm -f "$dest"; fi
        PRUNES=$((PRUNES + 1))
      else
        say "PRUNE: $rel (user-modified — backed up first)"
        do_backup "$rel"
        if [[ "$DRY_RUN" == "false" ]]; then rm -f "$dest"; fi
        PRUNES=$((PRUNES + 1))
      fi
      prune_rmdir_walk "$rel"
    done
  fi
}

# --- Wiki (install-once user data; never managed, never pruned) ----------------------
bootstrap_wiki() {
  if [[ -f "$AGENTS_HOME/wiki/index.md" ]]; then
    note "wiki already exists — preserved (user data; not managed)"
    return 0
  fi
  if [[ ! -d "$REPO_ROOT/wiki-template" ]]; then
    note "no wiki-template in source — skipping wiki bootstrap"
    return 0
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    say "INSTALL: wiki/ (template, install-once)"
    return 0
  fi
  cp -r "$REPO_ROOT/wiki-template/"* "$AGENTS_HOME/wiki/" 2>/dev/null || true
  cp "$REPO_ROOT/wiki-template/.gitignore" "$AGENTS_HOME/wiki/" 2>/dev/null || true
  local dir
  for dir in concepts patterns projects entities comparisons languages domain; do
    mkdir -p "$AGENTS_HOME/wiki/$dir"
  done
  for dir in articles docs papers user; do
    mkdir -p "$AGENTS_HOME/wiki/raw/$dir"
  done
  ln -sfn ../../repos "$AGENTS_HOME/wiki/raw/repos"
  if [[ ! -d "$AGENTS_HOME/wiki/.git" ]] && command -v git >/dev/null 2>&1; then
    git -C "$AGENTS_HOME/wiki" init --quiet
    note "wiki initialized as git repo"
  fi
  note "wiki template installed (install-once; excluded from managed manifest)"
}

# --- Manifest write (atomic; always the last write of the run) -----------------------
write_manifest() {
  if [[ "$DRY_RUN" == "true" ]]; then
    note "(dry-run) manifest not written"
    return 0
  fi
  mkdir -p "$MANIFEST_DIR"
  local now installed tmp k first
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  installed="${OLD_INSTALLED:-$now}"
  tmp="$(mktemp "$MANIFEST_DIR/$TMP_PREFIX.manifest.XXXXXX")"
  TMP_FILES+=("$tmp")
  {
    printf '{\n'
    printf '  "manifest_version": 2,\n'
    printf '  "version": "%s",\n' "$(json_escape "$VERSION")"
    printf '  "installed": "%s",\n' "$(json_escape "$installed")"
    printf '  "updated": "%s",\n' "$(json_escape "$now")"
    printf '  "source": "%s",\n' "$(json_escape "$REPO_ROOT")"
    printf '  "managed": {\n'
    first=1
    if ((${#NEW_MANAGED[@]})); then
      while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        if (( first )); then first=0; else printf ',\n'; fi
        printf '    "%s": "%s"' "$(json_escape "$k")" "$(json_escape "${NEW_MANAGED[$k]}")"
      done < <(printf '%s\n' "${!NEW_MANAGED[@]}" | LC_ALL=C sort)
    fi
    printf '\n  }\n}\n'
  } > "$tmp"
  mv -f "$tmp" "$MANIFEST_FILE"
  note "manifest v2 written: .occams-agentic/manifest.json (${#NEW_MANAGED[@]} managed files)"
}

# === Main ============================================================================
cleanup_temp_litter
read_manifest
case "$MANIFEST_STATE" in
  ok)      : ;;
  missing) notice "no manifest found — existing files are treated as user data: divergent destinations will be backed up, but nothing will be pruned this run" ;;
  v1)      notice "legacy v1 manifest detected — it cannot enumerate managed files: nothing will be pruned this run; a v2 manifest will be written" ;;
  corrupt) notice "manifest is unreadable or contains illegal entries — nothing will be pruned this run; a fresh v2 manifest will be written" ;;
esac

enumerate_source
check_skill_locks
create_dirs
enforce_state_modes

say ""
say "=== Installing managed files ==="
while IFS= read -r rel; do
  [[ -n "$rel" ]] || continue
  case "$rel" in
    skills/*/*)
      skill="${rel#skills/}"; skill="${skill%%/*}"
      if [[ -L "$AGENTS_HOME/skills/$skill" ]]; then
        if [[ -z ${SKILL_SKIPPED[$skill]:-} ]]; then
          warn "skills/$skill is a symlink — skipping this skill (target untouched; not claimed in manifest)"
          SKILL_SKIPPED["$skill"]=1
        fi
        continue
      fi
      ;;
  esac
  install_file "$rel" "${SRC_PATH[$rel]}"
done < <(printf '%s\n' "${!SRC_PATH[@]}" | LC_ALL=C sort)

say ""
if [[ "$MANIFEST_STATE" == "ok" ]]; then
  say "=== Pruning files dropped from source ==="
  prune_old_managed
else
  say "=== Pruning disabled this run (manifest: $MANIFEST_STATE) ==="
fi

say ""
bootstrap_wiki
rotate_backups
write_manifest

# --- Optional: remind about API keys ---------------------------------------------------
if [[ ! -f "$HOME/.config/secrets/env" ]] && [[ -f "$REPO_ROOT/env.example" ]]; then
  say ""
  say "=== Optional: API Keys ==="
  say "Some scripts can use external APIs (e.g., analyze-video.py uses OpenRouter)."
  say "If needed: mkdir -p ~/.config/secrets && cp \"$REPO_ROOT/env.example\" ~/.config/secrets/env && chmod 600 ~/.config/secrets/env"
  say "See env.example for details. Native model capabilities work without keys."
fi

say ""
if [[ "$DRY_RUN" == "true" ]]; then
  say "=== Dry-run plan complete (nothing was written) ==="
else
  say "=== Bootstrap complete ==="
fi
say "Version: $VERSION"
say "Location: $AGENTS_HOME"
say "Planned/applied: $INSTALLS installs, $UPDATES updates, $SKIPS skips, $PRUNES prunes, $BACKUPS backups, $WARNINGS warnings"
