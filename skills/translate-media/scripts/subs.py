#!/usr/bin/env python3
"""subs.py - subtitle translation and voice-over toolkit (Python stdlib; `speak` also needs ffmpeg and a TTS command).

  split     cut a subtitle file into numbered passages a translator works through
  join      rebuild subtitles from the translated passages: timings kept, quality checked
  translit  convert Serbian text between Cyrillic and Latin script
  script    merge subtitle cues into whole sentences worth speaking
  speak     speak each cue with your TTS command at its time and mix it over the original audio

A passage line is `<cue id>| <text>`. The translation returns every id once, with the text for that moment.
The TTS command is any program that reads text on stdin (or takes it as {text}) and writes a WAV to {out};
{voice} in it is filled per speaker, from the brief.
"""

from __future__ import annotations

import argparse, bisect, contextlib, json, os, re, shlex, shutil, stat, subprocess, sys, tempfile, unicodedata, wave
from pathlib import Path

CUE_RE = re.compile(r"(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)[ \t]*-->[ \t]*(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)[^\n]*\n(.*?)(?=\n[ \t]*\n|\Z)", re.S)
TAG_RE = re.compile(r"<[^>]*>|\{\\[^}]*\}")
LINE_RE = re.compile(r"\s*(\d+)\s*\|(.*)")
DOUBT = "[?]"  # a translator ends a line with this to ask for a second look
LINE_CHARS, CUE_CHARS = 42, 84  # one subtitle line, and the two lines a cue may show
SENTENCE_END = re.compile(r"[.?!…。？！．｡؟۔।॥။]['\"’‘”“»«›‹」』｣）】》〉〕］｝＂＇)\]}\s]*$")  # the full stops of several scripts; closing quotes and brackets may follow
RATE = 24000  # voice track sample rate (mono, 16-bit)
# The voice is levelled, then keys a compressor on the original: it drops by a fixed amount (the dry share that `mix`
# leaves) while the voice speaks and returns in the pauses.
MIX = ("[1:a]loudnorm=I=-16:TP=-1.5:LRA=11,aresample=48000,apad,asplit=2[voice][key];[0:a]aresample=48000[orig];"
       "[orig][key]sidechaincompress=threshold=0.005:ratio=20:attack=20:release=700:mix={wet:.3f}[bed];"
       "[bed][voice]amix=inputs=2:duration=first:normalize=0,alimiter=limit=0.95[mix]")
CYRILLIC = dict(zip("абвгдђежзијклљмнњопрстћуфхцчџш",
                    ["a", "b", "v", "g", "d", "đ", "e", "ž", "z", "i", "j", "k", "l", "lj", "m", "n", "nj", "o", "p", "r", "s", "t", "ć", "u",
                     "f", "h", "c", "č", "dž", "š"]))
LATIN = {lat: cyr for cyr, lat in CYRILLIC.items()}


def die(msg: str) -> None:
    sys.exit(f"Error: {msg}")


def existing(raw: str, label: str) -> Path:
    if not (path := Path(raw)).is_file():
        die(f"{label} not found: {raw}")
    return path


def destination(raw: str | Path) -> Path:
    """The path `raw` names, never a symlink. Nor may it create anything through a dangling link, or step back (`..`) out of a
    directory that does not exist: to the system that is an error, while resolve() would quietly name some other file."""
    given = Path(raw).absolute()
    if given.is_symlink():
        die(f"refusing to write through a symlink: {given}")
    for part in (given, *given.parents):
        if (part.name == ".." and not part.parent.is_dir()) or (part.is_symlink() and not part.exists()):
            die(f"--out passes through a directory that does not exist: {given}")
    return given.resolve()


def output_path(raw: str | Path, *inputs: Path | None) -> Path:
    """The file to write: never a link, a directory, or a file this command reads, under that or any other name (a hard link)."""
    out = destination(raw)
    if out.exists():
        if not out.is_file():
            die(f"refusing to overwrite a directory or special file: {out}")
        if any(src and os.path.samefile(out, src) for src in inputs):
            die(f"--out must differ from the files the command reads: {out}")
        if not os.access(out, os.W_OK):
            die(f"refusing to replace a read-only file: {out}")
    return out


