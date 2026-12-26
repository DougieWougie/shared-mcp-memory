#!/bin/sh
set -eu

# ==============================================================================
# Harvest useful memory candidates from Gemini history into the shared staging
# queue (~/.local/share/mcp-memory-service/staging/candidates.jsonl) for review
# with review-memory-candidates.
#
# Supported sources:
#   - antigravity : Antigravity CLI (agy) brain transcripts
#   - gemini-cli  : Gemini CLI chats (.json / .jsonl) and fallback logs.json
#   - takeout     : Google Takeout Gemini Apps (MyActivity.json/.html/.zip/dir)
# ==============================================================================

python3 - "$@" <<'PYEOF'
import argparse
import hashlib
import html
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
import zipfile
from collections import Counter
from dataclasses import dataclass, field
from datetime import datetime, timezone
from html.parser import HTMLParser
from pathlib import Path
from typing import Dict, List, Optional, Set, Tuple

DEFAULT_AGY_DIR = os.environ.get(
    "AGY_BRAIN_DIR", str(Path.home() / ".gemini" / "antigravity-cli" / "brain")
)
DEFAULT_GEMINI_CLI_DIR = os.environ.get(
    "GEMINI_CLI_DIR", str(Path.home() / ".gemini" / "tmp")
)
DEFAULT_STAGING_DIR = os.environ.get(
    "MCP_MEMORY_STAGING_DIR",
    str(Path.home() / ".local" / "share" / "mcp-memory-service" / "staging"),
)
DEFAULT_URL = os.environ.get("MCP_MEMORY_URL", "http://127.0.0.1:8000")
DEFAULT_SIMILARITY_THRESHOLD = 0.82

MIN_TEXT_LENGTH = 30
MAX_MESSAGE_LENGTH = 10000
MAX_CANDIDATE_LENGTH = 500
MIN_SINGLE_SENTENCE_LENGTH = 40

TYPE_TO_TIER = {
    "decision": "tier:semantic",
    "bug": "tier:episodic",
    "convention": "tier:profile",
    "profile": "tier:profile",
    "learning": "tier:semantic",
}

HARNESS_MARKERS = (
    "<system-reminder>",
    "</system-reminder>",
    "<command-name>",
    "<command-message>",
    "<ide_opened_file>",
    "<!-- BEGIN SHARED-MCP-MEMORY-PROTOCOL -->",
    "Sender (untrusted metadata):",
    "Conversation context:",
    "(untrusted metadata):",
)

META_KEYWORDS = (
    "patternextractor",
    "harvester",
    "harvest pipeline",
    "rewriter",
    "bootstrap profile",
    "consolidator",
    "memory service",
    "memory-service",
    "meta-filter",
    "autodream",
    "autolearn",
    "bootstrap_utils",
)

CODE_BLOCK_RE = re.compile(r"```[\s\S]*?```", re.MULTILINE)
SENTENCE_SPLIT_RE = re.compile(r"(?<=[.!?])\s+|\n+")
STACK_TRACE_RE = re.compile(
    r"Traceback \(most recent call last\):|"
    r'File "[^"]+", line \d+, in |'
    r"^\s+at\s+\S+\s+\(.*:\d+:\d+\)",
    re.MULTILINE,
)
TEMPORAL_RE = re.compile(
    r"waiting\s+for\s+(?:review|action|response|merge)|"
    r"pending\s+review|"
    r"\bPRs?\s*#\d+",
    re.IGNORECASE,
)
GENERIC_RE = re.compile(
    r"^it\s+is\s+(?:important|necessary|essential)\s+",
    re.IGNORECASE,
)
PROMPT_PREFIX_RE = re.compile(r"^\s*prompted\s*:?\s*", re.IGNORECASE)
GEMINI_CONV_URL_RE = re.compile(r"gemini\.google\.com/app/(?:c/)?([A-Za-z0-9_-]+)")
HEX_HASH_RE = re.compile(r"^[0-9a-f]{16,}$", re.IGNORECASE)
USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*([\s\S]*?)\s*</USER_REQUEST>", re.IGNORECASE)
TAG_BLOCK_RE = re.compile(
    r"<(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|system-reminder|EPHEMERAL_MESSAGE)>"
    r"[\s\S]*?"
    r"</(?:ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|system-reminder|EPHEMERAL_MESSAGE)>",
    re.IGNORECASE,
)
TAKEOUT_DATE_RE = re.compile(
    r"^(?:[A-Z][a-z]{2}\s+\d{1,2},\s+\d{4},\s+\d{1,2}:\d{2}:\d{2}\s*(?:AM|PM)(?:\s+[A-Z]{2,5}(?:[+-]\d{1,2}(?::\d{2})?)?)?|"
    r"\d{1,2}\s+[A-Z][a-z]{2}\s+\d{4},\s+\d{2}:\d{2}:\d{2}(?:\s+[A-Z]{2,5})?|"
    r"\d{4}-\d{2}-\d{2}T[\d:.]+(?:Z|[+-]\d{2}:?\d{2})?)$"
)
TOOL_PATH_KEYS = ("Path", "TargetFile", "Cwd", "SearchPath", "DirectoryPath", "ScriptPath", "path", "cwd", "file_path")

