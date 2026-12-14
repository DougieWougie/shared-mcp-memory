import json
import os
import sqlite3
import stat
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import pytest


# Tests exercise the installed utilities; set SHARED_MEMORY_BIN_DIR to test another copy.
BIN_DIR = Path(os.environ.get("SHARED_MEMORY_BIN_DIR", Path.home() / ".local" / "bin"))


class MockMemoryHandler(BaseHTTPRequestHandler):
    """In-memory HTTP mock for mcp-memory-service REST endpoints."""

    store = []
    harvest_candidates = []
    ratings = {}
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
            # Same shape as mcp-memory-service's MemoryCreateResponse.
            self._send_json(
                200,
                {
                    "success": True,
                    "message": "Memory stored successfully",
                    "content_hash": rec["content_hash"],
                    "memory": rec,
                },
            )

        elif self.path.startswith("/api/quality/memories/") and self.path.endswith("/rate"):
            content_hash = self.path.split("/")[4]
            self.ratings[content_hash] = data
            self._send_json(200, {"success": True, "content_hash": content_hash})

        elif self.path == "/api/search/by-tag":
            req_tags = set(data.get("tags", []))
            if data.get("match_all"):
                matches = [m for m in self.store if req_tags.issubset(set(m.get("tags", [])))]
            else:
                matches = [m for m in self.store if req_tags & set(m.get("tags", []))]
            # Same shape as mcp-memory-service: each hit wrapped under "memory".
            self._send_json(
                200,
                {
                    "results": [{"memory": m, "similarity_score": 1.0} for m in matches],
                    "total_found": len(matches),
                    "search_type": "tag",
                },
            )

        elif self.path == "/api/harvest":
            self._send_json(200, {"candidates": self.harvest_candidates})

        else:
            self._send_json(404, {"error": "not found"})


@pytest.fixture
def mock_memory_server():
    MockMemoryHandler.store = []
    MockMemoryHandler.harvest_candidates = []
    MockMemoryHandler.ratings = {}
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