def match_mode(tmp: Path, out: Path) -> None:
    """Give a finished temporary file the permissions of the file it will replace, or those of a new one."""
    umask = os.umask(0o022)
    os.umask(umask)
    os.chmod(tmp, stat.S_IMODE(out.stat().st_mode) if out.exists() else 0o666 & ~umask)


@contextlib.contextmanager
def replacing(out: Path):
    """A private temporary file beside `out`, put in its place on success: a failed write keeps the old file, and nothing is written through a link."""
    out.parent.mkdir(parents=True, exist_ok=True)
    fd, raw = tempfile.mkstemp(prefix=f".{out.stem[:40]}.tmp.", suffix=out.suffix, dir=str(out.parent))
    os.close(fd)
    try:
        yield Path(raw)
        match_mode(Path(raw), out)
        os.replace(raw, out)
    finally:
        Path(raw).unlink(missing_ok=True)


@contextlib.contextmanager
def replacing_all(out: Path, old: list[Path]):
    """A temporary directory inside `out`. On success its files take the place of `old`, all of them or none: after a failure the
    old files are back where they were, and if even that fails they stay in the temporary directory, which the error names."""
    tmp = Path(tempfile.mkdtemp(prefix=".split.tmp.", dir=str(out)))
    fresh, aside = tmp / "new", tmp / "old"
    try:
        fresh.mkdir()
        aside.mkdir()
        yield fresh
        files = sorted(fresh.iterdir())
        for path in files:
            match_mode(path, out / path.name)
        try:
            for path in old:
                os.replace(path, aside / path.name)
            for path in files:
                os.replace(path, out / path.name)
        except BaseException:
            for path in files:
                if not path.exists():  # already moved into place
                    (out / path.name).unlink(missing_ok=True)
            for path in list(aside.iterdir()):
                with contextlib.suppress(OSError):
                    os.replace(path, out / path.name)
            raise
    except BaseException as e:
        if aside.is_dir() and any(aside.iterdir()):
            die(f"{str(e) or type(e).__name__}; the previous files could not be put back: they are in {aside}")
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    shutil.rmtree(tmp, ignore_errors=True)


def write_text(out: Path, text: str) -> None:
    with replacing(out) as tmp:
        tmp.write_text(text, encoding="utf-8")


def load_json(path: Path, label: str):
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError) as e:
        die(f"cannot read {label} {path}: {e}")


def seconds(raw: object) -> float:
    parts = str(raw).strip().replace(",", ".").split(":")
    value = sum(float(p) * 60 ** i for i, p in enumerate(reversed(parts))) if 1 <= len(parts) <= 3 else -1.0
    if not 0 <= value < float("inf"):
        raise ValueError(f"invalid time: {raw!r}")
    return value


