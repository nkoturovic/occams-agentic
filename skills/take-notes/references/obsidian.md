# Obsidian note definition

The note is a study companion to the recording: every section, slide, quote, and key statement is a link that makes the player jump to that moment; its properties feed Bases and Dataview; its key statements can be embedded in other notes. Follow this definition exactly in Obsidian mode; it replaces the **Markdown** format of `SKILL.md`.

Time links are played by the **Media Extended** plugin (clicking one opens the player in a split pane and seeks). Without it the note still reads correctly, but links open the file at 0:00: say so once if `.obsidian/plugins/media-extended/` is missing.

## Link targets

Write every target the way Obsidian itself would, never as an OS path:

- **`MEDIA`** — the recording's file name when it is unique in the vault (`Lecture 10.mp4`), otherwise its path from the vault root. Use one spelling throughout the note. A recording outside the vault cannot be linked: ask to move or link it in, or fall back to plain-text times.
- **Slides** — `slides/frame_NNN.jpg`, relative to the note.
- **Subtitles** — `<recording name>.srt` beside the recording; with several languages, `<recording name>.<lang>.srt` each. The player lists every track whose name starts with the recording's; viewers switch one on from the caption menu.

## Skeleton

```markdown
---
title: "Numerical differentiation"
type: lecture-notes
date: 2025-05-07
speakers: ["Ada Lovelace"]
duration: "2:08:42"
language: en
source: ["[[Lecture 10.mp4]]"]
transcript: ["[[Lecture 10.srt]]"]
series: "[[Numerical Methods]]"
episode: 10
tags: [lecture-notes, topic/numerical-differentiation, topic/taylor-series]
---

# Numerical differentiation

> [!abstract] Overview
> Three to five sentences: what the recording covers, in what order, and what the viewer takes away.
>
> - [[Lecture 10.mp4#t=00:00|00:00]] [[#Forward and backward differences]]
> - [[Lecture 10.mp4#t=15:17|15:17]] [[#Central difference]]

> [!info]- Recording
> ![[Lecture 10.mp4|350]]
> Transcript: [[Lecture 10.srt]]

## Forward and backward differences

[[Lecture 10.mp4#t=00:00|▶ 00:00 – 15:16]]

![[slides/frame_004.jpg|400]]
[[Lecture 10.mp4#t=02:10|▶ 02:10]] Taylor expansion around $x_0$

The lecturer derives the forward difference from the Taylor expansion and notes that its error is first order in $h$ ([[Lecture 10.mp4#t=03:42|03:42]]).

> [!important] Forward difference
> $$f'(x_0) \approx \frac{f(x_0+h)-f(x_0)}{h}$$

^forward-difference

> [!quote] Ada Lovelace, [[Lecture 10.mp4#t=09:48|09:48]]
> "It works either way, but this is more elegant."

---

## Central difference

[[Lecture 10.mp4#t=15:17|▶ 15:17 – 1:02:40]]

…

---

## Summary

- Five to ten takeaways, each one sentence.

## Related

- [[Lecture 09]] · [[Lecture 11]]
- [[Slides 10.pdf#page=4|Slides, p. 4]] — the derivation of the forward difference
```

## Rules

1. **Times.** Write `MM:SS` with two-digit minutes, and `H:MM:SS` past the hour, identically in the label and after `#t=`. Link the start only: a `,end` confines playback to that range.
2. **Three levels of time links.** The *chapter list* in the Overview callout (time, then the heading link); the *section line* under each heading (`▶ start – end`); and an *inline citation* `([[MEDIA#t=MM:SS|MM:SS]])` after every quote, key statement, and callout that reports something said. Never leave a time as plain text.
3. **Headings** are clean names — no numbers, no times — so heading links stay stable.
4. **Slides.** Embed at width 400 and caption each on the next line with the time it appears: `[[MEDIA#t=MM:SS|▶ MM:SS]]` plus a few words.
5. **Properties.** Metadata lives only in the frontmatter (no metadata table in the body). Links are quoted wikilinks so they stay clickable and survive renames. `source` and `transcript` are lists in playing order; `series`, `episode`, `date`, and `speakers` appear only when known. Tags are lowercase, hyphenated, nested with `/`, and never contain spaces or `#`.
6. **Callouts** have fixed meanings; their titles are written in the note's language.

   | Callout | Holds |
   |---|---|
   | `[!abstract]` | the overview and chapter list, once, at the top |
   | `[!info]-` | the recording: player and transcript, folded |
   | `[!important]` | a definition, theorem, formula, decision, or stated emphasis |
   | `[!note]` | what the speaker explains beyond the screen; `Editor:` clarifications |
   | `[!example]` | a worked example, demo, or code walk-through |
   | `[!tip]` | practical advice |
   | `[!warning]` | a pitfall, common mistake, limitation, or unclear audio |
   | `[!question]` | a question asked, with its answer |
   | `[!quote]` | a verified quote; the title is the speaker and the time link |
   | `[!todo]` | an action item, exercise, or follow-up |

7. **Reusable statements.** Give each definition, theorem, key formula, and decision a block ID: `^kebab-case-id` on its own line after the callout, with a blank line on both sides. Other notes can then link it (`[[Note#^id]]`) or embed it (`![[Note#^id]]`).
8. **Clips.** A moment that must be watched (a demo, a gesture at the board) may be embedded as `![[MEDIA#t=12:40,13:25|400]]`. Use at most a few per note: each embed loads a player.
9. **Companion slides.** Cite the page: `[[Slides 10.pdf#page=4|Slides, p. 4]]`.
10. **Language.** Everything the reader sees is in the recording's language: headings, prose, callout titles, captions. Property keys, `type`, and file names stay as defined here.
11. **Several recordings, one note.** Each time link targets the part it belongs to; separate the parts with `---` and a heading; keep one Summary and one Related section.
12. **Series.** The note that `series` links to is the course page. If it does not exist yet, create it with a sentence about the course and this block, which lists every note of the series from its properties (Bases, a core plugin). Never rewrite a page that exists.

    ```base
    filters: 'series == this'
    views:
      - type: table
        name: Episodes
        order:
          - episode
          - file.name
          - date
          - duration
          - speakers
        sort:
          - property: episode
            direction: ASC
    ```
