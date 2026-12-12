# Shared Cross-Agent MCP Memory Suite (`Claude Code` + `Antigravity CLI`)

A unified, human-readable, and locally hosted long-term memory system for Fedora Linux powered by [`doobidoo/mcp-memory-service`](https://github.com/doobidoo/mcp-memory-service) over local HTTP (`127.0.0.1:8000`).

## Architecture

1. **Single Local Daemon (`mcp-memory.service`):** Runs `mcp-memory-service[sqlite]` as a persistent `systemd` user service with `sqlite-vec` and local ONNX embeddings (`all-MiniLM-L6-v2`). HTTP transport avoids SQLite lock contention when `claude` and `agy` run concurrently, while `X-Agent-ID` headers (`claude-code` vs. `antigravity-cli`) track provenance.
2. **4-Tier Taxonomy:** Every record uses mandatory namespace tags:
   - **Tier:** `tier:profile`, `tier:semantic`, `tier:episodic`, `tier:procedural`
   - **Scope:** `scope:global` or `scope:project:<repo-name>`
   - **Status:** `status:active` or `status:superseded`
3. **Deterministic Startup Injection (`@.ai-context/memory-context.md`):**
   - **Claude Code** runs `sync-shared-memory-context` automatically via its `SessionStart` hook.
   - **Antigravity CLI** runs the same sync via the `agy-mem` wrapper.
   - `.ai-context/memory-context.md` is ignored globally via `~/.config/git/ignore`.
4. **Anti-Clutter Confirmation Gate:** Claude Code's `SessionEnd` hook stages extracted candidates into `~/.local/share/mcp-memory-service/staging/candidates.jsonl` (`dry_run: true`) instead of writing directly to SQLite. Promote or discard items explicitly with `review-memory-candidates`.
5. **Automated Backups & Human-Readable Exports:** `mcp-memory-backup.timer` runs daily online SQLite backups (`sqlite3.backup()`) and renders deterministic Markdown and JSON snapshots to `~/.local/share/mcp-memory-backups/latest/`.

## Installation

```sh
chmod +x install.sh uninstall.sh
./install.sh            # Installs service, CLI tools, hooks, and seeds 5 tier:profile rules
./install.sh --no-seed  # Same as above without seeding initial profile records
