---
name: take-notes
description: >
  Turn recorded lectures, talks, tutorials, demos, meetings, interviews, or podcasts
  (video or audio, with optional companion PDF/slides) into comprehensive, structured
  Markdown or Obsidian notes. Runs an adaptive audio-visual pipeline: assessment, local
  Whisper transcription, scene/keyframe detection, semantic segmentation, audio-visual
  fusion, parallel visual scouting, selective high-res OCR (LaTeX/code/diagrams), note
  composition, and independent quality review. Use when the user asks for "lecture notes",
  "study notes", "meeting notes", "podcast notes", or to "take notes on", "create notes
  from", or "transcribe and analyze" a video, audio recording, talk, tutorial, demo, or
  interview. Do not use for raw transcripts/subtitles alone (use audio-analysis) or
  ad-hoc visual inspection/debugging without producing a note document (use video-analysis).
compatibility: >
  Requires ffmpeg/ffprobe, ~/.agents/scripts/transcribe, ~/.agents/scripts/media-notes.py,
  and native multimodal read (preferred) or ~/.agents/scripts/analyze-video.py fallback.
---

# Take Notes Pipeline

**Transcript is the spine; visuals are precision enhancements** (except silent video, where visuals are the spine). Execute applicable phases in order and verify each gate before advancing; if a gate fails 3 times, flag affected sections for human review and proceed best-effort. Never invent unseen visual details or unspoken quotes; keep titles, prose, and callouts in the recording's language.

## Genre Adaptation

Pick the matching genre in Phase 1 to guide Phase 4 extraction and Phase 8 structure:

| Genre | `type:` | Primary Capture Focus | Key Sections & Callouts |
|---|---|---|---|
| **Lecture / course** | `lecture-notes` | Definitions, theorems, proofs (exact LaTeX), derivations, worked examples, board edits | `[!note]` intuition, `[!important]` emphasis/exam, `[!tip]` example, `[!info]` links |
| **Talk / conference / demo** | `talk-notes` | Problem framing, architecture & trade-offs, benchmarks/diagrams, live demo flow | `[!note]` rationale, `[!important]` core claim/trade-off, `[!tip]` demo, `[!warning]` limits |
| **Tutorial / screencast** | `tutorial-notes` | Ordered steps, exact code/commands/config (fenced + language tag), outputs, pitfalls | Prerequisites + steps, `[!tip]` snippets, `[!warning]` gotchas, `[!note]` why |
| **Meeting / interview** | `meeting-notes` | Speaker-attributed points, decisions, action items (owner/due), open questions, quotes | Top `## Decisions & Action Items`, `## Open Questions`, `[!important]` decision, `[!question]` |
| **Podcast / audio essay** | `podcast-notes` | Core thesis, arguments, stories/examples, verbatim quotes, referenced works | `[!important]` key insight, `[!note]` nuance, `[!info]` books/links mentioned |

## Phase 1: Assessment & Mode Detection

Run one `probe` call to inspect duration, audio/video streams, resolution, Obsidian vault mode (walks ancestors for `.obsidian/`), and extract 6 evenly spaced sample frames when video is present:

```bash
python3 ~/.agents/scripts/media-notes.py probe "$MEDIA" --samples 6 --out /tmp/take-notes-sample
```

Auto-enable **Obsidian Vault Mode** when `obsidian_vault` is non-null (or `$OUT_DIR` is inside a `.obsidian/` vault, or requested); else emit Clean Markdown. If `has_video` is true, inspect `sample_frames` (native image read preferred; `analyze-video.py --keyframes 6` fallback) and select parameters or fast-paths:

| Archetype / Case | `--threshold` | `--min-interval` | Pipeline Adjustment |
|---|:---:|:---:|---|
| Slide-heavy / Mixed / Animations | `0.25` / `0.25` / `0.40` | `8` / `6` / `6` | Full 9-phase pipeline (`0.40` avoids animation build spam) |
| Whiteboard / Screencast | `0.05` / `0.10` | `4` / `4` | Full pipeline; periodic fallback expected for gradual board writing |
| **Audio-only / Talking head** | Skip Ph 3 | — | Skip Ph 3, 6, 7 & Ph 5 `clips`; omit `--scenes` in `fuse` → compose |
| **Silent video** (`has_audio: false`) | Per archetype | Per archetype | Skip Ph 2 & 4; empty `.srt` + build `segments.json` sections from `scenes.json` (1 per scene or grouped scenes spanning `0..dur_s`) so `fuse` keeps all scenes, then Ph 6–7 |
| **Companion PDF / slides** | Per archetype | Per archetype | Harvest `WHISPER_PROMPT` terms; use PDF as crisp OCR source, video frames for live annotations/demos (pairs with audio-only; `pdftoppm -jpeg -r 150` if images needed) |
| **Multi-part recording** | Per part | Per part | Run Ph 1–7 per part; merge sequentially in Ph 8 with per-part links & combined duration |

