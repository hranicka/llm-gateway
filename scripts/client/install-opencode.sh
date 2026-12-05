#!/usr/bin/env bash
# Usage: ./scripts/client/install-opencode.sh
#
# Merges config/opencode/opencode.json (providers, models, agents, LSP) into
# ~/.config/opencode/opencode.json (OPENCODE_CONFIG_DIR overrides the directory).
# Live-only providers (e.g. cloud/gateway providers with credentials), live-only
# agents targeting live-only providers, and live-only top-level keys are
# preserved, while repo-managed keys (lsp, model, compaction,
# permission, repo-provider agents, and repo-defined providers) are updated from
# the repo. A differing live file is kept as opencode.json.bak-<timestamp> with
# its file mode preserved. The repo copy holds no credentials (the gateway is
# keyless); put any key in the live file's environment or live-only provider,
# not here. Re-running is safe.

set -euo pipefail

command -v jq >/dev/null 2>&1 || { echo "ERROR: jq is required (sudo apt install jq)."; exit 1; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../config/opencode/opencode.json"
DEST_DIR="${OPENCODE_CONFIG_DIR:-$HOME/.config/opencode}"
DEST="$DEST_DIR/opencode.json"

mkdir -p "$DEST_DIR"
if [ -f "$DEST" ]; then
	jq -s '
		.[0] as $live | .[1] as $repo
		| ($repo.provider // {} | keys) as $repo_providers
		| ($live.agent // {} | with_entries(
			select(((.value.model // "") | split("/")[0]) as $p | ($repo_providers | index($p)) == null)
		)) as $live_only_agents
		| ($live + $repo)
		| .provider = (($live.provider // {}) + ($repo.provider // {}))
		| .agent = ($live_only_agents + ($repo.agent // {}))
		| if ($repo | has("small_model") | not) and ((($live.small_model // "") | split("/")[0]) as $sp | ($repo_providers | index($sp)) != null) then del(.small_model) else . end
	' "$DEST" "$SRC" > "$DEST.new"
	if ! cmp -s "$DEST.new" "$DEST"; then
		cp -p "$DEST" "$DEST.bak-$(date +%Y%m%d%H%M%S)"
		chmod --reference="$DEST" "$DEST.new"
		mv "$DEST.new" "$DEST"
		echo "previous opencode.json kept as a .bak-<timestamp> copy"
	else
		rm -f "$DEST.new"
	fi
else
	cp "$SRC" "$DEST"
fi
echo "opencode config synced into ${DEST_DIR}"
