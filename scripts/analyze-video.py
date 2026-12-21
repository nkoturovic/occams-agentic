#!/usr/bin/env python3
"""Analyze a video via OpenRouter or any OpenAI-compatible multimodal endpoint (stdlib-only)."""

from __future__ import annotations

import argparse, base64, json, os, shutil, subprocess, sys, tempfile, urllib.error, urllib.parse, urllib.request
from pathlib import Path

DEFAULT_BASE = "https://openrouter.ai/api/v1"
DEFAULT_MODEL = "~google/gemini-flash-latest"
CLOUD_FALLBACK_KEYS = {"openrouter.ai": "OPENROUTER_API_KEY", "api.openai.com": "OPENAI_API_KEY"}
LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}
MIME_MAP = {
    ".mp4": "mp4", ".mpeg": "mpeg", ".mov": "mov", ".avi": "avi", ".flv": "x-flv",
    ".mpg": "mpg", ".webm": "webm", ".wmv": "wmv", ".mkv": "x-matroska", ".3gpp": "3gpp", ".3gp": "3gpp",
}


def fmt_ts(sec: float) -> str:
    s = max(0, int(sec))
    return f"{s // 3600:02d}:{(s % 3600) // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60:02d}:{s % 60:02d}"


def pick_h264_encoder() -> list[str]:
    enc = subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True).stdout
    if "libx264" in enc: return ["-c:v", "libx264", "-crf", "28", "-preset", "veryfast"]
    if "libopenh264" in enc: return ["-c:v", "libopenh264", "-allow_skip_frames", "1"]
    return ["-c:v", "mpeg4", "-q:v", "6"]


def compress_video(video: Path, tmpdir: Path, max_mb: float) -> Path:
    if not shutil.which("ffmpeg"): sys.exit("Error: ffmpeg not found on PATH (required for --compress)")
    vcodec, out, last_err, last_size = pick_h264_encoder(), tmpdir / "compressed.mp4", "", None
    for height, fps in ((720, 1.0), (640, 0.5), (480, 0.3)):
        out.unlink(missing_ok=True)
        res = subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-i", str(video), "-vf", f"fps={fps},scale=-2:'min({height},trunc(ih/2)*2)'",
             *vcodec, "-c:a", "aac", "-ac", "1", "-b:a", "48k", str(out)],
            capture_output=True, text=True,
        )
        if res.returncode == 0 and out.is_file() and out.stat().st_size > 0:
            if (size := out.stat().st_size) <= max_mb * 1048576: return out
            last_size = size
        else:
            last_err = (res.stderr or res.stdout or f"exit status {res.returncode}").strip()
    if last_size is not None:
        sys.exit(f"Error: compressed video still exceeds --max-mb {max_mb:g} MB ({last_size / 1048576:.1f} MB); use --keyframes instead.")
    sys.exit(f"Error: ffmpeg failed to compress video{f': {last_err[:300]}' if last_err else ''}")


def extract_keyframes(video: Path, tmpdir: Path, count: int) -> list[tuple[Path, float]]:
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
    if dur <= 0: sys.exit("Error: video has non-positive duration")
    frames: list[tuple[Path, float]] = []
    for i in range(count):
        ts = dur * (2 * i + 1) / (2 * count)
        frame = tmpdir / f"frame_{i + 1:03d}.jpg"
        res = subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-ss", f"{ts:.3f}", "-i", str(video),
             "-vf", "scale=-2:'min(1080,ih)'", "-frames:v", "1", "-q:v", "2", str(frame)],
            capture_output=True, text=True,
        )
        if res.returncode == 0 and frame.is_file() and frame.stat().st_size > 0:
            frames.append((frame, ts))
    if not frames: sys.exit("Error: failed to extract any keyframes from video")
    return frames


def endpoint_hostname(endpoint: str) -> str:
    return (urllib.parse.urlparse(endpoint).hostname or "").lower()


def resolve_endpoint() -> tuple[str, str]:
    base = (os.environ.get("VIDEO_API_BASE") or DEFAULT_BASE).rstrip("/")
    endpoint = base if base.endswith("/chat/completions") else f"{base}/chat/completions"
    parsed = urllib.parse.urlparse(endpoint)
    host = (parsed.hostname or "").lower()
    if parsed.scheme not in ("http", "https") or not host:
        sys.exit(f"Error: invalid VIDEO_API_BASE URL: {base}")
    is_loopback = host in LOOPBACK_HOSTS
    fallback_env = CLOUD_FALLBACK_KEYS.get(host) if parsed.scheme == "https" else None
    api_key = os.environ.get("VIDEO_API_KEY") or (os.environ.get(fallback_env) or "" if fallback_env else "")
    if not api_key and not is_loopback:
        if fallback_env: sys.exit(f"Error: set VIDEO_API_KEY or {fallback_env} in the environment.")
        sys.exit(f"Error: set VIDEO_API_KEY in the environment for custom endpoint {parsed.scheme}://{host}.")
    return endpoint, api_key


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def call_api(endpoint: str, api_key: str, model: str, parts: list[dict], timeout: int) -> str:
    payload = json.dumps({"model": model, "messages": [{"role": "user", "content": parts}]}).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if api_key: headers["Authorization"] = f"Bearer {api_key}"
    if endpoint_hostname(endpoint) == "openrouter.ai":
        headers["X-Title"] = "occams-agentic video analysis"
    req = urllib.request.Request(endpoint, data=payload, headers=headers)
    with urllib.request.build_opener(_NoRedirect()).open(req, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, dict): raise ValueError("API response is not a JSON object")
    if data.get("error"):
        err = data["error"]
        raise RuntimeError(f"API error: {err.get('message') if isinstance(err, dict) else err}")
    choices = data.get("choices") or []
    msg = (choices[0].get("message") or {}) if isinstance(choices, list) and choices and isinstance(choices[0], dict) else {}
    content = msg.get("content") if isinstance(msg, dict) else None
    if not content:
        if isinstance(msg, dict) and msg.get("reasoning_content"):
            raise RuntimeError("API returned reasoning_content with empty content")
        raise RuntimeError("API response missing message content")
    return content if isinstance(content, str) else json.dumps(content, ensure_ascii=False)


