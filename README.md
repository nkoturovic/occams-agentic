# occams-agentic

A lean, harness-agnostic framework for AI coding agents — universal instructions, reusable prompts, media & orchestration skills, stdlib CLI tools, and a 3-layer Karpathy LLM wiki installed to `~/.agents/`.

## Quickstart

```bash
git clone https://github.com/nkoturovic/occams-agentic.git
cd occams-agentic

./bin/bootstrap.sh --dry-run    # Preview plan; writes nothing
./bin/bootstrap.sh              # Install to ~/.agents/ & wire detected harnesses
./bin/bootstrap.sh --update     # Idempotent in-place update
./bin/bootstrap.sh --uninstall  # Remove managed files only (keeps wiki/repos/scratch)
```

Optional flags: `--force` (back up and overwrite conflicting harness files), `--no-wiki` (skip wiki template), `--no-harness` (skip harness wiring), `--with NAME` (wire an opt-in harness; `--claude` is `--with claude`), `AGENTS_HOME=/custom/path`.

Requires `python3 >= 3.9` (stdlib only). `ffmpeg` and a Whisper backend (whisper.cpp, Python `faster-whisper`, or a `whisper` CLI) are optional and needed only for the media skills.

## What's Included

22 managed files installed to `~/.agents/` plus an install-once `wiki-template/`:

