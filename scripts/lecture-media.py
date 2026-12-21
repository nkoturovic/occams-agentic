#!/usr/bin/env python3
"""Unified media pipeline CLI for lecture notes: scenes, fuse, and clips.

Stdlib-only Python 3. Consolidates scene-change keyframe extraction, audio-visual
segment fusion (SRT/VTT/JSON transcripts), and size-bounded per-segment clipping.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path


def die(msg: str) -> None:
    print(f"Error: {msg}", file=sys.stderr)
    sys.exit(1)


def hms(sec: float) -> str:
    s = max(0, int(sec))
    return f"{s // 3600:02d}:{(s % 3600) // 60:02d}:{s % 60:02d}"


def ts_to_sec(raw: str) -> float:
    parts = raw.replace(",", ".").strip().split(":")
    if len(parts) == 3:
        return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
    if len(parts) == 2:
        return int(parts[0]) * 60 + float(parts[1])
    return float(parts[0])


def probe_duration(video: Path) -> float:
    res = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(video)],
        capture_output=True, text=True,
    )
    if res.returncode != 0:
        die(f"ffprobe failed: {res.stderr.strip()}")
    try:
        dur = float(res.stdout.strip())
    except ValueError:
        die(f"ffprobe returned non-numeric duration: {res.stdout.strip()!r}")
    if dur <= 0:
        die(f"video has non-positive duration: {dur}")
    return dur


def pick_h264_encoder(crf: int) -> list[str]:
    enc = subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True).stdout
    if "libx264" in enc:
        return ["-c:v", "libx264", "-crf", str(crf), "-preset", "veryfast"]
    if "libopenh264" in enc:
        return ["-c:v", "libopenh264", "-allow_skip_frames", "1"]
    return ["-c:v", "mpeg4", "-q:v", "6"]


# ── Subcommand: scenes ────────────────────────────────────────────────────

def detect_scene_ts(video: Path, threshold: float, min_gap: float = 3.0) -> list[float]:
    res = subprocess.run(
        ["ffmpeg", "-hide_banner", "-i", str(video), "-vf", f"select='gt(scene,{threshold})',showinfo", "-f", "null", "-"],
        capture_output=True, text=True,
    )
    if res.returncode != 0:
        die(f"ffmpeg scene detect failed: {res.stderr.strip()[-300:]}")
    pts = [float(m.group(1)) for line in res.stderr.splitlines() if (m := re.search(r"pts_time:([0-9.]+)", line))]
    if not pts or pts[0] > 1.0:
        pts.insert(0, 0.0)
    dedup = [pts[0]]
    for t in pts[1:]:
        if t - dedup[-1] >= min_gap:
            dedup.append(t)
    return dedup


def build_scenes(ts: list[float], total: float) -> list[dict]:
    out = []
    for i, start in enumerate(ts):
        end = ts[i + 1] if i + 1 < len(ts) else total
        out.append({
            "scene_id": i + 1,
            "start_seconds": round(start, 2),
            "end_seconds": round(end, 2),
            "midpoint_seconds": round((start + end) / 2, 2),
        })
    return out


def merge_short_scenes(scenes: list[dict], min_interval: float) -> list[dict]:
    if len(scenes) <= 1 or min_interval <= 0:
        return scenes
    merged = [dict(scenes[0])]
    for sc in scenes[1:]:
        if sc["end_seconds"] - sc["start_seconds"] < min_interval:
            merged[-1]["end_seconds"] = sc["end_seconds"]
            merged[-1]["midpoint_seconds"] = round((merged[-1]["start_seconds"] + merged[-1]["end_seconds"]) / 2, 2)
        else:
            merged.append(dict(sc))
    for i, sc in enumerate(merged, 1):
        sc["scene_id"] = i
    return merged


def cmd_scenes(args: argparse.Namespace) -> int:
    if args.max_frames <= 0:
        die("--max-frames must be > 0")
    if args.min_interval < 0:
        die("--min-interval must be >= 0")
    if not (0.0 <= args.threshold <= 1.0):
        die("--threshold must be between 0 and 1")
    if not shutil.which("ffmpeg") or not shutil.which("ffprobe"):
        die("ffmpeg and ffprobe are required on PATH")
    video = Path(args.video)
    if not video.is_file():
        die(f"video not found: {args.video}")
    out_dir = Path(args.out).resolve()
    kf_dir = out_dir / "keyframes"
    kf_dir.mkdir(parents=True, exist_ok=True)
    dur = probe_duration(video)
    n_max = min(args.max_frames, max(60, int(dur / 180)))
    n_min = min(max(12, int(dur / 300)), n_max)

    thresh = args.threshold
    best: list[dict] = []
    used_thresh: float | None = thresh
    for attempt in range(4):
        sc = build_scenes(detect_scene_ts(video, thresh), dur)
        durs = [s["end_seconds"] - s["start_seconds"] for s in sc] or [dur]
        ok = n_min <= len(sc) <= n_max and max(durs) < dur / 2 and statistics.median(durs) < dur / 8
        if not best or max(durs) < max(s["end_seconds"] - s["start_seconds"] for s in best):
            best, used_thresh = sc, thresh
        if ok:
            best, used_thresh = sc, thresh
            break
        if attempt < 3:
            if len(sc) > n_max and thresh + 0.05 <= 0.60:
                thresh = round(thresh + 0.05, 2)
            elif len(sc) < n_min and thresh - 0.05 >= 0.05:
                thresh = round(thresh - 0.05, 2)
            else:
                break

    if len(best) < min(6, n_max) or (n_max > 1 and max(s["end_seconds"] - s["start_seconds"] for s in best) > dur / 2):
        n = min(args.max_frames, max(12, int(dur / 300)))
        step = dur / n
        best = build_scenes([round(i * step, 1) for i in range(n)], dur)
        used_thresh = None

    best = merge_short_scenes(best, args.min_interval)[: args.max_frames]
    ext = args.format
    for s in best:
        s["start_time"] = hms(s["start_seconds"])
        s["end_time"] = hms(s["end_seconds"])
        s["keyframe"] = str((kf_dir / f"frame_{s['scene_id']:03d}.{ext}").resolve())

    manifest = {
        "video": str(video.resolve()),
        "duration_seconds": round(dur, 2),
        "threshold_initial": args.threshold,
        "threshold_used": used_thresh,
        "min_interval": args.min_interval,
        "scenes": best,
    }
    scenes_json = out_dir / "scenes.json"
    scenes_json.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    def extract_one(s: dict) -> int:
        cmd = ["ffmpeg", "-y", "-v", "error", "-ss", str(s["midpoint_seconds"]), "-i", str(video), "-frames:v", "1"]
        if ext == "jpg":
            cmd += ["-q:v", "2"]
        cmd.append(s["keyframe"])
        subprocess.run(cmd, check=True, capture_output=True)
        kf = Path(s["keyframe"])
        if not kf.is_file() or kf.stat().st_size <= 0:
            raise RuntimeError(f"empty keyframe output: {kf}")
        return s["scene_id"]

    failed = 0
    with ThreadPoolExecutor(max_workers=4) as ex:
        for fut in as_completed(ex.submit(extract_one, s) for s in best):
            try:
                fut.result()
            except (subprocess.CalledProcessError, RuntimeError, OSError):
                failed += 1
    print(f"Wrote {scenes_json} ({len(best)} scenes, {failed} keyframe failures)", file=sys.stderr)
    if best and failed == len(best):
        print("Error: all keyframe extractions failed", file=sys.stderr)
        return 1
    return 0


# ── Subcommand: fuse ──────────────────────────────────────────────────────

def parse_transcript(path: Path) -> list[dict]:
    raw = path.read_text(encoding="utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
    if path.suffix.lower() == ".json":
        data = json.loads(raw)
        items = data.get("transcription") or data.get("segments") if isinstance(data, dict) else data
        cues = []
        for it in items or []:
            if "offsets" in it:
                s, e = it["offsets"]["from"] / 1000.0, it["offsets"]["to"] / 1000.0
            elif "timestamps" in it:
                s, e = ts_to_sec(it["timestamps"]["from"]), ts_to_sec(it["timestamps"]["to"])
            else:
                s, e = float(it.get("start", 0.0)), float(it.get("end", 0.0))
            txt = str(it.get("text", "")).strip()
            if txt:
                cues.append({"s": round(s, 3), "e": round(e, 3), "t": txt})
        return cues

    pat = re.compile(
        r"(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)\s*-->\s*(\d{1,2}:\d{2}(?::\d{2})?[,.]\d+)[^\n]*\n(.*?)(?=\n\n|\Z)",
        re.DOTALL,
    )
    cues = []
    for m in pat.finditer(raw):
        txt = " ".join(line.strip() for line in m.group(3).splitlines() if line.strip())
        if txt:
            cues.append({"s": round(ts_to_sec(m.group(1)), 3), "e": round(ts_to_sec(m.group(2)), 3), "t": txt})
    return cues


def slice_transcript(cues: list[dict], t0: float, t1: float) -> str:
    lines = []
    for c in cues:
        if c["e"] > t0 and c["s"] < t1:
            sec = int(max(0, c["s"]))
            tag = hms(sec) if sec >= 3600 else f"{sec // 60:02d}:{sec % 60:02d}"
            lines.append(f"[{tag}] {c['t']}")
    return "\n".join(lines)


def pick_best_scene(t0: float, t1: float, scenes: list[dict]) -> dict | None:
    best, best_ov = None, 0.0
    for sc in scenes:
        ov = max(0.0, min(t1, sc["end_seconds"]) - max(t0, sc["start_seconds"]))
        if ov > best_ov:
            best_ov, best = ov, sc
    return best


def refine_keyframe(video: Path, t0: float, t1: float, dest: Path, min_bytes: int) -> Path | None:
    if t1 <= t0:
        return None
    with tempfile.TemporaryDirectory(prefix="occams-fuse-") as td:
        cands = []
        for idx, frac in enumerate((0.25, 0.50, 0.75)):
            t = round(t0 + (t1 - t0) * frac, 2)
            cand = Path(td) / f"c{idx}.jpg"
            res = subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-ss", str(t), "-i", str(video), "-frames:v", "1", "-q:v", "2", str(cand)],
                capture_output=True,
            )
            if res.returncode == 0 and cand.exists() and cand.stat().st_size > 0:
                cands.append(cand)
        if not cands:
            return None
        best = max(cands, key=lambda p: p.stat().st_size)
        if best.stat().st_size < max(1, min_bytes):
            return None
        dest_res = dest.resolve()
        dest_res.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(best, dest_res)
        return dest_res


def cmd_fuse(args: argparse.Namespace) -> int:
    transcript_path = Path(args.transcript)
    scenes_path = Path(args.scenes)
    segments_path = Path(args.segments)
    for label, p in (("transcript", transcript_path), ("scenes", scenes_path), ("segments", segments_path)):
        if not p.is_file():
            die(f"{label} file not found: {p}")
    cues = parse_transcript(transcript_path)
    sc_data = json.loads(scenes_path.read_text(encoding="utf-8"))
    seg_data = json.loads(segments_path.read_text(encoding="utf-8"))
    sections = seg_data if isinstance(seg_data, list) else (seg_data.get("sections") or seg_data.get("segments") or [])
    scenes = sc_data.get("scenes", [])
    video_str = sc_data.get("video", "")
    video_path = Path(video_str) if video_str else None
    can_refine = bool(video_path and video_path.is_file() and not args.no_refine and shutil.which("ffmpeg"))
    dur = float(sc_data.get("duration_seconds") or 0.0)

    out_path = Path(args.out).resolve()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    kf_dir = out_path.parent / "keyframes"
    scene_uses: dict[int, int] = {}
    segments = []

    for idx, sec in enumerate(sections, 1):
        sid = int(sec.get("section_id") or sec.get("segment_id") or idx)
        t0, t1 = float(sec["start_seconds"]), float(sec["end_seconds"])
        if t1 <= t0:
            die(f"segment {sid} has invalid time range: start_seconds ({t0}) >= end_seconds ({t1})")
        ms = pick_best_scene(t0, t1, scenes)
        keyframe: str | None = None
        if ms is not None:
            scid = int(ms["scene_id"])
            cnt = scene_uses.get(scid, 0)
            scene_uses[scid] = cnt + 1
            if can_refine and video_path is not None:
                ov0, ov1 = max(t0, ms["start_seconds"]), min(t1, ms["end_seconds"])
                suffix = chr(ord("a") + cnt) if cnt < 26 else f"_{cnt + 1}"
                chosen = refine_keyframe(
                    video_path, ov0, ov1, (kf_dir / f"frame_{scid:03d}{suffix}.jpg").resolve(), args.min_visual_bytes
                )
                keyframe = str(chosen.resolve()) if chosen else None
            else:
                raw_kf = ms.get("keyframe")
                if raw_kf:
                    kf_p = Path(raw_kf)
                    keyframe = str(kf_p.resolve() if kf_p.is_absolute() else (scenes_path.parent / kf_p).resolve())
                else:
                    keyframe = None
            win0 = max(0.0, t0 - args.pad_back)
            win1 = min(dur, t1 + args.pad_forward) if dur > 0 else t1 + args.pad_forward
        else:
            win0, win1 = t0, t1

        segments.append({
            "segment_id": sid,
            "section": {**sec, "start_time": hms(t0), "end_time": hms(t1)},
            "scene": ms,
            "keyframe": keyframe,
            "has_visual": bool(ms is not None and keyframe),
            "transcript_excerpt": slice_transcript(cues, win0, win1),
        })

    result = {
        "video": video_str,
        "duration_seconds": dur,
        "total_segments": len(segments),
        "lecture": seg_data.get("lecture", {}) if isinstance(seg_data, dict) else {},
        "global_tags": seg_data.get("global_tags", []) if isinstance(seg_data, dict) else [],
        "segments": segments,
    }
    out_path.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Fused {len(segments)} segments -> {out_path}", file=sys.stderr)
    return 0


# ── Subcommand: clips ─────────────────────────────────────────────────────

def extract_bounded_clip(video: Path, start: float, end: float, out: Path, max_mb: float, vcodec: list[str]) -> tuple[str, Path | None]:
    if start < 0 or end <= start or max_mb <= 0:
        return "error", None
    out = out.resolve()
    max_bytes = max_mb * 1024 * 1024
    r1 = subprocess.run(
        ["ffmpeg", "-y", "-v", "error", "-ss", str(start), "-to", str(end), "-i", str(video), "-c", "copy", str(out)],
        capture_output=True,
    )
    if r1.returncode == 0 and out.exists() and 0 < out.stat().st_size <= max_bytes:
        return "ok", out

    last_ok = False
    for height, fps in ((720, 0.75), (640, 0.5), (480, 0.3)):
        out.unlink(missing_ok=True)
        cmd = [
            "ffmpeg", "-y", "-v", "error", "-ss", str(start), "-to", str(end), "-i", str(video),
            "-vf", f"fps={fps},scale=-2:'min({height},ih)'", *vcodec,
            "-c:a", "aac", "-ac", "1", "-b:a", "48k", str(out),
        ]
        res = subprocess.run(cmd, capture_output=True)
        last_ok = res.returncode == 0
        if last_ok and out.exists() and 0 < out.stat().st_size <= max_bytes:
            return "re_encoded", out
    if last_ok and out.exists() and out.stat().st_size > max_bytes:
        return "oversize", out
    out.unlink(missing_ok=True)
    return "error", None


def cmd_clips(args: argparse.Namespace) -> int:
    if args.max_mb <= 0:
        die("--max-mb must be > 0")
    if not shutil.which("ffmpeg"):
        die("ffmpeg is required on PATH")
    video = Path(args.video)
    seg_path = Path(args.segments)
    if not video.is_file():
        die(f"video not found: {args.video}")
    if not seg_path.is_file():
        die(f"segments file not found: {args.segments}")
    data = json.loads(seg_path.read_text(encoding="utf-8"))
    segments = data.get("segments") or []
    out_dir = Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    vcodec = pick_h264_encoder(args.crf)
    digits = 3 if len(segments) >= 100 else 2

    def work(seg: dict) -> dict:
        sid = seg["segment_id"]
        if not seg.get("has_visual", True):
            seg["clip_path"], seg["clip_status"] = None, "no_visual"
            return seg
        sec = seg.get("section", {})
        t0, t1 = sec.get("start_seconds"), sec.get("end_seconds")
        if t0 is None or t1 is None:
            seg["clip_path"], seg["clip_status"] = None, "error"
            return seg
        try:
            start, end = float(t0), float(t1)
        except (TypeError, ValueError):
            seg["clip_path"], seg["clip_status"] = None, "error"
            return seg
        if start < 0 or end <= start:
            seg["clip_path"], seg["clip_status"] = None, "error"
            return seg
        status, clip = extract_bounded_clip(video, start, end, out_dir / f"section_{sid:0{digits}d}.mp4", args.max_mb, vcodec)
        seg["clip_path"] = str(clip.resolve()) if clip else None
        seg["clip_status"] = status
        return seg

    with ThreadPoolExecutor(max_workers=min(4, max(1, len(segments)))) as ex:
        updated = [fut.result() for fut in as_completed(ex.submit(work, s) for s in segments)]
    data["segments"] = sorted(updated, key=lambda s: s["segment_id"])
    seg_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"Updated {seg_path} with {len(updated)} clip entries", file=sys.stderr)
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Lecture media pipeline: scenes, fuse, clips")
    sub = p.add_subparsers(dest="cmd", required=True)

    ps = sub.add_parser("scenes", help="Detect scene changes and extract keyframes")
    ps.add_argument("video", help="Path to source video")
    ps.add_argument("--out", required=True, help="Output directory (writes scenes.json + keyframes/)")
    ps.add_argument("--threshold", type=float, default=0.3, help="Scene sensitivity threshold (default: 0.3)")
    ps.add_argument("--min-interval", type=float, default=5.0, help="Merge scenes shorter than N seconds (default: 5)")
    ps.add_argument("--max-frames", type=int, default=120, help="Maximum keyframes to keep (default: 120)")
    ps.add_argument("--format", choices=("jpg", "png"), default="jpg", help="Keyframe image format (default: jpg)")
    ps.set_defaults(func=cmd_scenes)

    pf = sub.add_parser("fuse", help="Fuse transcript (SRT/VTT/JSON), scenes.json, and segments.json")
    pf.add_argument("--transcript", required=True, help="Transcript path (.srt, .vtt, or .json)")
    pf.add_argument("--scenes", required=True, help="Path to scenes.json")
    pf.add_argument("--segments", required=True, help="Path to semantic segments JSON")
    pf.add_argument("--out", required=True, help="Output path for fused JSON")
    pf.add_argument("--pad-back", type=float, default=15.0, help="Seconds to pad transcript backward (default: 15)")
    pf.add_argument("--pad-forward", type=float, default=5.0, help="Seconds to pad transcript forward (default: 5)")
    pf.add_argument("--min-visual-bytes", type=int, default=40000, help="Minimum JPEG size to treat as non-blank")
    pf.add_argument("--no-refine", action="store_true", help="Use scene midpoint keyframes without ffmpeg refinement")
    pf.set_defaults(func=cmd_fuse)

    pc = sub.add_parser("clips", help="Extract size-bounded per-segment MP4 clips")
    pc.add_argument("video", help="Path to source video")
    pc.add_argument("--segments", required=True, help="Path to fused.json (updated in place)")
    pc.add_argument("--out", required=True, help="Output directory for MP4 clips")
    pc.add_argument("--max-mb", type=float, default=18.0, help="Maximum clip size in MB (default: 18)")
    pc.add_argument("--crf", type=int, default=28, help="H.264 CRF when re-encoding with libx264 (default: 28)")
    pc.set_defaults(func=cmd_clips)
    return p


def main() -> int:
    args = build_parser().parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