def data_uri(path: Path, mime: str) -> str:
    return f"data:{mime};base64,{base64.b64encode(path.read_bytes()).decode('ascii')}"


def build_parser() -> argparse.ArgumentParser:
    epilog = (
        "Environment:\n"
        "  OPENROUTER_API_KEY, OPENAI_API_KEY  Ambient keys for https://openrouter.ai and https://api.openai.com\n"
        "  VIDEO_API_BASE, VIDEO_API_KEY       Custom OpenAI-compatible base URL (loopback keyless) and explicit key\n"
        f"  VIDEO_MODEL                         Default model override (default: {DEFAULT_MODEL})"
    )
    p = argparse.ArgumentParser(description="Analyze a video via OpenRouter or OpenAI-compatible multimodal API",
                                epilog=epilog, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("video", help="Path to video file")
    p.add_argument("prompt_pos", nargs="?", default=None, help="Optional positional prompt")
    p.add_argument("-p", "--prompt", default=None, help="Analysis prompt (overrides positional prompt)")
    p.add_argument("-m", "--model", default=os.environ.get("VIDEO_MODEL") or DEFAULT_MODEL, help="Model ID")
    p.add_argument("--max-mb", type=float, default=20.0, help="Max inline video size in MB (default: 20)")
    p.add_argument("--compress", action="store_true", help="Auto-downscale via ffmpeg if video exceeds --max-mb")
    p.add_argument("--keyframes", type=int, default=0, help="Extract N evenly spaced 1080p-capped JPEG keyframes instead of sending video")
    p.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON result to stdout")
    p.add_argument("--timeout", type=int, default=180, help="HTTP timeout in seconds (default: 180)")
    return p


def main() -> int:
    args = build_parser().parse_args()
    video = Path(args.video)
    if not video.is_file(): sys.exit(f"Error: file not found: {args.video}")
    if args.max_mb <= 0: sys.exit("Error: --max-mb must be positive")
    if args.keyframes < 0: sys.exit("Error: --keyframes must be >= 0")

    prompt = args.prompt or args.prompt_pos or "Describe this video in detail."
    endpoint, api_key = resolve_endpoint()

    with tempfile.TemporaryDirectory(prefix="occams-video-") as td:
        tmpdir = Path(td)
        if args.keyframes > 0:
            frames = extract_keyframes(video, tmpdir, args.keyframes)
            parts: list[dict] = [{"type": "image_url", "image_url": {"url": data_uri(f, "image/jpeg")}} for f, _ in frames]
            ts_line = ", ".join(f"{i}={fmt_ts(ts)}" for i, (_, ts) in enumerate(frames, 1))
            parts.append({"type": "text", "text": f"Keyframes extracted at: {ts_line}\n\n{prompt}"})
            mode = "keyframes"
            print(f"Analyzing {len(frames)} keyframes from {video.name} with {args.model}...", file=sys.stderr)
        else:
            target, size_mb = video, video.stat().st_size / 1048576
            if size_mb > args.max_mb:
                if not args.compress:
                    sys.exit(f"Error: video is {size_mb:.1f} MB (limit {args.max_mb:g} MB). Re-run with --compress or --keyframes N.")
                print(f"Compressing {video.name} ({size_mb:.1f} MB > {args.max_mb:g} MB)...", file=sys.stderr)
                target = compress_video(video, tmpdir, args.max_mb)
                size_mb = target.stat().st_size / 1048576
            mime = f"video/{MIME_MAP.get(target.suffix.lower(), 'mp4')}"
            parts = [{"type": "video_url", "video_url": {"url": data_uri(target, mime)}}, {"type": "text", "text": prompt}]
            mode = "video"
            print(f"Analyzing {video.name} ({size_mb:.1f} MB) with {args.model}...", file=sys.stderr)
        try:
            content = call_api(endpoint, api_key, args.model, parts, args.timeout)
        except urllib.error.HTTPError as e:
            body = e.read(4096).decode("utf-8", errors="replace")[:400]
            hint = " Hint: endpoint may be image-only; retry with --keyframes 8." if mode == "video" and e.code in (400, 422) else ""
            sys.exit(f"API HTTP error ({e.code}): {body}{hint}")
        except (urllib.error.URLError, TimeoutError, OSError, RuntimeError, ValueError) as e:
            sys.exit(f"Error: {e}")

    out = json.dumps({"model": args.model, "mode": mode, "file": str(video), "content": content}, indent=2, ensure_ascii=False)
    print(out if args.as_json else content)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
