![Shared Cross-Agent MCP Memory Suite](assets/banner.svg)

# Shared Cross-Agent MCP Memory Suite (`Claude Code` + `Antigravity CLI`)

> [!NOTE]
> **Personal wrapper suite — not an upstream fork.** This repository is an opinionated personal Fedora Linux setup and tooling suite built on top of [`doobidoo/mcp-memory-service`](https://github.com/doobidoo/mcp-memory-service), not the upstream project itself or a code fork of it. `./install.sh` installs upstream `mcp-memory-service[sqlite,ml]` via `uv` and adds local `systemd` units, agent hooks, backup/restore utilities, and Claude/Gemini history importers around it.

A unified, human-readable, and locally hosted long-term memory system for Fedora Linux powered by [`doobidoo/mcp-memory-service`](https://github.com/doobidoo/mcp-memory-service) over local HTTP (`127.0.0.1:8000`).

## Architecture

1. **Single Local Daemon (`mcp-memory.service`):** Runs `mcp-memory-service[sqlite,ml]` as a persistent `systemd` user service with `sqlite-vec` and local ONNX embeddings (`all-MiniLM-L6-v2`). Quality scoring uses the local `nvidia-quality-classifier-deberta` model (`MCP_QUALITY_LOCAL_MODEL`), because the default `ms-marco` cross-encoder only scores relevance to a search query and is skipped when there is none. The first evaluation exports the model to ONNX, which takes about a minute. The classifier rates prose quality, so terse operational notes score low; give the memories you rely on a thumbs-up with `memory_quality(action="rate")`, which outweighs the machine score. HTTP transport avoids SQLite lock contention when `claude` and `agy` run concurrently, while `X-Agent-ID` headers (`claude-code`, `antigravity-cli`, `*-harvest-approved`) track provenance. MCP servers are registered in `~/.claude.json` and `~/.gemini/config/mcp_config.json` (any stale entry in legacy `~/.gemini/antigravity-cli/mcp_config.json` is cleaned up).
2. **4-Tier Taxonomy:** Every record uses mandatory namespace tags:
   - **Tier:** `tier:profile`, `tier:semantic`, `tier:episodic`, `tier:procedural`
   - **Scope:** `scope:global` or `scope:project:<repo-name>`
   - **Status:** `status:active` or `status:superseded`
3. **Deterministic Startup Injection:**
   - **Claude Code:** Its `SessionStart` hook runs `sync-shared-memory-context` and prints active global and project memories directly into the session (capped at 20 records / 9,500 characters, with project records prioritised).
   - **Antigravity CLI:** The `agy-mem` wrapper runs `sync-shared-memory-context` to refresh `.ai-context/memory-context.md` (imported via `@.ai-context/memory-context.md` in `~/.gemini/GEMINI.md` and ignored globally via `~/.config/git/ignore`) before launching `agy`.
4. **Anti-Clutter Confirmation Gate:** Claude Code's `SessionEnd` hook (`claude-harvest-stage`) and the Gemini history harvester (`harvest-gemini-history` / `harvest_gemini.sh`) stage extracted candidates into `~/.local/share/mcp-memory-service/staging/candidates.jsonl` instead of writing directly to SQLite. Promote or discard items explicitly with `review-memory-candidates`, which honours `suggested_tier`, displays source provenance, handles server-side `HTTP 409` duplicate rejections gracefully, and rates approved memories thumbs-up (as do the installer's profile seeds and, per the agent protocol, any memory an agent writes after you approve it).
5. **Automated Backups & Human-Readable Exports:** `mcp-memory-backup.timer` runs daily online SQLite backups (`sqlite3.backup()`, 14-day retention) and renders deterministic Markdown and JSON snapshots to `~/.local/share/mcp-memory-backups/latest/`. Use `restore-mcp-memory` (`--dry-run` supported) to restore records from `memories.json`.

## Installed CLI Utilities (`~/.local/bin/`)

| Utility | Purpose |
| --- | --- |
| `sync-shared-memory-context` | Fetches active global + lowercased git-root project memories, writes `.ai-context/memory-context.md`, and prints it to stdout |
| `agy-mem` | Refreshes `.ai-context/memory-context.md` and launches `agy` |
| `backup-mcp-memory` | Runs online SQLite backup (`sqlite3.backup()`), exports JSON/Markdown, and prunes snapshots older than 14 days |
| `restore-mcp-memory` | Imports records from `memories.json` into the HTTP API, skipping duplicates (`--dry-run` supported) |
| `claude-harvest-stage` | Claude Code `SessionEnd` hook that calls `POST /api/harvest` (`dry_run: true`) and stages candidates |
| `harvest-gemini-history` | Extracts candidates from Antigravity CLI, Gemini CLI, and Google Takeout into `candidates.jsonl` |
| `review-memory-candidates` | Interactive promoter/discarder for `candidates.jsonl` with `suggested_tier` defaults, `HTTP 409` handling, and thumbs-up rating |

## Installation & Uninstallation

```sh
chmod +x install.sh uninstall.sh
./install.sh                # Installs service, CLI tools, hooks, and seeds 5 tier:profile rules
./install.sh --no-seed      # Same as above without seeding initial profile records

./uninstall.sh              # Removes service, CLI tools, hooks, and MCP entries; keeps DB & backups
./uninstall.sh --purge-data # Also deletes SQLite DB, staging queue, and backups
```

## Importing Claude Code auto-memory notes

`import_claude.sh` copies Claude Code's own notes (`~/.claude/projects/*/memory/*.md`) into the shared store:

```sh
./import_claude.sh --dry-run   # show what would be imported or skipped
./import_claude.sh
```

- **One memory per note:** the note body without its frontmatter, so each fact keeps its **Why:** and **How to apply:** lines. `MEMORY.md` index files and `~/.claude/CLAUDE.md` (already loaded every session) are not imported.
- **Tags:** the tier comes from the note's type (`user`/`feedback` → `tier:profile`, `project`/`reference` → `tier:semantic`), plus `status:active`, `claude-import` and `note:<note-name>`.
- **Scope:** `scope:project:<name>` uses the name the session-start hook looks up: the lowercased basename of the git top level of the session's working directory. The directory comes from the project's session transcripts or, failing that, from the folder name; a deleted repo keeps its full name (`ghost-docker`, not `docker`).
- **Curated memories win:** a note is skipped when any memory is already tagged `note:<note-name>`. After rewriting a note's content by hand, tag your version with `note:<note-name>` so the raw note is never imported beside it.
- Imported notes are not reviewed, so they are not rated; rate the ones you rely on.

## Harvesting Gemini history (`Antigravity CLI`, `Gemini CLI`, `Google Takeout`)

`harvest_gemini.sh` (installed as `harvest-gemini-history` by `./install.sh`) extracts durable memory candidates from all three Gemini history sources and stages them into `~/.local/share/mcp-memory-service/staging/candidates.jsonl` for approval with `review-memory-candidates`:

```sh
./harvest_gemini.sh --dry-run                                     # preview candidates from local sources
./harvest_gemini.sh --source antigravity --since 2026-01-01       # Antigravity CLI only
./harvest_gemini.sh --source gemini-cli                           # Gemini CLI only
./harvest_gemini.sh --source takeout --takeout ~/Downloads/takeout.zip --review
./harvest_gemini.sh --force                                       # ignore prior harvest state
```

- **Default discovery paths:**
  - **Antigravity CLI (`--source antigravity`):** `~/.gemini/antigravity-cli/brain/*/.system_generated/logs/` (prefers `transcript_full.jsonl` over `transcript.jsonl`). Ignores `GENERIC` tool outputs and `thinking` blocks; infers `scope:project:<name>` from git roots of tool-call paths.
  - **Gemini CLI (`--source gemini-cli`):** `~/.gemini/tmp/*/chats/` (`*.jsonl` and `*.json`, with `logs.json` fallback). Resolves project scope from `.project_root`, `../projects.json`, non-hash folder names, or tool-call paths; ignores thought parts and error messages.
  - **Google Takeout (`--source takeout --takeout PATH`):** accepts `MyActivity.json`, `MyActivity.html`, a Takeout `.zip`, or a directory (searched recursively, preferring `.json` over `.html` in the same folder). Defaults to `scope:global`.
- **Anti-clutter gate & idempotency:** extracted items are never written directly to SQLite. Candidates are deduplicated against active store memories (exact hash via `POST /api/search/by-tag` plus semantic near-duplicates via `POST /api/search`, configurable with `--similarity-threshold`, default `0.82`, `0` to disable, ignoring `status:superseded` entries), already-staged items, and `~/.local/share/mcp-memory-service/staging/gemini-harvest-state.json` so discarded items are not resurrected unless `--force` is passed.
- **Review integration:** `review-memory-candidates` displays the candidate's `source`, defaults to its `suggested_tier`, records `agent:<source>-harvest-approved`, handles server-side `HTTP 409` duplicate rejections gracefully, and rates approved memories thumbs-up.

## Testing

```sh
pytest -q
```

Runs the test suite in `test_memory_suite.py` against an in-memory mock HTTP server covering backup/restore, context sync, Claude/Gemini harvesting, semantic deduplication, review promotion (including `HTTP 409` handling), note import, and `install.sh`/`uninstall.sh`. Set `SHARED_MEMORY_BIN_DIR` to test scripts installed in a directory other than `~/.local/bin`.
