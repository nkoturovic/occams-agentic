#!/usr/bin/env python3
"""media.py - local media toolkit for agents (Python stdlib + ffmpeg).

  probe    duration, streams, subtitles, Obsidian vault, optional sample frames
  scenes   keyframes at visual changes -> scenes.json + keyframes/frame_NNN.jpg
  clip     size-bounded MP4 excerpt of a time range
  fuse     outline + transcript + scenes -> one evidence bundle per section
  mux      one playable file: the recording + subtitle and audio tracks + a chapter per section
  check    verify a finished note: time links, linked and embedded files, block IDs, fences
  analyze  describe a video or images through an OpenAI-compatible multimodal API

Only `analyze` uses the network. Times accept seconds, MM:SS, or HH:MM:SS.
"""

from __future__ import annotations

import argparse, base64, bisect, glob, json, math, os, re, shutil, statistics, subprocess, sys, tempfile, unicodedata
import urllib.error, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

NUM = r"([0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)"
IMAGE_MIME = {".jpg": "jpeg", ".jpeg": "jpeg", ".png": "png", ".webp": "webp", ".gif": "gif"}
VIDEO_MIME = {".mp4": "mp4", ".mpeg": "mpeg", ".mov": "mov", ".avi": "avi", ".flv": "x-flv", ".mpg": "mpg",
              ".webm": "webm", ".wmv": "wmv", ".mkv": "x-matroska", ".3gpp": "3gpp", ".3gp": "3gpp"}
SHRINK_LADDER = ((720, 1.0), (640, 0.5), (480, 0.3))  # (max height, fps), tried in order until the file fits
NOISE_WINDOW, NOISE_FACTOR = 60, 8.0  # a cut must exceed 8x the median score of the surrounding +-30 s
DEFAULT_BASE, DEFAULT_MODEL = "https://openrouter.ai/api/v1", "~google/gemini-flash-latest"
CLOUD_KEYS = {"openrouter.ai": "OPENROUTER_API_KEY", "api.openai.com": "OPENAI_API_KEY"}
LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}
CUE_RE = re.compile(r"(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)[ \t]*-->[ \t]*(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)[^\n]*\n(.*?)(?=\n[ \t]*\n|\Z)", re.S)
TAG_RE = re.compile(r"<[^>]*>|\{\\[^}]*\}")
OWN_KEYS = {"id", "start", "end", "start_time", "end_time", "quotes", "timeline"}  # section fields that fuse computes
LINKED = {*IMAGE_MIME, *VIDEO_MIME, ".mp3", ".m4a", ".wav", ".ogg", ".opus", ".flac", ".srt", ".vtt", ".pdf"}  # link targets that are files
WIKI_RE = re.compile(r"(!?)\[\[([^\]\[|#\n]*)(?:#([^\]\[|\n]*))?(?:\|([^\]\[\n]*))?\]\]")  # [[target#fragment|label]], ! when embedded
MDLINK_RE = re.compile(r"\[[^\]\n]*\]\(<?([^)>\s]+)>?(?:\s+\"[^\"\n]*\")?\)")
SHOWN = r"(?<![\d:])(?:\d+:)?[0-5]\d:[0-5]\d(?![\d:])"  # a time as a note shows it: MM:SS, or H:MM:SS past the hour
ISO639_2 = dict(pair.split(":") for pair in (
    "aa:aar ab:abk ae:ave af:afr ak:aka am:amh an:arg ar:ara as:asm av:ava ay:aym az:aze ba:bak be:bel bg:bul bh:bih bi:bis bm:bam bn:ben bo:bod br:bre bs:bos ca:cat ce:che "
    "ch:cha co:cos cr:cre cs:ces cu:chu cv:chv cy:cym da:dan de:deu dv:div dz:dzo ee:ewe el:ell en:eng eo:epo es:spa et:est eu:eus fa:fas ff:ful fi:fin fj:fij fo:fao fr:fra "
    "fy:fry ga:gle gd:gla gl:glg gn:grn gu:guj gv:glv ha:hau he:heb hi:hin ho:hmo hr:hrv ht:hat hu:hun hy:hye hz:her ia:ina id:ind ie:ile ig:ibo ii:iii ik:ipk in:ind io:ido "
    "is:isl it:ita iu:iku iw:heb ja:jpn ji:yid jv:jav jw:jav ka:kat kg:kon ki:kik kj:kua kk:kaz kl:kal km:khm kn:kan ko:kor kr:kau ks:kas ku:kur kv:kom kw:cor ky:kir la:lat "
    "lb:ltz lg:lug li:lim ln:lin lo:lao lt:lit lu:lub lv:lav mg:mlg mh:mah mi:mri mk:mkd ml:mal mn:mon mo:ron mr:mar ms:msa mt:mlt my:mya na:nau nb:nob nd:nde ne:nep ng:ndo "
    "nl:nld nn:nno no:nor nr:nbl nv:nav ny:nya oc:oci oj:oji om:orm or:ori os:oss pa:pan pi:pli pl:pol ps:pus pt:por qu:que rm:roh rn:run ro:ron ru:rus rw:kin sa:san sc:srd "
    "sd:snd se:sme sg:sag sh:hbs si:sin sk:slk sl:slv sm:smo sn:sna so:som sq:sqi sr:srp ss:ssw st:sot su:sun sv:swe sw:swa ta:tam te:tel tg:tgk th:tha ti:tir tk:tuk tl:tgl "
    "tn:tsn to:ton tr:tur ts:tso tt:tat tw:twi ty:tah ug:uig uk:ukr ur:urd uz:uzb ve:ven vi:vie vo:vol wa:wln wo:wol xh:xho yi:yid yo:yor za:zha zh:zho zu:zul"
).split())


# -- shared helpers --------------------------------------------------------

def die(msg: str) -> None:
    sys.exit(f"Error: {msg}")


def run(*cmd: str) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace")


def need(*bins: str) -> None:
    if missing := [b for b in bins if not shutil.which(b)]:
        die(f"{' and '.join(missing)} required on PATH")


def existing(raw: str, label: str) -> Path:
    if not (path := Path(raw)).is_file():
        die(f"{label} not found: {raw}")
    return path


