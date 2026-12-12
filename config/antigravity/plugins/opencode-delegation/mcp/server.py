#!/usr/bin/env python3
"""Zero-dependency stdio MCP server bridging Antigravity to OpenCode CLI."""

from __future__ import annotations

import argparse
import datetime
import fcntl
import ipaddress
import json
import os
import pathlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

LOCK_PATH = pathlib.Path("/tmp/ag-opencode-local.lock")
CACHE_DIR = pathlib.Path.home() / ".cache" / "ag-opencode-mcp"
SESSIONS_PATH = CACHE_DIR / "sessions.json"
DEFAULT_USAGE_PATH = CACHE_DIR / "usage.jsonl"
LOG_DIR = pathlib.Path("/tmp/ag-opencode-mcp")

LOCK_WAIT_TIMEOUT_SEC = 180.0
LOCK_POLL_INTERVAL_SEC = 0.5
DEFAULT_HEALTH_TIMEOUT_SEC = 1.5
MAX_RESPONSE_CHARS = 10000
DEFAULT_PROTOCOL_VERSION = "2025-03-26"
SERVER_INFO = {"name": "local-opencode", "version": "2.1.0"}

NETWORK_ERROR_MARKERS = (
    "econnrefused",
    "connection refused",
    "failed to connect",
    "unable to connect",
    "fetch failed",
    "host is down",
    "no route to host",
    "network is unreachable",
    "etimedout",
    "enotfound",
    "econnreset",
)

TOOLS = [
    {
        "name": "opencode_execute",
        "description": (
            "Delegate a simpler, well-specified coding, refactoring, boilerplate, or "
            "edit->build/lint/test->fix task to the OpenCode implementer agent. "
            "Use ONLY with comprehensive, detailed, self-contained instructions "
            "(exact file paths, interfaces, constraints, edge cases, and verification "
            "commands). NEVER invoke in parallel—run one task at a time and wait."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "cwd": {
                    "type": "string",
                    "description": "Absolute path to the workspace/project directory.",
                },
                "prompt": {
                    "type": "string",
                    "description": (
                        "Self-contained task brief including exact file paths, "
                        "constraints, interfaces, and verification commands."
                    ),
                },
                "reset_session": {
                    "type": "boolean",
                    "default": False,
                    "description": (
                        "Start a fresh OpenCode implementer session instead of "
                        "resuming the cached session for this workspace."
                    ),
                },
                "timeout_sec": {
                    "type": "integer",
                    "default": 300,
                    "minimum": 30,
                    "maximum": 900,
                    "description": "Hard timeout in seconds for the opencode run subprocess.",
                },
                "model": {
                    "type": "string",
                    "description": (
                        "Optional provider/model override passed via --model; omit to "
                        "use OPENCODE_MODEL or OpenCode's default."
                    ),
                },
                "agent": {
                    "type": "string",
                    "description": (
                        "Optional OpenCode agent override passed via --agent; omit to "
                        "use OPENCODE_EXECUTE_AGENT or 'build'."
                    ),
                },
            },
            "required": ["cwd", "prompt"],
            "additionalProperties": False,
        },
    },
    {
        "name": "opencode_scout",
        "description": (
            "Delegated read-only scout/explorer subagent (preferred over built-in "
            "research for multi-file codebase exploration, searching, architecture "
            "tracing, or read-only review). Ephemeral by default so it never "
            "pollutes the implementer's session. NEVER invoke in parallel on a "
            "single-slot backend."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "cwd": {
                    "type": "string",
                    "description": "Absolute path to the workspace/project directory.",
                },
                "prompt": {
                    "type": "string",
                    "description": (
                        "Read-only exploration or review question specifying target "
                        "areas, symbols, or files and desired output format."
                    ),
                },
                "mode": {
                    "type": "string",
                    "enum": ["explore", "plan"],
                    "default": "explore",
                    "description": (
                        "'explore' (fast read-only search/trace agent) or 'plan' "
                        "(read-only analysis/review agent)."
                    ),
                },
                "persist_session": {
                    "type": "boolean",
                    "default": False,
                    "description": (
                        "Reuse a cached scout session per workspace instead of running "
                        "ephemerally (default false)."
                    ),
                },
                "reset_session": {
                    "type": "boolean",
                    "default": False,
                    "description": (
                        "When persist_session is true, start a fresh scout session "
                        "instead of resuming the cached one."
                    ),
                },
                "timeout_sec": {
                    "type": "integer",
                    "default": 180,
                    "minimum": 30,
                    "maximum": 900,
                    "description": "Hard timeout in seconds for the opencode run subprocess.",
                },
                "model": {
                    "type": "string",
                    "description": (
                        "Optional provider/model override passed via --model; omit to "
                        "use OPENCODE_SCOUT_MODEL, OPENCODE_MODEL, or OpenCode's default."
                    ),
                },
            },
            "required": ["cwd", "prompt"],
            "additionalProperties": False,
        },
    },
    {
        "name": "opencode_reset_session",
        "description": (
            "Clear cached OpenCode session(s) for a workspace so the next call "
            "starts a fresh context."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "cwd": {
                    "type": "string",
                    "description": "Absolute path to the workspace/project directory.",
                },
                "role": {
                    "type": "string",
                    "enum": ["all", "execute", "scout"],
                    "default": "all",
                    "description": "Which cached role session to clear (default: 'all').",
                },
            },
            "required": ["cwd"],
            "additionalProperties": False,
        },
    },
    {
        "name": "opencode_session_status",
        "description": (
            "Check active OpenCode session metadata, backend health, MCP usage "
            "summary, and whether the single-slot lock is free or busy (read-only, "
            "does not invoke any model)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "cwd": {
                    "type": "string",
                    "description": "Absolute path to the workspace/project directory.",
                },
            },
            "required": ["cwd"],
            "additionalProperties": False,
        },
    },
]


