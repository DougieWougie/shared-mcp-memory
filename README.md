# Shared Cross-Agent MCP Memory Suite (`Claude Code` + `Antigravity CLI`)

A unified, human-readable, and locally hosted long-term memory system for Fedora Linux powered by [`doobidoo/mcp-memory-service`](https://github.com/doobidoo/mcp-memory-service) over local HTTP (`127.0.0.1:8000`).

## Architecture

1. **Single Local Daemon (`mcp-memory.service`):** Runs `mcp-memory-service[sqlite,ml]` as a persistent `systemd` user service with `sqlite-vec` and local ONNX embeddings (`all-MiniLM-L6-v2`). Quality scoring uses the local `nvidia-quality-classifier-deberta` model (`MCP_QUALITY_LOCAL_MODEL`), because the default `ms-marco` cross-encoder only scores relevance to a search query and is skipped when there is none. The first evaluation exports the model to ONNX, which takes about a minute. The classifier rates prose quality, so terse operational notes score low; give the memories you rely on a thumbs-up with `memory_quality(action="rate")`, which outweighs the machine score. HTTP transport avoids SQLite lock contention when `claude` and `agy` run concurrently, while `X-Agent-ID` headers (`claude-code` vs. `antigravity-cli`) track provenance.
2. **4-Tier Taxonomy:** Every record uses mandatory namespace tags:
   - **Tier:** `tier:profile`, `tier:semantic`, `tier:episodic`, `tier:procedural`
   - **Scope:** `scope:global` or `scope:project:<repo-name>`
   - **Status:** `status:active` or `status:superseded`
3. **Deterministic Startup Injection (`@.ai-context/memory-context.md`):**
   - **Claude Code** runs `sync-shared-memory-context` automatically via its `SessionStart` hook.
   - **Antigravity CLI** runs the same sync via the `agy-mem` wrapper.
   - `.ai-context/memory-context.md` is ignored globally via `~/.config/git/ignore`.
4. **Anti-Clutter Confirmation Gate:** Claude Code's `SessionEnd` hook stages extracted candidates into `~/.local/share/mcp-memory-service/staging/candidates.jsonl` (`dry_run: true`) instead of writing directly to SQLite. Promote or discard items explicitly with `review-memory-candidates`. Promoting a candidate also rates it thumbs-up, and so does the installer's profile seeding and (per the CLAUDE.md protocol) any memory an agent writes after you approve it, so approved memories are not left at the classifier's low score.
5. **Automated Backups & Human-Readable Exports:** `mcp-memory-backup.timer` runs daily online SQLite backups (`sqlite3.backup()`) and renders deterministic Markdown and JSON snapshots to `~/.local/share/mcp-memory-backups/latest/`.

## Installation

```sh
chmod +x install.sh uninstall.sh
./install.sh            # Installs service, CLI tools, hooks, and seeds 5 tier:profile rules
./install.sh --no-seed  # Same as above without seeding initial profile records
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
