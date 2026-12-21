#!/usr/bin/env python3
"""Unified media pipeline CLI for take-notes: probe, scenes, fuse, and clips (stdlib-only)."""

from __future__ import annotations

import argparse, json, re, shutil, statistics, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

NUM_RE = r"([0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)"


def die(msg: str) -> None: print(f"Error: {msg}", file=sys.stderr); sys.exit(1)
def hms(sec: float) -> str: s = max(0, int(sec)); return f"{s // 3600:02d}:{(s % 3600) // 60:02d}:{s % 60:02d}"
def require_bins(*bins: str) -> None:
    if missing := [b for b in bins if not shutil.which(b)]: die(f"{' and '.join(missing)} required on PATH")
def require_file(path: Path, label: str) -> Path:
    if not path.is_file(): die(f"{label} not found: {path}")
    return path


def ts_to_sec(raw: str) -> float:
    p = raw.replace(",", ".").strip().split(":")
    if len(p) == 3: return int(p[0]) * 3600 + int(p[1]) * 60 + float(p[2])
    return int(p[0]) * 60 + float(p[1]) if len(p) == 2 else float(p[0])

def write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True); path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

def find_obsidian_vault(*starts: Path | None) -> str | None:
    for start in starts:
        if start is None: continue
        cur = start.resolve()
        if cur.is_file(): cur = cur.parent
        for d in (cur, *cur.parents):
            if (d / ".obsidian").is_dir(): return str(d)
    return None


def probe_duration(video: Path) -> float:
    res = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(video)],
                         capture_output=True, text=True)
    if res.returncode != 0: die(f"ffprobe failed: {res.stderr.strip()}")
    try: dur = float(res.stdout.strip())
    except ValueError: die(f"ffprobe returned non-numeric duration: {res.stdout.strip()!r}")
    if dur <= 0: die(f"video has non-positive duration: {dur}")
    return dur


def pick_h264_encoder(crf: int) -> list[str]:
    enc = subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True).stdout
    if "libx264" in enc: return ["-c:v", "libx264", "-crf", str(crf), "-preset", "veryfast"]
    if "libopenh264" in enc: return ["-c:v", "libopenh264", "-allow_skip_frames", "1"]
    return ["-c:v", "mpeg4", "-q:v", "6"]


# ── probe ─────────────────────────────────────────────────────────────────

def cmd_probe(args: argparse.Namespace) -> int:
    if args.samples < 0: die("--samples must be >= 0")
    require_bins("ffprobe")
    media = require_file(Path(args.media), "media file").resolve()
    res = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries",
         "format=duration,size:stream=codec_type,width,height:stream_disposition=attached_pic", "-of", "json", str(media)],
        capture_output=True, text=True,
    )
    if res.returncode != 0: die(f"ffprobe failed: {res.stderr.strip()}")
    try: info = json.loads(res.stdout)
    except ValueError as e: die(f"ffprobe returned invalid JSON: {e}")
    fmt, streams = info.get("format") or {}, info.get("streams") or []
    try: dur = float(fmt.get("duration") or 0.0)
    except (TypeError, ValueError): die(f"ffprobe returned non-numeric duration: {fmt.get('duration')!r}")
    if dur <= 0: die(f"media has non-positive duration: {dur}")
    try: size_bytes = int(fmt.get("size") or 0)
    except (TypeError, ValueError): size_bytes = 0
    if size_bytes <= 0: size_bytes = media.stat().st_size
    vs = next((s for s in streams if s.get("codec_type") == "video" and not (s.get("disposition") or {}).get("attached_pic")), None)
    has_video, has_audio = vs is not None, any(s.get("codec_type") == "audio" for s in streams)
    resolution = f"{vs['width']}x{vs['height']}" if (vs and vs.get("width") and vs.get("height")) else None
    out_p = Path(args.out).resolve() if args.out else None
    sample_frames: list[str] = []
    if out_p is not None and has_video and args.samples > 0:
        require_bins("ffmpeg")
        out_p.mkdir(parents=True, exist_ok=True)
        digits = max(2, len(str(args.samples)))
        def grab(idx: int) -> tuple[int, str | None]:
            ts, dest = dur * (2 * idx + 1) / (2 * args.samples), out_p / f"sample_{idx + 1:0{digits}d}.jpg"
            r = subprocess.run(["ffmpeg", "-y", "-v", "error", "-ss", f"{ts:.3f}", "-i", str(media), "-frames:v", "1", "-q:v", "3", str(dest)],
                               capture_output=True)
            return idx, (str(dest) if r.returncode == 0 and dest.is_file() and dest.stat().st_size > 0 else None)
        with ThreadPoolExecutor(max_workers=min(4, args.samples)) as ex:
            sample_frames = [p for _, p in sorted(f.result() for f in as_completed(ex.submit(grab, i) for i in range(args.samples))) if p]
    print(json.dumps({
        "path": str(media), "duration_seconds": round(dur, 2), "duration_hms": hms(dur),
        "size_mb": round(size_bytes / 1048576, 2), "has_video": has_video, "has_audio": has_audio,
        "resolution": resolution, "obsidian_vault": find_obsidian_vault(out_p, media.parent, Path.cwd()),
        "sample_frames": sample_frames,
    }, indent=2, ensure_ascii=False))
    return 0


