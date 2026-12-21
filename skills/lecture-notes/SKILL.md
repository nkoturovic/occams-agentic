---
name: lecture-notes
description: >
  Transform recorded lectures, talks, and presentations into comprehensive, structured
  study notes (clean Markdown or Obsidian). Multi-phase pipeline: assessment, local
  transcription, scene/keyframe detection, semantic segmentation, audio-visual fusion,
  per-segment visual scouting, selective OCR (LaTeX/diagrams/code), note composition,
  and quality review. Use when the user has a video file and wants detailed study notes,
  or says "create notes", "make lecture notes", or "transcribe and analyze." Do not use
  for audio-only transcription — use audio-analysis instead.
compatibility: >
  Requires ffmpeg/ffprobe, ~/.agents/scripts/transcribe, ~/.agents/scripts/lecture-media.py,
  and native vision/video reading (preferred) or ~/.agents/scripts/analyze-video.py fallback.
---

# Lecture Notes Pipeline

**Transcript is the spine; visuals are precision enhancements.** Run all 9 phases in order, verifying each phase's gate before continuing. Adapt parameters to the lecture archetype from Phase 1 — generic defaults produce generic notes.

If a phase fails its gate 3 times, flag affected sections for human review and proceed best-effort rather than stalling.

## Phase 1: Assessment

Probe metadata and sample 6 evenly spaced frames across the full video:

```bash
video_abs="$(realpath video.mp4)"
ffprobe -v error -show_entries format=duration,format_name,size -of json "$video_abs"
dur_s=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$video_abs" | cut -d. -f1)
mkdir -p /tmp/lecture-sample
for i in 1 2 3 4 5 6; do
  ffmpeg -y -v error -ss $((dur_s * (2*i - 1) / 12)) -i "$video_abs" \
    -frames:v 1 -q:v 3 "/tmp/lecture-sample/sample_$(printf '%02d' "$i").jpg"
done
```

Inspect the 6 frames with vision (native image read preferred) to determine:
1. **Archetype** and pipeline parameters:

| Archetype | `--threshold` | `--min-interval` | Notes |
|-----------|:---:|:---:|---|
| Slide-heavy | `0.25` | `8` | Ignores cursor flickers and transition tails |
| Whiteboard | `0.05` | `4` | Gradual writing triggers periodic fallback — expected |
| Screencast | `0.10` | `4` | Code/terminal demos; preserve syntax in fenced blocks |
| Talking head | Skip Phase 3 | — | Transcript-driven; emit minimal `scenes.json` stub |
| Mixed | `0.25` | `6` | Handled per segment during scouting |
| Animations | `0.40` | `6` | Avoids spurious animation boundaries |

2. **Output directory, markdown flavor (standard Markdown vs Obsidian vault), and spoken language** — confirm with the user if unspecified.
3. **Whisper priming prompt:** Extract 10–20 domain terms visible on slides/board, formatted in the **spoken language** (matching `--language`), max ~30 words (~50 tokens): `WHISPER_PROMPT="Lecture on <topic>. term1, term2, ..."`. Leave empty for talking-head videos without visible text.

**Gate 1:** Archetype, output directory, language, and Markdown flavor confirmed.

## Phase 2: Transcription

Run local transcription (`audio-analysis` skill), writing the sibling SRT next to the source video:

```bash
prompt_args=()
[[ -n "${WHISPER_PROMPT:-}" ]] && prompt_args=(--prompt "$WHISPER_PROMPT")
~/.agents/scripts/transcribe "$video_abs" --language LANG --format srt \
  --output-dir "$(dirname "$video_abs")" "${prompt_args[@]}"
srt="${video_abs%.*}.srt"
head -40 "$srt" && tail -40 "$srt"
```

**Gate 2:** Sibling `.srt` exists and head/tail look coherent in the expected language.

## Phase 3: Visual Scene Detection

```bash
python3 ~/.agents/scripts/lecture-media.py scenes "$video_abs" \
  --out "$OUT_DIR" --threshold THRESHOLD --min-interval MIN_INTERVAL --max-frames 120
```

Outputs `$OUT_DIR/scenes.json` and `$OUT_DIR/keyframes/frame_NNN.jpg`. The script automatically merges short flicker scenes, retunes thresholds if counts fall out of range, and falls back to periodic keyframes for continuous whiteboard lectures.

