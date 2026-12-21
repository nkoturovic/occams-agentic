#!/usr/bin/env python3
"""Analyze a video file via OpenRouter or any OpenAI-compatible multimodal endpoint.

Stdlib-only Python 3. Supports direct video upload (<= --max-mb), automatic ffmpeg
compression (--compress), or evenly spaced PNG keyframe extraction (--keyframes N)
for image-only vision models.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

DEFAULT_BASE = "https://openrouter.ai/api/v1"
DEFAULT_MODEL = "google/gemini-2.5-flash"
CLOUD_FALLBACK_KEYS = {
    "openrouter.ai": "OPENROUTER_API_KEY",
    "api.openai.com": "OPENAI_API_KEY",
}

MIME_MAP = {
    ".mp4": "mp4", ".mpeg": "mpeg", ".mov": "mov", ".avi": "avi",
    ".flv": "x-flv", ".mpg": "mpg", ".webm": "webm", ".wmv": "wmv",
    ".mkv": "x-matroska", ".3gpp": "3gpp", ".3gp": "3gpp",
}


def pick_h264_encoder() -> list[str]:
    proc = subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True)
    enc = proc.stdout
    if "libx264" in enc:
        return ["-c:v", "libx264", "-crf", "28", "-preset", "veryfast"]
    if "libopenh264" in enc:
        return ["-c:v", "libopenh264", "-allow_skip_frames", "1"]
    return ["-c:v", "mpeg4", "-q:v", "6"]


def compress_video(video: Path, tmpdir: Path, max_mb: float) -> Path:
    if not shutil.which("ffmpeg"):
        sys.exit("Error: ffmpeg not found on PATH (required for --compress)")
    vcodec = pick_h264_encoder()
    out = tmpdir / "compressed.mp4"
    last_err = ""
    last_valid_size: int | None = None
    for height, fps in ((720, 1.0), (640, 0.5), (480, 0.3)):
        out.unlink(missing_ok=True)
        cmd = [
            "ffmpeg", "-y", "-v", "error", "-i", str(video),
            "-vf", f"fps={fps},scale=-2:'min({height},ih)'",
            *vcodec, "-c:a", "aac", "-ac", "1", "-b:a", "48k", str(out),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode == 0 and out.exists() and out.stat().st_size > 0:
            size = out.stat().st_size
            if size <= max_mb * 1024 * 1024:
                return out
            last_valid_size = size
        else:
            last_err = (res.stderr or res.stdout or f"exit status {res.returncode}").strip()
    if last_valid_size is not None:
        size_mb = last_valid_size / 1024 / 1024
        sys.exit(f"Error: compressed video still exceeds --max-mb {max_mb:g} MB ({size_mb:.1f} MB); use --keyframes instead.")
    detail = f": {last_err[:300]}" if last_err else ""
    sys.exit(f"Error: ffmpeg failed to compress video{detail}")


def extract_keyframes(video: Path, tmpdir: Path, count: int) -> list[Path]:
    if not shutil.which("ffmpeg") or not shutil.which("ffprobe"):
        sys.exit("Error: ffmpeg and ffprobe are required for --keyframes")
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(video)],
        capture_output=True, text=True,
    )
    try:
        dur = float(probe.stdout.strip())
    except ValueError:
        sys.exit(f"Error: could not determine video duration via ffprobe: {probe.stderr.strip()}")
    if dur <= 0:
        sys.exit("Error: video has non-positive duration")
    frames: list[Path] = []
    for i in range(count):
        ts = dur * (2 * i + 1) / (2 * count)
        frame = tmpdir / f"frame_{i + 1:03d}.png"
        res = subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-ss", f"{ts:.3f}", "-i", str(video), "-frames:v", "1", str(frame)],
            capture_output=True, text=True,
        )
        if res.returncode == 0 and frame.exists() and frame.stat().st_size > 0:
            frames.append(frame)
    if not frames:
        sys.exit("Error: failed to extract any keyframes from video")
    return frames


def endpoint_hostname(endpoint: str) -> str:
    return (urllib.parse.urlparse(endpoint).hostname or "").lower()


def resolve_endpoint() -> tuple[str, str]:
    base = (os.environ.get("VIDEO_API_BASE") or DEFAULT_BASE).rstrip("/")
    endpoint = base if base.endswith("/chat/completions") else f"{base}/chat/completions"
    parsed = urllib.parse.urlparse(endpoint)
    hostname = (parsed.hostname or "").lower()
    if parsed.scheme not in ("http", "https") or not hostname:
        sys.exit(f"Error: invalid VIDEO_API_BASE URL: {base}")

    fallback_env = CLOUD_FALLBACK_KEYS.get(hostname) if parsed.scheme == "https" else None
    api_key = os.environ.get("VIDEO_API_KEY") or (os.environ.get(fallback_env) or "" if fallback_env else "")

    if not api_key:
        if fallback_env:
            sys.exit(f"Error: set VIDEO_API_KEY or {fallback_env} in the environment.")
        sys.exit(f"Error: set VIDEO_API_KEY in the environment for custom endpoint {parsed.scheme}://{hostname}.")
    return endpoint, api_key


def call_api(endpoint: str, api_key: str, model: str, parts: list[dict], timeout: int) -> str:
    payload = json.dumps({"model": model, "messages": [{"role": "user", "content": parts}]}).encode("utf-8")
    headers = {"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"}
    if endpoint_hostname(endpoint) == "openrouter.ai":
        headers["X-Title"] = "occams-agentic video analysis"
    req = urllib.request.Request(endpoint, data=payload, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError("API response is not a JSON object")
    if "error" in data:
        err = data["error"]
        msg = err.get("message") if isinstance(err, dict) else str(err)
        raise RuntimeError(f"API error: {msg}")
    choices = data.get("choices") or []
    msg = (choices[0].get("message") or {}) if isinstance(choices, list) and choices and isinstance(choices[0], dict) else {}
    content = msg.get("content") if isinstance(msg, dict) else None
    if not content:
        raise RuntimeError("API response missing message content")
    return content if isinstance(content, str) else json.dumps(content, ensure_ascii=False)


def build_parser() -> argparse.ArgumentParser:
    epilog = (
        "Environment:\n"
        "  OPENROUTER_API_KEY, OPENAI_API_KEY  Ambient keys for https://openrouter.ai and https://api.openai.com\n"
        "  VIDEO_API_BASE, VIDEO_API_KEY       Custom OpenAI-compatible base URL and explicit API key\n"
        f"  VIDEO_MODEL                         Default model override (default: {DEFAULT_MODEL})"
    )
    p = argparse.ArgumentParser(
        description="Analyze a video via OpenRouter or OpenAI-compatible multimodal API",
        epilog=epilog,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("video", help="Path to video file")
    p.add_argument("prompt_pos", nargs="?", default=None, help="Optional positional prompt")
    p.add_argument("-p", "--prompt", default=None, help="Analysis prompt (overrides positional prompt)")
    p.add_argument("-m", "--model", default=os.environ.get("VIDEO_MODEL") or DEFAULT_MODEL, help="Model ID")
    p.add_argument("--max-mb", type=float, default=20.0, help="Max inline video size in MB (default: 20)")
    p.add_argument("--compress", action="store_true", help="Auto-downscale via ffmpeg if video exceeds --max-mb")
    p.add_argument("--keyframes", type=int, default=0, help="Extract N evenly spaced PNG keyframes instead of sending video")
    p.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON result to stdout")
    p.add_argument("--timeout", type=int, default=180, help="HTTP timeout in seconds (default: 180)")
    return p


def main() -> int:
    args = build_parser().parse_args()
    video = Path(args.video)
    if not video.is_file():
        sys.exit(f"Error: file not found: {args.video}")
    if args.max_mb <= 0:
        sys.exit("Error: --max-mb must be positive")
    if args.keyframes < 0:
        sys.exit("Error: --keyframes must be >= 0")

    prompt = args.prompt or args.prompt_pos or "Describe this video in detail."
    endpoint, api_key = resolve_endpoint()

    with tempfile.TemporaryDirectory(prefix="occams-video-") as td:
        tmpdir = Path(td)
        if args.keyframes > 0:
            frames = extract_keyframes(video, tmpdir, args.keyframes)
            parts: list[dict] = [
                {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{base64.b64encode(f.read_bytes()).decode()}"}}
                for f in frames
            ]
            parts.append({"type": "text", "text": prompt})
            mode = "keyframes"
            print(f"Analyzing {len(frames)} keyframes from {video.name} with {args.model}...", file=sys.stderr)
        else:
            target = video
            size_mb = target.stat().st_size / 1024 / 1024
            if size_mb > args.max_mb:
                if not args.compress:
                    sys.exit(
                        f"Error: video is {size_mb:.1f} MB (limit {args.max_mb:g} MB). "
                        "Re-run with --compress or --keyframes N."
                    )
                print(f"Compressing {video.name} ({size_mb:.1f} MB > {args.max_mb:g} MB)...", file=sys.stderr)
                target = compress_video(video, tmpdir, args.max_mb)
                size_mb = target.stat().st_size / 1024 / 1024
            mime = MIME_MAP.get(target.suffix.lower(), "mp4")
            b64 = base64.b64encode(target.read_bytes()).decode("ascii")
            parts = [
                {"type": "video_url", "video_url": {"url": f"data:video/{mime};base64,{b64}"}},
                {"type": "text", "text": prompt},
            ]
            mode = "video"
            print(f"Analyzing {video.name} ({size_mb:.1f} MB) with {args.model}...", file=sys.stderr)

        try:
            content = call_api(endpoint, api_key, args.model, parts, args.timeout)
        except urllib.error.HTTPError as e:
            body = e.read().decode("utf-8", errors="replace")[:400]
            sys.exit(f"API HTTP error ({e.code}): {body}")
        except (urllib.error.URLError, TimeoutError, OSError, RuntimeError, ValueError) as e:
            sys.exit(f"Error: {e}")

    if args.as_json:
        print(json.dumps({"model": args.model, "mode": mode, "file": str(video), "content": content}, indent=2, ensure_ascii=False))
    else:
        print(content)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