# ── scenes ────────────────────────────────────────────────────────────────

def detect_scene_scores(video: Path, min_thresh: float = 0.05) -> list[tuple[float, float]]:
    res = subprocess.run(
        ["ffmpeg", "-hide_banner", "-v", "error", "-i", str(video),
         "-vf", f"fps=2,scale=320:-2,select='gte(scene,{min_thresh:g})',metadata=print:file=-", "-f", "null", "-"],
        capture_output=True, text=True,
    )
    if res.returncode != 0: die(f"ffmpeg scene detect failed: {res.stderr.strip()[-300:]}")
    scores, cur_t = [], None
    for ln in res.stdout.splitlines():
        if m := re.search(rf"pts_time:{NUM_RE}", ln): cur_t = float(m.group(1))
        elif cur_t is not None and (m := re.search(rf"lavfi\.scene_score={NUM_RE}", ln)):
            scores.append((cur_t, float(m.group(1)))); cur_t = None
    return scores


def filter_scene_ts(scores: list[tuple[float, float]], threshold: float, min_gap: float = 3.0) -> list[float]:
    pts = [t for t, s in scores if (s > 0.0 if threshold == 0.0 else s >= threshold)]
    if not pts or pts[0] > 1.0: pts.insert(0, 0.0)
    dedup = [pts[0]]
    for t in pts[1:]:
        if t - dedup[-1] >= min_gap: dedup.append(t)
    return dedup


def build_scenes(ts: list[float], total: float) -> list[dict]:
    return [
        {"scene_id": i + 1, "start_seconds": round(s, 2),
         "end_seconds": round(e := (ts[i + 1] if i + 1 < len(ts) else total), 2),
         "midpoint_seconds": round((s + e) / 2, 2)}
        for i, s in enumerate(ts)
    ]


def merge_short_scenes(scenes: list[dict], min_interval: float) -> list[dict]:
    if len(scenes) <= 1 or min_interval <= 0: return scenes
    merged = [dict(scenes[0])]
    for sc in scenes[1:]:
        if round(sc["end_seconds"] - sc["start_seconds"], 6) < min_interval:
            merged[-1]["end_seconds"] = sc["end_seconds"]
            merged[-1]["midpoint_seconds"] = round((merged[-1]["start_seconds"] + sc["end_seconds"]) / 2, 2)
        else:
            merged.append(dict(sc))
    for i, sc in enumerate(merged, 1): sc["scene_id"] = i
    return merged


