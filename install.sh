#!/bin/sh
set -eu

# ==============================================================================
# Shared Cross-Agent MCP Memory Suite Installer (Fedora Linux)
# Installs:
#   - doobidoo/mcp-memory-service[sqlite,ml] (HTTP systemd user daemon)
#   - Daily atomic SQLite backup + Markdown/JSON export timer
#   - CLI utilities: sync-shared-memory-context, agy-mem, backup-mcp-memory,
#     restore-mcp-memory, claude-harvest-stage, review-memory-candidates,
#     harvest-gemini-history
#   - MCP configs & instruction blocks for Claude Code and Antigravity CLI
# ==============================================================================

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname "$0")" && pwd)"
MEMORY_PORT="8000"
MEMORY_HOST="127.0.0.1"
MEMORY_BASE_URL="http://${MEMORY_HOST}:${MEMORY_PORT}"

BIN_DIR="${HOME}/.local/bin"
DATA_DIR="${HOME}/.local/share/mcp-memory-service"
STAGING_DIR="${DATA_DIR}/staging"
BACKUP_ROOT="${HOME}/.local/share/mcp-memory-backups"
SYSTEMD_USER_DIR="${HOME}/.config/systemd/user"

CLAUDE_DIR="${HOME}/.claude"
CLAUDE_CONFIG="${HOME}/.claude.json"
CLAUDE_SETTINGS="${CLAUDE_DIR}/settings.json"
CLAUDE_MD="${CLAUDE_DIR}/CLAUDE.md"

GEMINI_DIR="${HOME}/.gemini"
AGY_CONFIG_DIR="${GEMINI_DIR}/config"
AGY_CONFIG="${AGY_CONFIG_DIR}/mcp_config.json"
AGY_LEGACY_CONFIG="${GEMINI_DIR}/antigravity-cli/mcp_config.json"
GEMINI_MD="${GEMINI_DIR}/GEMINI.md"

GIT_IGNORE_GLOBAL="${HOME}/.config/git/ignore"

SEED_PROFILE="1"
for arg in "$@"; do
    case "${arg}" in
        --no-seed) SEED_PROFILE="0" ;;
        -h|--help)
            printf "Usage: %s [--no-seed]\n" "$(basename "$0")"
            exit 0
            ;;
        *)
            printf "Unknown option: %s\n" "${arg}" >&2
            exit 1
            ;;
    esac
done

printf "==> [1/7] Checking Python (3.11-3.13 ABI) and uv prerequisites...\n"

# Enforce 3.11 <= Python <= 3.13 so onnxruntime and sqlite-vec wheels resolve cleanly
find_compatible_python() {
    for candidate in python3.12 python3.13 python3.11 python3; do
        if command -v "${candidate}" >/dev/null 2>&1; then
            if "${candidate}" -c 'import sys; raise SystemExit(0 if (3, 11) <= sys.version_info[:2] <= (3, 13) else 1)' 2>/dev/null; then
                command -v "${candidate}"
                return 0
            fi
        fi
    done
    return 1
}

SYS_PYTHON="$(find_compatible_python || true)"

if ! command -v uv >/dev/null 2>&1; then
    printf "==> Installing uv...\n"
    if command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y uv || curl -LsSf https://astral.sh/uv/install.sh | sh
    else
        curl -LsSf https://astral.sh/uv/install.sh | sh
    fi
    export PATH="${BIN_DIR}:${PATH}"
fi

UV_BIN="$(command -v uv)"
if [ -z "${UV_BIN}" ]; then
    printf "Error: Could not locate 'uv' binary after installation.\n" >&2
    exit 1
fi

if [ -n "${SYS_PYTHON}" ]; then
    PY_VERSION="$("${SYS_PYTHON}" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
    printf "==> Using compatible system Python %s (%s)\n" "${PY_VERSION}" "${SYS_PYTHON}"
    UV_PYTHON_ARG="${SYS_PYTHON}"
else
    printf "==> Host Python is outside 3.11-3.13 (e.g., cp314/cp315); installing Python 3.12 via uv...\n"
    "${UV_BIN}" python install 3.12
    UV_PYTHON_ARG="3.12"
fi

# The ml extra (transformers, torch) is needed to export the local quality
# classifier to ONNX; without it every quality score falls back to implicit
# usage signals. It is a large download (PyTorch).
printf "==> [2/7] Installing mcp-memory-service[sqlite,ml] via uv...\n"
"${UV_BIN}" tool install --python "${UV_PYTHON_ARG}" --upgrade "mcp-memory-service[sqlite,ml]"

MEMORY_BIN="${BIN_DIR}/memory"
if [ ! -x "${MEMORY_BIN}" ]; then
    printf "Error: Expected 'memory' binary at %s\n" "${MEMORY_BIN}" >&2
    exit 1
fi

PY_EXEC="${SYS_PYTHON:-${HOME}/.local/share/uv/tools/mcp-memory-service/bin/python}"

printf "==> [3/7] Creating directories and installing CLI utilities in %s...\n" "${BIN_DIR}"
mkdir -p "${BIN_DIR}" "${DATA_DIR}" "${STAGING_DIR}" "${BACKUP_ROOT}/snapshots" "${BACKUP_ROOT}/latest" \
         "${SYSTEMD_USER_DIR}" "${CLAUDE_DIR}" "${GEMINI_DIR}" "${AGY_CONFIG_DIR}"

# --- Utility 1: sync-shared-memory-context ---
cat > "${BIN_DIR}/sync-shared-memory-context" <<'EOF'
#!/bin/sh
set -eu

API_BASE="${MCP_MEMORY_URL:-http://127.0.0.1:8000}"

HOOK_CWD=""
if [ ! -t 0 ]; then
    HOOK_INPUT="$(cat || true)"
    if [ -n "${HOOK_INPUT}" ] && command -v python3 >/dev/null 2>&1; then
        HOOK_CWD="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1]).get("cwd", ""))' "${HOOK_INPUT}" 2>/dev/null || true)"
    fi
fi

TARGET_DIR="${HOOK_CWD:-$(pwd)}"

if git -C "${TARGET_DIR}" rev-parse --show-toplevel >/dev/null 2>&1; then
    WORKSPACE_ROOT="$(git -C "${TARGET_DIR}" rev-parse --show-toplevel)"
else
    WORKSPACE_ROOT="${TARGET_DIR}"
fi

PROJECT_NAME="$(basename "${WORKSPACE_ROOT}")"
CONTEXT_DIR="${WORKSPACE_ROOT}/.ai-context"
CONTEXT_FILE="${CONTEXT_DIR}/memory-context.md"

mkdir -p "${CONTEXT_DIR}"

if ! curl -fsS --max-time 2 "${API_BASE}/api/health" >/dev/null 2>&1; then
    cat > "${CONTEXT_FILE}" <<PLACEHOLDER
<!-- Shared Memory Service offline at session start -->
PLACEHOLDER
    cat "${CONTEXT_FILE}"
    exit 0
fi

python3 - "${API_BASE}" "${PROJECT_NAME}" "${CONTEXT_FILE}" <<'PYEOF'
import json
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

# Scope tags are lowercase (scope:project:ionoswebserverconfig), so match on the
# lowercased directory name.
api_base, project_name, out_path = sys.argv[1], sys.argv[2].lower(), Path(sys.argv[3])

