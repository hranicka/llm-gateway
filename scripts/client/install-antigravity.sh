#!/usr/bin/env bash
# Usage: ./scripts/client/install-antigravity.sh
#
# Installs the Antigravity OpenCode Delegation plugin into:
#   ~/.gemini/config/plugins/opencode-delegation/
#     plugin.json
#     README.md
#     mcp/server.py
#     mcp_config.json
#     skills/opencode-delegation/SKILL.md
#     rules/AGENTS.md
#
# Also migrates any older loose global install (removes "local-opencode" from
# ~/.gemini/config/mcp_config.json after backing up to mcp_config.json.bak while
# preserving all other MCP servers, and cleans up loose skill/rule/mcp files).
# Re-running is safe.
#
# Optional environment overrides:
#   PYTHON_BIN              Path to python3 binary (default: detected via PATH)
#   OPENCODE_BIN            Path to opencode binary (default: detected via PATH or ~/.opencode/bin/opencode)
#   OPENCODE_MODEL          Default model for opencode_execute/opencode_scout (default: network-gem12/qwen-4-35b-a3b#high)
#   OPENCODE_SCOUT_MODEL    Dedicated model override for opencode_scout (default: network-gem12/qwen-4-35b-a3b#off)
#   OPENCODE_EXECUTE_AGENT  Optional OpenCode agent override for opencode_execute (default: build)
#   OPENCODE_SCOUT_AGENT    Optional OpenCode agent override for opencode_scout mode='explore' (default: explore)
#   OPENCODE_HEALTH_URL     HTTP health URL checked before running OpenCode (default: http://192.168.50.103:1234/health; set "" to disable)

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
	echo "ERROR: run as your normal user; Antigravity config lives in your home directory."
	exit 1
fi

RESOLVED_PYTHON="${PYTHON_BIN:-$(command -v python3 2>/dev/null || true)}"
if [ -z "$RESOLVED_PYTHON" ] || [ ! -x "$RESOLVED_PYTHON" ]; then
	echo "ERROR: python3 is required."
	exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_PLUGIN="${SCRIPT_DIR}/../../config/antigravity/plugins/opencode-delegation"

GEMINI_DIR="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}"
PLUGIN_DEST="$GEMINI_DIR/plugins/opencode-delegation"
SERVER_DEST="$PLUGIN_DEST/mcp/server.py"
PLUGIN_MCP_CONFIG="$PLUGIN_DEST/mcp_config.json"
GLOBAL_MCP_CONFIG="$GEMINI_DIR/mcp_config.json"
OLD_MCP_LIB_DIR="$HOME/.local/lib/ag-opencode-mcp"
STAMP="$(date +%Y%m%d%H%M%S)"

RESOLVED_OPENCODE="${OPENCODE_BIN:-$(command -v opencode 2>/dev/null || echo "$HOME/.opencode/bin/opencode")}"
if [ ! -x "$RESOLVED_OPENCODE" ]; then
	echo "ERROR: opencode binary not found or not executable at: $RESOLVED_OPENCODE"
	exit 1
fi
RESOLVED_MODEL="${OPENCODE_MODEL-network-gem12/qwen-4-35b-a3b#high}"
RESOLVED_SCOUT_MODEL="${OPENCODE_SCOUT_MODEL-network-gem12/qwen-4-35b-a3b#off}"
RESOLVED_EXECUTE_AGENT="${OPENCODE_EXECUTE_AGENT:-}"
RESOLVED_SCOUT_AGENT="${OPENCODE_SCOUT_AGENT:-}"
RESOLVED_HEALTH_URL="${OPENCODE_HEALTH_URL-http://192.168.50.103:1234/health}"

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

