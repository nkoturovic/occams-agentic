---
name: take-notes
description: >
  Turn a recorded lecture, talk, tutorial, demo, meeting, interview, or podcast (video or
  audio, optionally with companion slides) into a structured, timestamped Markdown or
  Obsidian notes document grounded in its transcript and on-screen content. Use when the
  user asks for lecture, study, meeting, or podcast notes, or for a write-up or written
  summary of a recording. Do not use for a bare transcript, subtitles, or a quick question
  about what was said (use audio-analysis), or for one-off questions about what a video
  shows (use video-analysis).
compatibility: >
  Requires bash, python3 3.9+, ffmpeg/ffprobe, and a Whisper backend (whisper.cpp,
  faster-whisper, or a whisper CLI) unless a transcript already exists. Frames are read
  natively by image-capable models; text-only models need an OpenAI-compatible multimodal API.
---

# Take Notes

Produce notes someone can study instead of rewatching. **The transcript is the spine; frames add precision** (in silent video, frames are the spine). Write only what was said or shown, in the recording's language unless asked otherwise: never invent quotes, visuals, or facts, and mark the rare clarification of your own as `Editor:`.

`$SKILL` is this skill's directory (the folder holding this file). It is self-contained: `scripts/transcribe` and `scripts/media.py` need only bash, python3, ffmpeg, and a Whisper backend; `--help` on either lists every option. Each step ends in a **Gate** — do not continue until it holds; after three failed attempts, flag the affected part for the user and proceed best-effort.

```bash
MEDIA=/abs/path/recording.mp4     # the recording
SRT="${MEDIA%.*}.srt"             # its transcript: beside it, where players and later runs pick it up
OUT="${MEDIA%.*}-notes"           # one folder per recording (or the folder the user names)
WORK="$OUT/.work"                 # intermediates: reuse them when resuming, delete them at the end
```

Deliverables: `$OUT/<Title>.md`, the frames it embeds in `$OUT/slides/`, and `$SRT` — subtitles that mpv, VLC, and most players load on their own.

## 1. Probe

```bash
python3 "$SKILL/scripts/media.py" probe "$MEDIA" --frames 6 --out "$WORK/probe"
```

Read the JSON, view the sample frames, and fix four things (ask the user only if truly ambiguous):