**Gate 3:** `scenes.json` is valid JSON and extracted keyframes exist on disk.

## Phase 4: Semantic Segmentation

Read the full transcript (`.srt`) and partition the lecture into **5–15 coherent sections** saved as `$OUT_DIR/segments.json`:

```json
{
  "lecture": { "title": "Lecture Title", "speaker": "Speaker Name", "language": "en" },
  "global_tags": ["topic1", "topic2"],
  "sections": [
    {
      "section_id": 1,
      "title": "Short Section Title (in lecture language)",
      "start_seconds": 0,
      "end_seconds": 420,
      "summary": "1–2 sentence summary",
      "concepts_introduced": ["concept A"],
      "key_quotes": ["1–3 verbatim high-value sentences"],
      "content_type": "text|whiteboard|code|formulas|diagrams|mixed"
    }
  ]
}
```

Rules: exact timestamps from the SRT; no time gaps > 2 s; every section has ≥ 1 verbatim `key_quote`; titles and summaries stay in the lecture's language; never invent content absent from the transcript.

**Gate 4:** 5–15 sections, valid JSON, no gaps > 2 s, every section has ≥ 1 `key_quote`.

## Phase 5: Audio-Visual Fusion & Clip Extraction

Fuse transcript slices, semantic sections, and visual scenes, then extract size-bounded clips for visual+audio scouting:

```bash
python3 ~/.agents/scripts/lecture-media.py fuse \
  --transcript "$srt" --scenes "$OUT_DIR/scenes.json" \
  --segments "$OUT_DIR/segments.json" --out "$OUT_DIR/fused.json"

python3 ~/.agents/scripts/lecture-media.py clips "$video_abs" \
  --segments "$OUT_DIR/fused.json" --out "$OUT_DIR/clips" --max-mb 18
```

`fuse` matches each section to its best overlapping scene, selects the richest non-blank keyframe across 25%/50%/75% of the overlap window, and pads transcript excerpts 15 s backward and 5 s forward. `clips` stream-copies first and adaptively re-encodes only oversized clips, updating `clip_path` and `clip_status` (`ok` | `re_encoded` | `oversize` | `error` | `no_visual`) in `fused.json`.

**Gate 5:** Every visual section has a playable `ok` or `re_encoded` clip ≤ 18 MB (or explicit `no_visual` for talking-head segments).

## Phase 6: Per-Segment Visual & Audio Scouting

Analyze segments independently (parallelizable across subagents if available). For each segment in `fused.json`, provide:
- The canonical `keyframe` image (read natively with vision — captures sharp fine text/formulas).
- The segment `clip_path` when `clip_status` is `ok` or `re_encoded`: **read natively if your harness supports video**; otherwise run `python3 ~/.agents/scripts/analyze-video.py <clip> --prompt "..."` (or `--keyframes 6` for image-only endpoints).
- The padded `transcript_excerpt` and original lecture `[start_time, end_time]`.

Extract a JSON object per segment and assemble `$OUT_DIR/segments_analyzed.json`:
- `slide_content`: Detailed progression of visible text, formulas, code, diagrams, and annotations with `~MM:SS` lecture-time hints. **Anti-hallucination:** report ONLY what is visibly present — never invent visual transitions from the transcript.
- `content_type`: `text | formulas | diagrams | code | whiteboard | talking_head | screencast | title_slide | mixed`.
- `needs_ocr`: `true` if precise text, multi-line math, code, or tables need dedicated high-res extraction.
- `speaker_added`: Insights, intuition, caveats, and examples the speaker gave that are **not** on the slide/board.
- `speaker_emphasis`: 2–5 vocal emphasis moments `[{"time": "14:20", "text": "exact quote", "cue": "slows down / repeats"}]`.
- `connection_type`: `opening | core | application | summary | transition`.
- `video_note` (non-empty string if clip analyzed, `null` if absent) and `image_note` (non-empty string).

**Gate 6:** All visual segments have `slide_content`, `speaker_added`, `speaker_emphasis` (unless silent video), `image_note`, and `needs_ocr` set.

## Phase 7: Selective Deep OCR

For **every** segment with `needs_ocr: true`, inspect its canonical `keyframe` from `fused.json` (in parallel if possible) and save `$OUT_DIR/ocr_results/frame_NN.md` using these exact headings (keep headings even if empty):

```markdown
## Text
## Formulas (LaTeX)
## Diagrams
## Tables
## Annotations
```