def seconds(raw: object) -> float:
    """Parse 90, "90.5", "1:30", or "0:01:30,500" into seconds."""
    parts = str(raw).strip().replace(",", ".").split(":")
    value = sum(float(p) * 60 ** i for i, p in enumerate(reversed(parts))) if 1 <= len(parts) <= 3 else -1.0
    if not 0 <= value < math.inf:
        raise ValueError(f"invalid time: {raw!r}")
    return value


def clock(sec: float) -> str:
    """MM:SS, or H:MM:SS past the hour."""
    s = max(0, int(sec))
    h, m = divmod(s // 60, 60)
    return f"{h}:{m:02d}:{s % 60:02d}" if h else f"{m:02d}:{s % 60:02d}"


def load_json(path: Path, label: str):
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError) as e:
        die(f"cannot read {label} {path}: {e}")


def dump_json(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def media_info(media: Path) -> tuple[float, int, list[dict]]:
    """(duration in seconds, size in bytes, streams) from ffprobe."""
    need("ffprobe")
    res = run("ffprobe", "-v", "error", "-show_entries",
              "format=duration,size:stream=codec_type,codec_name,width,height:stream_disposition=attached_pic:stream_tags=language",
              "-of", "json", str(media))
    if res.returncode != 0:
        die(f"ffprobe failed: {res.stderr.strip()[-300:] or 'unreadable media'}")
    try:
        info = json.loads(res.stdout)
        fmt = info.get("format") or {}
        dur = float(fmt.get("duration") or 0)
    except (ValueError, TypeError, AttributeError):
        dur = 0.0
    if dur <= 0:
        die(f"{media} states no duration, as browser recordings often do not; remux it first: ffmpeg -i IN -c copy OUT")
    try:
        size = int(fmt.get("size") or 0)
    except (TypeError, ValueError):
        size = 0
    return dur, size if size > 0 else media.stat().st_size, info.get("streams") or []


def grab(video: Path, t: float, dest: Path, height: int) -> bool:
    """Write the frame at t seconds as a JPEG at most `height` px tall."""
    res = subprocess.run(["ffmpeg", "-y", "-v", "error", "-ss", f"{max(0.0, t):.3f}", "-i", str(video),
                          "-vf", f"scale=-2:'min({height},ih)'", "-frames:v", "1", "-q:v", "2", str(dest)], capture_output=True)
    return res.returncode == 0 and dest.is_file() and dest.stat().st_size > 0


def aliases(path: Path, inputs: list[Path]) -> bool:
    """True when `path` refers to the same file as any input (via realpath or samefile/hardlink)."""
    p_real, p_exists = os.path.realpath(str(path)), path.exists()
    for inp in inputs:
        if p_real == os.path.realpath(str(inp)):
            return True
        if p_exists and inp.exists():
            try:
                if os.path.samefile(path, inp):
                    return True
            except OSError:
                pass
    return False


def temp_sibling(out: Path) -> Path:
    """Create a unique temp file beside `out` keeping `out.suffix` so ffmpeg picks the right muxer."""
    out.parent.mkdir(parents=True, exist_ok=True)
    fd, raw = tempfile.mkstemp(prefix=f".{out.stem[:40]}.tmp.{os.getpid()}.", suffix=out.suffix, dir=str(out.parent))
    os.close(fd)
    u = os.umask(0o022)
    os.umask(u)
    os.chmod(raw, 0o666 & ~u)
    return Path(raw)


def audio_stream_count(media: Path) -> int:
    """Count audio streams in `media` via ffprobe (fallback 1 when ffprobe is unavailable or cannot inspect it)."""
    if shutil.which("ffprobe"):
        res = run("ffprobe", "-v", "error", "-show_entries", "stream=codec_type", "-of", "json", str(media))
        if res.returncode == 0:
            try:
                streams = (json.loads(res.stdout) or {}).get("streams")
                if isinstance(streams, list):
                    return sum(1 for s in streams if isinstance(s, dict) and s.get("codec_type") == "audio")
            except (ValueError, TypeError, AttributeError):
                pass
    return 1


def mux_lang(lang: str, ext: str) -> str:
    """Format track language: map 2-letter ISO-639-1 to 3-letter ISO-639-2 for MP4/M4V/MOV containers."""
    if not lang or ext not in (".mp4", ".m4v", ".mov"):
        return lang
    base = lang.split("-", 1)[0].lower()
    if base in ISO639_2:
        return ISO639_2[base]
    return base if len(base) == 3 and base.isalpha() else lang


def shrink(src: Path, dest: Path, max_mb: float, window: tuple[str, ...] = ()) -> str:
    """Re-encode src (or a -ss/-to window of it) until it fits max_mb; return "" on success, else the reason."""
    enc = run("ffmpeg", "-hide_banner", "-encoders").stdout
    codec = (["-c:v", "libx264", "-crf", "28", "-preset", "veryfast"] if "libx264" in enc
             else ["-c:v", "libopenh264", "-allow_skip_frames", "1"] if "libopenh264" in enc else ["-c:v", "mpeg4", "-q:v", "6"])
    reason, tmp_out = "", temp_sibling(dest)
    try:
        for height, fps in SHRINK_LADDER:
            tmp_out.unlink(missing_ok=True)
            res = run("ffmpeg", "-y", "-v", "error", *window, "-i", str(src), "-vf", f"fps={fps},scale=-2:'min({height},trunc(ih/2)*2)'",
                      *codec, "-c:a", "aac", "-ac", "1", "-b:a", "48k", str(tmp_out))
            if res.returncode != 0 or not tmp_out.is_file() or tmp_out.stat().st_size == 0:
                reason = (res.stderr or res.stdout or f"ffmpeg exit status {res.returncode}").strip()[-300:]
            elif tmp_out.stat().st_size <= max_mb * 1048576:
                os.replace(tmp_out, dest)
                return ""
            else:
                reason = f"still {tmp_out.stat().st_size / 1048576:.2f} MB at {height}p, {fps:g} fps"
        return reason
    finally:
        tmp_out.unlink(missing_ok=True)


# -- probe -----------------------------------------------------------------

def cmd_probe(a: argparse.Namespace) -> int:
    if a.frames < 0 or (a.frames and not a.out):
        die("--frames needs a count >= 0 and --out DIR")
    media = existing(a.media, "media file").resolve()
    dur, size, streams = media_info(media)
    video = next((s for s in streams if s.get("codec_type") == "video" and not (s.get("disposition") or {}).get("attached_pic")), None)
    out = Path(a.out).resolve() if a.out else None
    samples: list[dict] = []
    if video and a.frames:
        need("ffmpeg")
        out.mkdir(parents=True, exist_ok=True)
        shots = [(dur * (2 * i + 1) / (2 * a.frames), out / f"sample_{i + 1:02d}.jpg") for i in range(a.frames)]
        with ThreadPoolExecutor(max_workers=4) as pool:
            done = list(pool.map(lambda shot: grab(media, shot[0], shot[1], 720), shots))
        samples = [{"time": clock(t), "path": str(p)} for (t, p), good in zip(shots, done) if good]
        if not samples:
            print(f"Warning: no frame could be extracted; this ffmpeg may not decode the video codec ({video.get('codec_name', 'unknown')})", file=sys.stderr)
    vault = next((str(d) for start in (out, media.parent, Path.cwd().resolve()) if start
                  for d in (start, *start.parents) if (d / ".obsidian").is_dir()), None)
    try:  # same-name subtitle files beside the media: lec.srt, lec.en.vtt
        sidecars = sorted(str(p) for p in media.parent.iterdir() if p.suffix.lower() in (".srt", ".vtt")
                          and (p.stem == media.stem or p.stem.startswith(media.stem + ".")))
    except OSError:
        sidecars = []
    print(json.dumps({
        "path": str(media), "duration_seconds": round(dur, 2), "duration": clock(dur), "size_mb": round(size / 1048576, 2),
        "has_video": video is not None, "has_audio": any(s.get("codec_type") == "audio" for s in streams),
        "resolution": f"{video['width']}x{video['height']}" if video and video.get("width") and video.get("height") else None,
        "subtitles": {"sidecar": sidecars, "embedded": [f"{(s.get('tags') or {}).get('language', 'und')}:{s.get('codec_name', '?')}"
                                                         for s in streams if s.get("codec_type") == "subtitle"]},
        "obsidian_vault": vault, "sample_frames": samples,
    }, indent=2, ensure_ascii=False))
    return 0


# -- scenes ----------------------------------------------------------------

def scene_scores(video: Path) -> list[tuple[float, float]]:
    """One downscaled pass at 2 fps: (time, score) per frame, score = share of the picture that changed."""
    res = run("ffmpeg", "-hide_banner", "-v", "error", "-an", "-sn", "-dn", "-i", str(video),
              "-vf", "fps=2,scale=320:-2,select='gte(scene,0)',metadata=print:file=-", "-f", "null", "-")
    if res.returncode != 0:
        die(f"ffmpeg scene scoring failed: {res.stderr.strip()[-300:]}")
    scores, t = [], None
    for line in res.stdout.splitlines():
        if m := re.search(rf"pts_time:{NUM}", line):
            t = float(m.group(1))
        elif t is not None and (m := re.search(rf"lavfi\.scene_score={NUM}", line)):
            scores.append((t, float(m.group(1))))
            t = None
    return scores


def pick_cuts(scores: list[tuple[float, float]], floor: float, min_interval: float, budget: int) -> tuple[list[tuple[float, float]], float]:
    """Strongest changes first: ([(time, score)], spacing used). Cuts stand clear of local motion and of each other."""
    vals = [s for _, s in scores]
    strong = [(s, t) for i, (t, s) in enumerate(scores) if s >= floor and t >= min_interval
              and s >= NOISE_FACTOR * statistics.median(vals[max(0, i - NOISE_WINDOW): i + NOISE_WINDOW + 1])]
    strong.sort(key=lambda c: (-c[0], c[1]))
    gap = min_interval
    while budget > 0:
        cuts: list[tuple[float, float]] = []
        for s, t in strong:
            if all(abs(t - c) >= gap for c, _ in cuts):
                cuts.append((t, s))
        if len(cuts) <= budget:
            return sorted(cuts), gap
        gap *= 1.25  # too many cuts: demand more spacing, keeping the strongest in each neighbourhood
    return [], gap


def cmd_scenes(a: argparse.Namespace) -> int:
    if a.max_frames < 1: die("--max-frames must be >= 1")
    if a.min_interval <= 0: die("--min-interval must be > 0")
    if not 0 < a.threshold < 1: die("--threshold must be between 0 and 1")
    if a.max_gap is not None and a.max_gap <= 0: die("--max-gap must be > 0")
    if a.height < 0: die("--height must be >= 0")
    need("ffmpeg")
    video = existing(a.video, "video").resolve()
    dur, _, streams = media_info(video)
    if not any(s.get("codec_type") == "video" for s in streams):
        die(f"no video stream in {video}")
    scores = scene_scores(video)
    if not scores:
        die(f"no video frames decoded from {video}")
    dur = max(dur, scores[-1][0] + 0.5)  # containers sometimes report less than the video stream holds
    cuts, spacing = pick_cuts(scores, a.threshold, a.min_interval, a.max_frames - 1)
    edges, strength = [0.0, *(t for t, _ in cuts), dur], dict(cuts)
    # Long scenes get periodic frames: always with --max-gap, otherwise only while the picture keeps changing.
    busy = [a.max_gap is not None or sum(s for t, s in scores if lo + 1 < t < hi - 1) >= 3 * a.threshold
            for lo, hi in zip(edges, edges[1:])]
    max_gap = a.max_gap or max(30.0, dur / 12)
    while True:
        spans = []
        for lo, hi, active in zip(edges, edges[1:], busy):
            n = max(1, math.ceil((hi - lo) / max_gap - 1e-6)) if active else 1
            spans += [(lo + i * (hi - lo) / n, lo + (i + 1) * (hi - lo) / n, strength.get(lo) if i == 0 else None) for i in range(n)]
        if len(spans) <= a.max_frames:
            break
        max_gap *= 1.25

    out = Path(a.out).resolve()
    kf_dir = out / "keyframes"
    kf_dir.mkdir(parents=True, exist_ok=True)
    for stale in kf_dir.glob("frame_*.jpg"):
        stale.unlink()
    # Content accumulates within a scene (builds, handwriting, typing): shoot 2 s before it ends, never before its midpoint.
    scenes = [{"scene_id": i, "start_seconds": round(lo, 2), "end_seconds": round(hi, 2), "start_time": clock(lo), "end_time": clock(hi),
               "cut_score": round(score, 4) if score else None, "keyframe_seconds": round(max((lo + hi) / 2, hi - 2.0), 2),
               "keyframe": str(kf_dir / f"frame_{i:03d}.jpg")} for i, (lo, hi, score) in enumerate(spans, 1)]

    def shoot(scene: dict) -> None:
        dest = Path(scene["keyframe"])
        mid = (scene["start_seconds"] + scene["end_seconds"]) / 2
        if not (grab(video, scene["keyframe_seconds"], dest, a.height) or grab(video, mid, dest, a.height)):
            scene["keyframe"] = None

    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(shoot, scenes))
    failed = sum(1 for s in scenes if not s["keyframe"])
    dump_json(out / "scenes.json", {"video": str(video), "duration_seconds": round(dur, 2), "threshold": a.threshold,
                                    "min_interval": round(spacing, 2), "max_gap": round(max_gap, 2), "scenes": scenes})
    print(out / "scenes.json")
    print(f"scenes: {len(scenes)} (cuts: {len(cuts)}, periodic: {len(scenes) - len(cuts) - 1}), keyframes failed: {failed}", file=sys.stderr)
    if failed == len(scenes):
        die("all keyframe extractions failed")
    return 0


