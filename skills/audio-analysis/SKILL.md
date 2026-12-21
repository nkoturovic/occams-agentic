---
name: audio-analysis
description: >
  Transcribe speech to text from audio or video files — generate subtitles (SRT/VTT),
  lecture transcripts, verbatim transcripts, or spoken audio text. Use when the user
  has an audio or video file and wants spoken content converted to text or subtitles,
  even if they do not say "transcribe." Do not use for visual video analysis (use
  video-analysis) or structured study/meeting/podcast notes (use take-notes).
compatibility: >
  Requires ffmpeg and either a Whisper CLI (whisper-cli, whisper-cpp, whisper-ctranslate2,
  whisper), Python faster_whisper module, or optional WHISPER_NIX_FLAKE with nix.
---

# Audio Analysis

Local speech-to-text transcription via `~/.agents/scripts/transcribe`.

## Usage

```bash
# Default: auto language, SRT output in current directory
~/.agents/scripts/transcribe /path/to/recording.mp3

# Video input (auto-converted to 16kHz mono WAV), explicit language & output dir
~/.agents/scripts/transcribe /path/to/lecture.mp4 --language en --output-dir ./out

# Plain text, WebVTT, JSON, or all formats
~/.agents/scripts/transcribe /path/to/meeting.m4a --format txt
~/.agents/scripts/transcribe /path/to/talk.mp4 --format all --output-dir ./transcripts

# Custom model, threads, vocabulary priming prompt, denoising, or opt-in ggml download
~/.agents/scripts/transcribe /path/to/lecture.mp4 \
  --model large-v3-turbo --language de --threads 8 --denoise \
  --prompt "Vorlesung über Analysis. Ableitung, Integral, Grenzwert"
~/.agents/scripts/transcribe /path/to/audio.wav --download-model
```

Forward backend-specific flags after `--` (CLI backends only, e.g. `transcribe audio.wav -- --no-timestamps`).

## Backends, Formats & Cache

| Order | Backend | Notes |
|------:|---------|-------|
| 1 | `whisper-cli` / `whisper-cpp` | C++ whisper.cpp (fastest, GPU-capable); models in `${XDG_DATA_HOME:-$HOME/.local/share}/occams-agentic/models/whisper/` |
| 2 | Python `faster_whisper` | Inline `python3` module backend (`int8` CPU / `float16` CUDA, automatic VAD when `onnxruntime` is installed) |
| 3 | `whisper-ctranslate2` / `faster-whisper` / `whisper` | Python Whisper CLIs on `PATH` |
| 4 | `WHISPER_NIX_FLAKE` + `nix` | Opt-in fallback only when `WHISPER_NIX_FLAKE` is set |

- **Inputs:** Any `ffmpeg`-readable audio/video container; non-16kHz-mono WAV inputs (or `--denoise`) auto-convert to a temp WAV cleaned up on exit/signal.
- **Outputs:** `srt` (default), `txt`, `vtt`, `json`, or `all`. Default model: `WHISPER_MODEL` or `large-v3-turbo`.

## Quality Check

Inspect the first and last ~30 lines of output to verify language, timestamps, and completeness. For noisy audio, pass `--denoise` to apply voice-band filtering (`highpass=f=200,lowpass=f=3000,afftdn`) without breaking the output filename.
