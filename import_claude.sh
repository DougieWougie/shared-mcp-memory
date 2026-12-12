#!/bin/sh
set -eu

# ==============================================================================
# Import Claude Code Global & Auto-Memory Files into Shared MCP Memory
# Scans ~/.claude/CLAUDE.md and ~/.claude/projects/*/memory/*.md, maps sections
# to our 4-tier taxonomy, and imports idempotently via POST /api/memories.
# ==============================================================================

DEFAULT_CLAUDE_DIR="${HOME}/.claude"
DEFAULT_URL="http://127.0.0.1:8000"

CLAUDE_DIR="${DEFAULT_CLAUDE_DIR}"
BASE_URL="${DEFAULT_URL}"
DRY_RUN="0"
INCLUDE_PROJECT_AUTO="1"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  -d, --claude-dir PATH   Path to ~/.claude directory (default: ${DEFAULT_CLAUDE_DIR})
  -u, --url URL           Base URL of mcp-memory-service (default: ${DEFAULT_URL})
  -g, --global-only       Only import ~/.claude/CLAUDE.md (skip project auto-memory files)
  -n, --dry-run           Preview parsed entries and tags without posting to API
  -h, --help              Show this help message
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -d|--claude-dir)
            [ "$#" -ge 2 ] || { printf "Error: %s requires a path.\n" "$1" >&2; exit 1; }
            CLAUDE_DIR="$2"
            shift 2
            ;;
        -u|--url)
            [ "$#" -ge 2 ] || { printf "Error: %s requires a URL.\n" "$1" >&2; exit 1; }
            BASE_URL="$2"
            shift 2
            ;;
        -g|--global-only)
            INCLUDE_PROJECT_AUTO="0"
            shift
            ;;
        -n|--dry-run)
            DRY_RUN="1"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf "Error: Unknown option: %s\n" "$1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [ ! -d "${CLAUDE_DIR}" ]; then
    printf "Error: Claude directory not found at %s\n" "${CLAUDE_DIR}" >&2
    exit 1
fi

if [ "${DRY_RUN}" = "0" ]; then
    if ! curl -fsS --max-time 2 "${BASE_URL}/api/health" >/dev/null 2>&1; then
        printf "Error: mcp-memory-service is not reachable at %s/api/health\n" "${BASE_URL}" >&2
        exit 1
    fi
fi

python3 - "${CLAUDE_DIR}" "${BASE_URL}" "${DRY_RUN}" "${INCLUDE_PROJECT_AUTO}" <<'PYEOF'
import json
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

claude_dir = Path(sys.argv[1])
base_url = sys.argv[2].rstrip("/")
dry_run = sys.argv[3] == "1"
include_project_auto = sys.argv[4] == "1"

START_MARKER = "<!-- BEGIN SHARED-MCP-MEMORY-PROTOCOL -->"
END_MARKER = "<!-- END SHARED-MCP-MEMORY-PROTOCOL -->"


def strip_managed_protocol(text: str) -> str:
    if START_MARKER in text and END_MARKER in text:
        before = text.split(START_MARKER)[0].rstrip()
        after = text.split(END_MARKER)[1].lstrip()
        return "\n\n".join(p for p in (before, after) if p)
    return text


def infer_tier(heading: str, content: str) -> str:
    combined = f"{heading} {content}".lower()
    if any(k in combined for k in ("workflow", "runbook", "checklist", "deploy", "command", "step", "how to", "script")):
        return "tier:procedural"
    if any(k in combined for k in ("architecture", "adr", "schema", "database", "api", "service", "pattern", "design")):
        return "tier:semantic"
    if any(k in combined for k in ("bug", "fixed", "incident", "resolved", "root cause", "session", "2025-", "2026-")):
        return "tier:episodic"
    return "tier:profile"


def infer_project_name(encoded_dir_name: str) -> str:
    parts = [p for p in encoded_dir_name.split("-") if p]
    return parts[-1] if parts else "global"


