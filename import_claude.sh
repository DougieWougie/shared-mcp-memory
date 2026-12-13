#!/bin/sh
set -eu

# ==============================================================================
# Import Claude Code auto-memory notes into Shared MCP Memory
#
# Each note in ~/.claude/projects/*/memory/*.md becomes ONE memory: the note
# body without its frontmatter, so the fact stays together with its **Why:** and
# **How to apply:** lines. MEMORY.md index files are skipped, and so is
# ~/.claude/CLAUDE.md, which is already loaded into every session.
#
# Tags: tier from the note's type (user/feedback -> tier:profile,
# project/reference -> tier:semantic), scope:project:<name> using the same
# project name the session-start hook looks up, status:active, claude-import,
# and note:<note-name>.
#
# A note is skipped when any memory is already tagged note:<note-name>, so tag a
# hand-curated memory with note:<note-name> to keep the importer from adding the
# raw note next to it.
# ==============================================================================

DEFAULT_CLAUDE_DIR="${HOME}/.claude"
DEFAULT_URL="http://127.0.0.1:8000"

CLAUDE_DIR="${DEFAULT_CLAUDE_DIR}"
BASE_URL="${DEFAULT_URL}"
DRY_RUN="0"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  -d, --claude-dir PATH   Path to ~/.claude directory (default: ${DEFAULT_CLAUDE_DIR})
  -u, --url URL           Base URL of mcp-memory-service (default: ${DEFAULT_URL})
  -n, --dry-run           Show what would be imported without writing anything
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

# The dry run still reads the store, to report which notes would be skipped.
if ! curl -fsS --max-time 2 "${BASE_URL}/api/health" >/dev/null 2>&1; then
    printf "Error: mcp-memory-service is not reachable at %s/api/health\n" "${BASE_URL}" >&2
    exit 1
fi

python3 - "${CLAUDE_DIR}" "${BASE_URL}" "${DRY_RUN}" <<'PYEOF'
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

claude_dir = Path(sys.argv[1])
base_url = sys.argv[2].rstrip("/")
dry_run = sys.argv[3] == "1"

# Note type -> (tier tag, memory_type)
TYPE_MAP = {
    "user": ("tier:profile", "decision"),
    "feedback": ("tier:profile", "decision"),
    "project": ("tier:semantic", "reference"),
    "reference": ("tier:semantic", "reference"),
}
DEFAULT_TYPE = ("tier:semantic", "reference")


def post_json(path, payload):
    req = urllib.request.Request(
        f"{base_url}{path}",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Agent-ID": "claude-global-importer"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8") or "{}")


def parse_note(text):
    """Return (frontmatter fields, body). Only the simple keys notes use are read."""
    fields = {}
    body = text
    match = re.match(r"\A---\s*\n(.*?)\n---\s*\n?", text, re.S)
    if match:
        body = text[match.end():]
        for line in match.group(1).splitlines():
            kv = re.match(r"^\s*(name|description|type):\s*(.*?)\s*$", line)
            if kv:
                fields[kv.group(1)] = kv.group(2).strip().strip("\"'")
    body = re.sub(r"\[\[([^\]]+)\]\]", r"\1", body)  # [[note-link]] -> note-link
    return fields, body.strip()


def cwd_from_transcripts(project_dir):
    """The working directory Claude Code recorded in this project's session logs."""
    logs = sorted(project_dir.glob("*.jsonl"), key=lambda p: p.stat().st_mtime, reverse=True)
    for log in logs:
        try:
            with log.open(encoding="utf-8") as fh:
                for line in fh:
                    try:
                        cwd = json.loads(line).get("cwd")
                    except (ValueError, AttributeError):
                        continue
                    if cwd:
                        return Path(cwd)
        except OSError:
            continue
    return None