# -- clip ------------------------------------------------------------------

def cmd_clip(a: argparse.Namespace) -> int:
    if a.max_mb <= 0: die("--max-mb must be > 0")
    if a.end <= a.start: die("--end must be after --start")
    need("ffmpeg")
    video, out = existing(a.video, "video").resolve(), Path(a.out).resolve()
    if aliases(out, [video]):
        die("--out must differ from the input video")
    if out.is_dir():
        die(f"--out is a directory: {out}")
    tmp_out = temp_sibling(out)
    try:
        window, how = ("-ss", f"{a.start:.3f}", "-to", f"{a.end:.3f}"), "stream copy"
        res = run("ffmpeg", "-y", "-v", "error", *window, "-i", str(video), "-c", "copy", "-avoid_negative_ts", "make_zero", str(tmp_out))
        if res.returncode != 0 or not tmp_out.is_file() or not 0 < tmp_out.stat().st_size <= a.max_mb * 1048576:
            how = "re-encoded"
            if reason := shrink(video, tmp_out, a.max_mb, window):
                die(f"cannot fit {clock(a.start)}-{clock(a.end)} into {a.max_mb:g} MB: {reason}")
        os.replace(tmp_out, out)
    finally:
        tmp_out.unlink(missing_ok=True)
    print(out)
    print(f"{clock(a.start)}-{clock(a.end)}, {out.stat().st_size / 1048576:.2f} MB, {how}", file=sys.stderr)
    return 0