def parse_markdown_entries(md_text: str, scope_tag: str, source_file: str):
    cleaned = strip_managed_protocol(md_text)
    entries = []
    current_heading = "General"
    bullet_buf = []

    def flush_bullets():
        for b in bullet_buf:
            text = b.strip()
            if len(text) < 15 or text.startswith("@"):
                continue
            full_text = f"[{current_heading}] {text}" if current_heading != "General" else text
            tier = infer_tier(current_heading, full_text)
            entries.append({
                "content": full_text,
                "tags": sorted({tier, scope_tag, "status:active", "claude-import"}),
                "metadata": {"imported_from": source_file, "section": current_heading},
            })
        bullet_buf.clear()

    para_lines = []

    def flush_paragraph():
        if para_lines:
            joined = " ".join(para_lines).strip()
            para_lines.clear()
            if len(joined) >= 20 and not joined.startswith("@"):
                full_text = f"[{current_heading}] {joined}" if current_heading != "General" else joined
                tier = infer_tier(current_heading, full_text)
                entries.append({
                    "content": full_text,
                    "tags": sorted({tier, scope_tag, "status:active", "claude-import"}),
                    "metadata": {"imported_from": source_file, "section": current_heading},
                })

    in_code_fence = False
    for raw_line in cleaned.splitlines():
        line = raw_line.strip()
        if line.startswith("```"):
            in_code_fence = not in_code_fence
            continue
        if in_code_fence:
            continue

        heading_match = re.match(r"^#{1,4}\s+(.+)$", line)
        if heading_match:
            flush_bullets()
            flush_paragraph()
            current_heading = heading_match.group(1).strip()
            continue

        bullet_match = re.match(r"^[-*+]\s+(.+)$", line)
        if bullet_match:
            flush_paragraph()
            bullet_buf.append(bullet_match.group(1))
            continue

        if not line:
            flush_bullets()
            flush_paragraph()
            continue

        if bullet_buf:
            bullet_buf[-1] += f" {line}"
        else:
            para_lines.append(line)

    flush_bullets()
    flush_paragraph()
    return entries


files_to_scan = []
global_claude_md = claude_dir / "CLAUDE.md"
if global_claude_md.is_file():
    files_to_scan.append((global_claude_md, "scope:global"))

if include_project_auto:
    projects_dir = claude_dir / "projects"
    if projects_dir.is_dir():
        for mem_file in sorted(projects_dir.glob("*/memory/*.md")):
            proj_name = infer_project_name(mem_file.parent.parent.name)
            files_to_scan.append((mem_file, f"scope:project:{proj_name}"))

all_entries = []
for fpath, scope_tag in files_to_scan:
    raw = fpath.read_text(encoding="utf-8")
    all_entries.extend(parse_markdown_entries(raw, scope_tag, str(fpath)))

print(f"Scanned {len(files_to_scan)} file(s) -> extracted {len(all_entries)} candidate memory item(s).")
if dry_run:
    print("Running in DRY-RUN mode (no records will be written):\n")

imported = 0
duplicates = 0
failed = 0
endpoint = f"{base_url}/api/memories"

for idx, entry in enumerate(all_entries, start=1):
    preview = entry["content"][:70].replace("\n", " ") + ("..." if len(entry["content"]) > 70 else "")
    if dry_run:
        print(f"[{idx}/{len(all_entries)}] {entry['tags']} -> {preview}")
        imported += 1
        continue

    req = urllib.request.Request(
        endpoint,
        data=json.dumps(entry).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Agent-ID": "claude-global-importer"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            if resp.status in (200, 201):
                imported += 1
            else:
                failed += 1
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", errors="replace").lower()
        if err.code == 409 or "duplicate" in detail or "already exists" in detail:
            duplicates += 1
        else:
            failed += 1
            print(f"[{idx}] FAILED ({err.code}): {detail}", file=sys.stderr)
    except urllib.error.URLError as err:
        failed += 1
        print(f"[{idx}] CONNECTION ERROR: {err.reason}", file=sys.stderr)

print(f"\nImport summary | Imported: {imported} | Duplicates skipped: {duplicates} | Failed: {failed}")
if failed > 0:
    sys.exit(1)
PYEOF
chmod +x ~/Projects/shared-mcp-memory/import_claude.sh
