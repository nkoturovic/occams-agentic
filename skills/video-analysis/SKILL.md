---
name: video-analysis
description: >
  Analyze visual content in video files — describe scenes, extract slide text or code
  from screen recordings, identify UI elements and timing, or summarize visual lectures.
  Use when the user has a video file (mp4, mov, webm, mkv, etc.) and wants to understand
  what happens visually, even if they do not say "analyze." Do not use for audio-only
  transcription or speech-to-text — use audio-analysis instead.
compatibility: >
  Prefer native harness/model video reading. Fallbacks use ffmpeg, lecture-media.py,
  or analyze-video.py with OPENROUTER_API_KEY or VIDEO_API_KEY + VIDEO_API_BASE.
---

# Video Analysis

## 1. Native-First (Preferred)

If your active harness and model natively read video files, read the video directly. Native reading requires no extra API keys, preserves audio-visual alignment, and avoids re-encoding.

Fall back to the tools below only when:
- Your harness/model does not support direct video input.
- The video exceeds your harness's native file size limit.
- You need repeatable batch analysis over many clips.

## 2. Multimodal API Fallback (`analyze-video.py`)

Uses OpenRouter (`OPENROUTER_API_KEY`) or any OpenAI-compatible multimodal endpoint (`VIDEO_API_BASE` + `VIDEO_API_KEY`). Default model is configurable via `--model` or `VIDEO_MODEL` (`google/gemini-2.5-flash`).

```bash
# Direct inline video analysis (<= 20 MB)
python3 ~/.agents/scripts/analyze-video.py clip.mp4 \
  --prompt "Describe all visible slides, formulas (LaTeX), code, and UI actions."

# Auto-compress oversized video before sending
python3 ~/.agents/scripts/analyze-video.py talk.mp4 --compress --max-mb 18 \
  --prompt "Summarize key visual transitions with approximate timestamps."

# Image-only vision models: extract N evenly spaced PNG keyframes automatically
python3 ~/.agents/scripts/analyze-video.py demo.mp4 --keyframes 8 \
  --model openai/gpt-4o --json \
  --prompt "List every UI screen and error message shown."
```

## 3. Local Keyframe Fallback (No External API)

For text+image models with native image reading, extract scene-change keyframes locally and read the resulting images directly:

```bash
python3 ~/.agents/scripts/lecture-media.py scenes recording.mp4 --out /tmp/video-scenes
# Inspect /tmp/video-scenes/scenes.json and read /tmp/video-scenes/keyframes/frame_*.jpg
```

## 4. Long Videos (> 20 MB)

Combine local transcription (`audio-analysis` → `~/.agents/scripts/transcribe`) with keyframe extraction (`lecture-media.py scenes`) or bounded clips (`lecture-media.py clips`). For full structured study notes from recorded lectures or talks, switch to the `lecture-notes` skill.
