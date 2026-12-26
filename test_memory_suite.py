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
    semantic_results = None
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

        elif self.path == "/api/search":
            import re as _re
            query = data.get("query", "")
            threshold = data.get("similarity_threshold")
            n_results = int(data.get("n_results", 10))
            if self.semantic_results is not None:
                raw_results = self.semantic_results(query) if callable(self.semantic_results) else list(self.semantic_results)
                results = [
                    r for r in raw_results
                    if threshold is None or r.get("similarity_score", 0.0) >= threshold
                ][:n_results]
            else:
                q_tokens = set(_re.findall(r"[a-z0-9]+", query.lower()))
                scored = []
                for m in self.store:
                    m_tokens = set(_re.findall(r"[a-z0-9]+", m.get("content", "").lower()))
                    score = (len(q_tokens & m_tokens) / len(q_tokens | m_tokens)) if (q_tokens and m_tokens) else 0.0
                    if score > 0 and (threshold is None or score >= threshold):
                        scored.append({"memory": m, "similarity_score": round(score, 4)})
                scored.sort(key=lambda r: r["similarity_score"], reverse=True)
                results = scored[:n_results]
            self._send_json(
                200,
                {
                    "results": results,
                    "total_found": len(results),
                    "query": query,
                    "search_type": "semantic",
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
    MockMemoryHandler.semantic_results = None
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


GEMINI_HARVESTER = Path(__file__).resolve().parent / "harvest_gemini.sh"


def _run_gemini_harvester(*args, env=None):
    return subprocess.run(
        ["sh", str(GEMINI_HARVESTER), *args],
        env=env,
        capture_output=True,
        text=True,
    )


def test_gemini_harvester_exists_executable_and_posix():
    assert GEMINI_HARVESTER.exists(), f"Missing harvester script: {GEMINI_HARVESTER}"
    assert os.access(GEMINI_HARVESTER, os.X_OK), f"Script not executable: {GEMINI_HARVESTER}"
    first_line = GEMINI_HARVESTER.read_text(encoding="utf-8").splitlines()[0]
    assert first_line == "#!/bin/sh", f"Expected #!/bin/sh, got {first_line}"


def test_gemini_harvest_antigravity_extracts_and_infers_project_scope(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    repo_dir = tmp_path / "repos" / "Demo-App"
    repo_dir.mkdir(parents=True)
    subprocess.run(["git", "init"], cwd=repo_dir, check=True, capture_output=True)
    target_file = repo_dir / "app.py"
    target_file.write_text("print('hi')\n", encoding="utf-8")

    brain_dir = tmp_path / "brain"
    logs_dir = brain_dir / "conv-1" / ".system_generated" / "logs"
    logs_dir.mkdir(parents=True)

    # transcript.jsonl has noise that must NOT be selected when transcript_full.jsonl exists.
    (logs_dir / "transcript.jsonl").write_text(
        json.dumps(
            {
                "source": "USER_EXPLICIT",
                "type": "USER_INPUT",
                "created_at": "2026-12-20T10:00:00Z",
                "content": "<USER_REQUEST>Always use truncated_marker instead of real_config in tests.</USER_REQUEST>",
            }
        )
        + "\n",
        encoding="utf-8",
    )

    full_events = [
        {
            "source": "USER_EXPLICIT",
            "type": "USER_INPUT",
            "created_at": "2026-12-20T10:00:00Z",
            "content": (
                "<USER_REQUEST>\n"
                "Going forward, always use Podman instead of Docker for local containers.\n"
                "</USER_REQUEST>\n"
                "<ADDITIONAL_METADATA>\n"
                "The current local time is: 2026-12-20T10:00:00Z.\n"
                "</ADDITIONAL_METADATA>\n"
                "<USER_SETTINGS_CHANGE>\n"
                "Model changed.\n"
                "</USER_SETTINGS_CHANGE>"
            ),
        },
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-20T10:00:05Z",
            "tool_calls": [
                {"name": "read_file", "args": {"Path": json.dumps(str(target_file))}},
            ],
        },
        {
            "source": "MODEL",
            "type": "GENERIC",
            "created_at": "2026-12-20T10:00:06Z",
            "content": "We decided to use fake_tool_output instead of real_tool because GENERIC output should be ignored.",
        },
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-20T10:00:10Z",
            "thinking": "The root cause was thinking-only secret that must never be staged.",
            "content": (
                "We decided to use SQLite WAL mode instead of DELETE journaling because concurrent readers were blocking.\n"
                "The root cause was a missing timeout on the connection pool.\n"
                "```sh\n"
                "# always use magic_hack inside code fences\n"
                "```\n"
            ),
        },
    ]
    (logs_dir / "transcript_full.jsonl").write_text(
        "\n".join(json.dumps(e) for e in full_events) + "\n",
        encoding="utf-8",
    )

    staging_dir = tmp_path / "staging"
    res = _run_gemini_harvester(
        "--source", "antigravity",
        "--agy-dir", str(brain_dir),
        "--staging-dir", str(staging_dir),
        "--url", base_url,
    )
    assert res.returncode == 0, res.stderr
    assert handler.store == []

    candidates_file = staging_dir / "candidates.jsonl"
    assert candidates_file.exists(), res.stdout
    items = [json.loads(line) for line in candidates_file.read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items) >= 2, items

    joined = "\n".join(item["content"] for item in items)
    for forbidden in ("<USER_REQUEST>", "<ADDITIONAL_METADATA>", "thinking-only", "fake_tool_output", "GENERIC", "magic_hack", "truncated_marker"):
        assert forbidden not in joined, f"Unexpected text {forbidden!r} in staged candidates: {joined}"

    assert "Podman" in joined
    assert "SQLite WAL mode" in joined
    assert "missing timeout" in joined

    tiers = {item["suggested_tier"] for item in items}
    assert "tier:semantic" in tiers
    assert ("tier:episodic" in tiers) or ("tier:profile" in tiers)

    for item in items:
        assert item["source"] == "antigravity-cli"
        assert item["suggested_scope"] == "scope:project:demo-app"
        assert "gemini-harvest" in item["suggested_tags"]
        assert "source:antigravity-cli" in item["suggested_tags"]


def test_gemini_harvest_gemini_cli_json_and_jsonl(tmp_path):
    repo_dir = tmp_path / "work" / "api-svc"
    repo_dir.mkdir(parents=True)
    subprocess.run(["git", "init"], cwd=repo_dir, check=True, capture_output=True)

    gemini_tmp = tmp_path / "gemini_tmp"
    proj_a = gemini_tmp / "0123456789abcdef0123456789abcdef"
    (proj_a / "chats").mkdir(parents=True)
    (proj_a / ".project_root").write_text(str(repo_dir) + "\n", encoding="utf-8")
    (proj_a / "chats" / "session-1.json").write_text(
        json.dumps(
            {
                "sessionId": "cli-sess-1",
                "startTime": "2026-12-18T09:00:00Z",
                "messages": [
                    {
                        "type": "user",
                        "timestamp": "2026-12-18T09:00:00Z",
                        "content": "Always use Pydantic v2 models for request validation in this API.",
                    },
                    {
                        "type": "error",
                        "timestamp": "2026-12-18T09:00:01Z",
                        "content": "The root cause was an ignored_cli_error message.",
                    },
                    {
                        "type": "gemini",
                        "timestamp": "2026-12-18T09:00:05Z",
                        "content": [
                            {"text": "We decided to use httpx instead of requests because async endpoints need non-blocking IO."}
                        ],
                    },
                ],
            }
        ),
        encoding="utf-8",
    )

    proj_b = gemini_tmp / "my-notes-tool"
    (proj_b / "chats").mkdir(parents=True)
    jsonl_events = [
        {
            "role": "user",
            "timestamp": "2026-12-19T12:00:00Z",
            "parts": [{"text": "I prefer pytest fixtures over unittest classes for testing."}],
        },
        {
            "role": "model",
            "timestamp": "2026-12-19T12:00:05Z",
            "parts": [
                {"thought": True, "text": "The root cause was a thought_only_cli leak."},
                {"text": "The fix was enabling UTF-8 mode when reading Markdown notes."},
            ],
        },
    ]
    (proj_b / "chats" / "session-2.jsonl").write_text(
        "\n".join(json.dumps(e) for e in jsonl_events) + "\n",
        encoding="utf-8",
    )

    staging_dir = tmp_path / "staging"
    res = _run_gemini_harvester(
        "--source", "gemini-cli",
        "--gemini-cli-dir", str(gemini_tmp),
        "--staging-dir", str(staging_dir),
        "--offline",
    )
    assert res.returncode == 0, res.stderr

    items = [json.loads(line) for line in (staging_dir / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    joined = "\n".join(item["content"] for item in items)
    assert "ignored_cli_error" not in joined
    assert "thought_only_cli" not in joined
    assert "httpx" in joined
    assert "UTF-8 mode" in joined

    scopes_by_text = [(item["suggested_scope"], item["content"], item["source"]) for item in items]
    assert any(s == "scope:project:api-svc" and "httpx" in c and src == "gemini-cli" for s, c, src in scopes_by_text)
    assert any(s == "scope:project:my-notes-tool" and "UTF-8 mode" in c and src == "gemini-cli" for s, c, src in scopes_by_text)


def test_gemini_harvest_takeout_json_html_and_zip(tmp_path):
    import zipfile

    # 1. MyActivity.json (newest-first, mixed safeHtmlItem list and str, plus non-Gemini entry)
    json_path = tmp_path / "MyActivity.json"
    json_path.write_text(
        json.dumps(
            [
                {
                    "header": "YouTube",
                    "title": "Watched video about something",
                    "time": "2026-12-22T11:00:00.000Z",
                    "products": ["YouTube"],
                    "safeHtmlItem": [{"html": "<p>We decided to use youtube_noise instead of real_choice because noise.</p>"}],
                },
                {
                    "header": "Gemini Apps",
                    "title": "Prompted : Remember to use UK English spelling in reports.",
                    "titleUrl": "https://gemini.google.com/app/c/conv123",
                    "time": "2026-12-22T10:05:00.000Z",
                    "products": ["Gemini Apps"],
                    "safeHtmlItem": [
                        {"html": "<p>We decided to use FastAPI instead of Flask because async handlers scale better.</p>"}
                    ],
                },
                {
                    "header": "Gemini Apps",
                    "title": "Prompted How do I fix the deploy?",
                    "details": [{"url": "https://gemini.google.com/app/conv456"}],
                    "time": "2026-12-21T08:00:00.000Z",
                    "products": ["Gemini Apps"],
                    "safeHtmlItem": "<div><p>The root cause was a stale TLS certificate in the proxy container.</p></div>",
                },
            ]
        ),
        encoding="utf-8",
    )

    staging_json = tmp_path / "staging_json"
    res = _run_gemini_harvester(
        "--source", "takeout",
        "--takeout", str(json_path),
        "--staging-dir", str(staging_json),
        "--offline",
    )
    assert res.returncode == 0, res.stderr
    json_items = [json.loads(line) for line in (staging_json / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    joined_json = "\n".join(i["content"] for i in json_items)
    assert "youtube_noise" not in joined_json
    assert "<p>" not in joined_json and "<div>" not in joined_json
    assert "Prompted" not in joined_json
    assert "FastAPI" in joined_json
    assert "stale TLS certificate" in joined_json
    assert all(i["suggested_scope"] == "scope:global" and i["source"] == "gemini-takeout" for i in json_items)

    # 2. MyActivity.html
    html_path = tmp_path / "MyActivity.html"
    html_path.write_text(
        """<html><body>
        <div class="outer-cell">
          <div class="header-cell">Gemini Apps</div>
          <div class="content-cell">Prompted Always use UK English spelling in documentation.<br>Dec 12, 2026, 10:00:00 AM GMT<br><p>Understood. The root cause was a US locale fallback in the linter config.</p></div>
          <div class="content-cell mdl-typography--caption">Products:<br>&emsp;Gemini Apps</div>
        </div>
        </body></html>""",
        encoding="utf-8",
    )
    staging_html = tmp_path / "staging_html"
    res = _run_gemini_harvester(
        "--source", "takeout",
        "--takeout", str(html_path),
        "--staging-dir", str(staging_html),
        "--offline",
    )
    assert res.returncode == 0, res.stderr
    html_items = [json.loads(line) for line in (staging_html / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    joined_html = "\n".join(i["content"] for i in html_items)
    assert "Prompted" not in joined_html
    assert "<p>" not in joined_html
    assert "UK English spelling" in joined_html
    assert "US locale fallback" in joined_html
    assert all(i["suggested_scope"] == "scope:global" and i["source"] == "gemini-takeout" for i in html_items)

    # 3. takeout.zip containing Takeout/My Activity/Gemini Apps/MyActivity.json
    zip_path = tmp_path / "takeout.zip"
    with zipfile.ZipFile(zip_path, "w") as zf:
        zf.writestr(
            "Takeout/My Activity/Gemini Apps/MyActivity.json",
            json.dumps(
                [
                    {
                        "header": "Gemini Apps",
                        "title": "Prompted : What happened to the backup job?",
                        "titleUrl": "https://gemini.google.com/app/c/zipconv1",
                        "time": "2026-12-23T09:00:00.000Z",
                        "products": ["Gemini Apps"],
                        "safeHtmlItem": [
                            {"html": "<p>The issue was a missing read permission on the archive directory.</p>"}
                        ],
                    }
                ]
            ),
        )
    staging_zip = tmp_path / "staging_zip"
    res = _run_gemini_harvester(
        "--source", "takeout",
        "--takeout", str(zip_path),
        "--staging-dir", str(staging_zip),
        "--offline",
    )
    assert res.returncode == 0, res.stderr
    zip_items = [json.loads(line) for line in (staging_zip / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    assert any("missing read permission" in i["content"] for i in zip_items)
    assert all(i["suggested_scope"] == "scope:global" and i["source"] == "gemini-takeout" for i in zip_items)


def test_gemini_harvest_filters_noise_stack_traces_meta_and_flags(tmp_path):
    brain_dir = tmp_path / "brain"

    old_logs = brain_dir / "old-conv" / ".system_generated" / "logs"
    old_logs.mkdir(parents=True)
    (old_logs / "transcript.jsonl").write_text(
        json.dumps(
            {
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "created_at": "2025-06-01T10:00:00Z",
                "content": "We decided to use old_2025_choice instead of something else because it was 2025.",
            }
        )
        + "\n",
        encoding="utf-8",
    )

    new_logs = brain_dir / "new-conv" / ".system_generated" / "logs"
    new_logs.mkdir(parents=True)
    events = [
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-01T10:00:00Z",
            "content": (
                "Traceback (most recent call last):\n"
                '  File "/tmp/x.py", line 10, in main\n'
                "ValueError: the error was bad_stack_trace"
            ),
        },
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-01T10:01:00Z",
            "content": "In PatternExtractor, the harvest pipeline calls the rewriter so the root cause was meta_noise.",
        },
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-01T10:02:00Z",
            "content": "Always use X.",
        },
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-01T10:03:00Z",
            "content": "We decided to use systemd user timers instead of cron because Persistent=true catches missed runs.",
        },
    ]
    (new_logs / "transcript.jsonl").write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")

    staging_dir = tmp_path / "staging"
    res = _run_gemini_harvester(
        "--source", "antigravity",
        "--agy-dir", str(brain_dir),
        "--staging-dir", str(staging_dir),
        "--since", "2026-01-01",
        "--scope", "scope:project:custom",
        "--offline",
    )
    assert res.returncode == 0, res.stderr

    items = [json.loads(line) for line in (staging_dir / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items) == 1, items
    assert "systemd user timers" in items[0]["content"]
    assert items[0]["suggested_scope"] == "scope:project:custom"
    joined = items[0]["content"]
    for noise in ("old_2025_choice", "bad_stack_trace", "meta_noise"):
        assert noise not in joined


def test_gemini_harvest_idempotent_dry_run_force_and_store_dedup(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
    already_text = "We decided to use PostgreSQL instead of MySQL because JSONB indexing is stronger."
    fresh_text = "The root cause was an expired API token in the systemd environment file."
    handler.store.append(
        {
            "content_hash": "existing_1",
            "content": already_text,
            "tags": ["tier:semantic", "scope:global", "status:active"],
        }
    )

    brain_dir = tmp_path / "brain"
    logs_dir = brain_dir / "conv-dedup" / ".system_generated" / "logs"
    logs_dir.mkdir(parents=True)
    events = [
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-10T10:00:00Z",
            "content": already_text,
        },
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-10T10:01:00Z",
            "content": fresh_text,
        },
    ]
    (logs_dir / "transcript.jsonl").write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")

    staging_dir = tmp_path / "staging"
    common = [
        "--source", "antigravity",
        "--agy-dir", str(brain_dir),
        "--staging-dir", str(staging_dir),
        "--url", base_url,
    ]

    # Dry run writes nothing
    res = _run_gemini_harvester(*common, "--dry-run")
    assert res.returncode == 0, res.stderr
    assert not (staging_dir / "candidates.jsonl").exists()
    assert not (staging_dir / "gemini-harvest-state.json").exists()
    assert "expired API token" in res.stdout

    # Normal run skips stored memory, stages fresh candidate, records state
    res = _run_gemini_harvester(*common)
    assert res.returncode == 0, res.stderr
    items = [json.loads(line) for line in (staging_dir / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items) == 1
    assert "expired API token" in items[0]["content"]
    assert (staging_dir / "gemini-harvest-state.json").exists()

    # Simulate user discarding candidates; re-run without --force must not resurrect
    (staging_dir / "candidates.jsonl").unlink()
    res = _run_gemini_harvester(*common)
    assert res.returncode == 0, res.stderr
    assert not (staging_dir / "candidates.jsonl").exists()

    # Re-run with --force re-scans and stages again
    res = _run_gemini_harvester(*common, "--force")
    assert res.returncode == 0, res.stderr
    items = [json.loads(line) for line in (staging_dir / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items) == 1
    assert "expired API token" in items[0]["content"]


def test_install_and_uninstall_manage_gemini_harvester_and_review_defaults(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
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

    env = os.environ.copy()
    env["HOME"] = str(home)
    env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"

    res = subprocess.run(["sh", str(INSTALLER), "--no-seed"], env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr

    installed_harvester = home / ".local" / "bin" / "harvest-gemini-history"
    assert installed_harvester.exists()
    assert os.access(installed_harvester, os.X_OK)
    assert installed_harvester.read_text(encoding="utf-8").splitlines()[0] == "#!/bin/sh"

    staging_dir = tmp_path / "staging"
    staging_dir.mkdir()
    (staging_dir / "candidates.jsonl").write_text(
        json.dumps(
            {
                "source": "antigravity-cli",
                "project": "demo-app",
                "suggested_scope": "scope:project:demo-app",
                "suggested_tier": "tier:episodic",
                "suggested_tags": ["gemini-harvest", "source:antigravity-cli", "harvest:bug"],
                "content": "The root cause was a missing timeout on the connection pool.",
            }
        )
        + "\n",
        encoding="utf-8",
    )

    review_env = env.copy()
    review_env["MCP_MEMORY_URL"] = base_url
    review_env["MCP_MEMORY_STAGING_DIR"] = str(staging_dir)

    res = subprocess.run(
        [str(home / ".local" / "bin" / "review-memory-candidates")],
        input="a\n\n\n\n",
        env=review_env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr
    assert len(handler.store) == 1
    stored = handler.store[0]
    assert "tier:episodic" in stored["tags"]
    assert "agent:antigravity-cli-harvest-approved" in stored["tags"]
    assert handler.ratings[stored["content_hash"]]["rating"] == 1

    res = subprocess.run(["sh", str(UNINSTALLER)], env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr
    assert not installed_harvester.exists()


def test_gemini_harvest_semantic_dedup_skips_paraphrase_and_respects_superseded_and_threshold(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server

    def fake_semantic(query):
        q = query.lower()
        if "fedora" in q:
            return [
                {
                    "memory": {
                        "content_hash": "u1",
                        "content": "Primary workstation runs Fedora Linux.",
                        "tags": [],
                    },
                    "similarity_score": 0.89,
                }
            ]
        if "caddy" in q:
            return [
                {
                    "memory": {
                        "content_hash": "s1",
                        "content": "Use Caddy instead of Nginx.",
                        "tags": ["status:superseded"],
                    },
                    "similarity_score": 0.95,
                }
            ]
        return []

    handler.semantic_results = staticmethod(fake_semantic)

    brain_dir = tmp_path / "brain"
    logs_dir = brain_dir / "conv-sem" / ".system_generated" / "logs"
    logs_dir.mkdir(parents=True)
    events = [
        {
            "source": "USER_EXPLICIT",
            "type": "USER_INPUT",
            "created_at": "2026-12-20T10:00:00Z",
            "content": "<USER_REQUEST>I use Fedora Linux on my main desktop workstation for development.</USER_REQUEST>",
        },
        {
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-20T10:00:05Z",
            "content": "We decided to use Caddy instead of Nginx because automatic TLS simplifies deployment.",
        },
    ]
    (logs_dir / "transcript.jsonl").write_text(
        "\n".join(json.dumps(e) for e in events) + "\n",
        encoding="utf-8",
    )

    # Default threshold (0.82): Fedora paraphrase skipped (0.89 >= 0.82, untagged), Caddy staged (superseded ignored)
    staging_default = tmp_path / "staging_default"
    res = _run_gemini_harvester(
        "--source", "antigravity",
        "--agy-dir", str(brain_dir),
        "--staging-dir", str(staging_default),
        "--url", base_url,
    )
    assert res.returncode == 0, res.stderr
    items = [json.loads(line) for line in (staging_default / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items) == 1, items
    assert "Caddy" in items[0]["content"]
    assert all("Fedora" not in i["content"] for i in items)

    # Higher threshold (0.95): both Fedora (0.89 < 0.95) and Caddy staged
    staging_high = tmp_path / "staging_high"
    res = _run_gemini_harvester(
        "--source", "antigravity",
        "--agy-dir", str(brain_dir),
        "--staging-dir", str(staging_high),
        "--url", base_url,
        "--force",
        "--similarity-threshold", "0.95",
    )
    assert res.returncode == 0, res.stderr
    items_high = [json.loads(line) for line in (staging_high / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items_high) == 2, items_high
    joined_high = "\n".join(i["content"] for i in items_high)
    assert "Fedora" in joined_high and "Caddy" in joined_high

    # Disabled threshold (0): both Fedora and Caddy staged
    staging_off = tmp_path / "staging_off"
    res = _run_gemini_harvester(
        "--source", "antigravity",
        "--agy-dir", str(brain_dir),
        "--staging-dir", str(staging_off),
        "--url", base_url,
        "--force",
        "--similarity-threshold", "0",
    )
    assert res.returncode == 0, res.stderr
    items_off = [json.loads(line) for line in (staging_off / "candidates.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    assert len(items_off) == 2, items_off
    joined_off = "\n".join(i["content"] for i in items_off)
    assert "Fedora" in joined_off and "Caddy" in joined_off


def test_review_handles_409_duplicate_gracefully_and_continues(tmp_path, mock_memory_server):
    base_url, handler = mock_memory_server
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

    env = os.environ.copy()
    env["HOME"] = str(home)
    env["PATH"] = f"{stub_bin}:{env.get('PATH', '')}"

    res = subprocess.run(["sh", str(INSTALLER), "--no-seed"], env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr

    handler.store.append(
        {
            "content_hash": "existing_wal",
            "content": "Use SQLite WAL mode for concurrent reads.",
            "tags": ["tier:semantic", "scope:global", "status:active"],
        }
    )

    staging_dir = tmp_path / "staging"
    staging_dir.mkdir()
    candidates = [
        {
            "source": "antigravity-cli",
            "project": "demo",
            "suggested_scope": "scope:global",
            "suggested_tier": "tier:semantic",
            "suggested_tags": ["gemini-harvest"],
            "content": "Use SQLite WAL mode for concurrent reads.",
        },
        {
            "source": "antigravity-cli",
            "project": "demo",
            "suggested_scope": "scope:global",
            "suggested_tier": "tier:profile",
            "suggested_tags": ["gemini-harvest"],
            "content": "Always run pytest before pushing commits.",
        },
    ]
    (staging_dir / "candidates.jsonl").write_text(
        "\n".join(json.dumps(c) for c in candidates) + "\n",
        encoding="utf-8",
    )

    review_env = env.copy()
    review_env["MCP_MEMORY_URL"] = base_url
    review_env["MCP_MEMORY_STAGING_DIR"] = str(staging_dir)

    res = subprocess.run(
        [str(home / ".local" / "bin" / "review-memory-candidates")],
        input="a\n\n\n\na\n\n\n\n",
        env=review_env,
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr
    assert "already" in res.stdout.lower()
    assert not (staging_dir / "candidates.jsonl").exists()
    assert len(handler.store) == 2
    fresh = next(m for m in handler.store if "pytest" in m["content"])
    assert handler.ratings[fresh["content_hash"]]["rating"] == 1