Draft `WHISPER_PROMPT` (≤ 30 words in the spoken language) with 10–20 domain terms/proper nouns from sample frames, companion PDF, or user prompt (empty if none). Confirm `$OUT_DIR`, genre, language, and output mode only if ambiguous.
**Gate 1:** Genre, modality/archetype, `$OUT_DIR`, spoken language, and output mode confirmed.

## Phase 2: Transcription

Run `~/.agents/scripts/transcribe` (`whisper-cli`/`whisper-cpp` → Python `faster_whisper` → `whisper-ctranslate2`/`whisper` → opt-in `WHISPER_NIX_FLAKE`), writing the sibling `.srt` alongside the media (add `--denoise` for noisy audio, `--download-model` for first `whisper.cpp` run, explicit `--language` for non-English):

```bash
prompt_args=(); [[ -n "${WHISPER_PROMPT:-}" ]] && prompt_args=(--prompt "$WHISPER_PROMPT")
~/.agents/scripts/transcribe "$media_abs" --language "$AUDIO_LANG" --format srt \
  --output-dir "$(dirname "$media_abs")" "${prompt_args[@]}"
srt="${media_abs%.*}.srt"
python3 -c 'import pathlib, re, sys; p = pathlib.Path(sys.argv[1]); p.write_text(re.sub(r"(?m)^ ", "", p.read_text(encoding="utf-8")), encoding="utf-8")' "$srt"
head -40 "$srt" && tail -40 "$srt"
```

Mark degraded/noisy passages with `[!warning]` in the final note. **Gate 2:** Sibling `.srt` exists and head/tail read coherently in the expected language across full duration.

## Phase 3: Visual Scene Detection (Visual Runs Only)

```bash
python3 ~/.agents/scripts/media-notes.py scenes "$media_abs" \
  --out "$OUT_DIR" --threshold "$THRESHOLD" --min-interval "$MIN_INTERVAL" --max-frames 120
```

Runs 1-pass downscaled scene scoring into `$OUT_DIR/scenes.json` + 3-digit `keyframes/frame_NNN.jpg` (auto flicker merge, threshold retuning, periodic fallback). Skip for audio-only/talking-head runs. **Gate 3:** Valid `scenes.json` and keyframes exist on disk.

## Phase 4: Semantic Segmentation

Read the full `.srt` and partition into **5–15 coherent sections** (fewer for < 15 min) at `$OUT_DIR/segments.json`:

```json
{"metadata": {"title": "Title", "speaker": "Name(s)", "genre": "lecture-notes", "language": "en"},
 "global_tags": ["topic1", "topic2"],
 "sections": [{"section_id": 1, "title": "Section Title", "start_seconds": 0, "end_seconds": 420,
   "summary": "1-2 sentence summary", "concepts_introduced": ["..."],
   "key_quotes": [{"time": "03:15", "speaker": "optional", "text": "verbatim quote"}],
   "decisions_or_actions": ["meeting/interview only, else []"],
   "content_type": "text|whiteboard|code|formulas|diagrams|talking_head|mixed"}]}
```

Rules: exact SRT timestamps; no gaps > 2 s; ≥ 1 verbatim `key_quote` per section; keep titles/summaries in the recording's language; never invent unstated content. **Gate 4:** Valid JSON, coherent section count, no gaps > 2 s, every section has ≥ 1 verbatim `key_quote`.

## Phase 5: Audio-Visual Fusion & Clip Extraction

```bash
# Omit --scenes for audio-only or talking-head runs:
python3 ~/.agents/scripts/media-notes.py fuse --transcript "$srt" --scenes "$OUT_DIR/scenes.json" \
  --segments "$OUT_DIR/segments.json" --out "$OUT_DIR/fused.json"
# Visual recordings only:
python3 ~/.agents/scripts/media-notes.py clips "$media_abs" --segments "$OUT_DIR/fused.json" --out "$OUT_DIR/clips" --max-mb 18
```

`fuse` pairs each section to its best overlapping scene, refines a non-blank 25/50/75% keyframe (15 KB min) without overwriting Phase 3 midpoints, and pads excerpts -15 s / +5 s. `clips` stream-copies first and adaptively re-encodes oversized clips, writing `clip_path` + `clip_status` into `fused.json`. **Gate 5:** `fused.json` covers every section; every visual section has an `ok` or `re_encoded` clip ≤ 18 MB (or explicit `no_visual`).

## Phase 6: Per-Segment Visual & Audio Scouting (Visual Runs Only)

