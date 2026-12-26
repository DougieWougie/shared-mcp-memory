#!/bin/sh
set -eu

# ==============================================================================
# Shared Cross-Agent MCP Memory Suite Uninstaller
# Usage:
#   ./uninstall.sh               # Removes services, scripts & configs; keeps DB/backups
#   ./uninstall.sh --purge-data  # Also deletes SQLite DB, staging, and backups
# ==============================================================================

PURGE_DATA="0"
for arg in "$@"; do
    case "${arg}" in
        --purge-data) PURGE_DATA="1" ;;
        -h|--help)
            printf "Usage: %s [--purge-data]\n" "$(basename "$0")"
            exit 0
            ;;
        *)
            printf "Unknown option: %s\n" "${arg}" >&2
            exit 1
            ;;
    esac
done

BIN_DIR="${HOME}/.local/bin"
DATA_DIR="${HOME}/.local/share/mcp-memory-service"
BACKUP_ROOT="${HOME}/.local/share/mcp-memory-backups"
SYSTEMD_USER_DIR="${HOME}/.config/systemd/user"

CLAUDE_CONFIG="${HOME}/.claude.json"
CLAUDE_SETTINGS="${HOME}/.claude/settings.json"
CLAUDE_MD="${HOME}/.claude/CLAUDE.md"
AGY_CONFIG="${HOME}/.gemini/config/mcp_config.json"
AGY_LEGACY_CONFIG="${HOME}/.gemini/antigravity-cli/mcp_config.json"
GEMINI_MD="${HOME}/.gemini/GEMINI.md"

printf "==> [1/4] Stopping and removing systemd user units...\n"
systemctl --user disable --now mcp-memory-backup.timer 2>/dev/null || true
systemctl --user stop mcp-memory-backup.service 2>/dev/null || true
systemctl --user disable --now mcp-memory.service 2>/dev/null || true

rm -f "${SYSTEMD_USER_DIR}/mcp-memory-backup.timer" \
      "${SYSTEMD_USER_DIR}/mcp-memory-backup.service" \
      "${SYSTEMD_USER_DIR}/mcp-memory.service"
systemctl --user daemon-reload 2>/dev/null || true

printf "==> [2/4] Removing CLI wrapper scripts and uv tool...\n"
rm -f "${BIN_DIR}/sync-shared-memory-context" \
      "${BIN_DIR}/agy-mem" \
      "${BIN_DIR}/backup-mcp-memory" \
      "${BIN_DIR}/restore-mcp-memory" \
      "${BIN_DIR}/claude-harvest-stage" \
      "${BIN_DIR}/review-memory-candidates" \
      "${BIN_DIR}/harvest-gemini-history"

if command -v uv >/dev/null 2>&1; then
    uv tool uninstall mcp-memory-service 2>/dev/null || true
fi

printf "==> [3/4] Cleaning MCP entries, hooks, and instruction blocks...\n"
if command -v python3 >/dev/null 2>&1; then
    python3 - "${CLAUDE_CONFIG}" "${CLAUDE_SETTINGS}" "${AGY_CONFIG}" "${AGY_LEGACY_CONFIG}" "${CLAUDE_MD}" "${GEMINI_MD}" "${BIN_DIR}" <<'PYEOF'
import json
import os
import shutil
import sys
from datetime import datetime
from pathlib import Path

claude_cfg_path, claude_settings_path, agy_cfg_path, agy_legacy_cfg_path, claude_md_path, gemini_md_path, bin_dir = sys.argv[1:8]

def backup_file(path_str):
    if os.path.exists(path_str):
        shutil.copy2(path_str, f"{path_str}.uninstall.bak.{datetime.now().strftime('%Y%m%d%H%M%S')}")

# Clean mcpServers["shared-memory"]
for cfg_path in [claude_cfg_path, agy_cfg_path, agy_legacy_cfg_path]:
    if os.path.exists(cfg_path):
        with open(cfg_path, "r", encoding="utf-8") as f:
            raw = f.read().strip()
        if raw:
            data = json.loads(raw)
            if isinstance(data.get("mcpServers"), dict) and "shared-memory" in data["mcpServers"]:
                backup_file(cfg_path)
                data["mcpServers"].pop("shared-memory", None)
                with open(cfg_path, "w", encoding="utf-8") as f:
                    json.dump(data, f, indent=2)
                    f.write("\n")

# Clean Claude hooks
if os.path.exists(claude_settings_path):
    backup_file(claude_settings_path)
    with open(claude_settings_path, "r", encoding="utf-8") as f:
        raw = f.read().strip()
    if raw:
        settings = json.loads(raw)
        hooks = settings.get("hooks", {})
        managed_cmds = {f"{bin_dir}/sync-shared-memory-context", f"{bin_dir}/claude-harvest-stage"}
        for event_name in ["SessionStart", "SessionEnd"]:
            if event_name in hooks and isinstance(hooks[event_name], list):
                cleaned_entries = []
                for entry in hooks[event_name]:
                    remaining_hooks = [
                        h for h in entry.get("hooks", [])
                        if h.get("command") not in managed_cmds
                    ]
                    if remaining_hooks:
                        entry["hooks"] = remaining_hooks
                        cleaned_entries.append(entry)
                if cleaned_entries:
                    hooks[event_name] = cleaned_entries
                else:
                    del hooks[event_name]
        with open(claude_settings_path, "w", encoding="utf-8") as f:
            json.dump(settings, f, indent=2)
            f.write("\n")

# Strip managed marker blocks from CLAUDE.md and GEMINI.md
START_MARKER = "<!-- BEGIN SHARED-MCP-MEMORY-PROTOCOL -->"
END_MARKER = "<!-- END SHARED-MCP-MEMORY-PROTOCOL -->"

for md_str in [claude_md_path, gemini_md_path]:
    md_path = Path(md_str)
    if md_path.exists():
        backup_file(md_str)
        text = md_path.read_text(encoding="utf-8")
        if START_MARKER in text and END_MARKER in text:
            before = text.split(START_MARKER)[0].rstrip()
            after = text.split(END_MARKER)[1].lstrip()
            remaining = "\n\n".join(p for p in [before, after] if p)
            md_path.write_text((remaining + "\n") if remaining else "", encoding="utf-8")
PYEOF
fi

printf "==> [4/4] Handling stored data and backups...\n"
if [ "${PURGE_DATA}" = "1" ]; then
    rm -rf "${DATA_DIR}" "${BACKUP_ROOT}"
    printf "    Purged %s and %s.\n" "${DATA_DIR}" "${BACKUP_ROOT}"
else
    printf "    Preserved data at %s and backups at %s (use --purge-data to delete).\n" "${DATA_DIR}" "${BACKUP_ROOT}"
fi

printf "\n==> Uninstall complete.\n"