- **`AGENTS.md`** — Global harness-agnostic instructions (explicit precedence, on-demand wiki reads, top-80-line `log.md` skim, `legacy-frozen` guard, adversarial review invariant, security/attribution floor).
- **Conventions (2):** `principles.md` (7 behavioral principles) and `skill-authoring.md` (frontmatter, triggers, shadowing).
- **Prompts (4):** `notes`, `wiki`, `remember`, and `wiki-lint` — minimal `description:`-only slash-command prompts installed to `~/.agents/prompts/` and wired into OpenCode, Pi, and Octet.
- **Skills (5):** each a self-contained directory (`SKILL.md` + bundled `scripts/` and `references/`) — see [Standalone Media Skills](#standalone-media-skills).
  - `audio-analysis` — local Whisper speech-to-text into SRT/VTT/TXT/JSON. Bundles `transcribe`.
  - `video-analysis` — what a video shows: native reading, adaptive scene keyframes, bounded clips, or a multimodal API. Bundles `media.py`.
  - `take-notes` — recording → Markdown or Obsidian notes in six gated steps (probe, transcript, scenes, outline, write, review), plus player-ready subtitles; in a vault, every section, slide, and quote is a clickable time link. Bundles both tools.
  - `translate-media` — what is said, in another language: context-aware subtitles with the source timings, then optionally a voice-over and a multi-language file. Bundles both tools plus `subs.py`.
  - `t3-team` — multi-model, cross-family agent teams inside T3 Code with `frontier`/`budget`/`local`/`cross-family` rosters, worktree isolation, and non-author adversarial review.
- **Scripts (2):** framework tools in `~/.agents/scripts/`.
  - `project-init.py` — Scaffolds root `AGENTS.md`, minimal `.agents/`, and global wiki entry (`--dry-run`, `--no-local`, protected-path & `legacy-frozen`/git-tracked guards).
  - `wiki-lint.py` — Validates wikilinks (raw-safe, ambiguous-link detection), orphans, frontmatter dates/`type:`/`related:`/`sources:`, root junk dirs, and git-HEAD staleness (`--wiki-dir`, `--json`).
- **`wiki-template/`** — Install-once 3-layer LLM wiki (`raw/` immutable → `wiki/` compiled → `AGENTS.md` schema). Preserved if `~/.agents/wiki/index.md` exists.

## Harnesses

Skills need no wiring wherever a harness reads `~/.agents/skills/` (Codex, GitHub Copilot, Pi, OpenCode, Octet, T3 Code). The rest is data: `harnesses.json` names each harness's config directory and what belongs in it, and `bootstrap.sh` applies it to the directories that already exist — it never creates one.

| Harness | Directory | Instructions | Prompts |
|---------|-----------|--------------|---------|
| Antigravity / Gemini CLI | `~/.gemini` | `GEMINI.md` | — |
| Codex | `~/.codex` | `AGENTS.md` | — |
| GitHub Copilot | `~/.copilot` | `copilot-instructions.md` | — |
| Pi | `~/.pi/agent` | `AGENTS.md` | `prompts/` |
| OpenCode | `~/.config/opencode` | via `instructions` in `opencode.jsonc` | `commands/` |
| Octet | `~/.octet` | `AGENTS.md` | `prompts/` |
| Claude Code | `~/.claude` | `CLAUDE.md`, only with `--claude` | — |

Instructions and prompts are symlinks into `~/.agents/` (regular-file copies for Octet, which refuses links). Any other harness is one entry in your own `~/.agents/harnesses.json`:

```json
{"acme": {"dir": ".acme", "instructions": "RULES.md", "prompts": "commands", "skills": "skills"}}
```

`skills` links every skill into a harness that does not read `~/.agents/skills/`; `"copy": true` writes files instead of links; `"opt_in": true` waits for `--with acme`; `"codex": null` switches a default off.

## Standalone Media Skills

`audio-analysis`, `video-analysis`, `take-notes`, and `translate-media` depend on nothing outside their own directory, so any of them can be copied alone into any harness or machine without installing occams-agentic:

```bash
cp -r skills/take-notes ~/.claude/skills/              # one skill, one harness
cp -r skills/*-analysis skills/take-notes skills/translate-media <repo>/.agents/skills/   # a team repository or a work setup
```

A repository's `.agents/skills/` is read by the same harnesses that read `~/.agents/skills/`; Copilot also reads `.github/skills/` and Claude Code `.claude/skills/`. To carry the whole framework instead, run `./bin/bootstrap.sh` on the other machine, or install it into any directory with `AGENTS_HOME=<dir> ./bin/bootstrap.sh --no-harness`.

| Tool | Bundled in | Does |
|------|------------|------|
| `scripts/transcribe` | `audio-analysis`, `take-notes`, `translate-media` | Whisper wrapper (`whisper-cli`/`whisper-cpp` → Python `faster_whisper` → `whisper-ctranslate2`/`whisper` → opt-in `WHISPER_NIX_FLAKE`): auto-WAV conversion, `--denoise`, vocabulary `--prompt`, signal-safe temp cleanup; stdout lists only the files written |
| `scripts/media.py` | `video-analysis`, `take-notes`, `translate-media` | Stdlib + ffmpeg toolkit: `probe` (streams, subtitles, Obsidian vault, sample frames), `scenes` (noise-adaptive scene keyframes taken just before each change), `clip` (size-bounded excerpt), `fuse` (outline + transcript + scenes → verified per-section bundles), `mux` (one playable copy with subtitle and audio tracks per language and a chapter per section), `analyze` (OpenAI-compatible multimodal API, keyless loopback) |
| `scripts/subs.py` | `translate-media` | Stdlib subtitle toolkit: `split` (numbered passages for the translator), `join` (source timings kept, cues snapped out of silence, glossary/number/reading-speed checks), `translit` (Serbian Cyrillic ↔ Latin), `script` and `speak` (voice-over with any text-to-speech command, mixed over the lowered original) |

Each tool is one file vendored byte-identically into the skills that use it; `tests/test-all.sh` fails if the copies drift and proves every skill works from a bare copy of its directory.

Upgrading from v2.1: the media tools used to live in `~/.agents/scripts/`; `--update` prunes those copies and installs the bundled ones. Harness prompt files you already had are left alone unless they match the new ones — pass `--force` to back them up and replace them.

No API keys are required by default — transcription, scene detection, clipping, and native frame or video reading run locally:

| Variable | Used By | Purpose |
|----------|---------|---------|
| `WHISPER_MODEL` | `transcribe` | Default Whisper model (default: `large-v3-turbo`) |
| `WHISPER_MODEL_DIR` | `transcribe` | Directory holding whisper.cpp `ggml-*.bin` models (default: `~/.local/share/whisper.cpp`) |
| `WHISPER_NIX_FLAKE` | `transcribe` | Opt-in Nix flake fallback when no local Whisper backend is available |
| `OPENROUTER_API_KEY` | `media.py analyze` | Ambient key for `https://openrouter.ai/api/v1` (`https://` only) |
| `OPENAI_API_KEY` | `media.py analyze` | Ambient key for `https://api.openai.com` (`https://` only) |
| `VIDEO_API_BASE`, `VIDEO_API_KEY` | `media.py analyze` | Custom OpenAI-compatible multimodal endpoint (`127.0.0.1`/`localhost`/`::1` keyless) and explicit key |
| `VIDEO_MODEL` | `media.py analyze` | Model override (default: `~google/gemini-flash-latest`) |

## Ownership, Safety & Uninstall

`bin/bootstrap.sh` tracks every managed file by SHA-256 in `~/.agents/.occams-agentic/manifest.json` (manifest v2):
- **Atomic writes & backups:** Same-directory `O_EXCL` temp file + mode preservation + atomic `os.replace`; divergent files, user-edited pruned files, and forced harness replacements back up to mode-700 `.occams-agentic/backups/<UTC>/` (symlinks preserved as links; newest 5 kept by mtime).
- **Strict safety guards:** Invalid/traversal/control-byte manifest entries disable pruning and repair cleanly; symlinked section roots fail fatally pre-write; symlinked skill ancestors and special files (FIFOs/sockets/devices) are skipped safely without hanging or claiming.
- **Unmanaged data untouched:** `wiki/`, `repos/`, `scratch/`, your own skills, and harness configs outside `~/.agents/` survive `--uninstall` (validated all-or-nothing pre-delete).

## Testing

```bash
bash tests/test-all.sh
```

Hermetic (sandboxed `HOME`, mock backends, loopback-only HTTP): the bootstrap lifecycle and harness wiring, both media tools, vendored-copy parity, and every command the media skills document — executed from a bare copy of each skill.

## License

MIT