def clock(sec: float) -> str:
    s = max(0, int(sec))
    h, m = divmod(s // 60, 60)
    return f"{h}:{m:02d}:{s % 60:02d}" if h else f"{m:02d}:{s % 60:02d}"


def stamp(sec: float) -> str:
    ms = max(0, round(sec * 1000))
    return f"{ms // 3600000:02d}:{ms // 60000 % 60:02d}:{ms // 1000 % 60:02d},{ms % 1000:03d}"


def squash(text: str) -> str:
    return "".join(ch for ch in unicodedata.normalize("NFKC", text).casefold() if ch.isalnum())


def read_cues(path: Path) -> list[tuple[float, float, str]]:
    """(start, end, text) cues from SRT or VTT; markup stripped, rolling-caption repeats dropped."""
    try:
        raw = path.read_text(encoding="utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
    except (OSError, ValueError) as e:
        die(f"cannot read {path}: {e}")
    cues, prev_lines, prev_start, prev_end = [], [], -1.0, -1.0
    for m in CUE_RE.finditer(raw):
        start, end = seconds(m.group(1)), seconds(m.group(2))
        lines = [ln for raw_ln in m.group(3).splitlines() if (ln := " ".join(TAG_RE.sub("", raw_ln).split()))]
        if not lines:
            continue
        overlap = 0
        if prev_lines and prev_start <= start <= prev_end + 0.05:
            for k in range(min(len(prev_lines), len(lines)), 0, -1):
                if prev_lines[-k:] == lines[:k]:
                    overlap = k
                    break
        if overlap == len(lines):
            if start < prev_end - 1e-6 or end - start <= 0.1 + 1e-6:
                prev_end = max(prev_end, end)
                continue
            fresh = lines
        else:
            fresh = lines[overlap:]
        cues.append((start, end, " ".join(fresh)))
        prev_lines, prev_start, prev_end = lines, start, end
    if not cues:
        die(f"no subtitle cues found in {path}")
    return sorted(cues)


def write_srt(path: Path, cues: list[tuple[float, float, str]]) -> None:
    write_text(path, "".join(f"{n}\n{stamp(s)} --> {stamp(e)}\n{text}\n\n" for n, (s, e, text) in enumerate(cues, 1)))


def load_brief(raw: str | None) -> dict:
    """The translation brief. The tool reads its glossary, keep list, corrections, and speakers; the rest is for the translator."""
    brief = load_json(existing(raw, "brief"), "brief") if raw else {}
    ok = (isinstance(brief, dict) and isinstance(brief.get("glossary", {}), dict) and isinstance(brief.get("corrections", {}), dict)
          and isinstance(brief.get("keep", []), list) and isinstance(brief.get("speakers", []), list)
          and all(isinstance(s, dict) and isinstance(s.get("name"), str) and isinstance(s.get("voice", ""), str) for s in brief.get("speakers", []))
          and all(isinstance(v, str) or (isinstance(v, list) and all(isinstance(x, str) for x in v)) for v in brief.get("glossary", {}).values())
          and all(isinstance(v, str) for v in [*brief.get("corrections", {}).values(), *brief.get("keep", [])]))
    if not ok:
        die('the brief needs "glossary": {term: translation or [translations]}, "keep": [terms], "corrections": {wrong: right}, '
            '"speakers": [{"name": ..., "voice"?: ...}]')
    return brief


def voices(brief: dict) -> dict[str, str]:
    """Speaker name, case-folded -> the voice that speaks their lines ("" when the brief names none)."""
    return {s["name"].casefold(): s.get("voice", "") for s in brief.get("speakers", [])}


def speaker(text: str, names: dict[str, str]) -> tuple[str, str]:
    """(name, what they say) when a line opens with `Name:` for a speaker the brief knows, else ("", the line)."""
    name, colon, rest = text.partition(":")
    return (name.strip().casefold(), rest.strip()) if colon and name.strip().casefold() in names else ("", text)


def term(pattern: str) -> re.Pattern:
    """A glossary term as a whole-word regex: `*` matches any word ending, a space any whitespace, case is ignored."""
    words = [re.escape(w).replace(r"\*", r"\w*") for w in pattern.split()]
    return re.compile(r"(?<!\w)" + r"\s+".join(words) + r"(?!\w)", re.I)


def corrected(text: str, brief: dict) -> str:
    for wrong, right in brief.get("corrections", {}).items():
        text = re.sub(re.escape(wrong), lambda _: right, text, flags=re.I)
    return text


# -- split -----------------------------------------------------------------

def in_the_way(out: Path, names: list[str]) -> list[Path]:
    """What a run that writes `names` replaces in `out`: the passages and index of an earlier one, and whatever the file system
    finds under a new name. Where it ignores case that is INDEX.JSON for index.json; the entry is returned as it is spelled."""
    entries = {p.name: p for p in out.iterdir()}
    old = [p for name, p in entries.items() if re.fullmatch(r"\d+\.txt|index\.json", name)]
    for name in names:
        if name not in entries and os.path.lexists(out / name):
            old.append(next((p for p in entries.values() if p.name.lower() == name), out / name))
    return old


def cmd_split(a: argparse.Namespace) -> int:
    if a.cues < 1: die("--cues must be >= 1")
    source = existing(a.subtitles, "subtitle file").resolve()
    cues, brief = read_cues(source), load_brief(a.brief)
    texts, starts, titles = [corrected(c[2], brief) for c in cues], [c[0] for c in cues], {}
    if a.outline:  # one passage per section: an outline.json, or the index.json that `media.py fuse` writes
        doc = load_json(existing(a.outline, "outline"), "outline")
        sections = doc.get("sections") if isinstance(doc, dict) else doc
        try:
            marks = [(0.0 if i == 0 else seconds(sec["start"]), str(sec.get("title") or "")) for i, sec in enumerate(sections)]
        except (AttributeError, KeyError, TypeError, ValueError) as e:
            die(f"{a.outline} has no usable sections: {e!r}")
        for start, title in marks:
            titles.setdefault(bisect.bisect_left(starts, start), title)
        firsts = sorted(i for i in titles if i < len(cues))
    else:  # otherwise about --cues lines each, cut at a pause or the end of a sentence
        firsts, count = [0], 0
        for i in range(1, len(cues)):
            count += 1
            at_break = cues[i][0] - cues[i - 1][1] >= 1.0 or SENTENCE_END.search(texts[i - 1])
            if (count >= a.cues and at_break) or count >= a.cues * 1.5:
                firsts.append(i)
                count = 0
    if not firsts or firsts[0] != 0:
        firsts.insert(0, 0)

    out = destination(a.out)
    if out.exists() and not out.is_dir():
        die(f"--out is not a directory: {out}")
    out.mkdir(parents=True, exist_ok=True)
    width, passages = max(2, len(str(len(firsts)))), []
    names = [f"{n:0{width}d}.txt" for n in range(1, len(firsts) + 1)]
    old = in_the_way(out, [*names, "index.json"])
    for path in old:
        output_path(path, source, *(Path(p) for p in (a.brief, a.outline) if p))
    with replacing_all(out, old) as tmp:
        for n, (name, lo, hi) in enumerate(zip(names, firsts, [*firsts[1:], len(cues)]), 1):
            title = titles.get(lo, "")
            head = f"# Passage {n} of {len(firsts)} · {clock(cues[lo][0])}–{clock(cues[hi - 1][1])}" + (f" · {title}" if title else "")
            context = [f"~{i + 1}| {texts[i]}" for i in range(max(0, lo - 3), lo)]  # the lines before, for continuity only
            (tmp / name).write_text("\n".join([head, *context, *(f"{i + 1}| {texts[i]}" for i in range(lo, hi))]) + "\n", encoding="utf-8")
            passages.append({"id": n, "file": name, "first": lo + 1, "last": hi, "start_time": clock(cues[lo][0]), "end_time": clock(cues[hi - 1][1]), "title": title})
        (tmp / "index.json").write_text(json.dumps({"subtitles": str(source), "cues": len(cues), "passages": passages}, indent=2, ensure_ascii=False) + "\n",
                                        encoding="utf-8")
    for p in passages:
        print(f"{p['file']}  {p['start_time']}-{p['end_time']}  cues {p['first']}-{p['last']}  {p['title']}".rstrip())
    return 0


# -- join ------------------------------------------------------------------

def tighten(cues: list[tuple[float, float, str]], media: Path) -> list[tuple[float, float, str]]:
    """Speech recognisers stretch a cue across the pause around it: start it when sound starts, end it soon after sound stops."""
    if not shutil.which("ffmpeg"): die("ffmpeg required on PATH for --media")
    res = subprocess.run(["ffmpeg", "-hide_banner", "-nostats", "-vn", "-i", str(media), "-af", "silencedetect=noise=-35dB:d=1", "-f", "null", "-"],
                         capture_output=True, text=True, errors="replace")
    if res.returncode != 0:
        die(f"ffmpeg could not read the audio of {media}: {res.stderr.strip()[-300:]}")
    quiet = list(zip(map(float, re.findall(r"silence_start: (-?[0-9.]+)", res.stderr)), map(float, re.findall(r"silence_end: ([0-9.]+)", res.stderr))))
    out = []
    for start, end, text in cues:
        for lo, hi in quiet:
            if lo <= start + 0.05 < hi and hi < end - 0.5:
                start = hi - 0.1  # the cue began in silence: wait for the voice
            if start < lo < end - 0.5 <= hi:
                end = lo + 0.5  # the cue lingered into silence: let it go
        out.append((start, end, text))
    return out


def pieces(text: str) -> list[str]:
    """Cut a text too long for one cue into the fewest parts of similar length, each at most two lines, breaking after punctuation where it can."""
    words = text.split()
    for n in range(max(1, -(-len(text) // CUE_CHARS)), len(words) + 1):
        target, parts, cur = len(text) / n, [], ""
        for word in words:
            longer = f"{cur} {word}".strip()
            closer = abs(len(cur) - target) <= abs(len(longer) - target)  # stopping here lands nearer the even share
            if cur and len(parts) < n - 1 and len(longer) > 0.75 * target and (closer or cur[-1] in ".?!…;:,"):
                parts.append(cur)
                cur = word
            else:
                cur = longer
        parts.append(cur)
        if max(map(len, parts)) <= CUE_CHARS:
            return parts
    return words


def wrap(text: str) -> str:
    """Two balanced lines when one is too long."""
    if len(text) <= LINE_CHARS or " " not in text:
        return text
    cut = min((i for i, ch in enumerate(text) if ch == " "), key=lambda i: (max(i, len(text) - i - 1) > LINE_CHARS, abs(len(text) - 2 * i)))
    return text[:cut] + "\n" + text[cut + 1:]


def cmd_join(a: argparse.Namespace) -> int:
    if not re.fullmatch(r"[A-Za-z]{2,3}(-[A-Za-z0-9]+)*", a.lang): die("--lang must be a language code such as en, sr, or sr-Latn")
    source = existing(a.subtitles, "subtitle file").resolve()
    cues, brief, folder = read_cues(source), load_brief(a.brief), Path(a.dir)
    timed = tighten(cues, existing(a.media, "media file")) if a.media else cues
    files = sorted(p for p in folder.glob(f"*.{a.lang}.txt") if re.fullmatch(rf"\d+\.{re.escape(a.lang)}\.txt", p.name)) if folder.is_dir() else []
    if not files:
        die(f"no translated passages (NN.{a.lang}.txt) in {folder}")
    done: dict[int, str] = {}
    doubts, problems = set(), []
    for path in files:
        for n, line in enumerate(path.read_text(encoding="utf-8-sig").splitlines(), 1):
            if not line.strip() or line.lstrip().startswith(("#", "~")):
                continue
            m = LINE_RE.fullmatch(line)
            cid = int(m.group(1)) if m else 0
            if not m:
                problems.append(f"{path.name}:{n}: not a `<id>| <text>` line")
            elif not 1 <= cid <= len(cues):
                problems.append(f"{path.name}:{n}: there is no cue {cid}")
            elif cid in done:
                problems.append(f"{path.name}:{n}: cue {cid} is translated twice")
            else:
                text = " ".join(m.group(2).split())
                if text.endswith(DOUBT):
                    doubts.add(cid)
                    text = text[: -len(DOUBT)].rstrip()
                done[cid] = text
    if missing := [i for i in range(1, len(cues) + 1) if i not in done]:
        problems.append(f"{len(missing)} cues have no line, starting at {missing[0]} ({clock(cues[missing[0] - 1][0])})")
    if problems:
        die("the translation does not line up with the source:\n  " + "\n  ".join(problems[:40]))

    notes: list[tuple[int, str, str]] = [(cid, "doubt", done[cid]) for cid in sorted(doubts)]
    for cid, (_, _, raw) in enumerate(cues, 1):
        src, text = corrected(raw, brief), done[cid]
        near = " ".join(done.get(j, "") for j in (cid - 1, cid, cid + 1))  # words may move to a neighbouring cue
        for src_term, wanted in brief.get("glossary", {}).items():
            options = [wanted] if isinstance(wanted, str) else wanted
            if term(src_term).search(src) and not any(term(t).search(near) for t in options):
                notes.append((cid, "glossary", f"{src_term!r} should be {' or '.join(map(repr, options))}"))
        for kept in brief.get("keep", []):
            if kept.casefold() in src.casefold() and kept not in near:
                notes.append((cid, "keep", f"{kept!r} must stay as written"))
        if lost := [n for n in re.findall(r"\d+(?:[.,]\d+)?", src) if n.replace(",", ".") not in near.replace(",", ".")]:
            notes.append((cid, "number", f"{', '.join(lost)} is missing"))
        if text and len(src.split()) >= 3 and squash(text) == squash(src):
            notes.append((cid, "untranslated", text))

    entries = []
    for cid, (start, end, _) in enumerate(timed, 1):
        parts = pieces(done[cid])
        total, shown, at = sum(len(p) for p in parts), 0, start
        for part in parts:  # a long cue becomes several, each timed by its share of the text
            shown += len(part)
            stop = start + (end - start) * shown / total
            entries.append((at, stop, wrap(part)))
            at = stop
        if total / max(end - start, 0.2) > a.cps:
            notes.append((cid, "fast", f"{total / max(end - start, 0.2):.0f} characters per second: shorten"))
    out = output_path(a.out or source.with_name(re.sub(r"\.[A-Za-z]{2,3}(-[A-Za-z0-9]+)*$", "", source.stem) + f".{a.lang}.srt"),
                 source, *files, *(Path(p) for p in (a.brief, a.media) if p))
    write_srt(out, entries)
    print(out)
    blank = sum(1 for text in done.values() if not text)
    print(f"cues: {len(entries)} written from {len(cues)} ({blank} left blank), to review: {len(notes)}")
    for cid, kind, detail in sorted(notes):
        print(f"  {clock(cues[cid - 1][0])} #{cid} {kind}: {detail}")
    return 0


# -- translit --------------------------------------------------------------

def to_latin(text: str) -> str:
    out = []
    for i, ch in enumerate(text):
        lat = CYRILLIC.get(ch.lower())
        if lat is None:
            out.append(ch)
        elif ch.islower():
            out.append(lat)
        else:  # Љ is "LJ" inside an upper-case word and "Lj" at the start of a capitalised one
            shouting = text[i + 1: i + 2].isupper() or (not text[i + 1: i + 2].isalpha() and text[i - 1: i].isupper() and i > 0)
            out.append(lat.upper() if shouting else lat.capitalize())
    return "".join(out)


def to_cyrillic(text: str) -> str:
    out, i = [], 0
    while i < len(text):
        pair, one = text[i: i + 2], text[i]
        if pair.lower() in LATIN:
            out.append(LATIN[pair.lower()].upper() if pair[0].isupper() else LATIN[pair.lower()])
            i += 2
        else:
            cyr = LATIN.get(one.lower())
            out.append(one if cyr is None else cyr.upper() if one.isupper() else cyr)
            i += 1
    return "".join(out)


# -- script, speak ---------------------------------------------------------

def cmd_script(a: argparse.Namespace) -> int:
    source = existing(a.subtitles, "subtitle file").resolve()
    out = output_path(a.out, source, *([existing(a.brief, "brief")] if a.brief else []))
    lines, names = [], voices(load_brief(a.brief))
    for start, end, text in read_cues(source):  # a sentence cut across cues is spoken as one breath; a named speaker starts a new line
        if (lines and not speaker(text, names)[0] and not SENTENCE_END.search(lines[-1][2]) and start - lines[-1][1] < 0.8
                and len(lines[-1][2]) + len(text) < a.max_chars):
            lines[-1] = (lines[-1][0], end, f"{lines[-1][2]} {text}")
        else:
            lines.append((start, end, text))
    write_srt(out, lines)
    print(out)
    print(f"lines to speak: {len(lines)}", file=sys.stderr)
    return 0


def cmd_speak(a: argparse.Namespace) -> int:
    if "{out}" not in a.tts: die("--tts must contain {out}, the WAV file your command writes")
    if not 1.0 <= a.max_speed <= 2.0: die("--max-speed must be between 1 and 2")
    if not 0 <= a.duck <= 40: die("--duck must be between 0 and 40 dB")
    if a.voice and "{voice}" not in a.tts: die("--voice needs {voice} in --tts")
    if not shutil.which("ffmpeg"): die("ffmpeg required on PATH")
    cues, argv, names, used = read_cues(existing(a.script, "voice script")), shlex.split(a.tts), voices(load_brief(a.brief)), set()
    cast = [speaker(text, names) for _, _, text in cues]  # (who, what they say): the label picks the voice and is not spoken
    voice_of = lambda who: names.get(who) or a.voice or ""
    if "{voice}" in a.tts and (mute := [i for i, (who, said) in enumerate(cast) if any(map(str.isalnum, said)) and not voice_of(who)]):
        die(f'line {mute[0] + 1} ({clock(cues[mute[0]][0])}) has no voice: pass --voice, or give its speaker a "voice" in the brief')
    media = existing(a.media, "media file") if a.media else None
    out = output_path(a.out, Path(a.script), media, Path(a.brief) if a.brief else None)
    out.parent.mkdir(parents=True, exist_ok=True)

    def render(src: Path, dest: Path, speed: float) -> float:
        tempo = ["-af", f"atempo={speed:.3f}"] if speed > 1.01 else []
        res = subprocess.run(["ffmpeg", "-y", "-v", "error", "-i", str(src), *tempo, "-ar", str(RATE), "-ac", "1", "-c:a", "pcm_s16le", str(dest)],
                             capture_output=True, text=True, errors="replace")
        if res.returncode != 0:
            die(f"ffmpeg could not read the TTS output: {res.stderr.strip()[-300:]}")
        with wave.open(str(dest), "rb") as w:
            return w.getnframes() / RATE

    late, fast, spoken, cursor = [], 0, 0, 0.0
    with tempfile.TemporaryDirectory(prefix="subs-speak-") as tmp:
        track = Path(tmp) / "voice.wav"
        with wave.open(str(track), "wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE)
            written = 0
            for i, ((start, _, _), (who, text)) in enumerate(zip(cues, cast)):
                if not any(ch.isalnum() for ch in text):
                    continue
                voice = voice_of(who)
                used.add(voice)
                raw, seg = Path(tmp) / f"{i}.tts.wav", Path(tmp) / f"{i}.wav"
                cmd = [tok.replace("{out}", str(raw)).replace("{voice}", voice).replace("{text}", text) for tok in argv]
                try:
                    res = subprocess.run(cmd, input=None if "{text}" in a.tts else text + "\n", capture_output=True, text=True, errors="replace", timeout=a.timeout)
                except (OSError, subprocess.TimeoutExpired) as e:
                    die(f"the TTS command failed on line {i + 1}: {e}")
                if res.returncode != 0 or not raw.is_file() or raw.stat().st_size == 0:
                    die(f"the TTS command failed on line {i + 1} ({clock(start)}): {(res.stderr or res.stdout).strip()[-300:] or 'no WAV written'}")
                # Start just after the speaker does, never on top of the previous line; hurry only as much as needed to clear the next one.
                at = max(start + a.delay, cursor + 0.15 if cursor else 0.0)
                due = cues[i + 1][0] + a.delay if i + 1 < len(cues) else None
                length = render(raw, seg, 1.0)
                if due is not None and at + length > due:
                    length = render(raw, seg, min(a.max_speed, length / max(due - at, 0.3)))
                    fast += 1
                with wave.open(str(seg), "rb") as r:
                    frames = r.readframes(r.getnframes())
                gap = round(at * RATE) - written
                while gap > 0:  # silence up to this line, in bounded blocks
                    w.writeframes(b"\0\0" * min(gap, RATE * 10))
                    gap -= min(gap, RATE * 10)
                w.writeframes(frames)
                written, cursor, spoken = round(at * RATE) + len(frames) // 2, at + length, spoken + 1
                if due is not None and cursor - due > 1.0:
                    late.append(f"  {clock(start)} line {i + 1} runs {cursor - due:.1f} s into the next: shorten it")
        with replacing(out) as mixed:
            if media is None:
                shutil.copyfile(track, mixed)
            else:
                res = subprocess.run(["ffmpeg", "-y", "-v", "error", "-i", str(media), "-i", str(track), "-filter_complex", MIX.format(wet=1 - 10 ** (-a.duck / 20)), "-map", "[mix]", str(mixed)],
                                     capture_output=True, text=True, errors="replace")
                if res.returncode != 0 or mixed.stat().st_size == 0:
                    die(f"ffmpeg could not mix the voice over {media.name}: {res.stderr.strip()[-300:]}")
    print(out)
    print(f"lines spoken: {spoken}, hurried: {fast}, too long: {len(late)}" + (f", voices: {len(used)}" if "{voice}" in a.tts else "")
          + ("" if media else " (voice only: pass --media to mix it over the original)"))
    print("\n".join(late), end="\n" if late else "")
    return 0


def cmd_translit(a: argparse.Namespace) -> int:
    src = existing(a.file, "file")
    out = output_path(a.out, src)
    try:
        text = src.read_text(encoding="utf-8-sig")
    except (OSError, ValueError) as e:
        die(f"cannot read {src}: {e}")
    write_text(out, to_latin(text) if a.to == "latin" else to_cyrillic(text))
    print(out)
    return 0


def main() -> int:
    p = argparse.ArgumentParser(prog="subs.py", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True, metavar="{split,join,translit,script,speak}")

    s = sub.add_parser("split", help="write numbered passages (NN.txt) and index.json")
    s.add_argument("subtitles", help="source SRT or VTT")
    s.add_argument("--out", required=True, help="working directory for the passages")
    s.add_argument("--outline", help="outline.json, or the index.json from `media.py fuse`: one passage per section")
    s.add_argument("--cues", type=int, default=60, help="lines per passage without an outline (default: 60)")
    s.add_argument("--brief", help="brief.json: its corrections are applied to the source lines")
    s.set_defaults(func=cmd_split)

    s = sub.add_parser("join", help="build <name>.<lang>.srt from NN.<lang>.txt and list what to review")
    s.add_argument("subtitles", help="the same source SRT or VTT given to split")
    s.add_argument("--from", dest="dir", required=True, help="directory holding the translated passages")
    s.add_argument("--lang", required=True, help="target language code: names the passages and the output")
    s.add_argument("--brief", help="brief.json: glossary and keep list are checked")
    s.add_argument("--out", help="output path (default: beside the source, <name>.<lang>.srt)")
    s.add_argument("--media", help="the recording: cues that start or end in silence are snapped to the speech")
    s.add_argument("--cps", type=float, default=20.0, help="reading speed above which a cue is reported (default: 20 characters/s)")
    s.set_defaults(func=cmd_join)

    s = sub.add_parser("translit", help="rewrite Serbian text in the other script")
    s.add_argument("file", help="any text file, such as an SRT")
    s.add_argument("--to", choices=("latin", "cyrillic"), required=True, help="Latin is exact; Cyrillic reads lj, nj, dž as single letters")
    s.add_argument("--out", required=True)
    s.set_defaults(func=cmd_translit)

    s = sub.add_parser("script", help="write a voice script: cues merged into whole sentences")
    s.add_argument("subtitles", help="translated SRT or VTT")
    s.add_argument("--out", required=True, help="voice script (SRT): edit its text for the ear, keep its times")
    s.add_argument("--max-chars", type=int, default=300, help="longest line to speak in one breath (default: 300 characters)")
    s.add_argument("--brief", help='brief.json: a cue that opens with a speaker\'s name ("Name: ...") starts a new line')
    s.set_defaults(func=cmd_script)

    s = sub.add_parser("speak", help="synthesise a voice script and mix it over the original audio")
    s.add_argument("script", help="voice script from `script` (any SRT or VTT works)")
    s.add_argument("--tts", required=True, help='TTS command, e.g. "piper -m voice.onnx -f {out}"; add {text} if it takes the text as an argument, '
                                                'and {voice} to give each speaker a voice')
    s.add_argument("--brief", help='brief.json: a line that opens with a speaker\'s name ("Name: ...") gets that speaker\'s "voice"; the name is not spoken')
    s.add_argument("--voice", help="{voice} for every line whose speaker has none")
    s.add_argument("--out", required=True, help="audio to write: .m4a or .mka mixed with --media, or .wav for the voice alone")
    s.add_argument("--media", help="recording whose audio plays underneath, lowered while the voice speaks")
    s.add_argument("--duck", type=float, default=12.0, help="dB the original drops while the voice speaks (default: 12)")
    s.add_argument("--delay", type=float, default=0.3, help="seconds the voice starts after the speaker, so the original is heard first (default: 0.3)")
    s.add_argument("--max-speed", type=float, default=1.2, help="most a line may be sped up to finish before the next (default: 1.2)")
    s.add_argument("--timeout", type=float, default=120.0, help="seconds allowed per line of TTS (default: 120)")
    s.set_defaults(func=cmd_speak)

    args = p.parse_args()
    try:
        return args.func(args)
    except (OSError, UnicodeError) as e:  # a full disk, a file we may not read or write
        die(str(e))


if __name__ == "__main__":
    raise SystemExit(main())
