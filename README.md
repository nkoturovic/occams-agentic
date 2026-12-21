# occams-agentic

One `~/.agents/` directory shared by every AI coding agent on your machine: a single instruction file, a knowledge wiki that outlives the session, and skills that turn recordings into notes. One script installs it and links it into the harnesses you already use.

- **Rules written once.** Each harness looks for its own instruction file; here they all lead to one `AGENTS.md`.
- **Knowledge that lasts.** A plain-Markdown wiki the agents maintain, with a schema and a linter.
- **Skills that travel.** Every media skill is a self-contained directory that works when copied anywhere.
- **Nothing hidden.** Standard-library Python, a manifest of every installed file, and a backup before anything of yours is replaced.

## Install

```bash
git clone https://github.com/nkoturovic/occams-agentic.git
cd occams-agentic
./bin/bootstrap.sh --dry-run    # preview; writes nothing
./bin/bootstrap.sh              # install to ~/.agents/ and wire the harnesses it finds
```

Run it again after a `git pull` to update. `--uninstall` removes what it installed and keeps your wiki and your own skills.

| Option | Effect |
|---|---|
| `--force` | Replace harness files that exist and differ, after backing them up |
| `--with NAME` | Wire an opt-in harness (`--claude` is `--with claude`) |
| `--no-harness`, `--no-wiki` | Skip the harness wiring or the wiki |
| `AGENTS_HOME=<dir>` | Install somewhere other than `~/.agents/` |

Needs `bash` and `python3` 3.9 or later, with no packages to install. The media skills use a few [local tools](#tooling).

## What gets installed

22 managed files installed to `~/.agents/`, plus a wiki that is created once and never overwritten:

| Path | Contents |
|---|---|
| `AGENTS.md` | The instructions every harness loads |
| `conventions/` | Working principles and a guide to writing skills |
| `prompts/` | `notes`, `wiki`, `remember`, `wiki-lint`: slash commands where the harness has them |
| `skills/` | The skills below |
| `scripts/` | `project-init.py` (scaffold a project workspace) and `wiki-lint.py` (check the wiki) |
| `wiki/` | Sources in `raw/`, compiled pages, and a schema; copied from `wiki-template/` |

## Skills

**`take-notes` is the main one.** Point it at a recording of a lecture, talk, tutorial, meeting, or podcast and it writes notes you can study instead of rewatching: a section per topic with its time range, the slides that were on screen, and quotes checked against the transcript.

```text
lecture.mp4
lecture.srt            # the transcript; players load it as subtitles
lecture-notes/
├── <Title>.md         # the notes
└── slides/            # the frames they embed
```

Ask in plain words, or use `/notes lecture.mp4` where prompts are wired. Local tools do the measurable work (speech recognition, scene detection, checking every quote and link), the model reads the frames and writes, and an independent review closes the job. In an Obsidian vault with the Media Extended plugin, each section, slide, and quote links to its moment in the recording.

The other skills do one part of that job on their own, or extend it:

| Skill | Ask for | You get |
|---|---|---|
| `audio-analysis` | a transcript or subtitles | SRT, VTT, TXT, or JSON from local Whisper |
| `video-analysis` | what a video shows, or when | answers read from the frames: slides, on-screen text, UI flows, errors |
| `translate-media` | a recording in another language | translated subtitles on the original timings; optionally a voice-over |
| `t3-team` | a multi-model agent team in T3 Code | rosters across model families, review by a non-author |

### Standalone

The four media skills bundle their tools in their own `scripts/` (`transcribe` for speech, `media.py` for frames, clips, and tracks, `subs.py` for subtitles) and depend on nothing outside their directory, so each works without this framework:

```bash
cp -r skills/take-notes ~/.claude/skills/         # one skill into one harness
cp -r skills/take-notes <repo>/.agents/skills/    # shared with a team through a repository
```

Put the copy wherever your harness reads skills from. Every tool lists its options with `--help`.

## Tooling

| Tool | For | Choosing one |
|---|---|---|
| `ffmpeg` with `ffprobe` | every media skill | any recent build |
| A Whisper backend | transcripts | `pip install faster-whisper` on a CPU or an NVIDIA GPU; whisper.cpp on Apple Silicon |
| `yt-dlp` | a recording given as a URL | optional |
| A text-to-speech command | a voice-over | optional; anything that writes a WAV, such as Piper |

`skills/take-notes/scripts/transcribe --check` reports the backend and model a run would use, or what is missing. Nothing is installed for you: use your own package manager.

## Harnesses

A harness that reads `~/.agents/skills/` needs no wiring for skills. Everything else is declared in one place, [`harnesses.json`](harnesses.json): each harness's directory, the instruction file that should lead to `AGENTS.md`, and the directory that takes the prompts. The installer links those into the directories that already exist and never creates one.

Add a harness, or change a shipped one, in your own `~/.agents/harnesses.json`:

```json
{"acme": {"dir": ".acme", "instructions": "RULES.md", "prompts": "commands", "skills": "skills"}}
```

`skills` links each skill into a harness that does not read `~/.agents/skills/`; `"copy": true` writes files instead of links; `"opt_in": true` waits for `--with acme`; `"codex": null` switches a shipped entry off.

## Configuration

No API key is needed: transcription and scene detection run locally, and image-capable models read the frames themselves. Only `media.py analyze`, for models that cannot, calls an API (OpenRouter by default).

| Variable | Purpose |
|---|---|
| `WHISPER_MODEL`, `WHISPER_MODEL_DIR` | Whisper model (`large-v3-turbo`) and where whisper.cpp models live (`~/.local/share/whisper.cpp`) |
| `WHISPER_NIX_FLAKE` | Opt-in: run Whisper from a Nix flake when no backend is installed |
| `OPENROUTER_API_KEY`, `OPENAI_API_KEY` | Key for `analyze`, sent only to that provider |
| `VIDEO_API_BASE`, `VIDEO_API_KEY`, `VIDEO_MODEL` | Another OpenAI-compatible endpoint for `analyze`; loopback needs no key |

## Safety

- Every installed file is recorded by SHA-256 in `~/.agents/.occams-agentic/manifest.json`; a file is backed up before it is replaced, and one you edited before it is removed.
- `wiki/`, `repos/`, `scratch/`, and your own skills are never touched. A harness file that exists and differs is left alone without `--force`.
- Writes are atomic, and the installer refuses to write through a symlinked directory.
- `--uninstall` also takes back what it wired into harness directories, but only a link that resolves into `~/.agents/` or a copy still identical to the installed file, and it deletes the backups.

## Tests

```bash
bash tests/test-all.sh
```

Hermetic: a sandboxed `HOME`, mock backends, loopback-only HTTP. It runs every command the media skills document from a bare copy of each skill; cases that need a real `ffmpeg` run when it is installed.

## License

MIT
