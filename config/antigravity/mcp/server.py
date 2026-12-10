#!/usr/bin/env python3
"""Zero-dependency stdio MCP server bridging Antigravity to OpenCode CLI."""

from __future__ import annotations

import datetime
import fcntl
import json
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from typing import Any

LOCK_PATH = pathlib.Path("/tmp/ag-opencode-local.lock")
CACHE_DIR = pathlib.Path.home() / ".cache" / "ag-opencode-mcp"
SESSIONS_PATH = CACHE_DIR / "sessions.json"
LOG_DIR = pathlib.Path("/tmp/ag-opencode-mcp")

LOCK_WAIT_TIMEOUT_SEC = 180.0
LOCK_POLL_INTERVAL_SEC = 0.5
MAX_RESPONSE_CHARS = 10000
DEFAULT_PROTOCOL_VERSION = "2025-03-26"
SERVER_INFO = {"name": "local-opencode", "version": "2.0.0"}

TOOLS = [
    {
        "name": "opencode_execute",
        "description": (
            "Delegate a bounded coding, refactoring, boilerplate, or "
            "edit->build/lint/test->fix task to the OpenCode implementer agent. "
            "NEVER invoke in parallel—run one task at a time and wait for completion."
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
            "Delegate read-only codebase exploration, multi-file searching, "
            "architecture tracing, or read-only code review to the OpenCode "
            "scout/explorer agent. Ephemeral by default so it never pollutes the "
            "implementer's session. NEVER invoke in parallel on a single-slot backend."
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
            "Check active OpenCode session metadata for a workspace and whether "
            "the single-slot lock is currently free or busy (read-only, does not "
            "invoke any model)."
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
) -> tuple[str | None, str, list[str], dict[str, int], dict[str, int]]:
    """Extract sessionID, assistant text, errors, tool counts, and token totals."""
    session_id: str | None = None
    text_chunks: list[str] = []
    errors: list[str] = []
    tool_counts: dict[str, int] = {}
    token_totals = {"input": 0, "output": 0, "cache_read": 0}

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
        elif ev_type == "error":
            err = event.get("error") or part.get("error") or event.get("message")
            if err:
                errors.append(str(err))

    return session_id, "\n\n".join(text_chunks).strip(), errors, tool_counts, token_totals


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
    lock_fd = acquire_lock(LOCK_WAIT_TIMEOUT_SEC)
    if lock_fd is None:
        return make_tool_result(
            f"Single-slot executor is busy (could not acquire {LOCK_PATH} within "
            f"{int(LOCK_WAIT_TIMEOUT_SEC)}s). Wait for the active task to finish.",
            is_error=True,
        )

    started = time.monotonic()
    try:
        pre_is_git, pre_git_status, _ = collect_git_summary(cwd) if role == "scout" else (False, "", "")

        sessions = read_sessions()
        ws_sessions = sessions.get(workspace_key, {})
        existing = ws_sessions.get(role, {}) if persist_session else {}

        cached_sid = None if (not persist_session or reset_session) else existing.get("session_id")
        if not isinstance(cached_sid, str) or not cached_sid:
            cached_sid = None
        turn_count = 0 if (not persist_session or reset_session or cached_sid is None) else int(existing.get("turn_count", 0) or 0)

        returncode, stdout_text, stderr_text, timed_out = run_opencode_once(
            opencode_bin=opencode_bin,
            cwd=cwd,
            prompt=prompt,
            timeout_sec=timeout_sec,
            session_id=cached_sid,
            model=effective_model,
            agent=effective_agent,
        )
        parsed_sid, response_text, errors, tool_counts, token_totals = parse_opencode_events(stdout_text)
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
            parsed_sid, response_text, errors, tool_counts, token_totals = parse_opencode_events(stdout_text)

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
        status_label = "OK" if ok else ("TIMEOUT" if timed_out else "FAILED")

        if persist_session:
            session_line = f"Session ({role}): id={final_sid or 'none'}, turn_count={new_turn_count}"
        else:
            session_line = f"Session ({role}): ephemeral (id={final_sid or 'none'}, not cached)"

        lines = [
            f"Status: {status_label} (exit_code={returncode}, elapsed={elapsed:.1f}s)",
            f"Workspace: {workspace_key}",
            f"Role/Agent: {role} ({effective_agent or 'default'})",
            f"Model: {effective_model or '(opencode default)'}",
            session_line,
            f"Tools: {format_tool_counts(tool_counts)}",
            f"Tokens: {format_token_totals(token_totals)}",
        ]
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
    sessions = read_sessions()
    ws_sessions = sessions.get(workspace_key, {})

    lines = [
        f"Workspace: {workspace_key}",
        f"Lock ({LOCK_PATH}): {lock_state}",
        f"OpenCode Binary: {resolve_opencode_bin()}",
        f"Execute Model: {resolve_execute_model() or '(opencode default)'}",
        f"Execute Agent: {resolve_execute_agent()}",
        f"Scout Model: {resolve_scout_model() or '(opencode default)'}",
        f"Scout Agent: {resolve_scout_agent('explore')}",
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


def main() -> int:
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