Analyze segments **in parallel** when your harness supports concurrent workers/subagents (else sequentially), deduplicating shared keyframes. Inspect `keyframe`, `clip_path`, and `transcript_excerpt` in order:
1. **Native multimodal read (preferred):** Read `keyframe` image + `clip_path` video directly.
2. **Image-only native harness:** Read `keyframe` natively; for motion/demo/board clips, run `python3 ~/.agents/scripts/analyze-video.py "$clip_path" --compress --max-mb 18 --prompt "..."` (or extract 3–5 local `ffmpeg` frames if no API key).
3. **Text-only model:** Run `analyze-video.py` with `--compress` (or `--keyframes 8` for image-only/loopback endpoints).

Write `$OUT_DIR/segments_analyzed.json` as `{ "video": "...", "total_segments": N, "segments": [...] }`, carrying through `segment_id`, `keyframe`, `has_visual`, plus: `slide_content` (visible text/formulas/code/diagrams/UI with `~MM:SS` hints — **never fabricate visual transitions from audio**), `content_type`, `needs_ocr`, `speaker_added` (commentary/intuition/examples **not** on screen), `speaker_emphasis` (`[{"time","text","cue"}]`), `connection_type` (`opening|core|application|summary|transition`), `video_note`, `image_note`. **Gate 6:** All visual segments populated with `keyframe`/`has_visual` preserved and zero hallucinated visual details.

## Phase 7: Selective Deep OCR (Visual Runs Only)

In parallel, inspect each `needs_ocr: true` canonical `keyframe` (or matching companion PDF page) and write `$OUT_DIR/ocr_results/frame_NN.md` with **all five exact headings** (keep even if empty): `## Text`, `## Formulas (LaTeX)`, `## Diagrams`, `## Tables`, `## Annotations`.
Specify language/script; use standard LaTeX (`\alpha`, `\sum`, `\frac{a}{b}`, `x_i`, `x^2`) — never Unicode math; preserve code indentation; use Phase 6 `speaker_emphasis`/`speaker_added` to verify highlighted regions; retry blank/header-only once. Put cross-frame whiteboard edits/deltas only in `ocr_results/_cross_frame.md`. **Gate 7:** Every `needs_ocr: true` segment has complete, syntactically valid OCR/LaTeX/code output.

## Phase 8: Note Composition

Copy canonical keyframes into `$OUT_DIR/slides/slide_NN.jpg`, then compose `$OUT_DIR/<Title>.md` (draft sections in parallel for 10+ sections, then harmonize transitions):
- **Prose first:** Thorough narrative integrating `slide_content`, OCR/code/LaTeX/tables, and `speaker_added` (or transcript narrative + speaker attribution for audio/meetings). Callouts supplement prose — never replace it.
- **Formatting:** `---` between sections; `$...$` / `$$...$$` LaTeX only (no bare `_` outside math/code); fenced code with language tags; end with `## Summary` and `## References` (plus top `## Decisions & Action Items` / `## Open Questions` for meetings).

| Element | Standard Markdown (Default) | Obsidian Vault Mode (`.obsidian/` detected or requested) |
|---|---|---|
| Metadata header | YAML frontmatter + compact metadata table | Same YAML + foldable `> [!info]-` callout (+ optional `![[rel/video.mp4\|350]]`) |
| Timestamp | `[▶ MM:SS – MM:SS]` | `[[rel/video.mp4#t=HH:MM:SS\|▶ MM:SS – MM:SS]]` (`#t=start` only, never `,end`) |
| Slide embed | `![Slide NN](slides/slide_NN.jpg)` | `![[slides/slide_NN.jpg\|400]]` |
| Callouts / links | GFM alerts (`> [!NOTE]`, `[!IMPORTANT]`, `[!TIP]`, `[!WARNING]`), MD links | Obsidian callouts (titles in recording language) + `[[wikilinks]]` |

In Obsidian mode, note briefly if Media Extended is absent from `.obsidian/plugins/` (or that sibling `.srt` subtitles may need toggling once). **Gate 8:** Substantive prose per section, all slide links resolve, valid LaTeX/code, complete frontmatter + Summary + References.

## Phase 9: Independent Quality Review

Run an **independent, fresh-context review** (separate worker/reviewer without drafting context; if single-context only, re-read raw `.srt`, keyframes, and finished `.md` from disk) checking: (1) completeness, section order, timestamps, frontmatter, genre sections, Summary, References; (2) valid LaTeX matching OCR, fenced code with language tags, zero bare `_` breaking Markdown, valid wikilinks/embeds; (3) every slide path exists + spot-check 2–3 random segments against keyframes/clips and transcript for zero fabricated visual transitions and grounded quotes/emphasis; (4) substantive narrative prose in every section — no thin stubs. Classify findings as `MUST-FIX`, `SHOULD-FIX`, or `NIT`; fix all `MUST-FIX` findings and re-verify until explicit `APPROVE`.
**Gate 9:** Explicit `APPROVE` with zero unresolved `MUST-FIX` findings.
