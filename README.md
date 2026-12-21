# occams-agentic

A lean, harness-agnostic framework for AI coding agents — universal instructions, media & knowledge skills, stdlib CLI tools, and a 3-layer Karpathy LLM wiki installed to `~/.agents/`.

## Quickstart

```bash
git clone https://github.com/nkoturovic/occams-agentic.git
cd occams-agentic

./bin/bootstrap.sh --dry-run    # Preview plan; writes nothing
./bin/bootstrap.sh              # Install to ~/.agents/
./bin/bootstrap.sh --update     # Idempotent in-place update
./bin/bootstrap.sh --uninstall  # Remove managed files only (keeps wiki/repos/scratch)
```

Requires `python3 >= 3.9` (stdlib only) for bootstrap and Python scripts; `ffmpeg` and a Whisper CLI are optional and needed only for media skills.

## What's Included

11 managed files installed to `~/.agents/` plus an install-once `wiki-template/`:

- **`AGENTS.md`** — Global harness-agnostic instructions with explicit precedence (project rules, session lead prompts, and project workflow skills always win), on-demand wiki reads, top-80-line `log.md` skimming, a no-auto-init / `legacy-frozen` guard, and a built-in adversarial review invariant.
- **Conventions (2):**
  - `conventions/principles.md` — 7 core behavioral rules (Context First → Anti-Loop Guard).
  - `conventions/skill-authoring.md` — Frontmatter, trigger, shadowing, and verification rules.
- **Media & Knowledge Skills (3):**
  - `skills/audio-analysis/SKILL.md` — Local speech-to-text via any Whisper backend (`whisper-cli`, `whisper-cpp`, `faster-whisper`, `whisper`, or optional `WHISPER_NIX_FLAKE`).
  - `skills/video-analysis/SKILL.md` — Native-first visual video reading with `analyze-video.py` and `lecture-media.py` fallbacks.
  - `skills/lecture-notes/SKILL.md` — 9-phase recorded lecture → structured Markdown/Obsidian study notes pipeline (LaTeX, diagrams, commentary, timestamps, quality review).
- **Scripts (5):**
  - `scripts/project-init.py` — Scaffolds root `AGENTS.md`, minimal `.agents/` workspace, and global wiki project entry (`--dry-run`, `--no-local`, `AGENTS_HOME`-aware).
  - `scripts/wiki-lint.py` — Validates wikilinks (raw-safe), orphans, frontmatter dates/`type:`, unexpected vault root junk dirs, and stale project pages (`--wiki-dir`, `--json`).
  - `scripts/transcribe` — Generic Whisper wrapper with auto-WAV conversion, format selection, and opt-in model download.
  - `scripts/analyze-video.py` — OpenRouter / OpenAI-compatible multimodal video & keyframe analyzer (`--compress`, `--keyframes`, `--json`).
  - `scripts/lecture-media.py` — Unified CLI with `scenes`, `fuse` (SRT/VTT/JSON), and `clips` subcommands.
- **`wiki-template/`** — Install-once 3-layer LLM wiki (`raw/` immutable → `wiki/` compiled → `AGENTS.md` schema). Preserved if `~/.agents/wiki/index.md` already exists.

## Optional Media Environment Variables

No API keys are required by default — transcription, scene detection, clipping, and native harness video reading run locally. Set these only if you use optional fallbacks (for example in `~/.config/secrets/env`, mode `600`):

| Variable | Used By | Purpose |
|----------|---------|---------|
| `WHISPER_MODEL` | `scripts/transcribe` | Default model name (default: `large-v3-turbo`) |
| `WHISPER_NIX_FLAKE` | `scripts/transcribe` | Optional Nix flake ref fallback when no Whisper CLI is on `PATH` |
| `OPENROUTER_API_KEY` | `scripts/analyze-video.py` | API key for default OpenRouter endpoint (`https://openrouter.ai/api/v1`) |
| `VIDEO_API_BASE` | `scripts/analyze-video.py` | Custom OpenAI-compatible multimodal base URL |
| `VIDEO_API_KEY` | `scripts/analyze-video.py` | API key override for `VIDEO_API_BASE` (`https://api.openai.com` also accepts `OPENAI_API_KEY`; ambient cloud keys apply to `https://` only) |
| `VIDEO_MODEL` | `scripts/analyze-video.py` | Model override (default: `google/gemini-2.5-flash`) |

## Multi-Harness Integration

| Harness | Wiring |
|---------|--------|
| **T3 Code** | Loads global `AGENTS.md` and universal `~/.agents/skills/` across hosted providers |
| **Antigravity** | Symlink `~/.agents/AGENTS.md` → `~/.gemini/AGENTS.md` and link desired skills into `~/.gemini/config/skills/` |
| **Codex** | Symlink `~/.agents/AGENTS.md` → `~/.codex/AGENTS.md`; reads `~/.agents/skills/` natively |
| **Pi** | Symlink `~/.agents/AGENTS.md` → `~/.pi/agent/AGENTS.md`; reads `~/.agents/skills/` natively |
| **OpenCode v2** | Add `"instructions": ["~/.agents/AGENTS.md"]` in `opencode.jsonc`; scans `~/.agents/skills/` natively |
| **Claude Code (optional opt-in)** | Import `@~/.agents/AGENTS.md` in `~/.claude/CLAUDE.md` only if you want global defaults in plain `claude` sessions (skip if an orchestrator manages its own prompts/skills) |

## Ownership, Safety & Uninstall

`bin/bootstrap.sh` tracks every managed file by SHA-256 in `~/.agents/.occams-agentic/manifest.json` (manifest v2):

- **Atomic per-file writes:** Same-directory `O_EXCL` temp file + mode preservation + atomic rename; skill directories are never swapped or recursively deleted.
- **Mode-700 backups & rotation:** Divergent destinations and user-edited pruned files are backed up to `.occams-agentic/backups/<UTC>/` (symlinks preserved as links) with mtime-ordered rotation keeping the newest 5 generations.
- **Strict manifest & symlink/FIFO safety:** Any invalid/traversal/control-byte manifest entry disables pruning for that run and repairs cleanly; symlinked section roots (`skills`, `scripts`, `conventions`, `.occams-agentic`, `backups`) fail fatally pre-write; symlinked skill roots/ancestors and special nodes (FIFOs/sockets/devices) are skipped and never claimed or hashed.
- **Unmanaged data stays untouched:** `wiki/`, `repos/`, `scratch/`, your own skills, and stray files are never modified or deleted — including on `./bin/bootstrap.sh --uninstall` (which validates all entries all-or-nothing before removing anything).

## Testing

```bash
bash tests/test-all.sh
```

## License

MIT
