---
name: audio-analysis
description: >
  Transcribe speech to text from audio or video files — generate subtitles (SRT/VTT),
  lecture transcripts, podcast notes, or meeting text. Use when the user has an audio
  or video file and wants spoken content converted to text or subtitles, even if they
  do not say "transcribe." Do not use for visual video analysis — use video-analysis instead.
compatibility: >
  Requires ffmpeg and a Whisper CLI on PATH (whisper-cli, whisper-cpp, faster-whisper,
  or whisper), or optional WHISPER_NIX_FLAKE with nix.
---

# Audio Analysis

Local speech-to-text transcription using `~/.agents/scripts/transcribe`.

## Usage

```bash
# Default: auto language detection, SRT output in current directory
~/.agents/scripts/transcribe /path/to/recording.mp3

# Video input (auto-converted to 16kHz mono WAV), explicit language and output dir
~/.agents/scripts/transcribe /path/to/lecture.mp4 --language en --output-dir ./out

# Plain text, WebVTT, JSON, or all formats
~/.agents/scripts/transcribe /path/to/meeting.m4a --format txt
~/.agents/scripts/transcribe /path/to/talk.mp4 --format all --output-dir ./transcripts

# Custom model, thread count, and vocabulary priming prompt
~/.agents/scripts/transcribe /path/to/lecture.mp4 \
  --model large-v3-turbo --language de --threads 8 \
  --prompt "Vorlesung über Analysis. Ableitung, Integral, Grenzwert"

# Opt-in ggml model download for whisper.cpp backends
~/.agents/scripts/transcribe /path/to/audio.wav --download-model
```

Pass backend-specific flags after `--` (e.g., `transcribe audio.wav -- --no-timestamps`).

## Backend Resolution Order

1. `whisper-cli` or `whisper-cpp` on `PATH` (C++ whisper.cpp — fastest, GPU-capable).
2. `faster-whisper` or `whisper` on `PATH` (Python Whisper CLIs).
3. Optional Nix flake **only** when `WHISPER_NIX_FLAKE` is set in the environment and `nix` is installed.

## Formats & Model Cache

- **Inputs:** Any audio or video container supported by `ffmpeg` (wav, mp3, flac, ogg, aac, m4a, opus, mp4, mkv, webm, mov, avi). Non-16kHz-mono WAV inputs are auto-converted into a temporary WAV file and cleaned up on exit.
- **Outputs:** `srt` (default), `txt`, `vtt`, `json`, or `all`.
- **Model cache (whisper.cpp):** `${XDG_DATA_HOME:-$HOME/.local/share}/occams-agentic/models/whisper/` (default model `large-v3-turbo`, override via `--model` or `WHISPER_MODEL`). Pass `--download-model` on first run or pass `--model /path/to/model.bin`.

## Quality Check

After transcription, inspect the first and last ~30 lines of the output file to verify language accuracy, timestamps, and completeness. For noisy recordings, pre-filter with `ffmpeg -i in.mp4 -af "highpass=f=200,lowpass=f=3000,afftdn" clean.wav` before transcribing.
