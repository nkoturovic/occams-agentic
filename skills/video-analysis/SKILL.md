---
name: video-analysis
description: >
  Analyze visual content in video files — describe scenes, extract slide text or code
  from screen recordings, identify UI elements and timing, or inspect short recordings.
  Use when the user has a video file (mp4, mov, webm, mkv, etc.) and wants to understand
  what happens visually, even if they do not say "analyze." Do not use for audio-only
  transcription or speech-to-text (use audio-analysis) or full structured notes from
  recordings (use take-notes).
compatibility: >
  Prefer native harness/model video reading. Fallbacks use ffmpeg, media-notes.py,
  or analyze-video.py with OPENROUTER_API_KEY, VIDEO_API_KEY + VIDEO_API_BASE, or
  keyless loopback VIDEO_API_BASE.
---

# Video Analysis

## 1. Native-First (Preferred)

Read the video directly when your active harness and model support native video input — no extra API keys, full audio-visual alignment, zero re-encoding. Use a fallback below only if native video input is unsupported, the file exceeds native limits, or you need repeatable batch runs.

## 2. Multimodal API Fallback (`analyze-video.py`)

Calls OpenRouter (`OPENROUTER_API_KEY`) or any OpenAI-compatible multimodal endpoint (`VIDEO_API_BASE` + `VIDEO_API_KEY`; loopback `127.0.0.1` / `localhost` / `::1` endpoints run keyless without leaking ambient cloud keys). Default model: `VIDEO_MODEL` or `~google/gemini-flash-latest` (OpenRouter floating alias, e.g. `google/gemini-helium`; ultra-budget native audio+video option: `meta/muse-ember-1.1`).

```bash
# Direct inline video (<= 20 MB)
python3 ~/.agents/scripts/analyze-video.py clip.mp4 \
  --prompt "Describe all visible slides, formulas (LaTeX), code, and UI actions."

# Auto-compress oversized video before sending
python3 ~/.agents/scripts/analyze-video.py talk.mp4 --compress --max-mb 18 \
  --prompt "Summarize key visual transitions with approximate timestamps."

# Image-only vision models / local loopback endpoints: N 1080p-capped JPEG keyframes (with timestamps)
python3 ~/.agents/scripts/analyze-video.py demo.mp4 --keyframes 8 \
  --json --prompt "List every UI screen and error shown."
```

## 3. Local Keyframe Fallback (No External API)

For models with native image reading, extract scene-change keyframes locally and inspect them directly:

```bash
python3 ~/.agents/scripts/media-notes.py scenes recording.mp4 --out /tmp/video-scenes
# Inspect /tmp/video-scenes/scenes.json and /tmp/video-scenes/keyframes/frame_*.jpg
```

## 4. Long Videos (> 20 MB)

Combine local transcription (`~/.agents/scripts/transcribe`) with `media-notes.py scenes` or bounded `media-notes.py clips`. For structured notes from lectures, talks, tutorials, meetings, or podcasts, use the `take-notes` skill.