# -- fuse ------------------------------------------------------------------

def read_cues(path: Path) -> list[tuple[float, float, str]]:
    """(start, end, text) cues from SRT, VTT, or Whisper JSON; markup stripped, rolling-caption repeats dropped."""
    cues: list[tuple[float, float, str]] = []
    if path.suffix.lower() == ".json":
        data = load_json(path, "transcript")
        try:
            for it in (data.get("transcription") or data.get("segments") or []) if isinstance(data, dict) else data:
                span = (it["offsets"]["from"] / 1000, it["offsets"]["to"] / 1000) if "offsets" in it else (float(it["start"]), float(it["end"]))
                if text := " ".join(str(it.get("text", "")).split()):
                    cues.append((*span, text))
        except (KeyError, TypeError, ValueError, AttributeError) as e:
            die(f"unsupported transcript JSON in {path}: {e!r}")
        return sorted(cues)
    try:
        raw = path.read_text(encoding="utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
    except (OSError, ValueError) as e:
        die(f"cannot read transcript {path}: {e}")
    prev_lines: list[str] = []
    prev_start, prev_end = -1.0, -1.0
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
    return sorted(cues)


def squash(text: str) -> str:
    """Letters and digits only, case-folded, so quotes match the transcript regardless of punctuation and spacing."""
    return "".join(ch for ch in unicodedata.normalize("NFKC", text).casefold() if ch.isalnum())


def timeline(lo: float, hi: float, scenes: list[dict]) -> list[dict]:
    """Tile [lo, hi) with the scenes shown during it; slivers under 3 s (or half a scene) join their neighbour."""
    hits = [(min(hi, s["end_seconds"]) - max(lo, s["start_seconds"]), s) for s in scenes]
    hits = [(overlap, s) for overlap, s in hits if overlap > 0]
    keep = [s for overlap, s in hits if overlap >= min(3.0, (s["end_seconds"] - s["start_seconds"]) / 2)]
    keep = keep or [s for _, s in sorted(hits, key=lambda h: -h[0])[:1]]
    marks = [lo, *(max(lo, s["start_seconds"]) for s in keep[1:]), hi]
    return [{"time": clock(start), "start": round(start, 2), "end": round(end, 2), "keyframe": s and s["keyframe"],
             "continued": bool(s) and s["start_seconds"] < lo - 1, "lines": []}
            for start, end, s in zip(marks, marks[1:], keep or [None])]


def cmd_fuse(a: argparse.Namespace) -> int:
    if not (a.transcript or a.scenes):
        die("fuse needs --transcript, --scenes, or both")
    outline = load_json(existing(a.outline, "outline"), "outline")
    outline = {"sections": outline} if isinstance(outline, list) else outline
    sections = outline.get("sections") if isinstance(outline, dict) else None
    if not isinstance(sections, list) or not sections or not all(isinstance(s, dict) for s in sections):
        die("the outline needs a non-empty \"sections\" list of objects")
    cues = read_cues(existing(a.transcript, "transcript")) if a.transcript else []
    scene_file = existing(a.scenes, "scenes file").resolve() if a.scenes else None
    scene_doc = load_json(scene_file, "scenes file") if scene_file else {}
    try:  # keep the scenes whose keyframe exists on screen, with paths resolved against the scenes file
        scenes = [{"start_seconds": float(s["start_seconds"]), "end_seconds": float(s["end_seconds"]),
                   "keyframe": str((scene_file.parent / s["keyframe"]).resolve())} for s in scene_doc.get("scenes") or [] if s.get("keyframe")]
        total = max(float(scene_doc.get("duration_seconds") or 0), max((end for _, end, _ in cues), default=0.0))
    except (AttributeError, KeyError, TypeError, ValueError) as e:
        die(f"unsupported scenes file {scene_file}: {e!r}")
    if total <= 0:
        die("no timing found: the transcript has no cues and the scenes file has no duration")
    if a.transcript and not cues:
        print(f"Warning: no cues found in {a.transcript}", file=sys.stderr)

    problems, starts = [], []
    for i, sec in enumerate(sections, 1):
        if not str(sec.get("title") or "").strip():
            problems.append(f"section {i}: missing title")
        try:
            start = 0.0 if i == 1 else seconds(sec.get("start"))
        except ValueError:
            problems.append(f"section {i}: missing or invalid start {sec.get('start')!r}")
            continue
        if starts and start <= starts[-1]:
            problems.append(f"section {i}: start {clock(start)} is not after the previous section")
        elif start >= total:
            problems.append(f"section {i}: start {clock(start)} is past the end of the recording ({clock(total)})")
        else:
            starts.append(start)
    if problems:
        die("invalid outline:\n  " + "\n  ".join(problems))

    ends, cue_starts = [*starts[1:], total], [c[0] for c in cues]
    first = [bisect.bisect_left(cue_starts, s) for s in starts] + [len(cues)]  # section i owns cues[first[i]:first[i + 1]]
    offsets, hay = [], ""  # where each cue begins in the squashed transcript
    for _, _, text in cues:
        offsets.append(len(hay))
        hay += squash(text)
    offsets.append(len(hay))

    out = Path(a.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    for stale in out.glob("[0-9]*.json"):
        stale.unlink()
    width, docs = max(2, len(str(len(sections)))), []
    for i, sec in enumerate(sections):
        quotes = []
        for q in sec.get("quotes") or []:
            q = dict(q) if isinstance(q, dict) else {"text": str(q)}
            needle = squash(str(q.get("text", "")))
            pos = hay.find(needle, offsets[first[i]]) if needle else -1
            if not 0 <= pos < offsets[first[i + 1]]:
                elsewhere = hay.find(needle) if needle else -1
                where = f"it is spoken at {clock(cues[bisect.bisect_right(offsets, elsewhere) - 1][0])}" if elsewhere >= 0 else "it is nowhere in the transcript"
                problems.append(f"section {i + 1}: quote not verbatim in this section ({where}): {q.get('text')!r}")
                continue
            quotes.append({**q, "time": clock(cues[bisect.bisect_right(offsets, pos) - 1][0])})
        spans = timeline(starts[i], ends[i], scenes)
        span_starts = [sp["start"] for sp in spans]
        for start, _, text in cues[first[i]:first[i + 1]]:
            spans[max(0, bisect.bisect_right(span_starts, start) - 1)]["lines"].append(f"[{clock(start)}] {text}")
        docs.append({"id": i + 1, **{k: v for k, v in sec.items() if k not in OWN_KEYS},
                     "start": round(starts[i], 2), "end": round(ends[i], 2), "start_time": clock(starts[i]), "end_time": clock(ends[i]),
                     "quotes": quotes, "timeline": spans})
    if problems:
        die("unverified quotes (copy them exactly from the transcript, or drop them):\n  " + "\n  ".join(problems))

    index = []
    for doc in docs:
        path = out / f"{doc['id']:0{width}d}.json"
        dump_json(path, doc)
        frames = len({sp["keyframe"] for sp in doc["timeline"] if sp["keyframe"]})
        lines = sum(len(sp["lines"]) for sp in doc["timeline"])
        index.append({"id": doc["id"], "title": doc["title"], "start": doc["start"], "end": doc["end"], "start_time": doc["start_time"],
                      "end_time": doc["end_time"], "frames": frames, "lines": lines, "file": str(path)})
        print(f"{path.name}  {doc['start_time']}-{doc['end_time']}  frames={frames}  lines={lines}  {doc['title']}")
        if cues and not lines:
            print(f"Warning: section {doc['id']} has no transcript lines", file=sys.stderr)
    dump_json(out / "index.json", {**{k: v for k, v in outline.items() if k != "sections"}, "media": scene_doc.get("video"),
                                   "duration_seconds": round(total, 2), "sections": index})
    return 0


# -- mux -------------------------------------------------------------------

def tracks(values: list[str], label: str) -> list[tuple[str, Path]]:
    """(language, file) per `[LANG=]FILE`; without a prefix the language is read from a name like talk.en.srt."""
    out = []
    for raw in values:
        m = re.fullmatch(r"([A-Za-z]{2,3}(?:-[A-Za-z0-9]+)*)=(.+)", raw)
        path = existing(m.group(2) if m else raw, label)
        infix = re.search(r"\.([A-Za-z]{2,3}(?:-[A-Za-z0-9]+)*)$", path.stem)
        out.append((m.group(1) if m else infix.group(1) if infix else "", path))
    return out


def cmd_mux(a: argparse.Namespace) -> int:
    if not (a.subtitles or a.audio or a.chapters):
        die("mux needs --subtitles, --audio, --chapters, or a combination")
    need("ffmpeg")
    video, out = existing(a.video, "video").resolve(), Path(a.out).resolve()
    out_ext = out.suffix.lower()
    sub_codec = {".mkv": "srt", ".mp4": "mov_text", ".m4v": "mov_text", ".mov": "mov_text"}.get(out_ext)
    if not sub_codec:
        die("--out must be a new .mkv, .mp4, .m4v, or .mov file")
    subs, dubs = tracks(a.subtitles, "subtitles file"), tracks(a.audio, "audio file")
    chapters_path = existing(a.chapters, "chapters file").resolve() if a.chapters else None
    all_inputs = [video, *(p for _, p in subs), *(p for _, p in dubs), *([chapters_path] if chapters_path else [])]
    if aliases(out, all_inputs):
        die("--out must be a new .mkv, .mp4, .m4v, or .mov file (distinct from all input files)")
    if out.is_dir():
        die(f"--out is a directory: {out}")
    orig_audio = audio_stream_count(video) if dubs else 0
    inputs, opts, chapters = ["-i", str(video)], ["-map", "0:v?", "-map", "0:a?"], 0
    for i, (lang, path) in enumerate(dubs):  # extra audio follows any original audio streams
        in_idx, out_a, tag = i + 1, orig_audio + i, mux_lang(lang, out_ext)
        inputs += ["-i", str(path)]
        opts += ["-map", f"{in_idx}:a:0"] + ([f"-disposition:a:{out_a}", "0"] if out_a > 0 else []) + ([f"-metadata:s:a:{out_a}", f"language={tag}"] if tag else [])
    opts += ["-c", "copy"]
    for n, (lang, path) in enumerate(subs):
        tag = mux_lang(lang, out_ext)
        inputs += ["-i", str(path)]
        opts += ["-map", f"{len(dubs) + n + 1}:0"] + ([f"-metadata:s:s:{n}", f"language={tag}"] if tag else [])
    if subs:
        opts += ["-c:s", sub_codec, "-disposition:s:0", "default"]
    with tempfile.TemporaryDirectory(prefix="media-mux-") as tmp:
        if chapters_path:
            doc = load_json(chapters_path, "chapters file")
            try:
                marks = [(round(float(sec["start"]) * 1000), round(float(sec["end"]) * 1000), re.sub(r"([=;#\\\n])", r"\\\1", str(sec["title"])))
                         for sec in doc["sections"]]
            except (KeyError, TypeError, ValueError) as e:
                die(f"{a.chapters} is not an index.json written by fuse: {e!r}")
            meta = Path(tmp) / "chapters.ffmeta"
            meta.write_text(";FFMETADATA1\n" + "".join(f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={lo}\nEND={hi}\ntitle={title}\n" for lo, hi, title in marks),
                            encoding="utf-8")
            opts += ["-map_chapters", str(inputs.count("-i"))]
            inputs += ["-f", "ffmetadata", "-i", str(meta)]
            chapters = len(marks)
        tmp_out = temp_sibling(out)
        try:
            res = run("ffmpeg", "-y", "-v", "error", *inputs, *opts, str(tmp_out))
            if res.returncode != 0 or not tmp_out.is_file() or tmp_out.stat().st_size == 0:
                hint = "" if out_ext == ".mkv" else " (an .mkv output holds any codec)"
                die(f"ffmpeg could not write {out.name}{hint}: {res.stderr.strip()[-300:]}")
            os.replace(tmp_out, out)
        finally:
            tmp_out.unlink(missing_ok=True)
    print(out)
    print(f"subtitle tracks: {len(subs)}, extra audio tracks: {len(dubs)}, chapters: {chapters}, streams copied without re-encoding", file=sys.stderr)
    return 0


# -- check -----------------------------------------------------------------

def check_note(note: Path) -> tuple[list[str], str]:
    """(problems, tally) for one finished note. Files resolve as Obsidian resolves them: from the note, from the vault
    root, or by bare name anywhere in the vault. Times are held to the length of the recording they link."""
    try:
        raw = note.read_text(encoding="utf-8-sig").splitlines()
    except (OSError, ValueError) as e:
        die(f"cannot read {note}: {e}")
    root = next((d for d in note.parents if (d / ".obsidian").is_dir()), note.parent)
    found: dict[str, Path | None] = {}
    spans: dict[Path, float | None] = {}
    problems: list[tuple[int, str]] = []

    def bad(n: int, msg: str) -> None:
        problems.append((n, msg))

    def find(target: str) -> Path | None:
        if target not in found:
            here = [p for p in (note.parent / target, root / target) if p.exists()]
            found[target] = here[0] if here else None if "/" in target else next(iter(root.rglob(glob.escape(target))), None)
        return found[target]

    def length(path: Path | None) -> float | None:
        if path and path not in spans:
            res = run("ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(path)) if shutil.which("ffprobe") else None
            spans[path] = float(res.stdout) if res and res.returncode == 0 and re.fullmatch(NUM, res.stdout.strip()) else None
        return spans.get(path)

    close = next((i for i, line in enumerate(raw[1:], 1) if line.strip() == "---"), 0) if raw and raw[0].strip() == "---" else 0
    if not close:
        bad(1, "the frontmatter is missing or never closed")
    stated = next((m.group(1) for line in raw[1:close] if (m := re.fullmatch(rf"duration:\s*\"?({SHOWN}|{NUM})\"?\s*", line))), None)
    lines, fence = [], 0  # the text outside code, line for line
    for n, line in enumerate(raw, 1):
        mark = re.match(r"[\s>]*(```|~~~)", line)
        fence = (0 if fence else n) if mark else fence
        lines.append("" if fence or mark else re.sub(r"`[^`\n]*`", "", line))
    if fence:
        bad(fence, "this code fence is never closed")
    if sum(line.count("$$") for line in lines) % 2:
        bad(max(n for n, line in enumerate(lines, 1) if "$$" in line), "display math `$$` is never closed")

    headings = {m.group(1).strip().casefold() for line in lines if (m := re.match(r"#{1,6}\s+(.+)", line))}
    ids: dict[str, int] = {}
    for n, line in enumerate(lines, 1):
        if m := re.search(r"(?:^|\s)\^([A-Za-z0-9-]+)\s*$", line):
            if m.group(1) in ids:
                bad(n, f"block ID ^{m.group(1)} is already used on line {ids[m.group(1)]}")
            ids.setdefault(m.group(1), n)
            if line.strip() == f"^{m.group(1)}" and any(lines[i].strip() for i in (n - 2, n) if 0 <= i < len(lines)):
                bad(n, f"^{m.group(1)} needs a blank line before and after it")

    times = files = 0
    for n, line in enumerate(lines, 1):
        for m in WIKI_RE.finditer(line):
            embed, label = m.group(1), m.group(4) or ""
            target, frag = ((m.group(i) or "").rstrip("\\").strip() for i in (2, 3))  # in a table the | of a link is written \|
            if Path(target).suffix.lower() in LINKED:
                files += 1
                if not find(target):
                    bad(n, f"{target} is neither beside the note nor in the vault")
                if not frag.startswith("t="):
                    continue
                times += 1
                span, shown, end = frag[2:].split(","), re.findall(SHOWN, label), length(find(target))
                if len(span) > 2 or not all(re.fullmatch(rf"{NUM}|{SHOWN}", t) for t in span):
                    bad(n, f"#{frag}: write the time as MM:SS, H:MM:SS, or seconds")
                    continue
                at = [seconds(t) for t in span] + [seconds(t) for t in shown[1:2]]  # link start, clip end, section end
                if len(span) == 2 and not (embed and at[0] < at[1]):
                    bad(n, f"#{frag}: link the start only; a start,end range belongs in an embedded clip")
                if shown and int(seconds(shown[0])) != int(at[0]):
                    bad(n, f"the label says {shown[0]} but the link goes to {span[0]}")
                if shown[1:] and at[-1] <= at[0]:
                    bad(n, f"the range {shown[0]} – {shown[1]} ends before it starts")
                if end and max(at) > end + 1:
                    bad(n, f"{clock(max(at))} is past the end of {target} ({clock(end)})")
            elif target in ("", note.stem) and frag.startswith("^"):
                if frag[1:] not in ids:
                    bad(n, f"no block ^{frag[1:]} in this note")
            elif target in ("", note.stem) and frag and frag.split("#")[-1].strip().casefold() not in headings:
                bad(n, f"no heading {frag!r} in this note")
        rest = WIKI_RE.sub("", line)
        for url in MDLINK_RE.findall(rest):
            if not re.match(r"[A-Za-z][A-Za-z0-9+.-]*:|#", url):  # a relative path, not a URL or an anchor
                files += 1
                if not (note.parent / urllib.parse.unquote(re.split(r"[#?]", url)[0])).exists():
                    bad(n, f"{url} does not exist beside the note")
        for lo, hi in re.findall(rf"▶\s*({SHOWN})\s*[–—-]\s*({SHOWN})", rest):  # a section range written as plain text
            if not seconds(lo) < seconds(hi) <= (seconds(stated) + 1 if stated else math.inf):
                bad(n, f"the range {lo} – {hi} ends before it starts, or after the stated duration ({stated})")
    return [f"{note.name}:{n}: {msg}" for n, msg in sorted(problems)], f"{times} time links, {files} files, {len(ids)} block IDs"


def cmd_check(a: argparse.Namespace) -> int:
    failed: list[str] = []
    for raw in a.notes:
        problems, tally = check_note(existing(raw, "note").resolve())
        failed += problems
        print(f"{raw}: {tally}, {len(problems)} problems")
    if failed:
        die("fix the note, then check again:\n  " + "\n  ".join(failed))
    return 0


# -- analyze ---------------------------------------------------------------

def resolve_endpoint() -> tuple[str, str]:
    """(chat-completions URL, API key). Ambient cloud keys go only to their own https host; loopback needs no key."""
    base = (os.environ.get("VIDEO_API_BASE") or DEFAULT_BASE).rstrip("/")
    endpoint = base if base.endswith("/chat/completions") else f"{base}/chat/completions"
    parsed = urllib.parse.urlparse(endpoint)
    host = (parsed.hostname or "").lower()
    if parsed.scheme not in ("http", "https") or not host:
        die(f"invalid VIDEO_API_BASE URL: {base}")
    ambient = CLOUD_KEYS.get(host) if parsed.scheme == "https" else None
    key = os.environ.get("VIDEO_API_KEY") or (os.environ.get(ambient) or "" if ambient else "")
    if not key and host not in LOOPBACK_HOSTS:
        die(f"set VIDEO_API_KEY or {ambient} in the environment." if ambient
            else f"set VIDEO_API_KEY in the environment for custom endpoint {parsed.scheme}://{host}.")
    return endpoint, key


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):  # never forward the key or the media to another host
        return None


def ask(endpoint: str, key: str, model: str, parts: list[dict], timeout: int) -> str:
    headers = {"Content-Type": "application/json", **({"Authorization": f"Bearer {key}"} if key else {})}
    body = json.dumps({"model": model, "messages": [{"role": "user", "content": parts}]}).encode("utf-8")
    with urllib.request.build_opener(NoRedirect()).open(urllib.request.Request(endpoint, data=body, headers=headers), timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError("API response is not a JSON object")
    if err := data.get("error"):
        raise RuntimeError(f"API error: {err.get('message') if isinstance(err, dict) else err}")
    choices = data.get("choices")
    msg = choices[0].get("message") if isinstance(choices, list) and choices and isinstance(choices[0], dict) else None
    content = msg.get("content") if isinstance(msg, dict) else None
    if not content:
        raise RuntimeError("API returned reasoning_content with empty content" if isinstance(msg, dict) and msg.get("reasoning_content")
                           else "API response missing message content")
    return content if isinstance(content, str) else json.dumps(content, ensure_ascii=False)


def data_uri(path: Path, mime: str) -> str:
    return f"data:{mime};base64,{base64.b64encode(path.read_bytes()).decode('ascii')}"


def cmd_analyze(a: argparse.Namespace) -> int:
    files = [existing(f, "file") for f in a.files]
    if a.max_mb <= 0: die("--max-mb must be > 0")
    if a.frames < 0: die("--frames must be >= 0")
    images = [f for f in files if f.suffix.lower() in IMAGE_MIME]
    if len(images) not in (0, len(files)) or (not images and len(files) > 1):
        die("pass either one video or one or more images")
    endpoint, key = resolve_endpoint()
    prompt, mode = a.prompt or "Describe in detail what is shown.", "images" if images else "frames" if a.frames else "video"
    with tempfile.TemporaryDirectory(prefix="media-analyze-") as tmp:
        if mode == "video":
            target, size_mb = files[0], files[0].stat().st_size / 1048576
            if size_mb > a.max_mb:
                if not a.compress:
                    die(f"video is {size_mb:.1f} MB (limit {a.max_mb:g} MB). Re-run with --compress or --frames N.")
                need("ffmpeg")
                target = Path(tmp) / "compressed.mp4"
                if reason := shrink(files[0], target, a.max_mb):
                    die(f"cannot compress below --max-mb {a.max_mb:g}: {reason}. Try --frames N.")
            parts = [{"type": "video_url", "video_url": {"url": data_uri(target, f"video/{VIDEO_MIME.get(target.suffix.lower(), 'mp4')}")}},
                     {"type": "text", "text": prompt}]
        else:
            shots = [(f, f.name) for f in images]
            if mode == "frames":
                need("ffmpeg")
                dur = media_info(files[0])[0]
                times = [dur * (2 * i + 1) / (2 * a.frames) for i in range(a.frames)]
                shots = [(p, clock(t)) for i, t in enumerate(times) if grab(files[0], t, p := Path(tmp) / f"frame_{i + 1:03d}.jpg", 1080)]
                if not shots:
                    die("could not extract any frame from the video")
            legend = ", ".join(f"{i}={label}" for i, (_, label) in enumerate(shots, 1))
            parts = [{"type": "image_url", "image_url": {"url": data_uri(p, f"image/{IMAGE_MIME[p.suffix.lower()]}")}} for p, _ in shots]
            parts.append({"type": "text", "text": f"{'Frames at' if mode == 'frames' else 'Images in order'}: {legend}\n\n{prompt}"})
        print(f"Asking {a.model} about {len(files)} file(s) as {mode}...", file=sys.stderr)
        try:
            content = ask(endpoint, key, a.model, parts, a.timeout)
        except urllib.error.HTTPError as e:
            hint = " Hint: the endpoint may be image-only; retry with --frames 8." if mode == "video" and e.code in (400, 422) else ""
            die(f"API HTTP error ({e.code}): {e.read(4096).decode('utf-8', errors='replace')[:400]}{hint}")
        except (urllib.error.URLError, TimeoutError, OSError, RuntimeError, ValueError) as e:
            die(str(e))
    print(json.dumps({"model": a.model, "mode": mode, "files": [str(f) for f in files], "content": content}, indent=2, ensure_ascii=False)
          if a.as_json else content)
    return 0


# -- cli -------------------------------------------------------------------

def main() -> int:
    p = argparse.ArgumentParser(prog="media.py", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True, metavar="{probe,scenes,clip,fuse,mux,check,analyze}")

    s = sub.add_parser("probe", help="print media facts as JSON")
    s.add_argument("media", help="audio or video file")
    s.add_argument("--frames", type=int, default=0, help="also save N evenly spaced 720p sample frames (needs --out)")
    s.add_argument("--out", help="directory for sample_NN.jpg; its ancestors are also checked for an Obsidian vault")
    s.set_defaults(func=cmd_probe)

    s = sub.add_parser("scenes", help="write scenes.json and one keyframe per scene")
    s.add_argument("video")
    s.add_argument("--out", required=True, help="output directory (scenes.json + keyframes/)")
    s.add_argument("--max-frames", type=int, default=120, help="keyframe budget; the strongest changes win (default: 120)")
    s.add_argument("--min-interval", type=float, default=5.0, help="minimum seconds between cuts (default: 5)")
    s.add_argument("--max-gap", type=float, help="longest stretch without a keyframe, in seconds (default: max(30, duration/12), "
                                                 "applied only while the picture keeps changing; set it to force a steady cadence)")
    s.add_argument("--threshold", type=float, default=0.003, help="smallest share of the picture that counts as a change (default: 0.003)")
    s.add_argument("--height", type=int, default=1080, help="maximum keyframe height in px; 0 keeps the source size (default: 1080)")
    s.set_defaults(func=cmd_scenes)

    s = sub.add_parser("clip", help="cut a time range into an MP4 that fits a size limit")
    s.add_argument("video")
    s.add_argument("--start", type=seconds, required=True, help="seconds, MM:SS, or HH:MM:SS")
    s.add_argument("--end", type=seconds, required=True)
    s.add_argument("--out", required=True, help="output .mp4 path")
    s.add_argument("--max-mb", type=float, default=18.0, help="size limit; stream copy first, then re-encode down (default: 18)")
    s.set_defaults(func=cmd_clip)

    s = sub.add_parser("fuse", help="check an outline against the transcript and write per-section bundles")
    s.add_argument("--outline", required=True, help='JSON: {"sections": [{"title", "start", "quotes"?, ...}], ...}')
    s.add_argument("--transcript", help="SRT, VTT, or Whisper JSON")
    s.add_argument("--scenes", help="scenes.json from `scenes`")
    s.add_argument("--out", required=True, help="output directory (NN.json per section + index.json)")
    s.set_defaults(func=cmd_fuse)

    s = sub.add_parser("mux", help="copy a recording into one file with subtitle and audio tracks and chapter markers")
    s.add_argument("video", help="recording to copy (no re-encode)")
    s.add_argument("--subtitles", action="append", default=[], metavar="[LANG=]FILE",
                   help="SRT or VTT to embed; repeat for more languages, the first is shown by default")
    s.add_argument("--audio", action="append", default=[], metavar="[LANG=]FILE", help="extra audio track, such as a voice-over; repeatable")
    s.add_argument("--chapters", help="index.json from `fuse`: one chapter per section")
    s.add_argument("--out", required=True, help="new .mkv (holds any codec) or .mp4/.m4v/.mov")
    s.set_defaults(func=cmd_mux)

    s = sub.add_parser("check", help="verify a finished note: time links, linked and embedded files, block IDs, fences")
    s.add_argument("notes", nargs="+", metavar="NOTE", help="Markdown or Obsidian note written from a recording")
    s.set_defaults(func=cmd_check)

    s = sub.add_parser("analyze", help="ask a multimodal API about one video or several images",
                       formatter_class=argparse.RawDescriptionHelpFormatter, epilog=(
                           "environment:\n"
                           "  OPENROUTER_API_KEY, OPENAI_API_KEY  ambient keys, sent only to https://openrouter.ai / https://api.openai.com\n"
                           "  VIDEO_API_BASE, VIDEO_API_KEY       any OpenAI-compatible endpoint and its key (loopback hosts need none)\n"
                           f"  VIDEO_MODEL                         model override (default: {DEFAULT_MODEL})"))
    s.add_argument("files", nargs="+", help="one video, or one or more images")
    s.add_argument("-p", "--prompt", help="what to look for")
    s.add_argument("-m", "--model", default=os.environ.get("VIDEO_MODEL") or DEFAULT_MODEL)
    s.add_argument("--frames", type=int, default=0, help="send N evenly spaced timestamped frames instead of the video")
    s.add_argument("--compress", action="store_true", help="downscale a video that exceeds --max-mb")
    s.add_argument("--max-mb", type=float, default=20.0, help="largest inline video (default: 20)")
    s.add_argument("--json", action="store_true", dest="as_json", help="print a JSON envelope instead of the bare answer")
    s.add_argument("--timeout", type=int, default=180, help="HTTP timeout in seconds (default: 180)")
    s.set_defaults(func=cmd_analyze)

    args = p.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
