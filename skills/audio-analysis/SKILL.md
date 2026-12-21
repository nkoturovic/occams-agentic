---
name: audio-analysis
description: >
  Transcribe speech from audio or video files into text or subtitles (SRT, VTT, TXT, JSON)
  locally with Whisper. Use when the user wants a transcript, subtitles or captions, or a
  quick answer about what was said in a recording, even if they do not say "transcribe."
  Do not use for what is visible on screen (use video-analysis), for a structured notes
  document or write-up of a recording (use take-notes), or for subtitles or audio in a
  different language (use translate-media).
compatibility: >
  Requires bash, ffmpeg, and one Whisper backend: whisper.cpp (whisper-cli), the Python
  faster-whisper module, a whisper or whisper-ctranslate2 CLI, or nix with WHISPER_NIX_FLAKE.
---

# Audio Analysis

Local speech-to-text: the audio never leaves the machine. `$SKILL` is this skill's directory (the folder holding this file); the bundled `scripts/transcribe` is all it needs. To answer a question about what was said, transcribe first, then answer from the transcript and cite its timestamps.

## Transcribe

```bash
"$SKILL/scripts/transcribe" talk.mp4                                 # -> ./talk.srt, language auto-detected
"$SKILL/scripts/transcribe" meeting.m4a --language de --format txt --output-dir out/
"$SKILL/scripts/transcribe" lecture.mkv --format all --denoise \
  --prompt "Fourier series, Gibbs phenomenon, Dirichlet kernel"
```

Any ffmpeg-readable audio or video works. stdout lists only the files written (named after the input); progress and errors go to stderr. Long recordings take minutes: allow a generous timeout or run in the background.

Subtitles need no further step: mpv, VLC, and most players load a `.srt` that sits beside the video under the same name (`--output-dir` the video's folder). To embed them instead: `ffmpeg -i talk.mp4 -i talk.srt -map 0:v -map 0:a -map 1 -c copy -c:s mov_text -disposition:s:0 default talk.subbed.mp4` (`-c:s srt` for `.mkv`).

| Option | Use |
|---|---|
| `--language <code>` | Set it when known: `auto` judges from the first 30 seconds |
| `--format srt\|vtt\|txt\|json\|all` | `srt`/`vtt` are timed subtitles, `txt` is plain text, `json` is timed segments |
| `--prompt "<terms>"` | Names, jargon, and acronyms to spell correctly (≤ 30 words, in the spoken language) |
| `--denoise` | Noisy, distant, or echoing recordings |
| `--model <name\|path>` | Default `large-v3-turbo` (or `WHISPER_MODEL`); smaller models are faster and less accurate |
| `--download-model` | Fetch a missing whisper.cpp model (`large-v3-turbo` ≈ 1.6 GB) — tell the user first |
| `-- <args>` | Pass remaining flags straight to a CLI backend |

## Backends

`"$SKILL/scripts/transcribe" --check` reports the backend and model a run would use, or what is missing. The first one available runs:

1. `whisper-cli` / `whisper-cpp` — whisper.cpp; uses a GPU when built for one (Metal, CUDA, Vulkan); models live in `WHISPER_MODEL_DIR` (default `~/.local/share/whisper.cpp`).
2. Python `faster_whisper` module — CPU `int8` or CUDA `float16`, with voice-activity filtering when `onnxruntime` is installed.
3. `whisper-ctranslate2`, `faster-whisper`, or `whisper` on `PATH`.
4. `nix run "$WHISPER_NIX_FLAKE"` — only when that variable is set.

If none exists, say so and offer an install rather than guessing: `pip install faster-whisper` suits a CPU or an NVIDIA GPU, a whisper.cpp package suits Apple Silicon.

## Verify before handing over

Read the first and last ~30 lines of the output:

- **Right language, coherent text.** Garbage or the wrong language: re-run with an explicit `--language`.
- **Full length.** The last timestamp should sit near the duration (`ffprobe -v error -show_entries format=duration -of csv=p=0 FILE`); an early stop means truncated or silent audio.
- **No hallucinations.** Looping lines or stock phrases ("Thanks for watching") over music or silence are Whisper artifacts: delete them or re-run with `--denoise`.

Whisper does not identify speakers: label them only from what is said, never by guessing.