def log_err(msg: str) -> None:
    """Write diagnostic output strictly to stderr."""
    sys.stderr.write(f"[local-opencode] {msg}\n")
    sys.stderr.flush()


def resolve_opencode_bin() -> str:
    """Resolve the opencode binary path from env, PATH, or default install dir."""
    env_bin = os.environ.get("OPENCODE_BIN", "").strip()
    if env_bin:
        return env_bin
    found = shutil.which("opencode")
    if found:
        return found
    return str(pathlib.Path.home() / ".opencode" / "bin" / "opencode")


def resolve_usage_path() -> pathlib.Path:
    """Return path to the MCP usage JSONL file."""
    override = os.environ.get("AG_OPENCODE_USAGE_PATH", "").strip()
    return pathlib.Path(override) if override else DEFAULT_USAGE_PATH


def resolve_execute_model(override: str | None = None) -> str:
    """Return effective model for opencode_execute."""
    if isinstance(override, str) and override.strip():
        return override.strip()
    return os.environ.get("OPENCODE_MODEL", "").strip()


def resolve_scout_model(override: str | None = None) -> str:
    """Return effective model for opencode_scout."""
    if isinstance(override, str) and override.strip():
        return override.strip()
    scout_model = os.environ.get("OPENCODE_SCOUT_MODEL", "").strip()
    if scout_model:
        return scout_model
    return os.environ.get("OPENCODE_MODEL", "").strip()


def resolve_execute_agent(override: str | None = None) -> str:
    """Return effective agent for opencode_execute."""
    if isinstance(override, str) and override.strip():
        return override.strip()
    env_agent = os.environ.get("OPENCODE_EXECUTE_AGENT", "").strip()
    return env_agent if env_agent else "build"


def resolve_scout_agent(mode: str) -> str:
    """Return effective agent for opencode_scout given mode ('explore' or 'plan')."""
    if mode == "plan":
        return "plan"
    env_agent = os.environ.get("OPENCODE_SCOUT_AGENT", "").strip()
    return env_agent if env_agent else "explore"


def resolve_health_timeout() -> float:
    """Return healthcheck timeout in seconds from env or default."""
    raw = os.environ.get("OPENCODE_HEALTH_TIMEOUT_SEC", "").strip()
    if not raw:
        return DEFAULT_HEALTH_TIMEOUT_SEC
    try:
        val = float(raw)
        return max(0.2, min(val, 10.0))
    except ValueError:
        return DEFAULT_HEALTH_TIMEOUT_SEC