def cmd_scenes(args: argparse.Namespace) -> int:
    if args.max_frames <= 0: die("--max-frames must be > 0")
    if args.min_interval < 0: die("--min-interval must be >= 0")
    if not (0.0 <= args.threshold <= 1.0): die("--threshold must be between 0 and 1")
    require_bins("ffmpeg", "ffprobe")
    video = require_file(Path(args.video), "video")
    out_dir = Path(args.out).resolve(); kf_dir = out_dir / "keyframes"; kf_dir.mkdir(parents=True, exist_ok=True)
    dur = probe_duration(video)
    n_max = min(args.max_frames, max(60, int(dur / 180)))
    n_min = min(max(12, int(dur / 300)), n_max)
    scores = detect_scene_scores(video, min(0.05, args.threshold))

    thresh, best, best_rank, used_thresh = args.threshold, [], None, args.threshold
    for attempt in range(4):
        sc = build_scenes(filter_scene_ts(scores, thresh), dur)
        durs = [s["end_seconds"] - s["start_seconds"] for s in sc] or [dur]
        max_d = max(durs)
        rank = (
            1 if (len(sc) < min(6, n_max) or (n_max > 1 and max_d >= dur / 2)) else 0,
            max(0, len(sc) - n_max) + max(0, n_min - len(sc)),
            max_d,
        )
        if best_rank is None or rank < best_rank:
            best, best_rank, used_thresh = sc, rank, thresh
        if n_min <= len(sc) <= n_max and max_d < dur / 2 and statistics.median(durs) < dur / 8:
            best, used_thresh = sc, thresh; break
        if attempt < 3:
            if len(sc) > n_max and thresh + 0.05 <= 0.60: thresh = round(thresh + 0.05, 2)
            elif len(sc) < n_min and thresh - 0.05 >= 0.05: thresh = round(thresh - 0.05, 2)
            else: break

    if len(best) < min(6, n_max) or (n_max > 1 and max(s["end_seconds"] - s["start_seconds"] for s in best) > dur / 2):
        n = min(args.max_frames, max(12, int(dur / 300)))
        if args.min_interval > 0:
            n = min(n, max(1, int(dur / args.min_interval)))
        best, used_thresh = build_scenes([round(i * (dur / n), 2) for i in range(n)], dur), None

    best = merge_short_scenes(best, args.min_interval)
    if len(best) > args.max_frames:
        best = build_scenes([best[(i * len(best)) // args.max_frames]["start_seconds"] for i in range(args.max_frames)], dur)
    ext = args.format
    for s in best:
        s["start_time"], s["end_time"] = hms(s["start_seconds"]), hms(s["end_seconds"])
        s["keyframe"] = str((kf_dir / f"frame_{s['scene_id']:03d}.{ext}").resolve())

    scenes_json = out_dir / "scenes.json"
    write_json(scenes_json, {
        "video": str(video.resolve()), "duration_seconds": round(dur, 2),
        "threshold_initial": args.threshold, "threshold_used": used_thresh,
        "min_interval": args.min_interval, "scenes": best,
    })

    def extract_one(s: dict) -> None:
        cmd = ["ffmpeg", "-y", "-v", "error", "-ss", str(s["midpoint_seconds"]), "-i", str(video), "-frames:v", "1"]
        if ext == "jpg": cmd += ["-q:v", "2"]
        subprocess.run(cmd + [s["keyframe"]], check=True, capture_output=True)
        if not (kf := Path(s["keyframe"])).is_file() or kf.stat().st_size <= 0: raise RuntimeError(f"empty keyframe: {kf}")

    failed = 0
    with ThreadPoolExecutor(max_workers=4) as ex:
        for fut in as_completed(ex.submit(extract_one, s) for s in best):
            try: fut.result()
            except (subprocess.CalledProcessError, RuntimeError, OSError): failed += 1
    print(f"Wrote {scenes_json} ({len(best)} scenes, {failed} keyframe failures)", file=sys.stderr)
    if best and failed == len(best): print("Error: all keyframe extractions failed", file=sys.stderr); return 1
    return 0


# ── fuse ──────────────────────────────────────────────────────────────────

def parse_transcript(path: Path) -> list[dict]:
    raw = path.read_text(encoding="utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
    cues: list[dict] = []
    if path.suffix.lower() == ".json":
        data = json.loads(raw)
        items = (data.get("transcription") or data.get("segments")) if isinstance(data, dict) else data
        for it in items or []:
            if "offsets" in it: s, e = it["offsets"]["from"] / 1000.0, it["offsets"]["to"] / 1000.0
            elif "timestamps" in it: s, e = ts_to_sec(it["timestamps"]["from"]), ts_to_sec(it["timestamps"]["to"])
            else: s, e = float(it.get("start", 0.0)), float(it.get("end", 0.0))
            if txt := str(it.get("text", "")).strip(): cues.append({"s": round(s, 3), "e": round(e, 3), "t": txt})
        return cues
    pat = re.compile(r"(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)\s*-->\s*(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)[^\n]*\n(.*?)(?=\n\n|\Z)", re.DOTALL)
    for m in pat.finditer(raw):
        if txt := " ".join(ln.strip() for ln in m.group(3).splitlines() if ln.strip()):
            cues.append({"s": round(ts_to_sec(m.group(1)), 3), "e": round(ts_to_sec(m.group(2)), 3), "t": txt})
    return cues


def slice_transcript(cues: list[dict], t0: float, t1: float) -> str:
    return "\n".join(
        f"[{hms(sec) if (sec := int(max(0, c['s']))) >= 3600 else f'{sec // 60:02d}:{sec % 60:02d}'}] {c['t']}"
        for c in cues if c["e"] > t0 and c["s"] < t1
    )


def refine_keyframe(video: Path, t0: float, t1: float, dest: Path, min_bytes: int) -> Path | None:
    if t1 <= t0: return None
    with tempfile.TemporaryDirectory(prefix="occams-fuse-") as td:
        cands = []
        for idx, frac in enumerate((0.25, 0.50, 0.75)):
            cand = Path(td) / f"c{idx}.jpg"
            res = subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-ss", str(round(t0 + (t1 - t0) * frac, 2)),
                 "-i", str(video), "-frames:v", "1", "-q:v", "2", str(cand)], capture_output=True)
            if res.returncode == 0 and cand.is_file() and cand.stat().st_size > 0: cands.append(cand)
        if not cands: return None
        best = max(cands, key=lambda p: p.stat().st_size)
        if best.stat().st_size < max(1, min_bytes): return None
        dest_res = dest.resolve(); dest_res.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(best, dest_res); return dest_res


def cmd_fuse(args: argparse.Namespace) -> int:
    tr_p, seg_p = require_file(Path(args.transcript), "transcript file"), require_file(Path(args.segments), "segments file")
    sc_p = require_file(Path(args.scenes), "scenes file") if args.scenes else None
    cues = parse_transcript(tr_p)
    sc_data = json.loads(sc_p.read_text(encoding="utf-8")) if sc_p else {}
    seg_data = json.loads(seg_p.read_text(encoding="utf-8"))
    sections = seg_data if isinstance(seg_data, list) else (seg_data.get("sections") or seg_data.get("segments") or [])
    scenes, video_str, dur = sc_data.get("scenes") or [], sc_data.get("video", ""), float(sc_data.get("duration_seconds") or 0.0)
    video_p = Path(video_str) if video_str else None
    can_refine = bool(video_p and video_p.is_file() and not args.no_refine and shutil.which("ffmpeg"))
    out_p = Path(args.out).resolve(); kf_dir, scene_uses, segments = out_p.parent / "keyframes", {}, []

    for idx, sec in enumerate(sections, 1):
        sid = int(sec.get("section_id") or sec.get("segment_id") or idx)
        t0, t1 = float(sec["start_seconds"]), float(sec["end_seconds"])
        if t1 <= t0: die(f"segment {sid} has invalid time range: start_seconds ({t0}) >= end_seconds ({t1})")
        ms = max(scenes, key=lambda s: max(0.0, min(t1, s["end_seconds"]) - max(t0, s["start_seconds"])), default=None)
        if ms and min(t1, ms["end_seconds"]) - max(t0, ms["start_seconds"]) <= 0: ms = None
        keyframe: str | None = None
        if ms is not None:
            scid = int(ms["scene_id"]); cnt = scene_uses.get(scid, 0); scene_uses[scid] = cnt + 1
            if can_refine and video_p is not None:
                suf = chr(ord("a") + cnt) if cnt < 26 else f"_{cnt + 1}"
                chosen = refine_keyframe(video_p, max(t0, ms["start_seconds"]), min(t1, ms["end_seconds"]),
                                         kf_dir / f"frame_{scid:03d}{suf}.jpg", args.min_visual_bytes)
                keyframe = str(chosen) if chosen else None
            elif (raw_kf := ms.get("keyframe")) and sc_p is not None:
                kp = Path(raw_kf); keyframe = str(kp.resolve() if kp.is_absolute() else (sc_p.parent / kp).resolve())
            win0, win1 = max(0.0, t0 - args.pad_back), (min(dur, t1 + args.pad_forward) if dur > 0 else t1 + args.pad_forward)
        else:
            win0, win1 = t0, t1
        segments.append({
            "segment_id": sid, "section": {**sec, "start_time": hms(t0), "end_time": hms(t1)},
            "scene": ms, "keyframe": keyframe, "has_visual": bool(ms is not None and keyframe),
            "transcript_excerpt": slice_transcript(cues, win0, win1),
        })

    meta = (seg_data.get("metadata") or seg_data.get("lecture") or {}) if isinstance(seg_data, dict) else {}
    write_json(out_p, {
        "video": video_str, "duration_seconds": dur, "total_segments": len(segments), "metadata": meta,
        "global_tags": seg_data.get("global_tags", []) if isinstance(seg_data, dict) else [], "segments": segments,
    })
    print(f"Fused {len(segments)} segments -> {out_p}", file=sys.stderr); return 0


# ── clips ─────────────────────────────────────────────────────────────────

def extract_bounded_clip(video: Path, start: float, end: float, out: Path, max_mb: float, vcodec: list[str]) -> tuple[str, Path | None]:
    if start < 0 or end <= start or max_mb <= 0: return "error", None
    out, max_bytes = out.resolve(), max_mb * 1048576
    r1 = subprocess.run(["ffmpeg", "-y", "-v", "error", "-ss", str(start), "-to", str(end), "-i", str(video),
                         "-c", "copy", "-avoid_negative_ts", "make_zero", str(out)], capture_output=True)
    if r1.returncode == 0 and out.is_file() and 0 < out.stat().st_size <= max_bytes: return "ok", out
    last_ok = False
    for height, fps in ((720, 0.75), (640, 0.5), (480, 0.3)):
        out.unlink(missing_ok=True)
        res = subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-ss", str(start), "-to", str(end), "-i", str(video),
             "-vf", f"fps={fps},scale=-2:'min({height},trunc(ih/2)*2)'", *vcodec, "-c:a", "aac", "-ac", "1", "-b:a", "48k", str(out)],
            capture_output=True)
        last_ok = res.returncode == 0
        if last_ok and out.is_file() and 0 < out.stat().st_size <= max_bytes: return "re_encoded", out
    if last_ok and out.is_file() and out.stat().st_size > max_bytes: return "oversize", out
    out.unlink(missing_ok=True); return "error", None