def decode_project_dir(encoded):
    """Rebuild a path from Claude Code's folder name, where every non-alphanumeric is '-'.

    Returns (deepest existing directory, name of the missing remainder or None).
    The remainder keeps its hyphens, so a deleted ~/Projects/ghost-docker gives
    (~/Projects, "ghost-docker") rather than "docker".
    """
    tokens = encoded.split("-")[1:]  # the leading '-' is the root '/'
    best = (Path("/"), "-".join(tokens) or None)
    listings = {}

    def entries(parent):
        if parent not in listings:
            try:
                listings[parent] = os.listdir(parent)
            except OSError:
                listings[parent] = []
        return listings[parent]

    def walk(parent, comp, i):
        nonlocal best
        # Deepest existing directory so far wins as the fallback.
        if len(str(parent)) > len(str(best[0])):
            best = (parent, "-".join(tokens[i - 1:]) if i - 1 < len(tokens) else None)
        if i == len(tokens):
            full = parent / comp
            return full if comp and full.is_dir() else None
        if comp and (parent / comp).is_dir():
            found = walk(parent / comp, tokens[i], i + 1)
            if found:
                return found
        for sep in ("-", "_", ".", " "):
            joined = comp + sep + tokens[i]
            if any(name.startswith(joined) for name in entries(parent)):
                found = walk(parent, joined, i + 1)
                if found:
                    return found
        return None

    if tokens:
        found = walk(Path("/"), tokens[0], 1)
        if found:
            return found, None
    return best


def project_name(project_dir):
    """Match the session-start hook: basename of the git top level of the cwd, lowercased."""
    cwd = cwd_from_transcripts(project_dir)
    missing = None
    if cwd is None or not cwd.is_dir():
        cwd, missing = decode_project_dir(project_dir.name)
    if missing:
        return missing.lower()
    try:
        top = subprocess.run(
            ["git", "-C", str(cwd), "rev-parse", "--show-toplevel"],
            capture_output=True, text=True, check=True,
        ).stdout.strip()
        if top:
            cwd = Path(top)
    except (OSError, subprocess.CalledProcessError):
        pass
    return cwd.name.lower()


def already_stored(note_tag):
    try:
        result = post_json("/api/search/by-tag", {"tags": [note_tag], "match_all": True})
    except (urllib.error.URLError, json.JSONDecodeError) as err:
        print(f"Error: could not check the store for {note_tag}: {err}", file=sys.stderr)
        sys.exit(1)
    items = result if isinstance(result, list) else (result.get("results") or result.get("memories") or [])
    return len(items) > 0


entries = []
projects_dir = claude_dir / "projects"
if projects_dir.is_dir():
    for project_dir in sorted(p for p in projects_dir.iterdir() if (p / "memory").is_dir()):
        notes = sorted(f for f in (project_dir / "memory").glob("*.md") if f.name != "MEMORY.md")
        if not notes:
            continue
        scope = f"scope:project:{project_name(project_dir)}"
        for note in notes:
            fields, body = parse_note(note.read_text(encoding="utf-8"))
            if not body:
                continue
            name = fields.get("name") or note.stem
            tier, memory_type = TYPE_MAP.get(fields.get("type", "").lower(), DEFAULT_TYPE)
            entries.append({
                "content": body,
                "tags": sorted({tier, scope, "status:active", "claude-import", f"note:{name}"}),
                "memory_type": memory_type,
                "metadata": {"imported_from": str(note), "description": fields.get("description", "")},
            })

print(f"Found {len(entries)} note(s).")
if dry_run:
    print("DRY-RUN: nothing will be written.\n")

imported = skipped = duplicates = failed = 0
for entry in entries:
    note_tag = next(t for t in entry["tags"] if t.startswith("note:"))
    scope_tag = next(t for t in entry["tags"] if t.startswith("scope:"))
    if already_stored(note_tag):
        skipped += 1
        print(f"skip   {note_tag} (already in the store)")
        continue
    if dry_run:
        imported += 1
        print(f"import {note_tag} -> {scope_tag} {entry['tags']}")
        continue
    try:
        post_json("/api/memories", entry)
        imported += 1
        print(f"import {note_tag} -> {scope_tag}")
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", errors="replace").lower()
        if err.code == 409 or "duplicate" in detail or "already exists" in detail:
            duplicates += 1
        else:
            failed += 1
            print(f"FAILED {note_tag} ({err.code}): {detail}", file=sys.stderr)
    except urllib.error.URLError as err:
        failed += 1
        print(f"FAILED {note_tag}: {err.reason}", file=sys.stderr)

verb = "Would import" if dry_run else "Imported"
print(f"\n{verb}: {imported} | Skipped {skipped} already stored | Duplicates: {duplicates} | Failed: {failed}")
if imported and not dry_run:
    print("Imported notes are unreviewed, so they keep the classifier's quality score. "
          "Rate the ones you rely on with memory_quality(action=\"rate\").")
if failed:
    sys.exit(1)
PYEOF