PATTERNS: Dict[str, List[Tuple[re.Pattern, float]]] = {
    "decision": [
        (re.compile(r"\b(?:decided|chose|choosing|going with|opted for|selected|switched)\b.{0,120}\b(?:over|instead of|because|rather than|for)\b", re.IGNORECASE), 0.75),
        (re.compile(r"\b(?:decision|approach|rationale|architecture):\s", re.IGNORECASE), 0.72),
        (re.compile(r"\buse\s+[^.!?\n]{2,60}\s+(?:instead of|rather than|over)\s+[^.!?\n]{2,60}\s+because\b", re.IGNORECASE), 0.80),
        (re.compile(r"\b(?:we(?:'ll| will)|i(?:'ll| will)|let's)\s+(?:use|go with|pick|choose|adopt)\b", re.IGNORECASE), 0.65),
    ],
    "bug": [
        (re.compile(r"\b(?:root cause|bug was|issue was|problem was|error was|cause was)\b", re.IGNORECASE), 0.75),
        (re.compile(r"\b(?:fixed by|fix was|resolved by|the fix|workaround is|workaround was)\b", re.IGNORECASE), 0.72),
        (re.compile(r"\b(?:crash|regression|broke|breaking|broken|failed|failing)\b.{0,100}\b(?:because|due to|caused by)\b", re.IGNORECASE), 0.70),
    ],
    "convention": [
        (re.compile(r"\b(?:convention|rule|pattern|standard|policy):\s", re.IGNORECASE), 0.80),
        (re.compile(r"\b(?:always|never)\s+(?:use|do|add|include|set|run|check|write|prefer|avoid|commit|push)\b", re.IGNORECASE), 0.72),
        (re.compile(r"\bmust\s+(?:always|never)\b", re.IGNORECASE), 0.72),
        (re.compile(r"\b(?:going forward|from now on|remember to|default to)\b", re.IGNORECASE), 0.72),
    ],
    "profile": [
        (re.compile(r"\b(?:i\s+(?:use|prefer|run|work on|live in|am based in)|my\s+(?:primary|preferred|default|setup|workstation|shell|os))\b", re.IGNORECASE), 0.75),
        (re.compile(r"\b(?:prefer|prioritise|prioritize)\s+[^.!?\n]{2,60}\s+(?:over|rather than|instead of)\b", re.IGNORECASE), 0.75),
    ],
    "learning": [
        (re.compile(r"\b(?:learned|learnt|discovered|realised|realized|found out|turns out|til)\b", re.IGNORECASE), 0.70),
        (re.compile(r"\b(?:insight|takeaway|lesson|key finding|gotcha|caveat):\s", re.IGNORECASE), 0.72),
    ],
}

ROLE_TYPES = {
    "user": ("profile", "convention", "decision"),
    "assistant": ("decision", "bug", "convention", "learning"),
}


@dataclass
class Message:
    role: str
    text: str
    timestamp: Optional[datetime] = None


@dataclass
class Session:
    source: str
    session_id: str
    project: str
    scope: str
    fingerprint: str
    mtime: float
    messages: List[Message] = field(default_factory=list)


@dataclass
class Candidate:
    source: str
    session_id: str
    project: str
    scope: str
    memory_type: str
    tier: str
    content: str
    confidence: float
    tags: List[str]


def normalize_text(text: str) -> str:
    return re.sub(r"\s+", " ", text.strip()).lower().rstrip(".!?")


def content_hash(text: str) -> str:
    return hashlib.sha256(normalize_text(text).encode("utf-8")).hexdigest()


def parse_timestamp(raw: Optional[str]) -> Optional[datetime]:
    if not raw or not isinstance(raw, str):
        return None
    s = raw.strip()
    if not s:
        return None
    # ISO 8601
    try:
        iso = s.replace("Z", "+00:00")
        dt = datetime.fromisoformat(iso)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)
    except ValueError:
        pass
    # Google Takeout human-readable timestamps
    cleaned = re.sub(r"\s+(?:GMT|UTC)$", "", s)
    cleaned = re.sub(r"\s+([+-]\d{2}):?(\d{2})$", r" \1\2", cleaned)
    for fmt in (
        "%b %d, %Y, %I:%M:%S %p",
        "%b %d, %Y, %I:%M:%S %p %z",
        "%d %b %Y, %H:%M:%S",
        "%d %b %Y, %H:%M:%S %z",
        "%Y-%m-%d",
    ):
        try:
            dt = datetime.strptime(cleaned, fmt)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt.astimezone(timezone.utc)
        except ValueError:
            continue
    return None


def file_fingerprint(path: Path) -> str:
    try:
        st = path.stat()
        return f"{st.st_size}:{int(st.st_mtime_ns)}"
    except OSError:
        return "0:0"


def data_fingerprint(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:24]


class GitRootResolver:
    def __init__(self) -> None:
        self._cache: Dict[Path, Optional[Path]] = {}
        self._home_gemini = (Path.home() / ".gemini").resolve()

    def git_root(self, raw_path: str) -> Optional[Path]:
        if not raw_path or not isinstance(raw_path, str):
            return None
        cleaned = raw_path.strip()
        if cleaned.startswith('"') and cleaned.endswith('"'):
            try:
                decoded = json.loads(cleaned)
                if isinstance(decoded, str):
                    cleaned = decoded
            except json.JSONDecodeError:
                cleaned = cleaned.strip('"')
        cleaned = cleaned.strip()
        if not cleaned or not cleaned.startswith("/"):
            return None
        path = Path(cleaned)
        try:
            resolved = path.resolve()
        except OSError:
            return None
        if resolved == self._home_gemini or self._home_gemini in resolved.parents:
            return None
        cur = resolved if resolved.is_dir() else resolved.parent
        while cur != cur.parent and not cur.exists():
            cur = cur.parent
        if not cur.exists():
            return None
        # Do not collapse arbitrary /tmp root files into a repo lookup
        if cur == Path("/tmp") or cur == Path("/"):
            return None
        if cur in self._cache:
            return self._cache[cur]
        try:
            res = subprocess.run(
                ["git", "-C", str(cur), "rev-parse", "--show-toplevel"],
                capture_output=True,
                text=True,
                timeout=3,
            )
            root = Path(res.stdout.strip()) if res.returncode == 0 and res.stdout.strip() else None
        except (OSError, subprocess.SubprocessError):
            root = None
        self._cache[cur] = root
        return root

    def infer_project_and_scope(self, paths: List[str]) -> Tuple[str, str]:
        counts: Counter = Counter()
        for p in paths:
            root = self.git_root(p)
            if root and root.name:
                counts[root.name.lower()] += 1
        if counts:
            name = counts.most_common(1)[0][0]
            return name, f"scope:project:{name}"
        return "global", "scope:global"


def extract_tool_paths(obj: object, out: List[str]) -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k in TOOL_PATH_KEYS and isinstance(v, str):
                out.append(v)
            elif isinstance(v, (dict, list)):
                extract_tool_paths(v, out)
    elif isinstance(obj, list):
        for item in obj:
            extract_tool_paths(item, out)


def clean_user_input(raw: str) -> str:
    match = USER_REQUEST_RE.search(raw)
    if match:
        text = match.group(1)
    else:
        text = TAG_BLOCK_RE.sub("", raw)
    return text.strip()


# ------------------------------------------------------------------------------
# HTML -> Plain text helper (stdlib only)
# ------------------------------------------------------------------------------