def cmd_clips(args: argparse.Namespace) -> int:
    if args.max_mb <= 0: die("--max-mb must be > 0")
    require_bins("ffmpeg")
    video, seg_p = require_file(Path(args.video), "video"), require_file(Path(args.segments), "segments file")
    data = json.loads(seg_p.read_text(encoding="utf-8"))
    segments = data.get("segments") or []
    out_dir = Path(args.out).resolve(); out_dir.mkdir(parents=True, exist_ok=True)
    vcodec, digits = pick_h264_encoder(args.crf), (3 if len(segments) >= 100 else 2)

    def work(seg: dict) -> dict:
        if not seg.get("has_visual", True): seg["clip_path"], seg["clip_status"] = None, "no_visual"; return seg
        sec = seg.get("section", {})
        try: start, end = float(sec["start_seconds"]), float(sec["end_seconds"])
        except (KeyError, TypeError, ValueError): seg["clip_path"], seg["clip_status"] = None, "error"; return seg
        status, clip = extract_bounded_clip(video, start, end, out_dir / f"section_{seg['segment_id']:0{digits}d}.mp4", args.max_mb, vcodec)
        seg["clip_path"], seg["clip_status"] = (str(clip) if clip else None), status
        return seg

    with ThreadPoolExecutor(max_workers=min(4, max(1, len(segments)))) as ex:
        updated = [fut.result() for fut in as_completed(ex.submit(work, s) for s in segments)]
    data["segments"] = sorted(updated, key=lambda s: s["segment_id"])
    write_json(seg_p, data); print(f"Updated {seg_p} with {len(updated)} clip entries", file=sys.stderr); return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Media notes pipeline: probe, scenes, fuse, clips")
    sub = p.add_subparsers(dest="cmd", required=True)
    pp = sub.add_parser("probe", help="Inspect streams, duration, Obsidian vault, and optional sample frames")
    pp.add_argument("media", help="Path to source audio or video")
    pp.add_argument("--samples", type=int, default=6, help="Sample frames when --out is set (default: 6)")
    pp.add_argument("--out", default=None, help="Optional dir for sample_NN.jpg frames and vault detection")
    pp.set_defaults(func=cmd_probe)
    ps = sub.add_parser("scenes", help="Detect scene changes (1-pass downscaled) and extract keyframes")
    ps.add_argument("video", help="Path to source video")
    ps.add_argument("--out", required=True, help="Output directory (scenes.json + keyframes/)")
    ps.add_argument("--threshold", type=float, default=0.3, help="Scene sensitivity (default: 0.3)")
    ps.add_argument("--min-interval", type=float, default=5.0, help="Min scene duration in s (default: 5)")
    ps.add_argument("--max-frames", type=int, default=120, help="Max keyframes (default: 120)")
    ps.add_argument("--format", choices=("jpg", "png"), default="jpg", help="Keyframe format (default: jpg)")
    ps.set_defaults(func=cmd_scenes)
    pf = sub.add_parser("fuse", help="Fuse transcript (SRT/VTT/JSON), optional scenes.json, and segments.json")
    pf.add_argument("--transcript", required=True, help="Transcript (.srt, .vtt, or .json)")
    pf.add_argument("--scenes", default=None, help="Optional scenes.json (omit for audio-only/talking-head)")
    pf.add_argument("--segments", required=True, help="Semantic segments JSON")
    pf.add_argument("--out", required=True, help="Output fused JSON")
    pf.add_argument("--pad-back", type=float, default=15.0, help="Backward transcript padding in s (default: 15)")
    pf.add_argument("--pad-forward", type=float, default=5.0, help="Forward transcript padding in s (default: 5)")
    pf.add_argument("--min-visual-bytes", type=int, default=15000, help="Min JPEG size for non-blank frame (default: 15000)")
    pf.add_argument("--no-refine", action="store_true", help="Skip ffmpeg keyframe refinement")
    pf.set_defaults(func=cmd_fuse)
    pc = sub.add_parser("clips", help="Extract size-bounded per-segment MP4 clips")
    pc.add_argument("video", help="Path to source video")
    pc.add_argument("--segments", required=True, help="Path to fused.json (updated in place)")
    pc.add_argument("--out", required=True, help="Output directory for MP4 clips")
    pc.add_argument("--max-mb", type=float, default=18.0, help="Max clip size in MB (default: 18)")
    pc.add_argument("--crf", type=int, default=28, help="H.264 CRF when re-encoding (default: 28)")
    pc.set_defaults(func=cmd_clips)
    return p


if __name__ == "__main__": _args = build_parser().parse_args(); raise SystemExit(_args.func(_args))