OCR rules: use standard LaTeX commands (`\alpha`, `\sum`, `\frac{a}{b}`, `x_i`, `x^2`) instead of Unicode math; use `speaker_emphasis` and `speaker_added` from Phase 6 to prioritize accuracy on highlighted regions; specify the lecture language/script. If any OCR result returns blank or header-only, retry that frame once. For whiteboard lectures with multiple frames per board state, note incremental edits/corrections in `ocr_results/_cross_frame.md`.

**Gate 7:** Every `needs_ocr: true` segment has complete, syntactically valid LaTeX/OCR output.

## Phase 8: Note Composition

Copy each segment's canonical `keyframe` from `fused.json` into `$OUT_DIR/slides/slide_NN.jpg`, then compose `$OUT_DIR/<Lecture Title>.md` (draft sections in parallel for 10+ sections):

- **Frontmatter:** `title`, `date`, `speaker`, `duration`, `language`, `tags`, `source_video`, `source_transcript`, `type: lecture-notes`.
- **Per section (separated by `---`):**
  1. `## <Section Title>` and timestamp range (`[▶ 12:30 – 25:00]` or Obsidian `#t=12:30` link).
  2. Embedded slide (`![Slide 03](slides/slide_03.jpg)` in standard Markdown; `![[slides/slide_03.jpg|400]]` in Obsidian mode).
  3. **Thorough narrative prose** integrating `slide_content`, OCR text/LaTeX/tables/code/diagrams, and `speaker_added` explanations. Callouts supplement prose — never replace it.
  4. Selective callouts (titles in the lecture's language): speaker intuition (`[!note]`), vocal emphasis (`[!important]`), exam/caveat warnings (`[!warning]`), concrete examples (`[!tip]`), and cross-section connections (`[!info]`, synthesized after viewing all `connection_type` arcs).
- **Formatting rules:** block math `$$...$$`, inline `$...$`, LaTeX commands only (no Unicode math), no raw unescaped underscores outside math/code, and finish with `## Summary` and `## References`.
- **Obsidian Vault Mode (optional):** When writing inside an Obsidian vault or requested by the user, use `![[slides/slide_NN.jpg|400]]` embeds and `[[video.mp4#t=HH:MM:SS|▶ MM:SS – MM:SS]]` Media Extended links (`#t=start` only, never `,end`). Warn if Media Extended is not installed.

**Gate 8:** Every section present with substantive prose, all slide images exist, LaTeX parses cleanly, frontmatter + Summary + References complete.

## Phase 9: Quality Review

Run an independent fresh-context review of `<Lecture Title>.md` checking:
1. **Structure & completeness:** All sections in order, accurate timestamps, frontmatter, Summary, References.
2. **Math & code:** Valid LaTeX syntax matching OCR output; fenced code blocks with language tags; no raw underscores breaking Markdown.
3. **Visual integrity & anti-hallucination:** Every image link resolves; spot-check 2–3 random segments against their keyframes/clips to confirm zero fabricated visual transitions and grounded `speaker_emphasis`.
4. **Prose quality:** Substantive narrative in every section, key quotes captured, no thin stubs.

Fix all critical and major issues and re-verify before finishing.

**Gate 9:** Zero critical or major review findings.

## Edge Cases & Skip-Phase Stubs

| Case | Adjustment |
|------|-----------|
| **Talking head** | Skip Phases 3, 6, 7. Write stub `{"video":"<abs>","duration_seconds":DUR,"scenes":[]}` to `scenes.json`, run `fuse`, and compose from `fused.json` (`key_quotes` → emphasis callouts). |
| **Silent / no audio** | Skip Phases 2, 4. Create empty sibling `.srt` and single-section `segments.json` (`0..DUR`), then run `scenes`, `fuse`, keyframe-only Phase 6 (omit `speaker_added`/`speaker_emphasis`), and Phase 7 OCR. |
| **Poor audio** | Pre-clean with `ffmpeg -af "highpass=f=200,lowpass=f=3000,afftdn"` before Phase 2; note degraded sections with a warning callout. |
| **Non-English** | Always pass explicit `--language` in Phase 2, keep Whisper `--prompt`, section titles, and callout titles in the lecture's language. |
| **Multi-video** | Run Phases 1–7 per part; merge in Phase 8 with per-part video links and combined duration. |