class HtmlToTextParser(HTMLParser):
    BLOCK_TAGS = {"p", "div", "br", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote"}

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self._chunks: List[str] = []
        self._skip_depth = 0
        self._in_pre = False

    def handle_starttag(self, tag: str, attrs) -> None:
        t = tag.lower()
        if t in ("script", "style"):
            self._skip_depth += 1
            return
        if self._skip_depth:
            return
        if t == "pre":
            self._in_pre = True
            self._chunks.append("\n```\n")
        elif t in self.BLOCK_TAGS:
            self._chunks.append("\n")

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t in ("script", "style") and self._skip_depth:
            self._skip_depth -= 1
            return
        if self._skip_depth:
            return
        if t == "pre" and self._in_pre:
            self._in_pre = False
            self._chunks.append("\n```\n")
        elif t in self.BLOCK_TAGS:
            self._chunks.append("\n")

    def handle_data(self, data: str) -> None:
        if self._skip_depth:
            return
        self._chunks.append(data)

    def get_text(self) -> str:
        raw = "".join(self._chunks)
        lines = [line.strip() for line in raw.splitlines()]
        cleaned: List[str] = []
        blank = False
        for line in lines:
            if not line:
                if not blank and cleaned:
                    cleaned.append("")
                blank = True
            else:
                cleaned.append(line)
                blank = False
        return "\n".join(cleaned).strip()


def html_to_text(fragment: str) -> str:
    parser = HtmlToTextParser()
    parser.feed(fragment)
    parser.close()
    return parser.get_text()


class TakeoutHtmlActivityParser(HTMLParser):
    """Parse Google Takeout MyActivity.html outer-cell blocks."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.entries: List[dict] = []
        self._div_stack: List[str] = []
        self._outer_depth: Optional[int] = None
        self._cur_role: Optional[str] = None
        self._cur_role_depth: Optional[int] = None
        self._header_parts: List[str] = []
        self._caption_parts: List[str] = []
        self._content_chunks: List[str] = []
        self._urls: List[str] = []
        self._skip_depth = 0
        self._in_pre = False

    def _flush_entry(self) -> None:
        header = " ".join(p.strip() for p in self._header_parts if p.strip())
        caption = " ".join(p.strip() for p in self._caption_parts if p.strip())
        content = "".join(self._content_chunks).strip()
        if content or header:
            self.entries.append(
                {
                    "header": header,
                    "caption": caption,
                    "content": content,
                    "urls": list(self._urls),
                }
            )
        self._header_parts = []
        self._caption_parts = []
        self._content_chunks = []
        self._urls = []

    def handle_starttag(self, tag: str, attrs) -> None:
        t = tag.lower()
        attr_map = {k.lower(): (v or "") for k, v in attrs}
        classes = set(attr_map.get("class", "").split())

        if t in ("script", "style"):
            self._skip_depth += 1
            return

        if t == "div":
            depth = len(self._div_stack) + 1
            role = "div"
            if self._outer_depth is None and "outer-cell" in classes:
                self._outer_depth = depth
                role = "outer"
            elif self._outer_depth is not None and self._cur_role is None:
                if "header-cell" in classes:
                    self._cur_role = "header"
                    self._cur_role_depth = depth
                    role = "header"
                elif "content-cell" in classes:
                    if "mdl-typography--caption" in classes:
                        self._cur_role = "caption"
                        role = "caption"
                    else:
                        self._cur_role = "content"
                        role = "content"
                    self._cur_role_depth = depth
            self._div_stack.append(role)
            if self._cur_role == "content" and not self._skip_depth:
                self._content_chunks.append("\n")
            return

        if self._skip_depth or self._outer_depth is None:
            return

        if t == "a" and self._cur_role in ("content", "caption"):
            href = attr_map.get("href", "")
            if href:
                self._urls.append(href)
        if self._cur_role == "content":
            if t == "pre":
                self._in_pre = True
                self._content_chunks.append("\n```\n")
            elif t in HtmlToTextParser.BLOCK_TAGS:
                self._content_chunks.append("\n")

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t in ("script", "style") and self._skip_depth:
            self._skip_depth -= 1
            return
        if t == "div" and self._div_stack:
            depth = len(self._div_stack)
            self._div_stack.pop()
            if self._cur_role == "content" and not self._skip_depth:
                self._content_chunks.append("\n")
            if self._cur_role_depth is not None and depth == self._cur_role_depth:
                self._cur_role = None
                self._cur_role_depth = None
            if self._outer_depth is not None and depth == self._outer_depth:
                self._flush_entry()
                self._outer_depth = None
            return
        if self._skip_depth or self._outer_depth is None:
            return
        if self._cur_role == "content":
            if t == "pre" and self._in_pre:
                self._in_pre = False
                self._content_chunks.append("\n```\n")
            elif t in HtmlToTextParser.BLOCK_TAGS:
                self._content_chunks.append("\n")

    def handle_data(self, data: str) -> None:
        if self._skip_depth or self._outer_depth is None:
            return
        if self._cur_role == "header":
            self._header_parts.append(data)
        elif self._cur_role == "caption":
            self._caption_parts.append(data)
        elif self._cur_role == "content":
            self._content_chunks.append(data)


# ------------------------------------------------------------------------------
# Source 1: Antigravity CLI
# ------------------------------------------------------------------------------

def load_antigravity_sessions(agy_dir: Path, git_resolver: GitRootResolver) -> List[Session]:
    sessions: List[Session] = []
    if not agy_dir.is_dir():
        return sessions

    for conv_dir in sorted(agy_dir.iterdir()):
        if not conv_dir.is_dir():
            continue
        logs_dir = conv_dir / ".system_generated" / "logs"
        if not logs_dir.is_dir():
            continue
        full_path = logs_dir / "transcript_full.jsonl"
        compact_path = logs_dir / "transcript.jsonl"
        transcript = full_path if full_path.is_file() else (compact_path if compact_path.is_file() else None)
        if transcript is None:
            continue

        messages: List[Message] = []
        tool_paths: List[str] = []
        try:
            with transcript.open(encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        obj = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if not isinstance(obj, dict):
                        continue
                    ts = parse_timestamp(obj.get("created_at") or obj.get("timestamp"))
                    src = str(obj.get("source") or "")
                    ev_type = str(obj.get("type") or "")
                    content = obj.get("content")

                    if ev_type == "USER_INPUT" or src.startswith("USER"):
                        if isinstance(content, str) and content.strip():
                            cleaned = clean_user_input(content)
                            if cleaned:
                                messages.append(Message(role="user", text=cleaned, timestamp=ts))
                    elif src == "MODEL":
                        if isinstance(obj.get("tool_calls"), list):
                            extract_tool_paths(obj["tool_calls"], tool_paths)
                        if ev_type != "GENERIC" and isinstance(content, str) and content.strip():
                            messages.append(Message(role="assistant", text=content.strip(), timestamp=ts))
        except OSError:
            continue

        if not messages:
            continue

        project, scope = git_resolver.infer_project_and_scope(tool_paths)
        try:
            mtime = transcript.stat().st_mtime
        except OSError:
            mtime = 0.0
        sessions.append(
            Session(
                source="antigravity-cli",
                session_id=conv_dir.name,
                project=project,
                scope=scope,
                fingerprint=f"{transcript.name}:{file_fingerprint(transcript)}",
                mtime=mtime,
                messages=messages,
            )
        )

    sessions.sort(key=lambda s: s.mtime, reverse=True)
    return sessions


# ------------------------------------------------------------------------------
# Source 2: Gemini CLI
# ------------------------------------------------------------------------------

def _extract_gemini_cli_text(item: dict) -> str:
    # Structured parts list (modern Gemini API / JSONL format)
    parts = item.get("parts")
    if isinstance(parts, list):
        chunks = []
        for part in parts:
            if isinstance(part, str) and part.strip():
                chunks.append(part.strip())
            elif isinstance(part, dict):
                if part.get("thought") is True:
                    continue
                if "functionCall" in part or "functionResponse" in part:
                    continue
                text = part.get("text")
                if isinstance(text, str) and text.strip():
                    chunks.append(text.strip())
        if chunks:
            return "\n".join(chunks)

    # content field (string or list of blocks)
    content = item.get("content")
    if isinstance(content, str) and content.strip():
        return content.strip()
    if isinstance(content, list):
        chunks = []
        for block in content:
            if isinstance(block, str) and block.strip():
                chunks.append(block.strip())
            elif isinstance(block, dict):
                if block.get("thought") is True:
                    continue
                text = block.get("text")
                if isinstance(text, str) and text.strip():
                    chunks.append(text.strip())
        if chunks:
            return "\n".join(chunks)

    # message field (string or nested dict)
    message = item.get("message")
    if isinstance(message, str) and message.strip():
        return message.strip()
    if isinstance(message, dict):
        return _extract_gemini_cli_text(message)

    text = item.get("text")
    if isinstance(text, str) and text.strip():
        return text.strip()
    return ""


def _normalise_cli_role(item: dict) -> Optional[str]:
    raw = str(item.get("type") or item.get("role") or "").strip().lower()
    if raw in ("user", "human"):
        return "user"
    if raw in ("gemini", "model", "assistant"):
        return "assistant"
    if raw in ("error", "info", "system", "tool", "thought"):
        return None
    return None


def _load_projects_map(gemini_cli_dir: Path) -> Dict[str, str]:
    projects_file = gemini_cli_dir.parent / "projects.json"
    if not projects_file.is_file():
        return {}
    try:
        data = json.loads(projects_file.read_text(encoding="utf-8", errors="replace"))
    except (OSError, json.JSONDecodeError):
        return {}
    result: Dict[str, str] = {}
    if isinstance(data, dict):
        mapping = data.get("projects") if isinstance(data.get("projects"), dict) else data
        for k, v in mapping.items():
            if isinstance(k, str) and isinstance(v, str):
                result[k] = v
                result[v] = k
    return result


def _resolve_gemini_cli_project(
    proj_dir: Path,
    projects_map: Dict[str, str],
    git_resolver: GitRootResolver,
    tool_paths: List[str],
) -> Tuple[str, str]:
    root_file = proj_dir / ".project_root"
    if root_file.is_file():
        try:
            raw_root = root_file.read_text(encoding="utf-8", errors="replace").strip()
        except OSError:
            raw_root = ""
        if raw_root:
            groot = git_resolver.git_root(raw_root)
            name = groot.name.lower() if groot else Path(raw_root).name.lower()
            if name:
                return name, f"scope:project:{name}"

    mapped = projects_map.get(proj_dir.name)
    if mapped:
        if mapped.startswith("/"):
            groot = git_resolver.git_root(mapped)
            name = groot.name.lower() if groot else Path(mapped).name.lower()
        else:
            name = mapped.lower()
        if name:
            return name, f"scope:project:{name}"

    if not HEX_HASH_RE.match(proj_dir.name):
        name = proj_dir.name.lower()
        return name, f"scope:project:{name}"

    return git_resolver.infer_project_and_scope(tool_paths)


def _parse_gemini_cli_items(raw_items: list, tool_paths: List[str]) -> List[Message]:
    messages: List[Message] = []
    for item in raw_items:
        if not isinstance(item, dict):
            continue
        extract_tool_paths(item.get("toolCalls") or item.get("tool_calls"), tool_paths)
        role = _normalise_cli_role(item)
        if not role:
            continue
        text = _extract_gemini_cli_text(item)
        if not text:
            continue
        ts = parse_timestamp(item.get("timestamp") or item.get("created_at") or item.get("time"))
        messages.append(Message(role=role, text=text, timestamp=ts))
    return messages


def load_gemini_cli_sessions(gemini_cli_dir: Path, git_resolver: GitRootResolver) -> List[Session]:
    sessions: List[Session] = []
    if not gemini_cli_dir.is_dir():
        return sessions

    projects_map = _load_projects_map(gemini_cli_dir)

    for proj_dir in sorted(p for p in gemini_cli_dir.iterdir() if p.is_dir()):
        chats_dir = proj_dir / "chats"
        files: List[Path] = []
        if chats_dir.is_dir():
            files = sorted(
                list(chats_dir.glob("*.jsonl")) + list(chats_dir.glob("*.json"))
            )
        if not files:
            logs_json = proj_dir / "logs.json"
            if logs_json.is_file():
                files = [logs_json]

        for fp in files:
            raw_items: list = []
            session_id = f"{proj_dir.name}/{fp.stem}"
            try:
                if fp.suffix.lower() == ".jsonl":
                    with fp.open(encoding="utf-8", errors="replace") as fh:
                        for line in fh:
                            line = line.strip()
                            if not line:
                                continue
                            try:
                                obj = json.loads(line)
                            except json.JSONDecodeError:
                                continue
                            if isinstance(obj, dict):
                                raw_items.append(obj)
                else:
                    data = json.loads(fp.read_text(encoding="utf-8", errors="replace"))
                    if isinstance(data, dict):
                        if data.get("sessionId"):
                            session_id = str(data["sessionId"])
                        msgs = data.get("messages")
                        if isinstance(msgs, list):
                            raw_items = msgs
                    elif isinstance(data, list):
                        raw_items = data
            except (OSError, json.JSONDecodeError):
                continue

            tool_paths: List[str] = []
            messages = _parse_gemini_cli_items(raw_items, tool_paths)
            if not messages:
                continue

            project, scope = _resolve_gemini_cli_project(proj_dir, projects_map, git_resolver, tool_paths)
            try:
                mtime = fp.stat().st_mtime
            except OSError:
                mtime = 0.0
            sessions.append(
                Session(
                    source="gemini-cli",
                    session_id=session_id,
                    project=project,
                    scope=scope,
                    fingerprint=file_fingerprint(fp),
                    mtime=mtime,
                    messages=messages,
                )
            )

    sessions.sort(key=lambda s: s.mtime, reverse=True)
    return sessions


# ------------------------------------------------------------------------------
# Source 3: Google Takeout (Gemini Apps)
# ------------------------------------------------------------------------------

def _is_gemini_activity(entry: dict) -> bool:
    header = str(entry.get("header") or "").lower()
    products = [str(p).lower() for p in (entry.get("products") or []) if isinstance(p, str)]
    if header or products:
        return ("gemini" in header) or any("gemini" in p for p in products)
    return True


def _extract_takeout_conv_id(entry: dict, ts: Optional[datetime]) -> str:
    urls: List[str] = []
    if isinstance(entry.get("titleUrl"), str):
        urls.append(entry["titleUrl"])
    details = entry.get("details")
    if isinstance(details, list):
        for d in details:
            if isinstance(d, dict) and isinstance(d.get("url"), str):
                urls.append(d["url"])
    for url in urls:
        m = GEMINI_CONV_URL_RE.search(url)
        if m:
            return m.group(1)
    if ts is not None:
        return ts.strftime("%Y-%m-%d")
    return "undated"


def _extract_safe_html_text(raw_html_item: object) -> str:
    fragments: List[str] = []
    if isinstance(raw_html_item, str):
        fragments.append(raw_html_item)
    elif isinstance(raw_html_item, list):
        for item in raw_html_item:
            if isinstance(item, str):
                fragments.append(item)
            elif isinstance(item, dict) and isinstance(item.get("html"), str):
                fragments.append(item["html"])
    elif isinstance(raw_html_item, dict) and isinstance(raw_html_item.get("html"), str):
        fragments.append(raw_html_item["html"])
    if not fragments:
        return ""
    return "\n\n".join(t for t in (html_to_text(f) for f in fragments) if t)


def _parse_takeout_json_bytes(raw_bytes: bytes, label: str) -> List[Session]:
    try:
        data = json.loads(raw_bytes.decode("utf-8", errors="replace"))
    except json.JSONDecodeError:
        return []
    if not isinstance(data, list):
        return []

    grouped: Dict[str, List[Message]] = {}
    for entry in data:
        if not isinstance(entry, dict):
            continue
        if not _is_gemini_activity(entry):
            continue
        ts = parse_timestamp(entry.get("time"))
        raw_title = str(entry.get("title") or "")
        prompt = PROMPT_PREFIX_RE.sub("", raw_title).strip() if PROMPT_PREFIX_RE.match(raw_title) else ""
        response = _extract_safe_html_text(entry.get("safeHtmlItem"))
        if not prompt and not response:
            continue
        conv_id = _extract_takeout_conv_id(entry, ts)
        bucket = grouped.setdefault(conv_id, [])
        if prompt:
            bucket.append(Message(role="user", text=prompt, timestamp=ts))
        if response:
            bucket.append(Message(role="assistant", text=response, timestamp=ts))

    fp = data_fingerprint(raw_bytes)
    sessions: List[Session] = []
    for conv_id, msgs in grouped.items():
        # Sort chronologically while keeping prompt before response for equal timestamps.
        msgs_indexed = list(enumerate(msgs))
        msgs_indexed.sort(
            key=lambda pair: (
                pair[1].timestamp.timestamp() if pair[1].timestamp else 0.0,
                0 if pair[1].role == "user" else 1,
                pair[0],
            )
        )
        ordered = [pair[1] for pair in msgs_indexed]
        latest = max((m.timestamp.timestamp() for m in ordered if m.timestamp), default=0.0)
        sessions.append(
            Session(
                source="gemini-takeout",
                session_id=f"{label}:{conv_id}",
                project="global",
                scope="scope:global",
                fingerprint=f"{fp}:{len(ordered)}",
                mtime=latest,
                messages=ordered,
            )
        )
    return sessions


def _parse_takeout_html_bytes(raw_bytes: bytes, label: str) -> List[Session]:
    parser = TakeoutHtmlActivityParser()
    parser.feed(raw_bytes.decode("utf-8", errors="replace"))
    parser.close()

    grouped: Dict[str, List[Message]] = {}
    for entry in parser.entries:
        header = entry["header"].lower()
        caption = entry["caption"].lower()
        urls = entry["urls"]
        content = entry["content"]
        is_gemini = (
            "gemini" in header
            or "gemini" in caption
            or any("gemini.google.com" in u for u in urls)
            or bool(PROMPT_PREFIX_RE.match(content))
        )
        if not is_gemini:
            continue

        lines = [ln.strip() for ln in content.splitlines() if ln.strip()]
        if not lines:
            continue

        ts: Optional[datetime] = None
        ts_idx: Optional[int] = None
        for idx, ln in enumerate(lines):
            if TAKEOUT_DATE_RE.match(ln):
                parsed = parse_timestamp(ln)
                if parsed is not None:
                    ts = parsed
                    ts_idx = idx
                    break

        if ts_idx is not None:
            before = lines[:ts_idx]
            after = lines[ts_idx + 1:]
            prompt_raw = "\n".join(before)
            response = "\n".join(after).strip()
        else:
            prompt_raw = lines[0]
            response = "\n".join(lines[1:]).strip()

        prompt = PROMPT_PREFIX_RE.sub("", prompt_raw).strip()
        if not prompt and not response:
            continue

        conv_id = None
        for url in urls:
            m = GEMINI_CONV_URL_RE.search(url)
            if m:
                conv_id = m.group(1)
                break
        if not conv_id:
            conv_id = ts.strftime("%Y-%m-%d") if ts else "undated"

        bucket = grouped.setdefault(conv_id, [])
        if prompt:
            bucket.append(Message(role="user", text=prompt, timestamp=ts))
        if response:
            bucket.append(Message(role="assistant", text=response, timestamp=ts))

    fp = data_fingerprint(raw_bytes)
    sessions: List[Session] = []
    for conv_id, msgs in grouped.items():
        latest = max((m.timestamp.timestamp() for m in msgs if m.timestamp), default=0.0)
        sessions.append(
            Session(
                source="gemini-takeout",
                session_id=f"{label}:{conv_id}",
                project="global",
                scope="scope:global",
                fingerprint=f"{fp}:{len(msgs)}",
                mtime=latest,
                messages=msgs,
            )
        )
    return sessions


def _select_takeout_paths(names: List[str]) -> List[str]:
    """From a list of archive/dir paths, prefer MyActivity.json over .html in the same dir."""
    by_dir: Dict[str, Dict[str, str]] = {}
    for name in names:
        lower = name.lower()
        base = os.path.basename(lower)
        if base not in ("myactivity.json", "myactivity.html"):
            continue
        parent = os.path.dirname(name)
        entry = by_dir.setdefault(parent, {})
        ext = os.path.splitext(base)[1]
        entry[ext] = name

    # Prefer Gemini Apps folders if any match
    selected: List[str] = []
    gemini_dirs = [d for d in by_dir if "gemini" in d.lower()]
    dirs_to_use = gemini_dirs if gemini_dirs else list(by_dir.keys())
    for d in sorted(dirs_to_use):
        exts = by_dir[d]
        if ".json" in exts:
            selected.append(exts[".json"])
        elif ".html" in exts:
            selected.append(exts[".html"])
    return selected


def load_takeout_sessions(takeout_path: Path) -> List[Session]:
    sessions: List[Session] = []
    if not takeout_path.exists():
        print(f"Error: Takeout path not found: {takeout_path}", file=sys.stderr)
        sys.exit(1)

    if takeout_path.is_file():
        suffix = takeout_path.suffix.lower()
        if suffix == ".zip":
            try:
                with zipfile.ZipFile(takeout_path, "r") as zf:
                    chosen = _select_takeout_paths(zf.namelist())
                    for member in chosen:
                        raw = zf.read(member)
                        label = Path(member).stem
                        if member.lower().endswith(".json"):
                            sessions.extend(_parse_takeout_json_bytes(raw, label))
                        else:
                            sessions.extend(_parse_takeout_html_bytes(raw, label))
            except (OSError, zipfile.BadZipFile) as exc:
                print(f"Error: Could not read Takeout zip {takeout_path}: {exc}", file=sys.stderr)
                sys.exit(1)
        elif suffix == ".json":
            raw = takeout_path.read_bytes()
            sessions.extend(_parse_takeout_json_bytes(raw, takeout_path.stem))
        elif suffix in (".html", ".htm"):
            raw = takeout_path.read_bytes()
            sessions.extend(_parse_takeout_html_bytes(raw, takeout_path.stem))
        else:
            print(f"Error: Unsupported Takeout file type: {takeout_path}", file=sys.stderr)
            sys.exit(1)
    else:
        found = [
            str(p)
            for p in takeout_path.rglob("*")
            if p.is_file() and p.name.lower() in ("myactivity.json", "myactivity.html")
        ]
        for path_str in _select_takeout_paths(found):
            p = Path(path_str)
            raw = p.read_bytes()
            if p.suffix.lower() == ".json":
                sessions.extend(_parse_takeout_json_bytes(raw, p.parent.name or p.stem))
            else:
                sessions.extend(_parse_takeout_html_bytes(raw, p.parent.name or p.stem))

    sessions.sort(key=lambda s: s.mtime, reverse=True)
    return sessions


# ------------------------------------------------------------------------------
# Extraction & Filtering
# ------------------------------------------------------------------------------

def is_harness_or_noise(text: str) -> bool:
    if any(marker in text for marker in HARNESS_MARKERS):
        return True
    if len(text) > MAX_MESSAGE_LENGTH:
        return True
    if STACK_TRACE_RE.search(text):
        return True
    return False


def is_meta_discussion(text: str) -> bool:
    lower = text.lower()
    return sum(1 for kw in META_KEYWORDS if kw in lower) >= 2


def has_convention_match(text: str) -> bool:
    return any(pat.search(text) for pat, _ in PATTERNS["convention"])


def split_sentences(text: str) -> List[str]:
    return [s.strip() for s in SENTENCE_SPLIT_RE.split(text.strip()) if s.strip()]


def extract_context(text: str, match: re.Match) -> str:
    sentences = split_sentences(text)
    if not sentences:
        return text[:MAX_CANDIDATE_LENGTH].strip()

    match_start = match.start()
    char_pos = 0
    match_idx = 0
    for idx, sent in enumerate(sentences):
        sent_start = text.find(sent, char_pos)
        if sent_start == -1:
            sent_start = char_pos
        sent_end = sent_start + len(sent)
        if sent_start <= match_start < sent_end:
            match_idx = idx
            break
        char_pos = sent_end

    target = sentences[match_idx]
    if len(target) >= MIN_SINGLE_SENTENCE_LENGTH:
        result = target
    else:
        start_idx = max(0, match_idx - 1)
        end_idx = min(len(sentences), match_idx + 2)
        result = " ".join(sentences[start_idx:end_idx])

    result = re.sub(r"\s+", " ", result).strip()
    if result and result[-1] not in ".!?":
        result += "."
    return result[:MAX_CANDIDATE_LENGTH].strip()


def extract_candidates_from_session(
    session: Session,
    min_confidence: float,
    since_dt: Optional[datetime],
    scope_override: Optional[str],
) -> List[Candidate]:
    scope = scope_override or session.scope
    extracted: List[Candidate] = []

    for msg in session.messages:
        if since_dt is not None and msg.timestamp is not None and msg.timestamp < since_dt:
            continue
        raw = msg.text.strip()
        if len(raw) < MIN_TEXT_LENGTH:
            continue
        if is_harness_or_noise(raw):
            continue

        clean = CODE_BLOCK_RE.sub("", raw).strip()
        if len(clean) < MIN_TEXT_LENGTH:
            continue
        if is_meta_discussion(clean) and not has_convention_match(clean):
            continue

        allowed_types = ROLE_TYPES.get(msg.role, ())
        for mtype in allowed_types:
            best_match = None
            best_conf = 0.0
            match_count = 0
            for pat, base_conf in PATTERNS[mtype]:
                m = pat.search(clean)
                if m:
                    match_count += 1
                    if base_conf > best_conf:
                        best_conf = base_conf
                        best_match = m
            if not best_match:
                continue
            confidence = min(best_conf + 0.05 * (match_count - 1), 1.0)
            if confidence < min_confidence:
                continue

            snippet = extract_context(clean, best_match)
            if len(snippet) < MIN_TEXT_LENGTH:
                continue
            if TEMPORAL_RE.search(snippet) or GENERIC_RE.search(snippet):
                continue
            if is_meta_discussion(snippet) and mtype != "convention":
                continue

            tags = ["gemini-harvest", f"source:{session.source}", f"harvest:{mtype}"]
            extracted.append(
                Candidate(
                    source=session.source,
                    session_id=session.session_id,
                    project=session.project,
                    scope=scope,
                    memory_type=mtype,
                    tier=TYPE_TO_TIER[mtype],
                    content=snippet,
                    confidence=round(confidence, 2),
                    tags=tags,
                )
            )

    return extracted


def consolidate_candidates(candidates: List[Candidate], threshold: float = 0.45) -> List[Candidate]:
    if len(candidates) <= 1:
        return candidates

    def jaccard(a: str, b: str) -> float:
        wa = set(re.findall(r"[a-z0-9]+", a.lower()))
        wb = set(re.findall(r"[a-z0-9]+", b.lower()))
        if not wa or not wb:
            return 0.0
        return len(wa & wb) / len(wa | wb)

    kept: List[Candidate] = []
    used: Set[int] = set()
    ordered = sorted(enumerate(candidates), key=lambda x: (-len(x[1].content), -x[1].confidence))
    for i, cand in ordered:
        if i in used:
            continue
        for j, other in ordered:
            if j != i and j not in used and jaccard(cand.content, other.content) > threshold:
                used.add(j)
        kept.append(cand)
        used.add(i)
    return kept


# ------------------------------------------------------------------------------
# State & Store Helpers
# ------------------------------------------------------------------------------

def load_state(state_path: Path) -> dict:
    if not state_path.is_file():
        return {"sessions": {}, "seen_hashes": []}
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            data.setdefault("sessions", {})
            data.setdefault("seen_hashes", [])
            return data
    except (OSError, json.JSONDecodeError):
        pass
    return {"sessions": {}, "seen_hashes": []}


def save_state(state_path: Path, state: dict) -> None:
    state_path.parent.mkdir(parents=True, exist_ok=True)
    state_path.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def is_service_healthy(base_url: str) -> bool:
    base = base_url.rstrip("/")
    try:
        with urllib.request.urlopen(f"{base}/api/health", timeout=2):
            return True
    except (urllib.error.URLError, urllib.error.HTTPError, OSError):
        return False


def fetch_active_memory_hashes(base_url: str) -> Set[str]:
    base = base_url.rstrip("/")
    req = urllib.request.Request(
        f"{base}/api/search/by-tag",
        data=json.dumps({"tags": ["status:active"], "match_all": True}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            payload = json.loads(resp.read().decode("utf-8") or "{}")
    except (urllib.error.URLError, urllib.error.HTTPError, json.JSONDecodeError, OSError):
        return set()

    items = payload if isinstance(payload, list) else (payload.get("memories") or payload.get("results") or [])
    hashes: Set[str] = set()
    for item in items:
        if not isinstance(item, dict):
            continue
        mem = item["memory"] if isinstance(item.get("memory"), dict) else item
        content = (mem.get("content") or "").strip()
        if content:
            hashes.add(content_hash(content))
    return hashes


def find_semantic_duplicate(
    base_url: str,
    content: str,
    threshold: float,
) -> Optional[Tuple[float, str]]:
    base = base_url.rstrip("/")
    req = urllib.request.Request(
        f"{base}/api/search",
        data=json.dumps(
            {
                "query": content,
                "n_results": 5,
                "similarity_threshold": threshold,
            }
        ).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            payload = json.loads(resp.read().decode("utf-8") or "{}")
    except (urllib.error.URLError, urllib.error.HTTPError, json.JSONDecodeError, OSError):
        return None

    items = payload.get("results") if isinstance(payload, dict) else []
    if not isinstance(items, list):
        return None

    target_hash = content_hash(content)
    for item in items:
        if not isinstance(item, dict):
            continue
        mem = item["memory"] if isinstance(item.get("memory"), dict) else item
        tags = mem.get("tags") or []
        if "status:superseded" in tags or item.get("status") == "superseded":
            continue
        existing_content = (mem.get("content") or "").strip()
        score = item.get("similarity_score")
        if existing_content and content_hash(existing_content) == target_hash:
            return (1.0, existing_content)
        if score is not None and float(score) >= threshold:
            return (float(score), existing_content)
    return None


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="harvest-gemini-history",
        description="Extract durable memory candidates from Gemini history into the review staging queue.",
    )
    parser.add_argument(
        "-s", "--source",
        action="append",
        choices=["all", "antigravity", "gemini-cli", "takeout"],
        help="Source to harvest (repeatable; default: all available sources).",
    )
    parser.add_argument("--agy-dir", default=DEFAULT_AGY_DIR, help="Antigravity brain directory.")
    parser.add_argument("--gemini-cli-dir", default=DEFAULT_GEMINI_CLI_DIR, help="Gemini CLI tmp directory.")
    parser.add_argument("--takeout", default=None, help="Path to Takeout MyActivity.json/.html/.zip or directory.")
    parser.add_argument("-c", "--min-confidence", type=float, default=0.70, help="Minimum pattern confidence (default: 0.70).")
    parser.add_argument(
        "--similarity-threshold",
        type=float,
        default=DEFAULT_SIMILARITY_THRESHOLD,
        help="Semantic similarity threshold (0.0-1.0) to skip near-duplicates already in the store (default: 0.82; 0 disables).",
    )
    parser.add_argument("--since", default=None, help="Only include messages/sessions on or after YYYY-MM-DD.")
    parser.add_argument("--limit", type=int, default=0, help="Max sessions per source, newest first (0 = unlimited).")
    parser.add_argument("--scope", default=None, help="Override suggested_scope for all staged candidates.")
    parser.add_argument("--staging-dir", default=DEFAULT_STAGING_DIR, help="Directory holding candidates.jsonl and state.")
    parser.add_argument("-u", "--url", default=DEFAULT_URL, help="Base URL of mcp-memory-service.")
    parser.add_argument("--offline", action="store_true", help="Do not query mcp-memory-service for deduplication.")
    parser.add_argument("--force", action="store_true", help="Re-scan sessions and ignore prior harvest state.")
    parser.add_argument("-n", "--dry-run", action="store_true", help="Preview extracted candidates without writing.")
    parser.add_argument("--review", action="store_true", help="Run review-memory-candidates after staging.")
    return parser.parse_args()


def main() -> int:
    args = parse_args()

    sources = args.source or ["all"]
    explicit_takeout = "takeout" in sources
    if "all" in sources:
        active_sources = ["antigravity", "gemini-cli"] + (["takeout"] if args.takeout else [])
    else:
        active_sources = list(dict.fromkeys(sources))

    if explicit_takeout and not args.takeout:
        print("Error: --source takeout requires --takeout PATH.", file=sys.stderr)
        return 1

    if not (0.0 <= args.similarity_threshold <= 1.0):
        print(
            f"Error: --similarity-threshold must be between 0.0 and 1.0, got {args.similarity_threshold}.",
            file=sys.stderr,
        )
        return 1

    since_dt: Optional[datetime] = None
    if args.since:
        since_dt = parse_timestamp(args.since)
        if since_dt is None:
            print(f"Error: Invalid --since date: {args.since} (expected YYYY-MM-DD).", file=sys.stderr)
            return 1

    staging_dir = Path(args.staging_dir)
    candidates_path = staging_dir / "candidates.jsonl"
    state_path = staging_dir / "gemini-harvest-state.json"

    state = {"sessions": {}, "seen_hashes": []} if args.force else load_state(state_path)
    processed_sessions: Dict[str, str] = state["sessions"]
    seen_hashes: Set[str] = set(state["seen_hashes"])

    # Load existing staged texts so we never duplicate within candidates.jsonl.
    existing_staged_hashes: Set[str] = set()
    if candidates_path.is_file():
        for line in candidates_path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
                c = (rec.get("content") or "").strip()
                if c:
                    existing_staged_hashes.add(content_hash(c))
            except json.JSONDecodeError:
                continue

    service_online = (not args.offline) and is_service_healthy(args.url)
    active_store_hashes: Set[str] = fetch_active_memory_hashes(args.url) if service_online else set()
    git_resolver = GitRootResolver()

    all_sessions: List[Session] = []
    if "antigravity" in active_sources:
        found = load_antigravity_sessions(Path(args.agy_dir), git_resolver)
        all_sessions.extend(found[: args.limit] if args.limit > 0 else found)
    if "gemini-cli" in active_sources:
        found = load_gemini_cli_sessions(Path(args.gemini_cli_dir), git_resolver)
        all_sessions.extend(found[: args.limit] if args.limit > 0 else found)
    if "takeout" in active_sources and args.takeout:
        found = load_takeout_sessions(Path(args.takeout))
        all_sessions.extend(found[: args.limit] if args.limit > 0 else found)

    scanned = 0
    skipped_sessions = 0
    skipped_dedup = 0
    raw_candidates: List[Candidate] = []
    updated_sessions: Dict[str, str] = dict(processed_sessions)

    for session in all_sessions:
        # Session-level --since check when session has a known timestamp.
        if since_dt is not None:
            dated = [m.timestamp for m in session.messages if m.timestamp is not None]
            if dated and max(dated) < since_dt:
                continue

        state_key = f"{session.source}:{session.session_id}"
        if not args.force and processed_sessions.get(state_key) == session.fingerprint:
            skipped_sessions += 1
            continue

        scanned += 1
        cands = extract_candidates_from_session(session, args.min_confidence, since_dt, args.scope)
        raw_candidates.extend(cands)
        updated_sessions[state_key] = session.fingerprint

    consolidated = consolidate_candidates(raw_candidates)
    to_stage: List[Candidate] = []
    for cand in consolidated:
        h = content_hash(cand.content)
        if h in active_store_hashes or h in existing_staged_hashes or (not args.force and h in seen_hashes):
            skipped_dedup += 1
            continue
        if service_online and args.similarity_threshold > 0.0:
            if find_semantic_duplicate(args.url, cand.content, args.similarity_threshold) is not None:
                skipped_dedup += 1
                continue
        to_stage.append(cand)
        existing_staged_hashes.add(h)
        seen_hashes.add(h)

    if args.dry_run:
        print(
            f"DRY-RUN | Scanned {scanned} session(s) (skipped {skipped_sessions} unchanged) | "
            f"Would stage {len(to_stage)} candidate(s) (deduped {skipped_dedup})"
        )
        for cand in to_stage:
            print(f"[{cand.source} | {cand.tier} | {cand.scope} | {cand.confidence:.2f}] {cand.content}")
        return 0

    if to_stage:
        staging_dir.mkdir(parents=True, exist_ok=True)
        now_iso = datetime.now(timezone.utc).isoformat()
        with candidates_path.open("a", encoding="utf-8") as out:
            for cand in to_stage:
                record = {
                    "staged_at": now_iso,
                    "source": cand.source,
                    "session_id": cand.session_id,
                    "project": cand.project,
                    "suggested_scope": cand.scope,
                    "suggested_tier": cand.tier,
                    "suggested_tags": cand.tags,
                    "confidence": cand.confidence,
                    "content": cand.content,
                }
                out.write(json.dumps(record, ensure_ascii=False) + "\n")

    if scanned > 0 or args.force:
        new_state = {
            "sessions": updated_sessions,
            "seen_hashes": sorted(seen_hashes),
        }
        save_state(state_path, new_state)

    print(
        f"Harvest complete | Scanned {scanned} session(s) (skipped {skipped_sessions} unchanged) | "
        f"Staged {len(to_stage)} candidate(s) (deduped {skipped_dedup})"
    )

    if args.review and to_stage:
        reviewer = shutil.which("review-memory-candidates")
        if not reviewer:
            fallback = Path.home() / ".local" / "bin" / "review-memory-candidates"
            if fallback.is_file() and os.access(fallback, os.X_OK):
                reviewer = str(fallback)
        if reviewer:
            env = os.environ.copy()
            env["MCP_MEMORY_STAGING_DIR"] = str(staging_dir)
            env["MCP_MEMORY_URL"] = args.url
            return subprocess.call([reviewer], env=env)
        print("Warning: review-memory-candidates not found; candidates remain staged.", file=sys.stderr)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYEOF
