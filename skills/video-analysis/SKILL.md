---
name: video-analysis
description: >
  Understand what is visible in a video: scenes, slides, on-screen text and code, UI flows,
  errors, and when things happen. Use when the user has a video or screen recording (mp4,
  mov, webm, mkv, ...) and asks what it shows, wants on-screen content extracted, needs to
  find when something appears, or wants a bug diagnosed from a recording, even if they do
  not say "analyze." Do not use for speech-to-text alone (use audio-analysis) or for a
  structured notes document or write-up of a recording (use take-notes).
compatibility: >
  Requires python3 3.9+ and ffmpeg/ffprobe. Video or frames are read natively when the model
  supports it; text-only models need an OpenAI-compatible multimodal API (OPENROUTER_API_KEY,
  or VIDEO_API_BASE with VIDEO_API_KEY; loopback endpoints need no key).
---

# Video Analysis

Answer from what is actually on screen, with timestamps. `$SKILL` is this skill's directory (the folder holding this file) and `$OUT` any scratch directory. The bundled `scripts/media.py` is all it needs; `--help` on any subcommand lists its options, and only `analyze` uses the network.

Pick the cheapest path that can see:

| The model reads… | Path |
|---|---|
| video | Read the file directly; `clip` the relevant range first when it is too large |
| images | `scenes`, then view the keyframes — the default for most models |
| text only | `analyze` through a multimodal API |

## 1. Orient

```bash
python3 "$SKILL/scripts/media.py" probe demo.mp4      # duration, resolution, audio, subtitles
```

## 2. Keyframes

```bash
python3 "$SKILL/scripts/media.py" scenes demo.mp4 --out "$OUT"      # $OUT/scenes.json + keyframes/frame_NNN.jpg
```

Each visual change starts a scene, and its keyframe is taken just before the next change, so every state appears complete. Read `scenes.json` (each scene's `start_time`, `end_time`, `keyframe`), then view the keyframes the question needs.

- `--max-frames 24` caps the cost; the strongest changes win.
- `--max-gap 10` forces a steady cadence through continuous footage; `--min-interval 2` follows fast UI flows.

For exact timing or motion between two keyframes, sample that window densely:

```bash
ffmpeg -ss 12 -to 20 -i demo.mp4 -vf "fps=4,scale=-2:720" "$OUT/dense_%03d.jpg"      # frame k shows 12 + (k-1)/4 s
```

## 3. Clips and the API fallback

```bash
python3 "$SKILL/scripts/media.py" clip demo.mp4 --start 1:10 --end 2:40 --out "$OUT/part.mp4"   # fits 18 MB by default
python3 "$SKILL/scripts/media.py" analyze "$OUT/part.mp4" --prompt "List each UI screen and every error shown, with timestamps"
python3 "$SKILL/scripts/media.py" analyze demo.mp4 --frames 8 --prompt "..."                    # image-only endpoints
python3 "$SKILL/scripts/media.py" analyze "$OUT"/keyframes/frame_00{1,2,3}.jpg --prompt "Transcribe the code on screen"
```

`analyze` sends one video (≤ 20 MB inline; `--compress` shrinks a larger one) or several images to OpenRouter (`OPENROUTER_API_KEY`) or to any OpenAI-compatible `VIDEO_API_BASE` (`VIDEO_API_KEY`; loopback hosts need none); `VIDEO_MODEL` picks the model. Put the actual question in `--prompt`: a vague prompt gets a vague description.

## Report

- Cite a timestamp for every observation; quote on-screen text exactly, with code and commands in fenced blocks.
- Say what you could not see — between keyframes, illegible, off screen — instead of guessing.
- When speech matters, get a transcript (the audio-analysis skill, or any Whisper CLI) and align it to the scenes by time.