def test_sync_context_matches_lowercase_scope_for_mixed_case_repo(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    repo_dir = tmp_path / "Sample-Repo"
    repo_dir.mkdir()
    subprocess.run(["git", "init"], cwd=repo_dir, check=True, capture_output=True)

    handler.store.append(
        {
            "content_hash": "h1",
            "content": "Mixed-case repo memory.",
            "tags": ["tier:semantic", "scope:project:sample-repo", "status:active"],
        }
    )

    env = os.environ.copy()
    env["MCP_MEMORY_URL"] = base_url
    res = subprocess.run(
        [str(BIN_DIR / "sync-shared-memory-context")],
        input=json.dumps({"cwd": str(repo_dir)}),
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr

    content = (repo_dir / ".ai-context" / "memory-context.md").read_text(encoding="utf-8")
    assert "Mixed-case repo memory." in content
    assert "scope:project:sample-repo" in content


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


def test_review_promotes_and_rates_approved_candidate(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    staging_dir = tmp_path / "staging"
    staging_dir.mkdir()
    (staging_dir / "candidates.jsonl").write_text(
        json.dumps(
            {
                "project": "my-service",
                "suggested_scope": "scope:project:my-service",
                "suggested_tags": ["sqlite"],
                "content": "Use SQLite WAL mode for concurrent reads because writers block readers otherwise.",
            }
        )
        + "\n",
        encoding="utf-8",
    )

    env = os.environ.copy()
    env["MCP_MEMORY_URL"] = base_url
    env["MCP_MEMORY_STAGING_DIR"] = str(staging_dir)

    # approve, default tier, default scope, keep text as-is
    res = subprocess.run(
        [str(BIN_DIR / "review-memory-candidates")],
        input="a\n\n\n\n",
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr
    assert len(handler.store) == 1
    stored = handler.store[0]
    assert "scope:project:my-service" in stored["tags"]
    # The user's approval is recorded as a thumbs-up so the memory is not left
    # at the classifier's low score for terse notes.
    assert handler.ratings[stored["content_hash"]]["rating"] == 1


IMPORTER = Path(__file__).resolve().parent / "import_claude.sh"


def _encode_project_dir(path: Path) -> str:
    """Claude Code names project folders after the cwd with every non-alphanumeric as '-'."""
    return "".join(c if c.isalnum() else "-" for c in str(path))


def _write_note(claude_dir: Path, project_dir: str, name: str, note_type: str, body: str) -> None:
    mem_dir = claude_dir / "projects" / project_dir / "memory"
    mem_dir.mkdir(parents=True, exist_ok=True)
    (mem_dir / f"{name}.md").write_text(
        f"---\nname: {name}\ndescription: \"About {name}\"\nmetadata:\n  type: {note_type}\n---\n\n{body}\n",
        encoding="utf-8",
    )
    (mem_dir / "MEMORY.md").write_text(f"- [{name}]({name}.md) — index line\n", encoding="utf-8")


def _run_importer(claude_dir: Path, base_url: str, *extra):
    return subprocess.run(
        ["sh", str(IMPORTER), "--claude-dir", str(claude_dir), "--url", base_url, *extra],
        capture_output=True,
        text=True,
    )


def test_importer_stores_one_memory_per_note(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    claude_dir = tmp_path / "claude"
    (claude_dir).mkdir()
    (claude_dir / "CLAUDE.md").write_text("# Rules\n\nSome global instruction paragraph text.\n", encoding="utf-8")

    workspace = tmp_path / "work" / "ghost-docker"
    workspace.mkdir(parents=True)
    proj = _encode_project_dir(workspace)
    _write_note(
        claude_dir, proj, "ghost-local-test-setup", "feedback",
        "First paragraph of the note.\n\n**Why:** a reason.\n\n- a bullet\n- another bullet with [[other-note]]",
    )
    # A session transcript records the real working directory.
    (claude_dir / "projects" / proj / "session.jsonl").write_text(
        json.dumps({"type": "user", "cwd": str(workspace)}) + "\n", encoding="utf-8"
    )

    res = _run_importer(claude_dir, base_url)
    assert res.returncode == 0, res.stderr

    assert len(handler.store) == 1, [m["content"] for m in handler.store]
    mem = handler.store[0]
    assert mem["content"].startswith("First paragraph of the note.")
    assert "**Why:** a reason." in mem["content"]
    assert "- another bullet with other-note" in mem["content"]
    assert "name:" not in mem["content"] and "---" not in mem["content"]
    assert "scope:project:ghost-docker" in mem["tags"]
    assert "tier:profile" in mem["tags"]
    assert "status:active" in mem["tags"]
    assert "note:ghost-local-test-setup" in mem["tags"]
    assert mem["memory_type"] == "decision"


def test_importer_resolves_scope_from_path_without_transcript(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    claude_dir = tmp_path / "claude"
    existing = tmp_path / "Nextcloud" / "Photos"
    existing.mkdir(parents=True)
    _write_note(claude_dir, _encode_project_dir(existing), "cat-names", "user", "The cats are named here.")
    # Deleted repo: only its parent still exists.
    _write_note(
        claude_dir, _encode_project_dir(tmp_path / "Projects" / "old-thing"), "old-note", "project",
        "Note about a deleted repo.",
    )
    (tmp_path / "Projects").mkdir()

    res = _run_importer(claude_dir, base_url)
    assert res.returncode == 0, res.stderr

    by_note = {next(t for t in m["tags"] if t.startswith("note:")): m for m in handler.store}
    assert "scope:project:photos" in by_note["note:cat-names"]["tags"]
    assert "tier:profile" in by_note["note:cat-names"]["tags"]
    assert "scope:project:old-thing" in by_note["note:old-note"]["tags"]
    assert "tier:semantic" in by_note["note:old-note"]["tags"]


def test_importer_skips_notes_already_in_store(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    claude_dir = tmp_path / "claude"
    workspace = tmp_path / "repo"
    workspace.mkdir()
    _write_note(claude_dir, _encode_project_dir(workspace), "curated", "project", "Original note text.")
    handler.store.append(
        {
            "content_hash": "curated_1",
            "content": "A rewritten, curated version of the note.",
            "tags": ["tier:semantic", "scope:project:repo", "status:active", "note:curated"],
        }
    )

    res = _run_importer(claude_dir, base_url)
    assert res.returncode == 0, res.stderr
    assert len(handler.store) == 1
    assert "skipped 1" in res.stdout.lower()


def test_importer_dry_run_writes_nothing(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    claude_dir = tmp_path / "claude"
    workspace = tmp_path / "repo"
    workspace.mkdir()
    _write_note(claude_dir, _encode_project_dir(workspace), "a-note", "reference", "Some reference text.")

    res = _run_importer(claude_dir, base_url, "--dry-run")
    assert res.returncode == 0, res.stderr
    assert handler.store == []
    assert "note:a-note" in res.stdout


INSTALLER = Path(__file__).resolve().parent / "install.sh"
UNINSTALLER = Path(__file__).resolve().parent / "uninstall.sh"


def _write_exec(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


def test_install_configures_agy_mcp_at_gemini_config_and_cleans_legacy(tmp_path):
    home = tmp_path / "home"
    stub_bin = tmp_path / "stub-bin"
    stub_bin.mkdir(parents=True)

    _write_exec(
        stub_bin / "uv",
        f"""#!/bin/sh
if [ "${{1:-}}" = "tool" ]; then
    mkdir -p "${{HOME}}/.local/bin" "${{HOME}}/.local/share/uv/tools/mcp-memory-service/bin"
    printf '#!/bin/sh\\nexit 0\\n' > "${{HOME}}/.local/bin/memory"
    chmod +x "${{HOME}}/.local/bin/memory"
    ln -sf {sys.executable} "${{HOME}}/.local/share/uv/tools/mcp-memory-service/bin/python"
fi
exit 0
""",
    )
    _write_exec(stub_bin / "systemctl", "#!/bin/sh\nexit 0\n")
    _write_exec(stub_bin / "curl", "#!/bin/sh\nexit 0\n")

    agy_cfg = home / ".gemini" / "config" / "mcp_config.json"
    agy_cfg.parent.mkdir(parents=True, exist_ok=True)
    agy_cfg.write_text("", encoding="utf-8")

    legacy_cfg = home / ".gemini" / "antigravity-cli" / "mcp_config.json"
    legacy_cfg.parent.mkdir(parents=True, exist_ok=True)
    legacy_cfg.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "shared-memory": {"serverUrl": "http://127.0.0.1:8000/mcp"},
                    "other-legacy": {"command": "echo"},
                }
            }
        ),
        encoding="utf-8",
    )

    env = os.environ.copy()
    env["HOME"] = str(home)
    env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"

    res = subprocess.run(
        ["sh", str(INSTALLER), "--no-seed"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr

    assert agy_cfg.exists()
    agy_data = json.loads(agy_cfg.read_text(encoding="utf-8"))
    assert agy_data["mcpServers"]["shared-memory"] == {
        "disabled": False,
        "serverUrl": "http://127.0.0.1:8000/mcp",
        "headers": {"X-Agent-ID": "antigravity-cli"},
    }

    legacy_data = json.loads(legacy_cfg.read_text(encoding="utf-8"))
    assert "shared-memory" not in legacy_data.get("mcpServers", {})
    assert legacy_data["mcpServers"]["other-legacy"] == {"command": "echo"}


def test_uninstall_removes_shared_memory_from_agy_config_and_legacy_path(tmp_path):
    home = tmp_path / "home"
    stub_bin = tmp_path / "stub-bin"
    stub_bin.mkdir(parents=True)

    _write_exec(stub_bin / "systemctl", "#!/bin/sh\nexit 0\n")
    _write_exec(stub_bin / "uv", "#!/bin/sh\nexit 0\n")

    claude_cfg = home / ".claude.json"
    claude_cfg.parent.mkdir(parents=True, exist_ok=True)
    claude_cfg.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "shared-memory": {"type": "http", "url": "http://127.0.0.1:8000/mcp"},
                    "other-claude": {"command": "echo"},
                }
            }
        ),
        encoding="utf-8",
    )

    agy_cfg = home / ".gemini" / "config" / "mcp_config.json"
    agy_cfg.parent.mkdir(parents=True, exist_ok=True)
    agy_cfg.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "shared-memory": {"disabled": False, "serverUrl": "http://127.0.0.1:8000/mcp"},
                    "other-agy": {"command": "echo"},
                }
            }
        ),
        encoding="utf-8",
    )

    legacy_cfg = home / ".gemini" / "antigravity-cli" / "mcp_config.json"
    legacy_cfg.parent.mkdir(parents=True, exist_ok=True)
    legacy_cfg.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "shared-memory": {"serverUrl": "http://127.0.0.1:8000/mcp"},
                    "other-legacy": {"command": "echo"},
                }
            }
        ),
        encoding="utf-8",
    )

    env = os.environ.copy()
    env["HOME"] = str(home)
    env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"

    res = subprocess.run(
        ["sh", str(UNINSTALLER)],
        env=env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr

    claude_data = json.loads(claude_cfg.read_text(encoding="utf-8"))
    assert "shared-memory" not in claude_data["mcpServers"]
    assert claude_data["mcpServers"]["other-claude"] == {"command": "echo"}

    agy_data = json.loads(agy_cfg.read_text(encoding="utf-8"))
    assert "shared-memory" not in agy_data["mcpServers"]
    assert agy_data["mcpServers"]["other-agy"] == {"command": "echo"}

    legacy_data = json.loads(legacy_cfg.read_text(encoding="utf-8"))
    assert "shared-memory" not in legacy_data["mcpServers"]
    assert legacy_data["mcpServers"]["other-legacy"] == {"command": "echo"}