- **Mode** — `visual`: slides, a board, code, or a demo is on screen. `audio`: no video, or frames show only speakers. `silent`: `has_audio` is false.
- **Genre** — see [Genres](#genres). **Language** — the spoken one.
- **Format** — Obsidian if `obsidian_vault` is set or requested, else Markdown.

**Gate:** mode, genre, language, format, and `$OUT` are decided.

## 2. Transcript — skip in `silent` mode

Point `SRT` at a transcript that already exists — user-supplied, a `subtitles.sidecar` file, or an embedded text track (`ffmpeg -i "$MEDIA" -map 0:s:0 "$WORK/embedded.srt"`) — when it is in the spoken language and reads accurately. Otherwise transcribe, priming Whisper with names and terms from the sample frames, companion slides, or the request:

```bash
"$SKILL/scripts/transcribe" "$MEDIA" --language en --output-dir "$(dirname "$SRT")" \
  --prompt "Fourier series, Gibbs phenomenon, Dirichlet kernel"     # writes and prints $SRT
```

It takes minutes on long recordings: allow a generous timeout or run it in the background. Add `--denoise` for noisy audio and `--download-model` if it reports a missing model (≈1.6 GB; tell the user). Then read the first, middle, and last ~30 lines.

**Gate:** the transcript is coherent, in the expected language, and reaches the end of the recording.

## 3. Scenes — skip in `audio` mode; run alongside step 2

```bash
python3 "$SKILL/scripts/media.py" scenes "$MEDIA" --out "$WORK"     # scenes.json + keyframes/frame_NNN.jpg
```

Each visual change starts a scene; its keyframe is taken just before the next change, so slide builds, boards, and terminals appear complete. Add `--max-gap 90` for handwriting, whiteboards, or live coding (content grows without cuts), and `--max-frames 60` when one context must view every frame of a long recording.

**Gate:** the scene count fits the recording and three spot-checked keyframes are legible — no flood of near-duplicates (raise `--min-interval`), no obviously missed changes (lower `--threshold`).

## 4. Outline

Read the whole transcript (`silent`: view every keyframe) and write `$WORK/outline.json`:

```json
{"title": "Fourier Series", "speakers": ["Ada Lovelace"], "date": "2026-03-14", "tags": ["analysis"],
 "sections": [{"title": "Why decompose a signal?", "start": "00:00", "summary": "One or two sentences.",
               "quotes": ["words copied exactly from the transcript"]}]}
```

- 5–15 sections (fewer under 15 minutes, more beyond two hours), one coherent topic each. `start` is the transcript timestamp where the topic shifts (`silent`: a scene's `start_time`); a section ends where the next begins.
- `quotes` (0–3 per section) are verbatim. Omit metadata you do not know rather than guessing.

```bash
python3 "$SKILL/scripts/media.py" fuse --outline "$WORK/outline.json" --transcript "$SRT" \
  --scenes "$WORK/scenes.json" --out "$WORK/sections"     # audio: omit --scenes; silent: omit --transcript
```

`fuse` rejects unordered sections and any quote not found in its section, then writes one bundle per section (`NN.json`): time-stamped quotes plus a `timeline` of spans, each pairing the `keyframe` on screen with the `lines` spoken over it.

**Gate:** `fuse` exits 0 and every section has lines (and frames, in `visual` mode).

## 5. Write

Write `$OUT/<Title>.md` from the bundles: one worker per bundle in parallel when the harness has subagents (brief each with this step, the genre, the format, and the outline; then unify terminology and transitions), otherwise section by section. For each section:

1. **Look** — view every keyframe in its timeline. Capture what is on screen exactly: formulas as LaTeX, code and commands verbatim in fenced blocks with a language tag, tables as tables, diagrams described. When consecutive frames show one slide building up, the last is the complete one; a `continued` frame was carried over from the previous section and is context only.
2. **Listen** — read the lines for what the speaker adds beyond the screen: reasoning, examples, emphasis, caveats, answers.
3. **Write** — thorough prose merging both in the order presented, never a list of fragments. Embed the complete frame of each slide, board, or screen you describe, once, copying it from `$WORK/keyframes/` to `$OUT/slides/`.

Correct evident transcription slips of names and terms against the screen; mark doubtful passages `[unclear 12:34]` instead of guessing. Whisper does not label speakers: attribute from introductions and context, else `Speaker A`.

- **Cannot view images?** `python3 "$SKILL/scripts/media.py" analyze "$WORK"/keyframes/frame_00{4,5}.jpg --prompt "Transcribe all text, formulas as LaTeX, and code; describe diagrams"` (see `analyze --help` for the API key or local endpoint).
- **Motion matters** (live demo, animation) and video is readable natively or via `analyze`? `python3 "$SKILL/scripts/media.py" clip "$MEDIA" --start 12:40 --end 14:05 --out "$WORK/clips/s03.mp4"`.

### Note format

Start with YAML frontmatter (`title`, `type`, `source`, `speakers`, `date`, `duration`, `language`, `tags` — known fields only), a one-paragraph abstract, then one `## N. Title` per section opening with its time range. Separate sections with `---`. End with `## Summary` (the 5–10 takeaways) and `## References` (works, links, and people mentioned). Math goes in `$…$` / `$$…$$` with LaTeX commands, never Unicode symbols.

| Element | Markdown (default) | Obsidian |
|---|---|---|
| Time range | `▶ 12:40 – 21:05` | `[[<vault path>/recording.mp4#t=760\|▶ 12:40 – 21:05]]` — start seconds only; plain text if the recording is outside the vault |
| Frame | `![Fourier coefficients](slides/frame_017.jpg)` | `![[<vault path of $OUT>/slides/frame_017.jpg\|600]]` |
| Quote | `> "…" — Speaker, 12:40` | `> [!quote] Speaker, 12:40` |
| Callout | `> [!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]` | `> [!note]`, `[!tip]`, `[!important]`, `[!warning]`, `[!question]`, titled in the recording's language |
| Link | `[text](#heading)` | `[[#Heading]]`, `[[Other note]]` |

Callouts accent prose, never replace it: `note` intuition, context, or an `Editor:` clarification · `tip` example or practical trick · `important` key claim, decision, or stated emphasis · `warning` pitfall, limitation, or unclear audio · `question` open question. Quote only what `fuse` verified. Obsidian timestamp links need the Media Extended plugin: say so if `.obsidian/plugins/` lacks it.

### Genres

| Genre | `type` | Capture | Structure |
|---|---|---|---|
| Lecture, course | `lecture-notes` | definitions, theorems, derivations step by step, worked examples | concept by concept; stated exam relevance as `important` |
| Talk, demo | `talk-notes` | problem, claims, architecture, trade-offs, benchmarks, demo flow | claim first, then evidence; limits as `warning` |
| Tutorial, screencast | `tutorial-notes` | prerequisites, ordered steps, exact commands and config, expected output, pitfalls | `## Prerequisites`, then numbered steps |
| Meeting, interview | `meeting-notes` | who said what, decisions, action items (owner, due date), open questions | open with `## Decisions & Action Items` and `## Open Questions` |
| Podcast, audio essay | `podcast-notes` | thesis, arguments, stories, notable quotes, works mentioned | thematic sections; `## Mentioned` list |

**Gate:** every section has substantive prose, every embedded frame exists in `$OUT/slides/`, and all math and code fences are closed.

## 6. Review

Give the note to an independent reviewer with fresh context (a subagent or separate session; if neither exists, re-read it from disk against the sources yourself). The reviewer checks it against the transcript and keyframes:

1. **Grounded** — in at least three sections, every claim, quote, formula, and described visual traces to a transcript line or a frame, or is marked `Editor:`.
2. **Complete** — all outline sections in order with correct time ranges; no thin sections; genre blocks, Summary, and References present.
3. **Renders** — frontmatter parses, every embed and link resolves, LaTeX and code are valid, no placeholders remain.

Findings are `MUST-FIX`, `SHOULD-FIX`, or `NIT`. Fix and re-review until the verdict is `APPROVE` with no open `MUST-FIX`.

**Gate:** `APPROVE`. Then delete `$WORK` (unless asked to keep it) and report the note path, the sections covered, and every `[unclear]` passage.

## Special cases

- **Portable copy** — if the user wants one playable file, run this before deleting `$WORK`: `python3 "$SKILL/scripts/media.py" mux "$MEDIA" --subtitles "$SRT" --chapters "$WORK/sections/index.json" --out "$OUT/recording.mkv"`. It copies the recording without re-encoding, embedding the subtitles and one chapter per section.
- **Companion slides or PDF** — mine them for the Whisper prompt and prefer them to frames for static slide text (`pdftoppm -jpeg -r 150 slides.pdf "$WORK/page"` renders the pages); frames still show annotations, demos, and order.
- **Multi-part recording** — run steps 1–4 per part with `WORK="$OUT/.work/partN"`, then write one note with a heading per part; timestamps restart in each part.
- **Resuming** — keep what `$WORK` already holds and continue from the first gate that fails.
