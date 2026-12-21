# occams-agentic

A lean, harness-agnostic framework for AI coding agents — universal instructions, media & knowledge skills, stdlib CLI tools, and a 3-layer Karpathy LLM wiki installed to `~/.agents/`.

## Quickstart

```bash
git clone https://github.com/nkoturovic/occams-agentic.git
cd occams-agentic

./bin/bootstrap.sh --dry-run    # Preview plan; writes nothing
./bin/bootstrap.sh              # Install to ~/.agents/ & wire detected harnesses
./bin/bootstrap.sh --update     # Idempotent in-place update
./bin/bootstrap.sh --uninstall  # Remove managed files only (keeps wiki/repos/scratch)
```

Optional flags: `--force` (back up and overwrite conflicting harness files), `--no-wiki` (skip wiki template), `--no-harness` (skip harness wiring), `--claude` (opt-in `~/.claude/CLAUDE.md` symlink), `AGENTS_HOME=/custom/path`.

Requires `python3 >= 3.9` (stdlib only). `ffmpeg` and a Whisper CLI or Python `faster-whisper` are optional and needed only for media skills.

## What's Included

11 managed files installed to `~/.agents/` plus an install-once `wiki-template/`:

- **`AGENTS.md`** — Global harness-agnostic instructions (explicit precedence, on-demand wiki reads, top-80-line `log.md` skim, `legacy-frozen` guard, adversarial review invariant, security/attribution floor).
- **Conventions (2):** `principles.md` (7 behavioral principles) and `skill-authoring.md` (frontmatter, triggers, shadowing).
- **Skills (3):** `audio-analysis` (local Whisper transcription), `video-analysis` (native-first + API/local keyframe fallbacks), `take-notes` (9-phase multi-genre audio/video → Clean Markdown or Obsidian notes pipeline).
- **Scripts (5):**
  - `project-init.py` — Scaffolds root `AGENTS.md`, minimal `.agents/`, and global wiki entry (`--dry-run`, `--no-local`, protected-path & `legacy-frozen`/git-tracked guards).
  - `wiki-lint.py` — Validates wikilinks (raw-safe, ambiguous-link detection), orphans, frontmatter dates/`type:`/`related:`/`sources:`, root junk dirs, and git-HEAD staleness (`--wiki-dir`, `--json`).
  - `transcribe` — Generic Whisper wrapper (`whisper-cli`/`whisper-cpp` → Python `faster_whisper` → `whisper-ctranslate2`/`whisper` → opt-in `WHISPER_NIX_FLAKE`) with auto-WAV conversion, `--denoise`, PCI-matched Vulkan ICD detection, and signal-safe temp cleanup.
  - `analyze-video.py` — OpenRouter / OpenAI-compatible multimodal analyzer (`--compress`, 1080p JPEG `--keyframes` with timestamps, `--json`, keyless loopback support, HTTPS-only ambient cloud keys).
  - `media-notes.py` — Unified `probe` (stream/duration/Obsidian vault/sample frames), 1-pass `scenes`, `fuse` (optional `--scenes`, SRT/VTT/JSON), and bounded `clips` CLI.
- **`wiki-template/`** — Install-once 3-layer LLM wiki (`raw/` immutable → `wiki/` compiled → `AGENTS.md` schema). Preserved if `~/.agents/wiki/index.md` exists.

## Multi-Harness Integration

`./bin/bootstrap.sh` automatically wires detected harnesses whose config directory already exists (never creating directories for uninstalled harnesses; pass `--no-harness` to skip):

| Harness | Wiring |
|---------|--------|
| **Antigravity & Gemini CLI** | Auto-symlinks `~/.gemini/GEMINI.md` → `~/.agents/AGENTS.md` when `~/.gemini/` exists |
| **Codex** | Auto-symlinks `~/.codex/AGENTS.md` → `~/.agents/AGENTS.md` when `~/.codex/` exists; reads `~/.agents/skills/` natively |
| **Pi** | Auto-symlinks `~/.pi/agent/AGENTS.md` → `~/.agents/AGENTS.md` when `~/.pi/agent/` exists; reads `~/.agents/skills/` natively |
| **OpenCode v2 / `occams-code`** | Reads `~/.agents/AGENTS.md` via `instructions` in `opencode.jsonc`; scans `~/.agents/skills/` natively (no symlink needed) |
| **Octet / `occams-octet`** | Auto-syncs `~/.octet/AGENTS.md` as an atomic regular-file copy (`O_NOFOLLOW`-safe, atomically replacing any accidental symlink) when `~/.octet/` exists; reads `~/.agents/skills/` natively |
| **T3 Code** | Loads global `AGENTS.md` and `~/.agents/skills/` across hosted providers natively |
| **Claude Code (opt-in `--claude`)** | Never touched by default; pass `--claude` to symlink `~/.claude/CLAUDE.md` → `~/.agents/AGENTS.md` when `~/.claude/` exists |

## Optional Media Environment Variables

No API keys are required by default — transcription, scene detection, clipping, and native harness video reading run locally:

| Variable | Used By | Purpose |
|----------|---------|---------|
| `WHISPER_MODEL` | `transcribe` | Default Whisper model (default: `large-v3-turbo`) |
| `WHISPER_NIX_FLAKE` | `transcribe` | Opt-in Nix flake fallback when no local Whisper backend is available |
| `OPENROUTER_API_KEY` | `analyze-video.py` | Ambient key for `https://openrouter.ai/api/v1` (`https://` only) |
| `OPENAI_API_KEY` | `analyze-video.py` | Ambient key for `https://api.openai.com` (`https://` only) |
| `VIDEO_API_BASE`, `VIDEO_API_KEY` | `analyze-video.py` | Custom OpenAI-compatible multimodal endpoint (`127.0.0.1`/`localhost`/`::1` keyless) and explicit key |
| `VIDEO_MODEL` | `analyze-video.py` | Model override (default: `~google/gemini-flash-latest`) |

## Ownership, Safety & Uninstall

`bin/bootstrap.sh` tracks every managed file by SHA-256 in `~/.agents/.occams-agentic/manifest.json` (manifest v2):
- **Atomic writes & backups:** Same-directory `O_EXCL` temp file + mode preservation + atomic `os.replace`; divergent files, user-edited pruned files, and forced harness replacements back up to mode-700 `.occams-agentic/backups/<UTC>/` (symlinks preserved as links; newest 5 kept by mtime).
- **Strict safety guards:** Invalid/traversal/control-byte manifest entries disable pruning and repair cleanly; symlinked section roots fail fatally pre-write; symlinked skill ancestors and special files (FIFOs/sockets/devices) are skipped safely without hanging or claiming.
- **Unmanaged data untouched:** `wiki/`, `repos/`, `scratch/`, your own skills, and harness configs outside `~/.agents/` survive `--uninstall` (validated all-or-nothing pre-delete).

## Testing

```bash
bash tests/test-all.sh
```

## License

MIT
