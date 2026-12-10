#!/usr/bin/env bash
# Usage: ./scripts/client/install-antigravity.sh
#
# Installs the Antigravity -> OpenCode stdio MCP bridge and syncs the
# Antigravity global skill and routing rule:
#   ~/.local/lib/ag-opencode-mcp/server.py
#   ~/.gemini/config/skills/opencode-delegation/SKILL.md
#   ~/.gemini/config/rules/opencode-delegation.md
#   ~/.gemini/config/mcp_config.json  (merges "local-opencode" under mcpServers)
#
# Existing files that differ are backed up before replacement, and
# ~/.gemini/config/mcp_config.json is backed up to mcp_config.json.bak with all
# existing MCP servers preserved. Re-running is safe.
#
# Optional environment overrides:
#   OPENCODE_BIN            Path to opencode binary (default: detected via PATH or ~/.opencode/bin/opencode)
#   OPENCODE_MODEL          Default model for opencode_execute/opencode_scout (default: opencode-go/deepseek-v4.1-flash)
#   OPENCODE_SCOUT_MODEL    Optional dedicated model override for opencode_scout
#   OPENCODE_EXECUTE_AGENT  Optional OpenCode agent override for opencode_execute (default: build)
#   OPENCODE_SCOUT_AGENT    Optional OpenCode agent override for opencode_scout mode='explore' (default: explore)

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
	echo "ERROR: run as your normal user; Antigravity config lives in your home directory."
	exit 1
fi

command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 is required."; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_ROOT="${SCRIPT_DIR}/../../config/antigravity"

GEMINI_DIR="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}"
MCP_LIB_DIR="$HOME/.local/lib/ag-opencode-mcp"
SERVER_DEST="$MCP_LIB_DIR/server.py"
SKILL_DEST="$GEMINI_DIR/skills/opencode-delegation/SKILL.md"
RULE_DEST="$GEMINI_DIR/rules/opencode-delegation.md"
MCP_CONFIG="$GEMINI_DIR/mcp_config.json"
STAMP="$(date +%Y%m%d%H%M%S)"

RESOLVED_OPENCODE="${OPENCODE_BIN:-$(command -v opencode 2>/dev/null || echo "$HOME/.opencode/bin/opencode")}"
if [ ! -x "$RESOLVED_OPENCODE" ]; then
	echo "ERROR: opencode binary not found or not executable at: $RESOLVED_OPENCODE"
	exit 1
fi
RESOLVED_MODEL="${OPENCODE_MODEL:-opencode-go/deepseek-v4.1-flash}"
RESOLVED_SCOUT_MODEL="${OPENCODE_SCOUT_MODEL:-}"
RESOLVED_EXECUTE_AGENT="${OPENCODE_EXECUTE_AGENT:-}"
RESOLVED_SCOUT_AGENT="${OPENCODE_SCOUT_AGENT:-}"

sync_file() {
	local src="$1"
	local dst="$2"
	local mode="$3"
	mkdir -p "$(dirname "$dst")"
	if [ -f "$dst" ] && ! cmp -s "$src" "$dst"; then
		cp -p "$dst" "${dst}.bak-${STAMP}"
		echo "previous $(basename "$dst") kept as $(basename "$dst").bak-${STAMP}"
	fi
	cp "$src" "$dst"
	chmod "$mode" "$dst"
}

cleanup_legacy() {
	shopt -s nullglob
	for old_dir in "$GEMINI_DIR/skills"/local-*-executor; do
		if [ -d "$old_dir" ] && [ -f "$old_dir/SKILL.md" ] && grep -q "local-opencode" "$old_dir/SKILL.md"; then
			rm -rf "$old_dir"
			echo "removed deprecated skill: $old_dir"
		fi
	done
	for old_rule in "$GEMINI_DIR/rules"/local-*-routing.md; do
		if [ -f "$old_rule" ] && grep -q "local-opencode" "$old_rule"; then
			rm -f "$old_rule"
			echo "removed deprecated rule: $old_rule"
		fi
	done
	shopt -u nullglob
}

chmod +x "$SRC_ROOT/mcp/server.py"
sync_file "$SRC_ROOT/mcp/server.py" "$SERVER_DEST" 755
sync_file "$SRC_ROOT/skills/opencode-delegation/SKILL.md" "$SKILL_DEST" 644
sync_file "$SRC_ROOT/rules/opencode-delegation.md" "$RULE_DEST" 644
cleanup_legacy

mkdir -p "$GEMINI_DIR"
TMP_MCP="$(mktemp "${MCP_CONFIG}.tmp.XXXXXX")"
trap 'rm -f "$TMP_MCP"' EXIT

python3 - "$MCP_CONFIG" "$TMP_MCP" "$SERVER_DEST" "$RESOLVED_OPENCODE" "$RESOLVED_MODEL" "$RESOLVED_SCOUT_MODEL" "$RESOLVED_EXECUTE_AGENT" "$RESOLVED_SCOUT_AGENT" <<'PY'
import json
import pathlib
import sys

src_path = pathlib.Path(sys.argv[1])
dst_path = pathlib.Path(sys.argv[2])
server_py = sys.argv[3]
opencode_bin = sys.argv[4]
opencode_model = sys.argv[5]
scout_model = sys.argv[6]
execute_agent = sys.argv[7]
scout_agent = sys.argv[8]

if src_path.exists() and src_path.read_text(encoding="utf-8").strip():
    data = json.loads(src_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise SystemExit(f"ERROR: {src_path} must contain a JSON object")
else:
    data = {}

servers = data.get("mcpServers")
if servers is None:
    servers = {}
elif not isinstance(servers, dict):
    raise SystemExit(f"ERROR: mcpServers in {src_path} must be a JSON object")

env_map = {
    "OPENCODE_BIN": opencode_bin,
    "OPENCODE_MODEL": opencode_model,
    "PYTHONUNBUFFERED": "1",
}
if scout_model:
    env_map["OPENCODE_SCOUT_MODEL"] = scout_model
if execute_agent:
    env_map["OPENCODE_EXECUTE_AGENT"] = execute_agent
if scout_agent:
    env_map["OPENCODE_SCOUT_AGENT"] = scout_agent

servers["local-opencode"] = {
    "command": "python3",
    "args": [server_py],
    "env": env_map,
}
data["mcpServers"] = servers

dst_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PY

if [ -f "$MCP_CONFIG" ]; then
	if ! cmp -s "$TMP_MCP" "$MCP_CONFIG"; then
		cp -p "$MCP_CONFIG" "${MCP_CONFIG}.bak"
		mv "$TMP_MCP" "$MCP_CONFIG"
		echo "previous mcp_config.json backed up to mcp_config.json.bak"
	else
		rm -f "$TMP_MCP"
	fi
else
	mv "$TMP_MCP" "$MCP_CONFIG"
fi

chmod 600 "$MCP_CONFIG"
python3 -m json.tool "$MCP_CONFIG" > /dev/null

echo "Antigravity local-opencode bridge synced:"
echo "  MCP server : $SERVER_DEST"
echo "  MCP config : $MCP_CONFIG (OPENCODE_BIN=$RESOLVED_OPENCODE, OPENCODE_MODEL=$RESOLVED_MODEL)"
echo "  Skill      : $SKILL_DEST"
echo "  Rule       : $RULE_DEST"
