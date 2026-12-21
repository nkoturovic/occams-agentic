# occams-agentic

A slim personal setup shared by every AI coding agent on your machine. Rules, knowledge, and skills live once in `~/.agents/`; one script links them into the harnesses you already use: Codex, GitHub Copilot, Antigravity, Gemini CLI, OpenCode, Pi, Octet, and, if you ask for it, Claude Code.

- **One set of rules.** Each harness looks for its own instruction file; here they lead to the same short `AGENTS.md`.
- **Memory that outlives the session.** A plain-Markdown wiki the agents maintain, with a schema and a linter.
- **Skills that stand alone.** Each is a directory that carries its own tools and works wherever you copy it.
- **Little to load, nothing hidden.** About 3 KB enters a session; the rest is read when a task needs it. It is all plain files, bash, and standard-library Python.

## Install

```bash
git clone https://github.com/nkoturovic/occams-agentic.git
cd occams-agentic
./bin/bootstrap.sh --dry-run    # preview; writes nothing
./bin/bootstrap.sh              # install to ~/.agents/ and wire the harnesses it finds
```

All it needs is `bash` and `python3` 3.9 or later. Run it again after a `git pull` to update.

| Option | Effect |
|---|---|
| `--with claude` | Also wire Claude Code: instructions, commands, and skills. Repeat it when you update, so that new files are linked too |
| `--force` | Back up and replace harness files that exist and differ |
| `--no-harness`, `--no-wiki` | Leave out the harness wiring or the wiki |
| `--uninstall` | Remove what was installed and wired; your wiki, your own skills, and files you edited stay |
| `AGENTS_HOME=<dir>` | Install somewhere other than `~/.agents/`, without wiring any harness |

## What you get

21 managed files, and a wiki that is created once and then yours:

```text
~/.agents/
├── AGENTS.md       the rules every harness loads
├── conventions/    working principles, and how to write a skill
├── prompts/        slash commands, for harnesses that have them
├── scripts/        project-init.py and wiki-lint.py
├── skills/         the suite below, beside your own
├── wiki/           sources, compiled pages, and the schema agents follow; opens in Obsidian
├── repos/          reference clones
└── scratch/        throwaway files
```

Day to day, four slash commands do most of the work. In a harness without them, ask in plain words:

```text
/wiki              what the wiki knows about this project
/remember          save what this session learned
/wiki-lint         find dead links, orphans, and stale pages
/notes talk.mp4    turn a recording into notes
```

To give a project its own wiki page and a gitignored `.agents/` workspace, run `python3 ~/.agents/scripts/project-init.py` in it.

## Skills

The current suite covers media and notes:

| Skill | You want | You get |
|---|---|---|
| `audio-analysis` | what was said | a transcript or subtitles: SRT, VTT, TXT, or JSON |
| `video-analysis` | what was shown, or when | answers read from the frames: slides, on-screen text, UI flows, errors |
| `take-notes` | notes or a write-up | a section per topic with its time range, the slides shown, and checked quotes; for Obsidian or plain Markdown |
| `translate-media` | another language | translated subtitles on the original timings; optionally a voice-over |

Local tools do the measurable work (speech recognition, scene detection, checking every quote and link); the model reads the frames and writes. No API key is needed: only `media.py analyze`, a fallback for models that cannot view images, calls an API.

The suite needs `ffmpeg` and, for speech, a Whisper backend: `pip install faster-whisper` on a CPU or an NVIDIA GPU, whisper.cpp on Apple Silicon. Two tools are optional: `yt-dlp` for a recording given as a URL, and a text-to-speech command such as Piper for a voice-over. `skills/audio-analysis/scripts/transcribe --check` reports what is missing; `--help` on any tool lists its options and environment variables.

A skill depends on nothing outside its directory, so you can also take just one:

```bash
cp -r skills/<name> ~/.claude/skills/         # into one harness
cp -r skills/<name> <repo>/.agents/skills/    # into a repository, for a whole team
```

## Harnesses

A harness is an entry in [`harnesses.json`](harnesses.json), not code: its directory, the instruction file that should lead to `AGENTS.md`, and the directory for prompts. The installer wires only the harnesses whose directory already exists. Most of them read `~/.agents/skills/` themselves, so skills need no wiring there.

To add a harness, or change a shipped one, write your own `~/.agents/harnesses.json`:

```json
{"acme": {"dir": ".acme", "instructions": "RULES.md", "prompts": "commands", "skills": "skills"}}
```

`skills` links each skill into a harness that does not read `~/.agents/skills/`; `"copy": true` writes files instead of links; `"opt_in": true` waits for `--with acme`; `"codex": null` switches a shipped entry off.

OpenCode's instructions are yours to set: add `~/.agents/AGENTS.md` to `instructions` in its configuration.

## Safety

- `wiki/`, `repos/`, `scratch/`, and your own skills are never touched, and a harness file that exists and differs is left alone without `--force`.
- Every installed file is recorded by SHA-256 in `~/.agents/.occams-agentic/manifest.json`. An update backs up each file it replaces, and any edited file it drops; the last five backups are kept.
- Writes are atomic, and the installer refuses to write through a symlinked directory, `~/.agents/` itself included.
- The manifest also records each link and copy placed in a harness. Only those are taken back, by `--uninstall` or by an update that drops their source, and only while unchanged; anything else that leads to `~/.agents/` is listed as `KEEP` and left to you.
- `--uninstall` removes only what is still as installed. It deletes the backups.

## Tests

```bash
bash tests/test-all.sh
```

Hermetic: a sandboxed `HOME`, mock backends, loopback-only HTTP. The suite runs every command the skills document from a bare copy of each skill; cases that need a real `ffmpeg` run when it is installed.

## License

MIT