cleanup_loose_install() {
	# Remove deprecated loose skill & rule files replaced by this plugin.
	if [ -d "$GEMINI_DIR/skills/opencode-delegation" ]; then
		rm -rf "$GEMINI_DIR/skills/opencode-delegation"
		echo "removed loose skill: $GEMINI_DIR/skills/opencode-delegation"
	fi
	if [ -f "$GEMINI_DIR/rules/opencode-delegation.md" ]; then
		rm -f "$GEMINI_DIR/rules/opencode-delegation.md"
		echo "removed loose rule: $GEMINI_DIR/rules/opencode-delegation.md"
	fi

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

	# Clean up ~/.local/lib/ag-opencode-mcp if it only contains server.py* / __pycache__.
	if [ -d "$OLD_MCP_LIB_DIR" ]; then
		local unexpected
		unexpected="$(find "$OLD_MCP_LIB_DIR" -mindepth 1 -maxdepth 1 ! -name 'server.py*' ! -name '__pycache__' -print -quit)"
		if [ -z "$unexpected" ]; then
			rm -rf "$OLD_MCP_LIB_DIR"
			echo "removed legacy MCP dir: $OLD_MCP_LIB_DIR"
		fi
	fi

	# Remove "local-opencode" from global ~/.gemini/config/mcp_config.json so the
	# plugin owns its lifecycle exclusively, preserving all other MCP servers.
	if [ -f "$GLOBAL_MCP_CONFIG" ] && [ -s "$GLOBAL_MCP_CONFIG" ]; then
		local tmp_global
		tmp_global="$(mktemp "${GLOBAL_MCP_CONFIG}.tmp.XXXXXX")"
		local changed
		changed="$(python3 - "$GLOBAL_MCP_CONFIG" "$tmp_global" <<'PY'
import json
import pathlib
import sys

src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
data = json.loads(src.read_text(encoding="utf-8"))
if isinstance(data, dict) and isinstance(data.get("mcpServers"), dict) and "local-opencode" in data["mcpServers"]:
    del data["mcpServers"]["local-opencode"]
    dst.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print("yes")
else:
    print("no")
PY
)"
		if [ "$changed" = "yes" ]; then
			cp -p "$GLOBAL_MCP_CONFIG" "${GLOBAL_MCP_CONFIG}.bak"
			mv "$tmp_global" "$GLOBAL_MCP_CONFIG"
			chmod 600 "$GLOBAL_MCP_CONFIG"
			python3 -m json.tool "$GLOBAL_MCP_CONFIG" > /dev/null
			echo "migrated local-opencode out of $GLOBAL_MCP_CONFIG (backup: ${GLOBAL_MCP_CONFIG}.bak)"
		else
			rm -f "$tmp_global"
		fi
	fi
}

chmod +x "$SRC_PLUGIN/mcp/server.py"
sync_file "$SRC_PLUGIN/plugin.json" "$PLUGIN_DEST/plugin.json" 644
sync_file "$SRC_PLUGIN/README.md" "$PLUGIN_DEST/README.md" 644
sync_file "$SRC_PLUGIN/mcp/server.py" "$SERVER_DEST" 755
sync_file "$SRC_PLUGIN/skills/opencode-delegation/SKILL.md" "$PLUGIN_DEST/skills/opencode-delegation/SKILL.md" 644
sync_file "$SRC_PLUGIN/rules/AGENTS.md" "$PLUGIN_DEST/rules/AGENTS.md" 644

TMP_PLUGIN_MCP="$(mktemp "${PLUGIN_MCP_CONFIG}.tmp.XXXXXX")"
trap 'rm -f "$TMP_PLUGIN_MCP"' EXIT

"$RESOLVED_PYTHON" - "$TMP_PLUGIN_MCP" "$RESOLVED_PYTHON" "$SERVER_DEST" "$RESOLVED_OPENCODE" "$RESOLVED_MODEL" "$RESOLVED_SCOUT_MODEL" "$RESOLVED_EXECUTE_AGENT" "$RESOLVED_SCOUT_AGENT" "$RESOLVED_HEALTH_URL" <<'PY'
import json
import pathlib
import sys

dst_path = pathlib.Path(sys.argv[1])
python_bin = sys.argv[2]
server_py = sys.argv[3]
opencode_bin = sys.argv[4]
opencode_model = sys.argv[5]
scout_model = sys.argv[6]
execute_agent = sys.argv[7]
scout_agent = sys.argv[8]
health_url = sys.argv[9]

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
if health_url:
    env_map["OPENCODE_HEALTH_URL"] = health_url

data = {
    "mcpServers": {
        "local-opencode": {
            "command": python_bin,
            "args": [server_py],
            "env": env_map,
        }
    }
}
dst_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PY

if [ -f "$PLUGIN_MCP_CONFIG" ] && ! cmp -s "$TMP_PLUGIN_MCP" "$PLUGIN_MCP_CONFIG"; then
	cp -p "$PLUGIN_MCP_CONFIG" "${PLUGIN_MCP_CONFIG}.bak-${STAMP}"
	echo "previous plugin mcp_config.json kept as mcp_config.json.bak-${STAMP}"
fi
mv "$TMP_PLUGIN_MCP" "$PLUGIN_MCP_CONFIG"
chmod 600 "$PLUGIN_MCP_CONFIG"
"$RESOLVED_PYTHON" -m json.tool "$PLUGIN_MCP_CONFIG" > /dev/null

cleanup_loose_install

echo "Antigravity plugin synced:"
echo "  Plugin dir : $PLUGIN_DEST"
echo "  MCP server : $SERVER_DEST (python: $RESOLVED_PYTHON)"
echo "  MCP config : $PLUGIN_MCP_CONFIG"
echo "    OPENCODE_BIN=$RESOLVED_OPENCODE"
echo "    OPENCODE_MODEL=$RESOLVED_MODEL"
echo "    OPENCODE_SCOUT_MODEL=${RESOLVED_SCOUT_MODEL:-<unset>}"
echo "    OPENCODE_HEALTH_URL=${RESOLVED_HEALTH_URL:-<unset>}"
echo "  Skill      : $PLUGIN_DEST/skills/opencode-delegation/SKILL.md"
echo "  Rule       : $PLUGIN_DEST/rules/AGENTS.md"