def read_opencode_config() -> dict[str, Any]:
    """Read OpenCode's user config read-only for provider baseURL inspection."""
    cfg_dir = os.environ.get("OPENCODE_CONFIG_DIR", "").strip()
    cfg_path = (
        pathlib.Path(cfg_dir) / "opencode.json"
        if cfg_dir
        else pathlib.Path.home() / ".config" / "opencode" / "opencode.json"
    )
    if not cfg_path.is_file():
        return {}
    try:
        data = json.loads(cfg_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def is_local_or_private_host(host: str) -> bool:
    """Return True if host is localhost, .local, or a private/loopback/link-local IP."""
    lower = host.strip().lower()
    if not lower:
        return False
    if lower == "localhost" or lower.endswith(".local"):
        return True
    try:
        ip = ipaddress.ip_address(lower)
        return ip.is_private or ip.is_loopback or ip.is_link_local
    except ValueError:
        return False


def check_backend_health(effective_model: str) -> tuple[bool, str]:
    """Check whether the target backend is reachable before running OpenCode."""
    timeout = resolve_health_timeout()
    health_url = os.environ.get("OPENCODE_HEALTH_URL", "").strip()
    if health_url:
        req = urllib.request.Request(health_url, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                if 200 <= resp.status < 300:
                    return True, f"ok ({health_url})"
                return False, f"{health_url} returned HTTP {resp.status}"
        except (urllib.error.URLError, OSError, ValueError) as exc:
            return False, f"{health_url} unreachable: {exc}"

    cfg = read_opencode_config()
    model_spec = effective_model or str(cfg.get("model", "")).strip()
    provider_id = model_spec.split("/", 1)[0] if "/" in model_spec else ""
    if not provider_id:
        return True, "n/a (default provider)"

    providers = cfg.get("provider")
    if not isinstance(providers, dict):
        return True, "n/a (managed/remote provider)"

    provider_cfg = providers.get(provider_id)
    if not isinstance(provider_cfg, dict):
        return True, "n/a (managed/remote provider)"

    options = provider_cfg.get("options")
    base_url = options.get("baseURL", "").strip() if isinstance(options, dict) else ""
    if not base_url:
        return True, "n/a (managed/remote provider)"

    parsed = urllib.parse.urlparse(base_url)
    host = parsed.hostname or ""
    if not is_local_or_private_host(host):
        return True, "n/a (managed/remote provider)"

    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True, f"ok ({host}:{port}, {provider_id})"
    except OSError as exc:
        return False, f"{host}:{port} ({provider_id}) unreachable: {exc}"


def validate_cwd(raw_cwd: Any) -> tuple[str | None, str | None]:
    """Validate cwd is an existing directory and return its realpath or error."""
    if not isinstance(raw_cwd, str) or not raw_cwd.strip():
        return None, "Invalid 'cwd': must be a non-empty directory path."
    path = pathlib.Path(raw_cwd)
    if not path.is_absolute():
        return None, f"Invalid 'cwd': '{raw_cwd}' must be an absolute path."
    if not path.exists():
        return None, f"Invalid 'cwd': '{raw_cwd}' does not exist."
    if not path.is_dir():
        return None, f"Invalid 'cwd': '{raw_cwd}' is not a directory."
    return os.path.realpath(raw_cwd), None


def resolve_workspace_key(cwd: str) -> str:
    """Return git repo root for cwd if available, otherwise realpath(cwd)."""
    try:
        res = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--show-toplevel"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=5,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            return os.path.realpath(res.stdout.strip())
    except (OSError, subprocess.SubprocessError) as exc:
        log_err(f"git rev-parse failed for {cwd}: {exc}")
    return os.path.realpath(cwd)


def normalize_workspace_sessions(entry: Any) -> dict[str, dict[str, Any]]:
    """Normalize a workspace session entry, migrating legacy flat entries."""
    if not isinstance(entry, dict):
        return {}
    if "session_id" in entry and ("execute" not in entry and "scout" not in entry):
        return {"execute": entry}
    out: dict[str, dict[str, Any]] = {}
    for role in ("execute", "scout"):
        sub = entry.get(role)
        if isinstance(sub, dict):
            out[role] = sub
    return out


def read_sessions() -> dict[str, dict[str, dict[str, Any]]]:
    """Load the workspace -> {role -> session metadata} map from disk."""
    if not SESSIONS_PATH.exists():
        return {}
    try:
        data = json.loads(SESSIONS_PATH.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            normalized: dict[str, dict[str, dict[str, Any]]] = {}
            for k, v in data.items():
                norm = normalize_workspace_sessions(v)
                if norm:
                    normalized[k] = norm
            return normalized
    except (OSError, json.JSONDecodeError) as exc:
        log_err(f"Failed reading {SESSIONS_PATH}: {exc}")
    return {}


def write_sessions_atomic(sessions: dict[str, dict[str, dict[str, Any]]]) -> None:
    """Atomically write sessions.json using a temp file and os.replace."""
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix="sessions_", suffix=".tmp", dir=str(CACHE_DIR))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(sessions, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, SESSIONS_PATH)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def append_usage_record(record: dict[str, Any]) -> None:
    """Append a single usage record to usage.jsonl without failing the tool call."""
    usage_path = resolve_usage_path()
    try:
        usage_path.parent.mkdir(parents=True, exist_ok=True)
        with usage_path.open("a", encoding="utf-8") as fh:
            fh.write(json.dumps(record, separators=(",", ":")) + "\n")
    except OSError as exc:
        log_err(f"Failed appending usage record to {usage_path}: {exc}")


def summarize_usage(days: int | None) -> dict[str, Any]:
    """Aggregate usage.jsonl records over the requested day window (0=today, None=all)."""
    usage_path = resolve_usage_path()
    now_local = datetime.datetime.now(datetime.timezone.utc).astimezone()
    cutoff: datetime.datetime | None = None
    if days is not None:
        if days <= 0:
            cutoff = now_local.replace(hour=0, minute=0, second=0, microsecond=0)
        else:
            cutoff = now_local - datetime.timedelta(days=days)

    summary: dict[str, Any] = {
        "usage_path": str(usage_path),
        "window_days": days,
        "calls": 0,
        "by_role": {"execute": 0, "scout": 0},
        "ok": 0,
        "failed": 0,
        "unreachable": 0,
        "elapsed_s": 0.0,
        "tokens": {"input": 0, "output": 0, "cache_read": 0, "cache_hit_pct": 0.0},
        "cost": 0.0,
        "by_model": {},
        "by_workspace": {},
    }
    if not usage_path.is_file():
        return summary

    try:
        raw_lines = usage_path.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        log_err(f"Failed reading {usage_path}: {exc}")
        return summary

    for line in raw_lines:
        s = line.strip()
        if not s:
            continue
        try:
            rec = json.loads(s)
        except json.JSONDecodeError:
            continue
        if not isinstance(rec, dict):
            continue

        if cutoff is not None:
            ts_raw = rec.get("ts")
            if not isinstance(ts_raw, str):
                continue
            try:
                ts_dt = datetime.datetime.fromisoformat(ts_raw)
                if ts_dt.tzinfo is None:
                    ts_dt = ts_dt.replace(tzinfo=datetime.timezone.utc)
                if ts_dt.astimezone() < cutoff:
                    continue
            except ValueError:
                continue

        summary["calls"] += 1
        role = rec.get("role")
        if role in summary["by_role"]:
            summary["by_role"][role] += 1

        status = rec.get("status")
        if status == "OK":
            summary["ok"] += 1
        elif status == "BACKEND_UNREACHABLE":
            summary["unreachable"] += 1
        else:
            summary["failed"] += 1

        elapsed = float(rec.get("elapsed_s", 0.0) or 0.0)
        summary["elapsed_s"] = round(summary["elapsed_s"] + elapsed, 2)

        tok = rec.get("tokens") if isinstance(rec.get("tokens"), dict) else {}
        t_in = int(tok.get("input", 0) or 0)
        t_out = int(tok.get("output", 0) or 0)
        t_cache = int(tok.get("cache_read", 0) or 0)
        summary["tokens"]["input"] += t_in
        summary["tokens"]["output"] += t_out
        summary["tokens"]["cache_read"] += t_cache

        cost = float(rec.get("cost", 0.0) or 0.0)
        summary["cost"] = round(summary["cost"] + cost, 6)

        model = str(rec.get("model") or "(default)")
        m_entry = summary["by_model"].setdefault(
            model, {"calls": 0, "input": 0, "output": 0, "cache_read": 0, "cost": 0.0}
        )
        m_entry["calls"] += 1
        m_entry["input"] += t_in
        m_entry["output"] += t_out
        m_entry["cache_read"] += t_cache
        m_entry["cost"] = round(m_entry["cost"] + cost, 6)

        ws = str(rec.get("workspace") or "(unknown)")
        w_entry = summary["by_workspace"].setdefault(
            ws, {"calls": 0, "input": 0, "output": 0, "cache_read": 0}
        )
        w_entry["calls"] += 1
        w_entry["input"] += t_in
        w_entry["output"] += t_out
        w_entry["cache_read"] += t_cache

    total_in_scope = summary["tokens"]["input"] + summary["tokens"]["cache_read"]
    if total_in_scope > 0:
        summary["tokens"]["cache_hit_pct"] = round(
            (summary["tokens"]["cache_read"] / total_in_scope) * 100.0, 1
        )
    return summary


def format_compact_usage_line(label: str, s: dict[str, Any]) -> str:
    """Format a compact one-line usage summary for opencode_session_status."""
    tok = s["tokens"]
    by_role = s["by_role"]
    return (
        f"  {label}: {s['calls']} calls "
        f"(exec={by_role['execute']}, scout={by_role['scout']}, "
        f"ok={s['ok']}, fail={s['failed']}, unreach={s['unreachable']}), "
        f"tokens(in={tok['input']}, out={tok['output']}, cache_read={tok['cache_read']}, "
        f"hit={tok['cache_hit_pct']}%), elapsed={s['elapsed_s']:.1f}s"
    )


def format_stats_report(s: dict[str, Any]) -> str:
    """Format human-readable CLI --stats output."""
    days = s["window_days"]
    title = "all time" if days is None else ("today" if days == 0 else f"last {days} days")
    tok = s["tokens"]
    by_role = s["by_role"]
    lines = [
        f"local-opencode MCP Usage ({title})",
        f"Log: {s['usage_path']}",
        f"Calls: {s['calls']} (execute={by_role['execute']}, scout={by_role['scout']})",
        f"Outcomes: ok={s['ok']}, failed={s['failed']}, unreachable={s['unreachable']}",
        f"Elapsed: {s['elapsed_s']:.1f}s",
        (
            f"Tokens: in={tok['input']}, out={tok['output']}, "
            f"cache_read={tok['cache_read']} (cache_hit={tok['cache_hit_pct']}%)"
        ),
        f"Cost: ${s['cost']:.4f}",
    ]
    if s["by_model"]:
        lines.append("\nModels:")
        for model, m in sorted(s["by_model"].items()):
            lines.append(
                f"  - {model}: calls={m['calls']}, in={m['input']}, "
                f"out={m['output']}, cache_read={m['cache_read']}, cost=${m['cost']:.4f}"
            )
    if s["by_workspace"]:
        lines.append("\nWorkspaces:")
        for ws, w in sorted(s["by_workspace"].items()):
            lines.append(
                f"  - {ws}: calls={w['calls']}, in={w['input']}, "
                f"out={w['output']}, cache_read={w['cache_read']}"
            )
    return "\n".join(lines)


def open_lock_fd() -> int:
    """Open the flock file descriptor without truncating it."""
    return os.open(str(LOCK_PATH), os.O_CREAT | os.O_RDWR, 0o666)


def acquire_lock(timeout_sec: float) -> int | None:
    """Poll non-blocking flock until acquired or timeout_sec elapses."""
    fd = open_lock_fd()
    deadline = time.monotonic() + timeout_sec
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            if time.monotonic() >= deadline:
                os.close(fd)
                return None
            time.sleep(LOCK_POLL_INTERVAL_SEC)
        except Exception:
            os.close(fd)
            raise


def release_lock(fd: int | None) -> None:
    """Unlock and close an acquired lock file descriptor."""
    if fd is None:
        return
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def probe_lock_state() -> str:
    """Check whether the single-slot lock is currently free or busy."""
    fd = open_lock_fd()
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return "free"
    except BlockingIOError:
        return "busy"
    finally:
        os.close(fd)


def parse_opencode_events(
    stdout_text: str,
) -> tuple[str | None, str, list[str], dict[str, int], dict[str, int], float]:
    """Extract sessionID, assistant text, errors, tool counts, tokens, and cost."""
    session_id: str | None = None
    text_chunks: list[str] = []
    errors: list[str] = []
    tool_counts: dict[str, int] = {}
    token_totals = {"input": 0, "output": 0, "cache_read": 0}
    total_cost = 0.0

    for raw_line in stdout_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(event, dict):
            continue

        sid = event.get("sessionID")
        part = event.get("part") if isinstance(event.get("part"), dict) else {}
        if not sid:
            sid = part.get("sessionID")
        if isinstance(sid, str) and sid:
            session_id = sid

        ev_type = event.get("type")
        if ev_type == "text":
            text = part.get("text")
            if isinstance(text, str) and text.strip():
                text_chunks.append(text.strip())
        elif ev_type == "tool_use":
            tool_name = part.get("tool") or event.get("tool")
            if isinstance(tool_name, str) and tool_name:
                tool_counts[tool_name] = tool_counts.get(tool_name, 0) + 1
        elif ev_type == "step_finish":
            tokens = part.get("tokens")
            if isinstance(tokens, dict):
                token_totals["input"] += int(tokens.get("input", 0) or 0)
                token_totals["output"] += int(tokens.get("output", 0) or 0)
                cache = tokens.get("cache")
                if isinstance(cache, dict):
                    token_totals["cache_read"] += int(cache.get("read", 0) or 0)
            cost = part.get("cost", event.get("cost", 0.0))
            if isinstance(cost, (int, float)):
                total_cost += float(cost)
        elif ev_type == "error":
            err = event.get("error") or part.get("error") or event.get("message")
            if err:
                errors.append(str(err))

    return session_id, "\n\n".join(text_chunks).strip(), errors, tool_counts, token_totals, total_cost


def format_tool_counts(tool_counts: dict[str, int]) -> str:
    """Format tool invocation counts as a compact one-line summary."""
    if not tool_counts:
        return "none"
    return ", ".join(f"{name}({count})" for name, count in sorted(tool_counts.items()))


def format_token_totals(token_totals: dict[str, int]) -> str:
    """Format aggregated token counts as a compact one-line summary."""
    return (
        f"in={token_totals.get('input', 0)}, "
        f"out={token_totals.get('output', 0)}, "
        f"cache_read={token_totals.get('cache_read', 0)}"
    )


def is_stale_session_error(returncode: int, stderr_text: str, stdout_text: str, errors: list[str]) -> bool:
    """Detect whether a failed --session run failed due to an unknown/missing session."""
    if returncode == 0:
        return False
    combined = "\n".join([stderr_text, stdout_text, *errors]).lower()
    if "session" not in combined:
        return False
    markers = ("not found", "unknown", "no such", "does not exist", "invalid session", "missing")
    return any(marker in combined for marker in markers)


def is_network_unreachable_error(stderr_text: str, errors: list[str]) -> bool:
    """Detect whether OpenCode failed because the model backend is unreachable."""
    combined = "\n".join([stderr_text, *errors]).lower()
    return any(marker in combined for marker in NETWORK_ERROR_MARKERS)


def run_opencode_once(
    opencode_bin: str,
    cwd: str,
    prompt: str,
    timeout_sec: int,
    session_id: str | None,
    model: str,
    agent: str,
) -> tuple[int, str, str, bool]:
    """Execute opencode run in a new process group and enforce hard timeout."""
    cmd = [opencode_bin, "run", "--standalone", "--archived", "--format", "json", "--auto"]
    if agent:
        cmd.extend(["--agent", agent])
    if session_id:
        cmd.extend(["--session", session_id])
    if model:
        cmd.extend(["--model", model])
    cmd.extend(["--", prompt])

    child_env = os.environ.copy()
    child_env["PWD"] = cwd

    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=child_env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        errors="replace",
        start_new_session=True,
    )
    timed_out = False
    try:
        stdout_text, stderr_text = proc.communicate(timeout=timeout_sec)
        returncode = proc.returncode
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            stdout_text, stderr_text = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            stdout_text, stderr_text = proc.communicate()
        returncode = proc.returncode if proc.returncode is not None else -1

    return returncode, stdout_text or "", stderr_text or "", timed_out


def collect_git_summary(cwd: str) -> tuple[bool, str, str]:
    """Return (is_git_repo, git status --short, git diff --stat) for cwd."""
    try:
        inside = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--is-inside-work-tree"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=5,
            check=False,
        )
        if inside.returncode != 0 or inside.stdout.strip() != "true":
            return False, "(not a git repository)", ""

        status_res = subprocess.run(
            ["git", "-C", cwd, "status", "--short"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=5,
            check=False,
        )
        diff_res = subprocess.run(
            ["git", "-C", cwd, "diff", "--stat"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=5,
            check=False,
        )
        return True, status_res.stdout.strip(), diff_res.stdout.strip()
    except (OSError, subprocess.SubprocessError) as exc:
        return False, f"(git summary error: {exc})", ""


def maybe_truncate_response(text: str) -> tuple[str, str | None]:
    """Save full response to /tmp/ag-opencode-mcp if over 10k chars and truncate."""
    if len(text) <= MAX_RESPONSE_CHARS:
        return text, None
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d_%H%M%S_%f")
    log_path = LOG_DIR / f"run_{stamp}.log"
    log_path.write_text(text, encoding="utf-8")
    return text[-MAX_RESPONSE_CHARS:], str(log_path)


def make_tool_result(text: str, is_error: bool = False) -> dict[str, Any]:
    return {"content": [{"type": "text", "text": text}], "isError": is_error}


def execute_role_task(
    *,
    role: str,
    cwd: str,
    prompt: str,
    timeout_sec: int,
    effective_model: str,
    effective_agent: str,
    persist_session: bool,
    reset_session: bool,
) -> dict[str, Any]:
    """Shared locked execution path for opencode_execute and opencode_scout."""
    opencode_bin = resolve_opencode_bin()
    if not (os.path.isfile(opencode_bin) and os.access(opencode_bin, os.X_OK)):
        return make_tool_result(
            f"OpenCode binary not found or not executable: {opencode_bin}",
            is_error=True,
        )

    workspace_key = resolve_workspace_key(cwd)
    started = time.monotonic()

    healthy, health_detail = check_backend_health(effective_model)
    if not healthy:
        elapsed = round(time.monotonic() - started, 2)
        append_usage_record(
            {
                "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "workspace": workspace_key,
                "role": role,
                "agent": effective_agent or "default",
                "model": effective_model or "(opencode default)",
                "session_id": None,
                "turn_count": 0,
                "status": "BACKEND_UNREACHABLE",
                "exit_code": -2,
                "elapsed_s": elapsed,
                "tools": {},
                "tokens": {"input": 0, "output": 0, "cache_read": 0},
                "cost": 0.0,
            }
        )
        return make_tool_result(
            f"BACKEND_UNREACHABLE: {health_detail}\n"
            "Action: Fall back immediately to native Antigravity tools for this "
            "task/session without retrying local-opencode.",
            is_error=True,
        )

    lock_fd = acquire_lock(LOCK_WAIT_TIMEOUT_SEC)
    if lock_fd is None:
        return make_tool_result(
            f"Single-slot executor is busy (could not acquire {LOCK_PATH} within "
            f"{int(LOCK_WAIT_TIMEOUT_SEC)}s). Wait for the active task to finish.",
            is_error=True,
        )

    try:
        pre_is_git, pre_git_status, _ = collect_git_summary(cwd) if role == "scout" else (False, "", "")

        sessions = read_sessions()
        ws_sessions = sessions.get(workspace_key, {})
        existing = ws_sessions.get(role, {}) if persist_session else {}

        cached_sid = None if (not persist_session or reset_session) else existing.get("session_id")
        if not isinstance(cached_sid, str) or not cached_sid:
            cached_sid = None
        turn_count = (
            0
            if (not persist_session or reset_session or cached_sid is None)
            else int(existing.get("turn_count", 0) or 0)
        )

        returncode, stdout_text, stderr_text, timed_out = run_opencode_once(
            opencode_bin=opencode_bin,
            cwd=cwd,
            prompt=prompt,
            timeout_sec=timeout_sec,
            session_id=cached_sid,
            model=effective_model,
            agent=effective_agent,
        )
        parsed_sid, response_text, errors, tool_counts, token_totals, total_cost = parse_opencode_events(
            stdout_text
        )
        session_recreated = False

        if cached_sid and not timed_out and is_stale_session_error(returncode, stderr_text, stdout_text, errors):
            log_err(f"Cached {role} session {cached_sid} rejected; retrying with fresh session.")
            turn_count = 0
            session_recreated = True
            returncode, stdout_text, stderr_text, timed_out = run_opencode_once(
                opencode_bin=opencode_bin,
                cwd=cwd,
                prompt=prompt,
                timeout_sec=timeout_sec,
                session_id=None,
                model=effective_model,
                agent=effective_agent,
            )
            parsed_sid, response_text, errors, tool_counts, token_totals, total_cost = parse_opencode_events(
                stdout_text
            )

        final_sid = parsed_sid or cached_sid
        new_turn_count = turn_count
        if persist_session and final_sid and (returncode == 0 or cached_sid is None or session_recreated):
            new_turn_count = turn_count + 1
            ws_sessions[role] = {
                "session_id": final_sid,
                "turn_count": new_turn_count,
                "updated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            }
            sessions[workspace_key] = ws_sessions
            write_sessions_atomic(sessions)

        elapsed = time.monotonic() - started
        is_git, git_status, git_diff_stat = collect_git_summary(cwd)
        truncated_text, log_path = maybe_truncate_response(response_text)

        ok = (returncode == 0) and not timed_out
        net_unreachable = (not ok) and (not timed_out) and is_network_unreachable_error(stderr_text, errors)
        if ok:
            status_label = "OK"
        elif timed_out:
            status_label = "TIMEOUT"
        elif net_unreachable:
            status_label = "BACKEND_UNREACHABLE"
        else:
            status_label = "FAILED"

        append_usage_record(
            {
                "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "workspace": workspace_key,
                "role": role,
                "agent": effective_agent or "default",
                "model": effective_model or "(opencode default)",
                "session_id": final_sid,
                "turn_count": new_turn_count if persist_session else 0,
                "status": status_label,
                "exit_code": returncode,
                "elapsed_s": round(elapsed, 2),
                "tools": tool_counts,
                "tokens": token_totals,
                "cost": round(total_cost, 6),
            }
        )

        if persist_session:
            session_line = f"Session ({role}): id={final_sid or 'none'}, turn_count={new_turn_count}"
        else:
            session_line = f"Session ({role}): ephemeral (id={final_sid or 'none'}, not cached)"

        lines: list[str] = []
        if net_unreachable:
            lines.extend([
                "BACKEND_UNREACHABLE: OpenCode could not reach the model backend.",
                "Action: Fall back immediately to native Antigravity tools for this task/session without retrying local-opencode.",
                "",
            ])

        lines.extend([
            f"Status: {status_label} (exit_code={returncode}, elapsed={elapsed:.1f}s)",
            f"Workspace: {workspace_key}",
            f"Role/Agent: {role} ({effective_agent or 'default'})",
            f"Model: {effective_model or '(opencode default)'}",
            session_line,
            f"Tools: {format_tool_counts(tool_counts)}",
            f"Tokens: {format_token_totals(token_totals)}",
        ])
        if session_recreated:
            lines.append("Note: Cached session was missing/stale and was recreated.")
        if persist_session and new_turn_count >= 10:
            lines.append(
                f"Warning: turn_count={new_turn_count} (>= 10). Consider calling "
                f"opencode_reset_session(role='{role}') before the next unrelated task."
            )

        if role == "scout" and pre_is_git and is_git and pre_git_status != git_status:
            lines.extend([
                "",
                "WARNING: read-only scout modified workspace files!",
                f"Before:\n{pre_git_status or '(clean)'}",
                f"After:\n{git_status or '(clean)'}",
            ])

        if role == "execute":
            lines.extend([
                "",
                "### git status --short",
                git_status if git_status else "(clean)",
                "",
                "### git diff --stat",
                git_diff_stat if git_diff_stat else "(no unstaged diff)",
            ])

        lines.extend([
            "",
            "### Assistant Summary",
            truncated_text if truncated_text else "(no assistant text emitted)",
        ])

        if log_path:
            lines.append(f"\n[Output exceeded {MAX_RESPONSE_CHARS} chars; truncated to tail. Full log: {log_path}]")

        if not ok:
            if errors:
                lines.extend(["", "### OpenCode Error Events", "\n".join(errors)])
            if stderr_text.strip():
                lines.extend(["", "### stderr (tail)", stderr_text.strip()[-2000:]])

        return make_tool_result("\n".join(lines), is_error=not ok)
    finally:
        release_lock(lock_fd)


def handle_opencode_execute(args: dict[str, Any]) -> dict[str, Any]:
    cwd, err = validate_cwd(args.get("cwd"))
    if err or cwd is None:
        return make_tool_result(err or "Invalid cwd.", is_error=True)

    prompt = args.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        return make_tool_result("Invalid 'prompt': must be a non-empty string.", is_error=True)

    reset_session = args.get("reset_session", False)
    if not isinstance(reset_session, bool):
        return make_tool_result("Invalid 'reset_session': must be a boolean.", is_error=True)

    timeout_sec = args.get("timeout_sec", 300)
    if isinstance(timeout_sec, bool) or not isinstance(timeout_sec, int) or not (30 <= timeout_sec <= 900):
        return make_tool_result("Invalid 'timeout_sec': must be an integer between 30 and 900.", is_error=True)

    raw_model = args.get("model")
    if raw_model is not None and not isinstance(raw_model, str):
        return make_tool_result("Invalid 'model': must be a string when provided.", is_error=True)

    raw_agent = args.get("agent")
    if raw_agent is not None and not isinstance(raw_agent, str):
        return make_tool_result("Invalid 'agent': must be a string when provided.", is_error=True)

    return execute_role_task(
        role="execute",
        cwd=cwd,
        prompt=prompt,
        timeout_sec=timeout_sec,
        effective_model=resolve_execute_model(raw_model),
        effective_agent=resolve_execute_agent(raw_agent),
        persist_session=True,
        reset_session=reset_session,
    )


def handle_opencode_scout(args: dict[str, Any]) -> dict[str, Any]:
    cwd, err = validate_cwd(args.get("cwd"))
    if err or cwd is None:
        return make_tool_result(err or "Invalid cwd.", is_error=True)

    prompt = args.get("prompt")
    if not isinstance(prompt, str) or not prompt.strip():
        return make_tool_result("Invalid 'prompt': must be a non-empty string.", is_error=True)

    mode = args.get("mode", "explore")
    if mode not in ("explore", "plan"):
        return make_tool_result("Invalid 'mode': must be 'explore' or 'plan'.", is_error=True)

    persist_session = args.get("persist_session", False)
    if not isinstance(persist_session, bool):
        return make_tool_result("Invalid 'persist_session': must be a boolean.", is_error=True)

    reset_session = args.get("reset_session", False)
    if not isinstance(reset_session, bool):
        return make_tool_result("Invalid 'reset_session': must be a boolean.", is_error=True)

    timeout_sec = args.get("timeout_sec", 180)
    if isinstance(timeout_sec, bool) or not isinstance(timeout_sec, int) or not (30 <= timeout_sec <= 900):
        return make_tool_result("Invalid 'timeout_sec': must be an integer between 30 and 900.", is_error=True)

    raw_model = args.get("model")
    if raw_model is not None and not isinstance(raw_model, str):
        return make_tool_result("Invalid 'model': must be a string when provided.", is_error=True)

    return execute_role_task(
        role="scout",
        cwd=cwd,
        prompt=prompt,
        timeout_sec=timeout_sec,
        effective_model=resolve_scout_model(raw_model),
        effective_agent=resolve_scout_agent(mode),
        persist_session=persist_session,
        reset_session=reset_session,
    )


def handle_opencode_reset_session(args: dict[str, Any]) -> dict[str, Any]:
    cwd, err = validate_cwd(args.get("cwd"))
    if err or cwd is None:
        return make_tool_result(err or "Invalid cwd.", is_error=True)

    role = args.get("role", "all")
    if role not in ("all", "execute", "scout"):
        return make_tool_result("Invalid 'role': must be 'all', 'execute', or 'scout'.", is_error=True)

    workspace_key = resolve_workspace_key(cwd)
    lock_fd = acquire_lock(5.0)
    if lock_fd is None:
        return make_tool_result(
            f"Cannot reset session while single-slot executor is busy ({LOCK_PATH} locked).",
            is_error=True,
        )
    try:
        sessions = read_sessions()
        ws_sessions = sessions.get(workspace_key)
        if not ws_sessions:
            return make_tool_result(f"No cached OpenCode session found for {workspace_key}.")

        cleared: list[str] = []
        roles_to_clear = ("execute", "scout") if role == "all" else (role,)
        for r in roles_to_clear:
            removed = ws_sessions.pop(r, None)
            if removed is not None:
                cleared.append(f"{r}={removed.get('session_id')}")

        if not cleared:
            return make_tool_result(f"No cached '{role}' OpenCode session found for {workspace_key}.")

        if ws_sessions:
            sessions[workspace_key] = ws_sessions
        else:
            sessions.pop(workspace_key, None)
        write_sessions_atomic(sessions)
        return make_tool_result(
            f"Cleared cached OpenCode session(s) for {workspace_key}: {', '.join(cleared)}."
        )
    finally:
        release_lock(lock_fd)


def handle_opencode_session_status(args: dict[str, Any]) -> dict[str, Any]:
    cwd, err = validate_cwd(args.get("cwd"))
    if err or cwd is None:
        return make_tool_result(err or "Invalid cwd.", is_error=True)

    workspace_key = resolve_workspace_key(cwd)
    lock_state = probe_lock_state()
    exec_model = resolve_execute_model()
    scout_model = resolve_scout_model()

    exec_ok, exec_health = check_backend_health(exec_model)
    if scout_model == exec_model:
        health_lines = [f"Backend Health: {'' if exec_ok else 'unreachable - '}{exec_health}"]
    else:
        scout_ok, scout_health = check_backend_health(scout_model)
        health_lines = [
            f"Backend Health (execute): {'' if exec_ok else 'unreachable - '}{exec_health}",
            f"Backend Health (scout): {'' if scout_ok else 'unreachable - '}{scout_health}",
        ]

    sessions = read_sessions()
    ws_sessions = sessions.get(workspace_key, {})

    lines = [
        f"Workspace: {workspace_key}",
        f"Lock ({LOCK_PATH}): {lock_state}",
        f"OpenCode Binary: {resolve_opencode_bin()}",
        f"Execute Model: {exec_model or '(opencode default)'}",
        f"Execute Agent: {resolve_execute_agent()}",
        f"Scout Model: {scout_model or '(opencode default)'}",
        f"Scout Agent: {resolve_scout_agent('explore')}",
        *health_lines,
    ]
    if ws_sessions:
        for role in ("execute", "scout"):
            entry = ws_sessions.get(role)
            if isinstance(entry, dict):
                lines.append(
                    f"Session ({role}): id={entry.get('session_id', 'unknown')}, "
                    f"turn_count={entry.get('turn_count', 0)}, "
                    f"updated_at={entry.get('updated_at', 'unknown')}"
                )
    else:
        lines.append("Sessions: none (next opencode_execute will start a fresh session)")

    today_stats = summarize_usage(0)
    week_stats = summarize_usage(7)
    lines.extend([
        "Usage (MCP):",
        format_compact_usage_line("Today", today_stats),
        format_compact_usage_line("Last 7d", week_stats),
    ])

    return make_tool_result("\n".join(lines))


def send_response(payload: dict[str, Any]) -> None:
    """Write a single-line JSON-RPC response to stdout and flush."""
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def make_result(req_id: Any, result: dict[str, Any]) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


def make_error(req_id: Any, code: int, message: str) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


def dispatch_request(msg: dict[str, Any]) -> dict[str, Any] | None:
    """Dispatch a parsed JSON-RPC 2.0 request; return None for notifications."""
    if "id" not in msg:
        return None

    req_id = msg["id"]
    method = msg.get("method")
    params = msg.get("params")
    if params is None:
        params = {}
    if not isinstance(method, str) or not isinstance(params, dict):
        return make_error(req_id, -32600, "Invalid Request")

    if method == "initialize":
        proto = params.get("protocolVersion")
        if not isinstance(proto, str) or not proto:
            proto = DEFAULT_PROTOCOL_VERSION
        return make_result(
            req_id,
            {
                "protocolVersion": proto,
                "capabilities": {"tools": {}},
                "serverInfo": SERVER_INFO,
            },
        )

    if method == "ping":
        return make_result(req_id, {})

    if method == "tools/list":
        return make_result(req_id, {"tools": TOOLS})

    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments")
        if args is None:
            args = {}
        if not isinstance(name, str) or not isinstance(args, dict):
            return make_error(req_id, -32602, "Invalid params for tools/call")

        if name == "opencode_execute":
            return make_result(req_id, handle_opencode_execute(args))
        if name == "opencode_scout":
            return make_result(req_id, handle_opencode_scout(args))
        if name == "opencode_reset_session":
            return make_result(req_id, handle_opencode_reset_session(args))
        if name == "opencode_session_status":
            return make_result(req_id, handle_opencode_session_status(args))
        return make_error(req_id, -32602, f"Unknown tool: {name}")

    return make_error(req_id, -32601, f"Method not found: {method}")


def run_cli_stats(argv: list[str]) -> int:
    """Print MCP-only usage statistics from usage.jsonl."""
    parser = argparse.ArgumentParser(description="local-opencode MCP usage statistics")
    parser.add_argument("--stats", action="store_true", help="Print MCP usage statistics and exit")
    parser.add_argument("--days", type=int, default=7, help="Number of days (0=today, default=7)")
    parser.add_argument("--all", action="store_true", help="Include all recorded history")
    parser.add_argument("--json", action="store_true", help="Output summary as JSON")
    args = parser.parse_args(argv)

    if not args.stats:
        parser.print_help()
        return 2

    window = None if args.all else args.days
    summary = summarize_usage(window)
    if args.json:
        sys.stdout.write(json.dumps(summary, indent=2) + "\n")
    else:
        sys.stdout.write(format_stats_report(summary) + "\n")
    return 0


def main() -> int:
    if len(sys.argv) > 1:
        return run_cli_stats(sys.argv[1:])

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as exc:
            send_response(make_error(None, -32700, f"Parse error: {exc}"))
            continue
        if not isinstance(msg, dict):
            send_response(make_error(None, -32600, "Invalid Request"))
            continue

        try:
            resp = dispatch_request(msg)
        except Exception as exc:
            log_err(f"Unhandled error in dispatch: {exc}")
            if "id" in msg:
                resp = make_error(msg["id"], -32603, f"Internal error: {exc}")
            else:
                resp = None

        if resp is not None:
            send_response(resp)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
