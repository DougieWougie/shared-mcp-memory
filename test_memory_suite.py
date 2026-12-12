import json
import os
import sqlite3
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import pytest


BIN_DIR = Path.home() / ".local" / "bin"


class MockMemoryHandler(BaseHTTPRequestHandler):
    """In-memory HTTP mock for mcp-memory-service REST endpoints."""

    store = []
    harvest_candidates = []
    fail_health = False

    def log_message(self, format, *args):
        pass

    def _send_json(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/api/health":
            if self.fail_health:
                self._send_json(503, {"status": "down"})
            else:
                self._send_json(200, {"status": "healthy"})
        else:
            self._send_json(404, {"error": "not found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8") if length else "{}"
        data = json.loads(raw)

        if self.path == "/api/memories":
            content = data.get("content", "").strip()
            if any(m["content"] == content for m in self.store):
                self._send_json(409, {"detail": "Duplicate memory"})
                return
            agent = self.headers.get("X-Agent-ID", "unknown")
            tags = sorted(set(data.get("tags", []) + [f"agent:{agent}"]))
            rec = {
                "content_hash": f"hash_{len(self.store) + 1}",
                "content": content,
                "tags": tags,
                "memory_type": data.get("memory_type", ""),
                "metadata": data.get("metadata", {}),
            }
            self.store.append(rec)
            self._send_json(201, rec)

        elif self.path == "/api/search/by-tag":
            req_tags = set(data.get("tags", []))
            matches = [
                m for m in self.store if req_tags.issubset(set(m.get("tags", [])))
            ]
            self._send_json(200, {"memories": matches})

        elif self.path == "/api/harvest":
            self._send_json(200, {"candidates": self.harvest_candidates})

        else:
            self._send_json(404, {"error": "not found"})


@pytest.fixture
def mock_memory_server():
    MockMemoryHandler.store = []
    MockMemoryHandler.harvest_candidates = []
    MockMemoryHandler.fail_health = False

    server = ThreadingHTTPServer(("127.0.0.1", 0), MockMemoryHandler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{port}", MockMemoryHandler
    server.shutdown()


def test_scripts_exist_and_have_posix_shebang():
    expected = [
        "sync-shared-memory-context",
        "agy-mem",
        "backup-mcp-memory",
        "restore-mcp-memory",
        "claude-harvest-stage",
        "review-memory-candidates",
    ]
    for name in expected:
        script = BIN_DIR / name
        assert script.exists(), f"Missing installed script: {script}"
        assert os.access(script, os.X_OK), f"Script not executable: {script}"
        first_line = script.read_text(encoding="utf-8").splitlines()[0]
        assert first_line == "#!/bin/sh", f"Expected #!/bin/sh in {name}, got {first_line}"


def test_backup_creates_sqlite_snapshot_json_and_grouped_markdown(tmp_path):
    db_path = tmp_path / "sqlite_vec.db"
    backup_dir = tmp_path / "backups"

    conn = sqlite3.connect(str(db_path))
    conn.execute(
        """
        CREATE TABLE memories (
            content_hash TEXT PRIMARY KEY,
            content TEXT NOT NULL,
            tags TEXT,
            memory_type TEXT,
            created_at_iso TEXT,
            metadata TEXT
        )
        """
    )
    conn.execute(
        "INSERT INTO memories VALUES (?, ?, ?, ?, ?, ?)",
        (
            "abc123def456",
            "Use FastAPI rather than Flask for async Python microservices.",
            json.dumps(["tier:semantic", "scope:project:demo-api", "status:active", "python", "fastapi", "agent:claude-code"]),
            "decision",
            "2026-12-12T10:00:00Z",
            json.dumps({"confidence": 1.0}),
        ),
    )
    conn.commit()
    conn.close()

    env = os.environ.copy()
    env["MCP_MEMORY_SQLITE_PATH"] = str(db_path)
    env["MCP_MEMORY_BACKUP_DIR"] = str(backup_dir)

    res = subprocess.run([str(BIN_DIR / "backup-mcp-memory")], env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr

    snapshots = list((backup_dir / "snapshots").glob("sqlite_vec-*.db"))
    assert len(snapshots) == 1

    json_file = backup_dir / "latest" / "memories.json"
    md_file = backup_dir / "latest" / "memories.md"
    assert json_file.exists()
    assert md_file.exists()

    exported = json.loads(json_file.read_text(encoding="utf-8"))
    assert exported["total_records"] == 1
    assert exported["memories"][0]["content_hash"] == "abc123def456"

    md_text = md_file.read_text(encoding="utf-8")
    assert "## Semantic Knowledge & Architecture Decisions (1)" in md_text
    assert "Use FastAPI rather than Flask" in md_text


def test_restore_imports_and_skips_duplicates(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    export_file = tmp_path / "memories.json"
    export_file.write_text(
        json.dumps(
            {
                "memories": [
                    {
                        "content": "Primary OS is Fedora Linux.",
                        "tags": ["tier:profile", "scope:global", "status:active"],
                        "created_at": "2026-12-12T09:00:00Z",
                    },
                    {
                        "content": "Primary OS is Fedora Linux.",
                        "tags": ["tier:profile", "scope:global", "status:active"],
                    },
                ]
            }
        ),
        encoding="utf-8",
    )

    res = subprocess.run(
        [str(BIN_DIR / "restore-mcp-memory"), "--file", str(export_file), "--url", base_url],
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr
    assert "Imported: 1 | Duplicates: 1" in res.stdout
    assert len(handler.store) == 1
    assert "agent:restore-script" in handler.store[0]["tags"]


def test_sync_context_renders_global_and_project_scope(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    repo_dir = tmp_path / "sample-repo"
    repo_dir.mkdir()
    subprocess.run(["git", "init"], cwd=repo_dir, check=True, capture_output=True)

    handler.store.extend(
        [
            {
                "content_hash": "h1",
                "content": "Global TDD rule: write failing tests first.",
                "tags": ["tier:profile", "scope:global", "status:active"],
            },
            {
                "content_hash": "h2",
                "content": "Repo uses Apache Iceberg on S3.",
                "tags": ["tier:semantic", "scope:project:sample-repo", "status:active"],
            },
            {
                "content_hash": "h3",
                "content": "Old deprecated decision.",
                "tags": ["tier:semantic", "scope:global", "status:superseded"],
            },
        ]
    )

    env = os.environ.copy()
    env["MCP_MEMORY_URL"] = base_url
    hook_payload = json.dumps({"cwd": str(repo_dir)})

    res = subprocess.run(
        [str(BIN_DIR / "sync-shared-memory-context")],
        input=hook_payload,
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr

    ctx_file = repo_dir / ".ai-context" / "memory-context.md"
    assert ctx_file.exists()
    content = ctx_file.read_text(encoding="utf-8")
    assert "Global TDD rule" in content
    assert "Repo uses Apache Iceberg on S3" in content
    assert "Old deprecated decision" not in content


def test_harvest_hook_stages_without_committing_to_db(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    staging_dir = tmp_path / "staging"
    transcript = tmp_path / "session.jsonl"
    transcript.write_text('{"role": "user", "content": "test"}\n', encoding="utf-8")

    handler.harvest_candidates = [
        {"content": "Use SQLite WAL mode for concurrent reads.", "tags": ["sqlite", "wal"]}
    ]

    env = os.environ.copy()
    env["MCP_MEMORY_URL"] = base_url
    env["MCP_MEMORY_STAGING_DIR"] = str(staging_dir)

    hook_input = json.dumps(
        {
            "session_id": "sess-001",
            "transcript_path": str(transcript),
            "cwd": str(tmp_path / "my-service"),
        }
    )

    res = subprocess.run(
        [str(BIN_DIR / "claude-harvest-stage")],
        input=hook_input,
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr

    # Database must remain untouched (anti-clutter gate)
    assert len(handler.store) == 0

    candidates_file = staging_dir / "candidates.jsonl"
    assert candidates_file.exists()
    staged = json.loads(candidates_file.read_text(encoding="utf-8").splitlines()[0])
    assert staged["suggested_scope"] == "scope:project:my-service"
    assert "SQLite WAL mode" in staged["content"]
