---
name: translate-media
description: >-
  Subtitles or a voice-over in another language. Use when a recording or subtitle file needs translating.
  Do not use for same-language subtitles (use audio-analysis) or notes (use take-notes).
compatibility: >
  Requires python3 3.9+. A recording without subtitles also needs bash, ffmpeg, and a
  Whisper backend. A voice-over needs ffmpeg and any text-to-speech command that writes a WAV.
---

# Translate Media

The translation is yours: meaning, register, and the terms the field really uses in the target language. The tools carry the timing and catch mechanical slips; they never translate. Subtitles come first — everything else is built from them.

`$SKILL` is this skill's directory (the folder holding this file); its tools, `scripts/subs.py`, `scripts/media.py`, and `scripts/transcribe`, list every option with `--help`. A step with a **Gate** is not done until the gate holds.

```bash
MEDIA=/abs/path/recording.mp4      # leave out --media below when only a subtitle file exists
FROM=es TO=en                      # spoken and target language codes
SRC="${MEDIA%.*}.srt"              # subtitles in the spoken language
WORK="${MEDIA%.*}-translation"     # brief, passages, voice script
```

Deliverable: `${MEDIA%.*}.$TO.srt` beside the recording, where players offer it as a language.

## 1. Source

Reuse subtitles in the spoken language when they exist (`python3 "$SKILL/scripts/media.py" probe "$MEDIA"` lists sidecar and embedded ones). Otherwise:

```bash
"$SKILL/scripts/transcribe" "$MEDIA" --language "$FROM" --output-dir "$(dirname "$SRC")"     # writes $SRC, replacing an older one
```

**Gate:** `$SRC` reads coherently to the end of the recording.

## 2. Brief

Gather what a human translator would ask for, cheapest first: notes already written from this recording, its slides or a handful of frames (`media.py scenes`), companion documents, what the user told you, then the subtitles themselves. Write `$WORK/brief.json`:

```json
{"source": "es", "target": "en", "variety": "US English", "purpose": "subtitles",
 "summary": "University lecture on numerical differentiation; one lecturer, informal but precise.",
 "speakers": [{"name": "Lecturer", "gender": "female", "addresses": "students, informally"}],
 "glossary": {"diferencia* progresiva*": "forward difference", "orden de precisión": "order of accuracy", "orden de Octave": "Octave command"},
 "keep": ["polyfit", "Octave"],
 "corrections": {"serie de Teilor": "serie de Taylor"}}
```

- `glossary` — source term to the established target term; `*` stands for any word ending. One word often needs several entries: *orden* is an "order" in one phrase and a "command" in another.
- `keep` — code, identifiers, and names that stay exactly as written.
- `corrections` — recognition slips in the source, repaired before anything is translated.
- `speakers` — gender and form of address decide verb forms, pronouns, and formality. If unknown, say so here; never guess.

Start from the brief of an earlier episode or language when one exists.

**Gate:** the recurring terms and every speaker are in the brief.

## 3. Split

```bash
python3 "$SKILL/scripts/subs.py" split "$SRC" --out "$WORK" --brief "$WORK/brief.json"
```

Writes passages `NN.txt` of numbered lines, `<id>| text`; lines starting with `~` are the previous passage's last lines, for continuity only. With notes at hand, add `--outline <outline.json>` to cut at their sections.

## 4. Translate

For each passage write `NN.$TO.txt` with the same ids — one worker per passage in parallel when the harness has subagents, each given the brief.

1. **Meaning first.** Read the whole passage, then say it the way a native speaker of that field would. Never mirror the source word order.
2. **Every id once.** A line carries what is being said at that moment. Move words to a neighbouring line when the target language orders them differently; leave a line empty when its content moved or was filler.
3. **Written for reading.** Drop false starts, fillers, and repetitions; aim for 84 characters or fewer per line where the speech allows.
4. **Brief before instinct.** Use its terms, kept strings, and speaker facts; add each new term decision to the glossary so it holds for the rest.
5. **Flag doubt.** End a line with `[?]` when the source is unclear or a choice is risky.

## 5. Join

```bash
python3 "$SKILL/scripts/subs.py" join "$SRC" --from "$WORK" --lang "$TO" --brief "$WORK/brief.json" --media "$MEDIA"
```

Builds the subtitle file on the source timings: long lines become several timed cues, each wrapped to two lines, and `--media` moves cues that start or end in silence onto the speech (subtitles written by `transcribe` already are). It stops if an id is missing or repeated, then lists what to look at: `doubt`, `glossary`, `keep`, `number`, `untranslated`, `fast`.

**Gate:** it exits 0 and every listed line is fixed or deliberately left.

## 6. Review

Give the result to an independent reviewer with fresh context (if there is none, re-read it from disk yourself), in two passes:

1. **As a viewer** — read only the translated file: unnatural phrasing, inconsistent terms, wrong register, lines that make no sense alone.
2. **Against the source** — three passages plus every `doubt` line: meaning, numbers, names, gender.

Findings are `MUST-FIX`, `SHOULD-FIX`, or `NIT`; fix and re-join until `APPROVE`.

**Gate:** `APPROVE`. Report the file and the ten lines most worth a native speaker's glance (time, line, why).

## Optional extras

- **One file with selectable languages** — the recording, untouched, plus every subtitle and audio track, each tagged with its language (from a `LANG=` prefix or a name like `talk.en.srt`):

  ```bash
  python3 "$SKILL/scripts/media.py" mux "$MEDIA" --subtitles "$FROM=$SRC" --subtitles "${MEDIA%.*}.$TO.srt" --out "$WORK/recording.mkv"
  ```

- **Voice-over** — spoken translation over the original, which stays audible underneath. Choose the best text-to-speech command available for the target language; quality differs widely between languages.

  ```bash
  python3 "$SKILL/scripts/subs.py" script "${MEDIA%.*}.$TO.srt" --out "$WORK/voice.$TO.srt"
  python3 "$SKILL/scripts/subs.py" speak "$WORK/voice.$TO.srt" --tts "piper -m voice.onnx -f {out}" --media "$MEDIA" --out "${MEDIA%.*}.$TO.m4a"
  python3 "$SKILL/scripts/media.py" mux "$MEDIA" --audio "${MEDIA%.*}.$TO.m4a" --subtitles "${MEDIA%.*}.$TO.srt" --out "$WORK/recording.mkv"
  ```

  `script` merges cues into whole sentences; before `speak`, rewrite its text for the ear (numbers, symbols, and abbreviations as words; nothing that only makes sense on screen). `speak` starts each line just after the speaker and lowers the original by 12 dB while the voice talks. Shorten every line it reports as too long. To check the voice, run `speak` without `--media` and transcribe the result back.

  Several speakers: give each a `"voice"` in the brief's `speakers` (one that fits their gender and age), open a script line with `Name:` where that person speaks, and run `speak` with `--tts "piper -m {voice} -f {out}" --voice <default voice> --brief "$WORK/brief.json"`. The name is not spoken; a line without one gets the default.

- **Serbian script** — `python3 "$SKILL/scripts/subs.py" translit "$SRC" --to latin --out "$WORK/latin.srt"` (or `--to cyrillic`).