def fetch_by_tags(tags):
    req = urllib.request.Request(
        f"{api_base}/api/search/by-tag",
        data=json.dumps({"tags": tags, "match_all": True}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, urllib.error.HTTPError, json.JSONDecodeError):
        return []
    if isinstance(payload, list):
        items = payload
    else:
        items = payload.get("memories") or payload.get("results") or []
    # mcp-memory-service wraps each hit as {"memory": {...}, "similarity_score": ...}.
    return [
        item["memory"] if isinstance(item.get("memory"), dict) else item
        for item in items
        if isinstance(item, dict)
    ]

global_mems = fetch_by_tags(["scope:global", "status:active"])
project_mems = fetch_by_tags([f"scope:project:{project_name}", "status:active"])

seen = set()
merged = []
for scope_label, items in [(f"project:{project_name}", project_mems), ("global", global_mems)]:
    for item in items:
        content = (item.get("content") or "").strip()
        key = item.get("content_hash") or content
        if not content or key in seen:
            continue
        seen.add(key)
        tags = item.get("tags") or []
        if "status:superseded" in tags:
            continue
        tier = next((t for t in tags if t.startswith("tier:")), "tier:general")
        merged.append((scope_label, tier, content))

merged = merged[:20]

lines = [
    f"<!-- Auto-generated at {datetime.now(timezone.utc).isoformat()} | Do not edit manually -->",
    f"### Active Shared Memory Context (`scope:global` + `scope:project:{project_name}`)",
    "",
]

if not merged:
    lines.append("_No active global or project memories found._")
else:
    # Claude Code truncates hook output over 10,000 characters to a short preview,
    # so leave room and drop what does not fit (project records are added first).
    size = len("\n".join(lines))
    omitted = 0
    for scope_label, tier, content in merged:
        line = f"- **[{scope_label} | {tier}]** {content}"
        if size + len(line) + 1 > 9500:
            omitted += 1
            continue
        lines.append(line)
        size += len(line) + 1
    if omitted:
        lines.append(f"_{omitted} records omitted for size; search `shared-memory` for them._")

out_path.write_text("\n".join(lines).rstrip() + "\n", encoding="utf-8")
PYEOF

# SessionStart hook stdout is what puts the memories into the session.
cat "${CONTEXT_FILE}"
EOF

# --- Utility 2: agy-mem launcher ---
cat > "${BIN_DIR}/agy-mem" <<'EOF'
#!/bin/sh
set -eu

"${HOME}/.local/bin/sync-shared-memory-context" >/dev/null
exec agy "$@"
EOF

# --- Utility 3: backup-mcp-memory ---
cat > "${BIN_DIR}/backup-mcp-memory" <<'EOF'
#!/bin/sh
set -eu

DB_PATH="${MCP_MEMORY_SQLITE_PATH:-${HOME}/.local/share/mcp-memory-service/sqlite_vec.db}"
BACKUP_ROOT="${MCP_MEMORY_BACKUP_DIR:-${HOME}/.local/share/mcp-memory-backups}"
RETENTION_DAYS="${MCP_MEMORY_BACKUP_RETENTION_DAYS:-14}"

if [ ! -f "${DB_PATH}" ]; then
    printf "Error: SQLite database not found at %s\n" "${DB_PATH}" >&2
    exit 1
fi

mkdir -p "${BACKUP_ROOT}/snapshots" "${BACKUP_ROOT}/latest"

python3 - "${DB_PATH}" "${BACKUP_ROOT}" "${RETENTION_DAYS}" <<'PYEOF'
import json
import sqlite3
import sys
from datetime import datetime, timezone
from pathlib import Path

db_path = Path(sys.argv[1])
backup_root = Path(sys.argv[2])
retention_days = int(sys.argv[3])

now = datetime.now(timezone.utc)
stamp = now.strftime("%Y%m%d-%H%M%S")
snapshot_path = backup_root / "snapshots" / f"sqlite_vec-{stamp}.db"

src_conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
dst_conn = sqlite3.connect(str(snapshot_path))
try:
    with dst_conn:
        src_conn.backup(dst_conn)
finally:
    dst_conn.close()
    src_conn.close()

conn = sqlite3.connect(str(snapshot_path))
conn.row_factory = sqlite3.Row
try:
    cursor = conn.cursor()
    cols = {row[1] for row in cursor.execute("PRAGMA table_info(memories)").fetchall()}
    order_col = "created_at_iso" if "created_at_iso" in cols else ("created_at" if "created_at" in cols else "rowid")
    rows = cursor.execute(f"SELECT * FROM memories ORDER BY {order_col} ASC").fetchall()
finally:
    conn.close()

records = []
for row in rows:
    item = dict(row)
    raw_tags = item.get("tags") or ""
    if isinstance(raw_tags, str):
        stripped = raw_tags.strip()
        if stripped.startswith("["):
            try:
                tags = json.loads(stripped)
            except json.JSONDecodeError:
                tags = [t.strip() for t in stripped.split(",") if t.strip()]
        else:
            tags = [t.strip() for t in stripped.split(",") if t.strip()]
    elif isinstance(raw_tags, list):
        tags = raw_tags
    else:
        tags = []

    raw_meta = item.get("metadata")
    if isinstance(raw_meta, str) and raw_meta.strip():
        try:
            meta = json.loads(raw_meta)
        except json.JSONDecodeError:
            meta = {"raw": raw_meta}
    elif isinstance(raw_meta, dict):
        meta = raw_meta
    else:
        meta = {}

    records.append({
        "content_hash": item.get("content_hash", ""),
        "content": item.get("content", ""),
        "tags": sorted(set(tags)),
        "memory_type": item.get("memory_type", ""),
        "created_at": item.get("created_at_iso") or item.get("created_at") or "",
        "updated_at": item.get("updated_at_iso") or item.get("updated_at") or "",
        "metadata": meta,
    })

json_out = backup_root / "latest" / "memories.json"
export_payload = {
    "exported_at_utc": now.isoformat(),
    "source_db": str(db_path),
    "total_records": len(records),
    "memories": records,
}
json_out.write_text(json.dumps(export_payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

tier_order = [
    ("tier:profile", "Profile & Environment Rules"),
    ("tier:semantic", "Semantic Knowledge & Architecture Decisions"),
    ("tier:procedural", "Procedural Workflows & Runbooks"),
    ("tier:episodic", "Episodic Milestones & Root-Cause Logs"),
]

grouped = {t[0]: [] for t in tier_order}
grouped["unclassified"] = []

for rec in records:
    matched = False
    for tier_tag, _ in tier_order:
        if tier_tag in rec["tags"]:
            grouped[tier_tag].append(rec)
            matched = True
            break
    if not matched:
        grouped["unclassified"].append(rec)

md_lines = [
    "---",
    f"exported_at_utc: {now.isoformat()}",
    f"total_memories: {len(records)}",
    "source: doobidoo/mcp-memory-service",
    "---",
    "",
    "# Shared Cross-Agent Memory Export",
    "",
]

sections = tier_order + [("unclassified", "Unclassified Entries")]
for tier_key, heading in sections:
    items = grouped[tier_key]
    md_lines.append(f"## {heading} ({len(items)})")
    md_lines.append("")
    if not items:
        md_lines.append("_No entries in this tier._")
        md_lines.append("")
        continue

    for rec in items:
        status = "superseded" if "status:superseded" in rec["tags"] else "active"
        scopes = [t for t in rec["tags"] if t.startswith("scope:")]
        agents = [t for t in rec["tags"] if t.startswith("agent:")]
        topic_tags = [
            t for t in rec["tags"]
            if not t.startswith(("tier:", "scope:", "status:", "agent:"))
        ]

        scope_str = ", ".join(scopes) if scopes else "scope:unspecified"
        agent_str = ", ".join(agents) if agents else "agent:unknown"
        short_hash = rec["content_hash"][:12] if rec["content_hash"] else "no-hash"

        md_lines.append(f"### [{status.upper()}] `{short_hash}` ({scope_str} | {agent_str})")
        md_lines.append("")
        md_lines.append(rec["content"].strip())
        md_lines.append("")
        if topic_tags:
            md_lines.append(f"- **Tags:** `{', '.join(topic_tags)}`")
        if rec["created_at"]:
            md_lines.append(f"- **Created:** `{rec['created_at']}`")
        md_lines.append("")

md_out = backup_root / "latest" / "memories.md"
md_out.write_text("\n".join(md_lines).rstrip() + "\n", encoding="utf-8")

cutoff_ts = now.timestamp() - (retention_days * 86400)
pruned = 0
for old_db in (backup_root / "snapshots").glob("sqlite_vec-*.db"):
    if old_db.stat().st_mtime < cutoff_ts:
        old_db.unlink()
        pruned += 1

print(
    f"Backup complete: {snapshot_path.name} | "
    f"Exported {len(records)} memories to JSON/Markdown | "
    f"Pruned {pruned} old snapshots"
)
PYEOF
EOF

# --- Utility 4: restore-mcp-memory ---
cat > "${BIN_DIR}/restore-mcp-memory" <<'EOF'
#!/bin/sh
set -eu

DEFAULT_JSON="${HOME}/.local/share/mcp-memory-backups/latest/memories.json"
DEFAULT_URL="http://127.0.0.1:8000"

JSON_PATH="${DEFAULT_JSON}"
BASE_URL="${DEFAULT_URL}"
DRY_RUN="0"

usage() {
    cat <<USAGE
Usage: $(basename "$0") [OPTIONS]

Options:
  -f, --file PATH     Path to memories.json (default: ${DEFAULT_JSON})
  -u, --url URL       Base URL of mcp-memory-service (default: ${DEFAULT_URL})
  -n, --dry-run       Validate JSON and preview records without writing
  -h, --help          Show this help message
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -f|--file)
            [ "$#" -ge 2 ] || { printf "Error: %s requires a path argument.\n" "$1" >&2; exit 1; }
            JSON_PATH="$2"
            shift 2
            ;;
        -u|--url)
            [ "$#" -ge 2 ] || { printf "Error: %s requires a URL argument.\n" "$1" >&2; exit 1; }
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

if [ ! -f "${JSON_PATH}" ]; then
    printf "Error: Export file not found at %s\n" "${JSON_PATH}" >&2
    exit 1
fi

if [ "${DRY_RUN}" = "0" ]; then
    if ! curl -fsS "${BASE_URL}/api/health" >/dev/null 2>&1; then
        printf "Error: mcp-memory-service is not reachable at %s/api/health\n" "${BASE_URL}" >&2
        exit 1
    fi
fi

python3 - "${JSON_PATH}" "${BASE_URL}" "${DRY_RUN}" <<'PYEOF'
import json
import sys
import urllib.error
import urllib.request
from pathlib import Path

json_path = Path(sys.argv[1])
base_url = sys.argv[2].rstrip("/")
dry_run = sys.argv[3] == "1"

try:
    payload = json.loads(json_path.read_text(encoding="utf-8"))
except json.JSONDecodeError as exc:
    print(f"Error: Invalid JSON in {json_path}: {exc}", file=sys.stderr)
    sys.exit(1)

memories = payload.get("memories")
if not isinstance(memories, list):
    print(f"Error: Expected a 'memories' list in {json_path}", file=sys.stderr)
    sys.exit(1)

imported = 0
skipped_duplicate = 0
skipped_empty = 0
failed = 0
api_endpoint = f"{base_url}/api/memories"

for idx, rec in enumerate(memories, start=1):
    content = (rec.get("content") or "").strip()
    if not content:
        skipped_empty += 1
        continue

    tags = rec.get("tags") or []
    if not isinstance(tags, list):
        tags = [str(tags)]

    clean_tags = sorted({str(t).strip() for t in tags if str(t).strip()})
    memory_type = rec.get("memory_type") or ""
    metadata = rec.get("metadata") if isinstance(rec.get("metadata"), dict) else {}

    if rec.get("created_at") and "original_created_at" not in metadata:
        metadata["original_created_at"] = rec["created_at"]

    body = {"content": content, "tags": clean_tags}
    if memory_type:
        body["memory_type"] = memory_type
    if metadata:
        body["metadata"] = metadata

    short_preview = content[:60].replace("\n", " ") + ("..." if len(content) > 60 else "")

    if dry_run:
        print(f"[{idx}/{len(memories)}] WOULD IMPORT: {short_preview}")
        imported += 1
        continue

    req = urllib.request.Request(
        api_endpoint,
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Agent-ID": "restore-script"},
        method="POST",
    )

    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            if resp.status in (200, 201):
                imported += 1
            else:
                failed += 1
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", errors="replace").strip()
        if err.code == 409 or "duplicate" in detail.lower() or "already exists" in detail.lower():
            skipped_duplicate += 1
        else:
            failed += 1
            print(f"[{idx}/{len(memories)}] FAILED ({err.code}): {detail}", file=sys.stderr)
    except urllib.error.URLError as err:
        failed += 1
        print(f"[{idx}/{len(memories)}] CONNECTION ERROR: {err.reason}", file=sys.stderr)

print(f"Restore complete | Imported: {imported} | Duplicates: {skipped_duplicate} | Empty: {skipped_empty} | Failed: {failed}")
if failed > 0:
    sys.exit(1)
PYEOF
EOF

# --- Utility 5: claude-harvest-stage ---
cat > "${BIN_DIR}/claude-harvest-stage" <<'EOF'
#!/bin/sh
set -eu

STAGING_DIR="${MCP_MEMORY_STAGING_DIR:-${HOME}/.local/share/mcp-memory-service/staging}"
CANDIDATES_FILE="${STAGING_DIR}/candidates.jsonl"
API_BASE="${MCP_MEMORY_URL:-http://127.0.0.1:8000}"

mkdir -p "${STAGING_DIR}"

HOOK_INPUT="$(cat || true)"
[ -n "${HOOK_INPUT}" ] || exit 0

curl -fsS --max-time 2 "${API_BASE}/api/health" >/dev/null 2>&1 || exit 0

python3 - "${HOOK_INPUT}" "${API_BASE}" "${CANDIDATES_FILE}" <<'PYEOF'
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

raw_input, api_base, candidates_path = sys.argv[1], sys.argv[2], Path(sys.argv[3])

try:
    hook_data = json.loads(raw_input)
except json.JSONDecodeError:
    sys.exit(0)

transcript_path = hook_data.get("transcript_path", "")
session_id = hook_data.get("session_id", "unknown")
cwd = hook_data.get("cwd", "")
project_name = Path(cwd).name if cwd else "global"

if not transcript_path or not os.path.isfile(transcript_path):
    sys.exit(0)

harvest_payload = {
    "transcript_path": transcript_path,
    "session_id": session_id,
    "dry_run": True,
    "min_confidence": 0.75,
}

req = urllib.request.Request(
    f"{api_base}/api/harvest",
    data=json.dumps(harvest_payload).encode("utf-8"),
    headers={"Content-Type": "application/json", "X-Agent-ID": "claude-code-harvest-hook"},
    method="POST",
)

try:
    with urllib.request.urlopen(req, timeout=10) as resp:
        result = json.loads(resp.read().decode("utf-8"))
except (urllib.error.URLError, urllib.error.HTTPError, json.JSONDecodeError):
    sys.exit(0)

candidates = result.get("candidates") or result.get("memories") or []
if not candidates:
    sys.exit(0)

existing_texts = set()
if candidates_path.exists():
    for line in candidates_path.read_text(encoding="utf-8").splitlines():
        try:
            existing_texts.add(json.loads(line).get("content", "").strip())
        except json.JSONDecodeError:
            continue

now_iso = datetime.now(timezone.utc).isoformat()
with candidates_path.open("a", encoding="utf-8") as out:
    for item in candidates:
        content = (item.get("content") if isinstance(item, dict) else str(item)).strip()
        if not content or content in existing_texts:
            continue
        staged_record = {
            "staged_at": now_iso,
            "session_id": session_id,
            "project": project_name,
            "suggested_scope": f"scope:project:{project_name}" if project_name != "global" else "scope:global",
            "suggested_tags": item.get("tags", []) if isinstance(item, dict) else [],
            "content": content,
        }
        out.write(json.dumps(staged_record, ensure_ascii=False) + "\n")
        existing_texts.add(content)
PYEOF
EOF

# --- Utility 6: review-memory-candidates ---
cat > "${BIN_DIR}/review-memory-candidates" <<'EOF'
#!/bin/sh
set -eu

CANDIDATES_FILE="${MCP_MEMORY_STAGING_DIR:-${HOME}/.local/share/mcp-memory-service/staging}/candidates.jsonl"
API_URL="${MCP_MEMORY_URL:-http://127.0.0.1:8000}/api/memories"

if [ ! -s "${CANDIDATES_FILE}" ]; then
    printf "No staged memory candidates waiting for review.\n"
    exit 0
fi

# The script is read from fd 3, not stdin: with `python3 -` the heredoc takes
# stdin and every input() prompt below would hit EOF.
python3 /dev/fd/3 "${CANDIDATES_FILE}" "${API_URL}" 3<<'PYEOF'
import json
import sys
import urllib.error
import urllib.request
from pathlib import Path

candidates_path = Path(sys.argv[1])
api_url = sys.argv[2]
base_url = api_url.rsplit("/api/memories", 1)[0]


def rate_approved(content_hash):
    """Record the user's approval as a thumbs-up.

    The local quality classifier scores terse technical notes low; the user's
    rating outweighs it, so approved memories are not left looking low quality.
    """
    req = urllib.request.Request(
        f"{base_url}/api/quality/memories/{content_hash}/rate",
        data=json.dumps({"rating": 1, "feedback": "Approved in review-memory-candidates"}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10):
            return True
    except (urllib.error.URLError, urllib.error.HTTPError):
        return False

lines = [l for l in candidates_path.read_text(encoding="utf-8").splitlines() if l.strip()]
remaining = []
promoted = 0
discarded = 0
skipped_dup = 0

tier_map = {
    "1": "tier:semantic",
    "2": "tier:episodic",
    "3": "tier:procedural",
    "4": "tier:profile",
}
tier_reverse_map = {v: k for k, v in tier_map.items()}

for idx, line in enumerate(lines, start=1):
    rec = json.loads(line)
    source_label = f" | Source: {rec['source']}" if rec.get("source") else ""
    print(f"\n--- Candidate {idx}/{len(lines)} (Project: {rec.get('project')}{source_label}) ---")
    print(rec["content"])
    print(f"Suggested scope: {rec.get('suggested_scope')} | Extra tags: {rec.get('suggested_tags')}")
    choice = input("[a]pprove, [d]iscard, [s]kip for later, [q]uit? ").strip().lower()

    if choice == "q":
        remaining.extend(lines[idx - 1:])
        break
    if choice == "d":
        discarded += 1
        continue
    if choice != "a":
        remaining.append(line)
        continue

    default_tier_num = tier_reverse_map.get(rec.get("suggested_tier", ""), "1")
    print("Select tier: [1] semantic (ADR/fact)  [2] episodic (fix/milestone)  [3] procedural (workflow)  [4] profile")
    tier_choice = input(f"Tier [1-4, default {default_tier_num}]: ").strip() or default_tier_num
    tier_tag = tier_map.get(tier_choice, tier_map[default_tier_num])

    scope_default = rec.get("suggested_scope", "scope:global")
    scope_tag = input(f"Scope [default {scope_default}]: ").strip() or scope_default

    edited_content = input("Press Enter to keep text as-is, or type revised text:\n> ").strip()
    final_content = edited_content if edited_content else rec["content"]

    extra_tags = [
        t for t in rec.get("suggested_tags", [])
        if not t.startswith(("tier:", "scope:", "status:", "agent:"))
    ]
    final_tags = sorted(set([tier_tag, scope_tag, "status:active"] + extra_tags))

    agent_id = f"{rec['source']}-harvest-approved" if rec.get("source") else "claude-code-harvest-approved"
    payload = {"content": final_content, "tags": final_tags}
    req = urllib.request.Request(
        api_url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Agent-ID": agent_id},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            if resp.status in (200, 201):
                created = json.loads(resp.read().decode("utf-8") or "{}")
                promoted += 1
                print(f"Promoted with tags: {final_tags}")
                content_hash = created.get("content_hash")
                if not (content_hash and rate_approved(content_hash)):
                    print("Warning: could not record your approval as a quality rating.", file=sys.stderr)
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", errors="replace").strip()
        if err.code == 409 or "duplicate" in detail.lower() or "already exists" in detail.lower():
            skipped_dup += 1
            print(f"Skipped (already in memory store): {detail or 'duplicate memory'}")
        else:
            print(f"Error storing candidate ({err.code}): {detail}", file=sys.stderr)
            remaining.append(line)
    except urllib.error.URLError as err:
        print(f"Error connecting to memory service: {err.reason}", file=sys.stderr)
        remaining.append(line)

if remaining:
    candidates_path.write_text("\n".join(remaining) + "\n", encoding="utf-8")
else:
    candidates_path.unlink(missing_ok=True)

dup_summary = f", {skipped_dup} duplicate(s) skipped" if skipped_dup else ""
print(f"\nReview complete: {promoted} promoted, {discarded} discarded, {len(remaining)} deferred{dup_summary}.")
PYEOF
EOF

chmod +x "${BIN_DIR}/sync-shared-memory-context" \
         "${BIN_DIR}/agy-mem" \
         "${BIN_DIR}/backup-mcp-memory" \
         "${BIN_DIR}/restore-mcp-memory" \
         "${BIN_DIR}/claude-harvest-stage" \
         "${BIN_DIR}/review-memory-candidates"

if [ -f "${SCRIPT_DIR}/harvest_gemini.sh" ]; then
    cp "${SCRIPT_DIR}/harvest_gemini.sh" "${BIN_DIR}/harvest-gemini-history"
    chmod +x "${BIN_DIR}/harvest-gemini-history"
fi

printf "==> [4/7] Configuring systemd user daemon and daily backup timer...\n"

cat > "${SYSTEMD_USER_DIR}/mcp-memory.service" <<EOF
[Unit]
Description=MCP Memory Service (doobidoo) - Local HTTP Transport
After=network.target

[Service]
Type=simple
Environment="MCP_ALLOW_ANONYMOUS_ACCESS=true"
Environment="MCP_MEMORY_STORAGE_BACKEND=sqlite_vec"
Environment="MCP_MEMORY_SQLITE_PATH=${DATA_DIR}/sqlite_vec.db"
Environment="MCP_HTTP_HOST=${MEMORY_HOST}"
Environment="MCP_HTTP_PORT=${MEMORY_PORT}"
# Score memories on their own content. The default ms-marco model is a
# query-relevance cross-encoder and is skipped when there is no query.
Environment="MCP_QUALITY_AI_PROVIDER=local"
Environment="MCP_QUALITY_LOCAL_MODEL=nvidia-quality-classifier-deberta"
ExecStart=${MEMORY_BIN} server --http
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
EOF

cat > "${SYSTEMD_USER_DIR}/mcp-memory-backup.service" <<EOF
[Unit]
Description=Backup MCP Memory SQLite DB and export Markdown/JSON snapshots
After=mcp-memory.service

[Service]
Type=oneshot
Environment="MCP_MEMORY_SQLITE_PATH=${DATA_DIR}/sqlite_vec.db"
Environment="MCP_MEMORY_BACKUP_DIR=${BACKUP_ROOT}"
Environment="MCP_MEMORY_BACKUP_RETENTION_DAYS=14"
ExecStart=${BIN_DIR}/backup-mcp-memory
StandardOutput=journal
StandardError=journal
EOF

cat > "${SYSTEMD_USER_DIR}/mcp-memory-backup.timer" <<EOF
[Unit]
Description=Daily backup and Markdown/JSON export for MCP Memory Service

[Timer]
OnCalendar=daily
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now mcp-memory.service
systemctl --user enable --now mcp-memory-backup.timer

printf "==> Waiting for mcp-memory.service health check on %s/api/health...\n" "${MEMORY_BASE_URL}"
ATTEMPTS=0
until curl -fsS "${MEMORY_BASE_URL}/api/health" >/dev/null 2>&1 || [ "${ATTEMPTS}" -ge 25 ]; do
    ATTEMPTS=$((ATTEMPTS + 1))
    sleep 1
done

printf "==> [5/7] Registering MCP servers and Claude hooks in JSON configs...\n"

"${PY_EXEC}" - "${CLAUDE_CONFIG}" "${CLAUDE_SETTINGS}" "${AGY_CONFIG}" "${AGY_LEGACY_CONFIG}" "${MEMORY_BASE_URL}/mcp" "${BIN_DIR}" <<'PYEOF'
import json
import os
import shutil
import sys
from datetime import datetime

claude_cfg_path, claude_settings_path, agy_cfg_path, agy_legacy_cfg_path, mcp_url, bin_dir = sys.argv[1:7]

def load_json_with_backup(filepath):
    if os.path.exists(filepath):
        backup = f"{filepath}.bak.{datetime.now().strftime('%Y%m%d%H%M%S')}"
        shutil.copy2(filepath, backup)
        with open(filepath, "r", encoding="utf-8") as f:
            raw = f.read().strip()
            if raw:
                return json.loads(raw)
    return {}

def save_json(filepath, data):
    with open(filepath, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")

# 1. ~/.claude.json
claude_cfg = load_json_with_backup(claude_cfg_path)
claude_cfg.setdefault("mcpServers", {})
claude_cfg["mcpServers"]["shared-memory"] = {
    "type": "http",
    "url": mcp_url,
    "headers": {"X-Agent-ID": "claude-code"},
}
save_json(claude_cfg_path, claude_cfg)

# 2. ~/.gemini/config/mcp_config.json
agy_cfg = load_json_with_backup(agy_cfg_path)
agy_cfg.setdefault("mcpServers", {})
agy_cfg["mcpServers"]["shared-memory"] = {
    "disabled": False,
    "serverUrl": mcp_url,
    "headers": {"X-Agent-ID": "antigravity-cli"},
}
save_json(agy_cfg_path, agy_cfg)

# 2b. Remove stale shared-memory entry from legacy ~/.gemini/antigravity-cli/mcp_config.json
if os.path.exists(agy_legacy_cfg_path):
    with open(agy_legacy_cfg_path, "r", encoding="utf-8") as f:
        legacy_raw = f.read().strip()
    if legacy_raw:
        legacy_cfg = json.loads(legacy_raw)
        if isinstance(legacy_cfg.get("mcpServers"), dict) and "shared-memory" in legacy_cfg["mcpServers"]:
            load_json_with_backup(agy_legacy_cfg_path)
            legacy_cfg["mcpServers"].pop("shared-memory", None)
            save_json(agy_legacy_cfg_path, legacy_cfg)

# 3. ~/.claude/settings.json (SessionStart + SessionEnd hooks)
settings = load_json_with_backup(claude_settings_path)
hooks = settings.setdefault("hooks", {})

sync_cmd = f"{bin_dir}/sync-shared-memory-context"
harvest_cmd = f"{bin_dir}/claude-harvest-stage"

def ensure_hook(event_name, cmd, timeout_sec):
    event_list = hooks.setdefault(event_name, [])
    for entry in event_list:
        for h in entry.get("hooks", []):
            if h.get("command") == cmd:
                return
    event_list.append({
        "hooks": [{"type": "command", "command": cmd, "timeout": timeout_sec}]
    })

ensure_hook("SessionStart", sync_cmd, 10)
ensure_hook("SessionEnd", harvest_cmd, 15)
save_json(claude_settings_path, settings)
PYEOF

printf "==> [6/7] Updating global CLAUDE.md, GEMINI.md, and global gitignore...\n"

mkdir -p "$(dirname "${GIT_IGNORE_GLOBAL}")"
grep -qxF '.ai-context/memory-context.md' "${GIT_IGNORE_GLOBAL}" 2>/dev/null || echo '.ai-context/memory-context.md' >> "${GIT_IGNORE_GLOBAL}"

"${PY_EXEC}" - "${CLAUDE_MD}" "${GEMINI_MD}" <<'PYEOF'
import sys
from pathlib import Path

START_MARKER = "<!-- BEGIN SHARED-MCP-MEMORY-PROTOCOL -->"
END_MARKER = "<!-- END SHARED-MCP-MEMORY-PROTOCOL -->"

BLOCK = f"""{START_MARKER}
## Session Context & Shared Memory (`shared-memory` MCP)

@.ai-context/memory-context.md

### 1. Retrieval & Runtime Context
- **Imported Context:** Treat `@.ai-context/memory-context.md` above as active global and project constraints without re-querying on turn 1.
- **Dynamic Deep Search:** Query `shared-memory` mid-session when looking up specific past ADRs, cross-project patterns, or older `tier:episodic` resolutions.
- **Lifecycle Status:** Respect `status:superseded` entries as historical context only; follow `status:active` records.

### 2. Required Taxonomy & Tagging
Every memory written MUST include one tag from each mandatory namespace plus topic tags:
- **Tier (`tier:*`):** `tier:profile` (OS/language/style rules), `tier:semantic` (ADRs/schemas/architecture), `tier:episodic` (milestone/root-cause summary), `tier:procedural` (workflows/runbooks)
- **Scope (`scope:*`):** `scope:global` or `scope:project:<repo-name>`
- **Status (`status:*`):** `status:active` or `status:superseded`

### 3. Content Format & Anti-Clutter Write Gate
- Write concise, self-contained statements including **both** the decision and the **rationale** (*"Use X instead of Y because Z"*).
- **DO NOT store:** Raw stack traces, transient compiler/test errors, unverified debugging hypotheses, or chat transcripts.
- **Confirmation Gate:** Never silently write `tier:profile`, `tier:semantic`, or `tier:procedural` memories mid-task. Propose the exact text and tags first and write only after explicit user confirmation.
- **Rate Approved Writes:** After writing a memory the user approved, rate it thumbs-up (`memory_quality` with `action: rate`, `rating: 1`), because the local quality classifier scores terse technical notes low and the user's rating outweighs it.
{END_MARKER}"""

# Claude Code resolves @imports against ~/.claude, not the project, so its copy
# relies on the SessionStart hook printing the memory context instead.
CLAUDE_BLOCK = BLOCK.replace("@.ai-context/memory-context.md\n\n", "", 1).replace(
    "- **Imported Context:** Treat `@.ai-context/memory-context.md` above as",
    '- **Injected Context:** A `SessionStart` hook prints the "Active Shared Memory Context" into the session. Treat it as',
)

for index, md_path_str in enumerate(sys.argv[1:]):
    block = CLAUDE_BLOCK if index == 0 else BLOCK
    md_path = Path(md_path_str)
    existing = md_path.read_text(encoding="utf-8") if md_path.exists() else ""
    if START_MARKER in existing and END_MARKER in existing:
        before = existing.split(START_MARKER)[0].rstrip()
        after = existing.split(END_MARKER)[1].lstrip()
        updated = "\n\n".join(part for part in [before, block, after] if part) + "\n"
    else:
        prefix = existing.rstrip()
        updated = (f"{prefix}\n\n{block}\n" if prefix else f"{block}\n")
    md_path.write_text(updated, encoding="utf-8")
PYEOF

if [ "${SEED_PROFILE}" = "1" ]; then
    printf "==> [7/7] Seeding initial tier:profile memories (idempotent)...\n"
    "${PY_EXEC}" - "${MEMORY_BASE_URL}/api/memories" <<'PYEOF'
import json
import sys
import urllib.error
import urllib.request

api_url = sys.argv[1]
memories = [
    {
        "content": "Primary desktop workstation runs Fedora Linux; prioritize native Linux CLI tools, DNF/Podman/systemd user workflows, and cross-platform open-source formats rather than macOS- or Windows-specific tooling.",
        "tags": ["tier:profile", "scope:global", "status:active", "os", "fedora", "linux"],
    },
    {
        "content": "Interactive shell is zsh rather than bash, and all provided shell scripts must be POSIX shell-agnostic (#!/bin/sh) avoiding bashisms so they run reliably across zsh, bash, and minimal containers.",
        "tags": ["tier:profile", "scope:global", "status:active", "shell", "zsh", "scripting"],
    },
    {
        "content": "Preferred programming language is Python, using FastAPI rather than Flask for web APIs and microservices due to native async support, automatic OpenAPI schema generation, and Pydantic type validation.",
        "tags": ["tier:profile", "scope:global", "status:active", "python", "fastapi", "backend"],
    },
    {
        "content": "Enforce strict Test-Driven Development when writing code: write failing tests first, execute them to verify failure, and then write only the minimum implementation required to pass before refactoring.",
        "tags": ["tier:profile", "scope:global", "status:active", "tdd", "testing", "workflow"],
    },
    {
        "content": "Based in Scotland, UK; default to UK English spelling, GBP (£) currency, and UK regulatory/technical references (prioritizing Scots law over English law when legal jurisdiction applies, and clearly distinguishing between them).",
        "tags": ["tier:profile", "scope:global", "status:active", "locale", "uk", "scotland"],
    },
]

for item in memories:
    req = urllib.request.Request(
        api_url,
        data=json.dumps(item).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Agent-ID": "installer-seed"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            content_hash = json.loads(resp.read().decode("utf-8") or "{}").get("content_hash")
    except urllib.error.HTTPError as err:
        if err.code != 409:
            print(f"Warning: Seed returned HTTP {err.code}", file=sys.stderr)
        continue
    # Seeds are the user's chosen defaults: rate them up so the local quality
    # classifier, which scores terse notes low, does not mark them low quality.
    if content_hash:
        rate_req = urllib.request.Request(
            api_url.rsplit("/api/memories", 1)[0] + f"/api/quality/memories/{content_hash}/rate",
            data=json.dumps({"rating": 1, "feedback": "Installer seed chosen by the user"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(rate_req, timeout=10):
                pass
        except urllib.error.URLError as err:
            print(f"Warning: could not rate seed memory: {err}", file=sys.stderr)
PYEOF
    systemctl --user start mcp-memory-backup.service || true
else
    printf "==> [7/7] Skipping profile seeding (--no-seed specified).\n"
fi

printf "\n==> Installation complete!\n"
printf "    Web Dashboard  : %s\n" "${MEMORY_BASE_URL}"
printf "    Service Status : systemctl --user status mcp-memory.service\n"
printf "    Backup Timer   : systemctl --user list-timers mcp-memory-backup.timer\n"
printf "    Markdown View  : %s/latest/memories.md\n" "${BACKUP_ROOT}"
