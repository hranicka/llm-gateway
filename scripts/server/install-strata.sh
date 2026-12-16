#!/usr/bin/env bash
# Usage: ./scripts/server/install-strata.sh
#
# Installs Strata Terminal (user-local under ~/.local) and prepares Qwen4-35B-A3B
# (GSQ-RCO-Q4_K_S at 240K / 245,760 ctx by default) with CUDA 13 engine, MTP, CPU
# vision tower, and tuned settings for 16 GB VRAM + 32 GB RAM (gem12 + RTX 5060 Ti eGPU),
# then writes ~/.config/llm-gateway/strata-<alias>.json for llm-gateway to launch serve/server.py.
#
# Run as the normal gateway user (never root). Environment overrides:
#   STRATA_MODEL=gsq-rco-q4_k_s   STRATA_CONTEXT=245760   STRATA_KV=int8
#   STRATA_VRAM_RESERVE_MIB=192   STRATA_KV_RESIDENT=24576  STRATA_PREFILL=4096
#   STRATA_CONV_CACHE_MIB=4096   STRATA_CONV_MIN_FREE_MIB=512
#   STRATA_MTP_HNORM=stream      STRATA_MTP_Q4=all
#   STRATA_MTP_DRAFT_VOCAB=draft_vocab_latin.bin
#   STRATA_ALIAS=qwen-4-35b-a3b  STRATA_PORT=1235
#   STRATA_UPDATE=1 (runs `strata update` if already installed)

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
	echo "ERROR: run as your normal gateway user (not root); Strata installs under ~/.local."
	exit 1
fi

STRATA_MODEL="${STRATA_MODEL:-gsq-rco-q4_k_s}"
STRATA_CONTEXT="${STRATA_CONTEXT:-245760}"
STRATA_KV="${STRATA_KV:-int8}"
STRATA_VRAM_RESERVE_MIB="${STRATA_VRAM_RESERVE_MIB:-192}"
STRATA_KV_RESIDENT="${STRATA_KV_RESIDENT:-24576}"
STRATA_PREFILL="${STRATA_PREFILL:-4096}"
STRATA_CONV_CACHE_MIB="${STRATA_CONV_CACHE_MIB:-4096}"
STRATA_CONV_MIN_FREE_MIB="${STRATA_CONV_MIN_FREE_MIB:-512}"
STRATA_MTP_HNORM="${STRATA_MTP_HNORM:-stream}"
STRATA_MTP_Q4="${STRATA_MTP_Q4:-all}"
STRATA_MTP_DRAFT_VOCAB="${STRATA_MTP_DRAFT_VOCAB:-draft_vocab_latin.bin}"
STRATA_ALIAS="${STRATA_ALIAS:-qwen-4-35b-a3b}"
STRATA_PORT="${STRATA_PORT:-1235}"
STRATA_UPDATE="${STRATA_UPDATE:-0}"

STRATA_BIN="${HOME}/.local/bin/strata"
STRATA_CUR="${HOME}/.local/share/strata/terminal/current"
ACTIVE_CTRL_JSON="${HOME}/.local/share/strata/components/control/active.json"
STRATA_DATA="${STRATA_DATA_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/strata/Strata-data}"
STRATA_STATE="${XDG_STATE_HOME:-${HOME}/.local/state}/strata/launch"
GATEWAY_CFG_DIR="${HOME}/.config/llm-gateway"
OUT_JSON="${GATEWAY_CFG_DIR}/strata-${STRATA_ALIAS}.json"

# 1. Install or update Strata Terminal
if [ ! -x "$STRATA_BIN" ]; then
	echo "[1/4] Installing Strata Terminal..."
	tmp="$(mktemp -d)"
	trap 'rm -rf "$tmp"' EXIT
	curl -fsSL --connect-timeout 15 --max-time 120 \
		https://github.com/Niko1221/Strata/releases/latest/download/install.sh \
		-o "${tmp}/install.sh"
	sh "${tmp}/install.sh"
elif [ "$STRATA_UPDATE" = "1" ]; then
	echo "[1/4] Updating Strata Terminal & engine..."
	"$STRATA_BIN" update
else
	echo "[1/4] Strata found: $("$STRATA_BIN" --version)"
fi

# Resolve active Control after install/update (falls back to terminal/current)
STRATA_CTRL="$STRATA_CUR"
if [ -f "$ACTIVE_CTRL_JSON" ] && command -v python3 >/dev/null 2>&1; then
	CTRL_REL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["folder"])' "$ACTIVE_CTRL_JSON" 2>/dev/null || true)"
	if [ -n "$CTRL_REL" ] && [ -d "${HOME}/.local/share/strata/components/control/${CTRL_REL}" ]; then
		STRATA_CTRL="${HOME}/.local/share/strata/components/control/${CTRL_REL}"
	fi
fi

# 2. Pre-seed shared byte-identical files from HF hub cache (zero extra disk)
echo "[2/4] Checking Strata model folder (${STRATA_DATA}/models/qwen4-35b-a3b)..."
MODEL_DIR="${STRATA_DATA}/models/qwen4-35b-a3b"
mkdir -p "$MODEL_DIR"

HF_SNAP_GLOB="${HOME}/.cache/huggingface/hub/models--unsloth--Qwen4-35B-A3B-GGUF/snapshots"
if [ -d "$HF_SNAP_GLOB" ]; then
	# IQ4_NL PLE shard is byte-identical across UD-Q4_K_M / UD-Q4_K_XL / UD-IQ4_XS / UD-IQ3_XXS.
	IQ4_NL_SHA="419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4"
	PLE_DST="${MODEL_DIR}/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf"
	case "${STRATA_MODEL,,}" in
		ud-q4_k_xl|ud-iq4_xs|ud-iq3_xxs)
			if [ ! -e "$PLE_DST" ]; then
				while IFS= read -r -d '' f; do
					real="$(realpath "$f")"
					if [ "$(sha256sum "$real" | cut -d' ' -f1)" = "$IQ4_NL_SHA" ]; then
						ln -f "$real" "$PLE_DST"
						echo " -> Linked shared IQ4_NL PLE shard from HF cache."
						break
					fi
				done < <(find "$HF_SNAP_GLOB" \( -type f -o -type l \) -name '*-00002-of-00002.gguf' -print0)
			fi
			;;
	esac

	MMPROJ_DST="${MODEL_DIR}/mmproj-BF16.gguf"
	if [ ! -e "$MMPROJ_DST" ]; then
		while IFS= read -r -d '' f; do
			ln -f "$(realpath "$f")" "$MMPROJ_DST"
			echo " -> Linked shared mmproj-BF16.gguf from HF cache."
			break
		done < <(find "$HF_SNAP_GLOB" \( -type f -o -type l \) -name 'mmproj-BF16.gguf' -print0)
	fi
fi

# 3. Download/prepare engine, model, pack, and MTP sidecar without starting a server
# (uses Runner.run(start=False) so install/update succeeds even if llm-gateway holds the GPU/port)
echo "[3/4] Preparing Strata ${STRATA_MODEL} (ctrl=${STRATA_CTRL}, ctx=${STRATA_CONTEXT}, kv=${STRATA_KV}, vision=cpu, mtp=on)..."
"${STRATA_CTRL}/python/bin/python3" - \
	"$STRATA_CTRL" "$STRATA_MODEL" "$STRATA_CONTEXT" "$STRATA_KV" \
	"$STRATA_VRAM_RESERVE_MIB" "$STRATA_KV_RESIDENT" "$STRATA_PREFILL" \
	"$STRATA_CONV_CACHE_MIB" "$STRATA_CONV_MIN_FREE_MIB" "$STRATA_PORT" <<'PY'
import sys

cur_dir, model, ctx, kv, vram_res, kv_res, prefill, conv_mib, conv_min_free, port = sys.argv[1:11]
sys.path.insert(0, cur_dir)

from strata_cli.cli import main as cli_main  # noqa: E402
from strata_cli.launch import runner as launch_runner  # noqa: E402

orig_run = launch_runner.Runner.run
def run_no_start(self, *, start=True):
    return orig_run(self, start=False)
launch_runner.Runner.run = run_no_start

sys.argv = [
    "strata", "launch",
    "--family", "qwen4-35b-a3b",
    "--model", model,
    "--context", ctx,
    "--kv", kv,
    "--vision", "cpu",
    "--mtp", "on",
    "--tune", "skip",
    "--set", f"vram-reserve-mib={vram_res}",
    "--set", f"kv-resident={kv_res}",
    "--set", f"prefill={prefill}",
    "--set", f"conversation-cache-mib={conv_mib}",
    "--set", f"conversation-cache-min-free-mib={conv_min_free}",
    "--set", "STRATA_ADAPT_OVERLAP=1",
    "--port", port,
    "--access", "local",
    "--no-api-key",
    "--yes",
    "--no-tui",
]
raise SystemExit(cli_main())
PY

# 4. Export gateway-managed run config with alias and active Control cwd
echo "[4/4] Writing gateway Strata config: ${OUT_JSON}..."
mkdir -p "$GATEWAY_CFG_DIR"
"${STRATA_CTRL}/python/bin/python3" - "$STRATA_STATE" "$STRATA_MODEL" "$STRATA_CONTEXT" "$STRATA_ALIAS" "$STRATA_PORT" "$STRATA_CTRL" "$STRATA_CUR" "$OUT_JSON" "$STRATA_MTP_HNORM" "$STRATA_MTP_Q4" "$STRATA_MTP_DRAFT_VOCAB" <<'PY'
import glob
import json
import os
import sys

state_dir, model, ctx, alias, port, ctrl_dir, cur_dir, out_path, mtp_hnorm, mtp_q4, mtp_vocab = sys.argv[1:12]
candidates = [
    p for p in glob.glob(os.path.join(state_dir, f"{model.lower()}-*.json"))
    if not p.endswith(".choices.json")
]
if not candidates:
    raise SystemExit(f"ERROR: no Strata launch config found in {state_dir} for {model}")

candidates.sort(key=os.path.getmtime, reverse=True)
chosen = None
for p in candidates:
    with open(p, encoding="utf-8") as f:
        d = json.load(f)
    args = [str(x) for x in d.get("args", [])]
    if "--max-context" in args and args[args.index("--max-context") + 1] == str(ctx):
        chosen = d
        break
if chosen is None:
    with open(candidates[0], encoding="utf-8") as f:
        chosen = json.load(f)

def set_flag(arg_list, flag, value):
    out = []
    i = 0
    while i < len(arg_list):
        if arg_list[i] == flag:
            i += 2 if i + 1 < len(arg_list) and not str(arg_list[i + 1]).startswith("--") else 1
            continue
        out.append(arg_list[i])
        i += 1
    if value:
        out.extend([flag, value])
    return out

vocab_path = ""
if mtp_vocab:
    if os.path.isabs(mtp_vocab):
        vocab_path = mtp_vocab
    elif os.path.exists(os.path.join(ctrl_dir, "data", mtp_vocab)):
        vocab_path = os.path.join(ctrl_dir, "data", mtp_vocab)
    else:
        vocab_path = os.path.join(cur_dir, "data", mtp_vocab)

chosen["aliases"] = [alias]
chosen["cwd"] = ctrl_dir
chosen["host"] = "127.0.0.1"
chosen["port"] = int(port)
chosen["open_browser"] = False
is_gsq = model.lower().startswith(("gsq-rco-", "ukisai-gsq-rco-"))
if not is_gsq:
    # "drafting": "mtp" stops serve/server.py's drafting.apply() from stripping --mtp-* flags.
    chosen["drafting"] = "mtp"
    for key in ("args", "user_args"):
        lst = list(chosen.get(key) or [])
        lst = set_flag(lst, "--mtp-hnorm", mtp_hnorm)
        lst = set_flag(lst, "--mtp-q4", mtp_q4)
        lst = set_flag(lst, "--mtp-draft-vocab", vocab_path)
        chosen[key] = lst
env = dict(chosen.get("env") or {})
env["STRATA_ADAPT_OVERLAP"] = "1"
chosen["env"] = env

tmp_path = out_path + ".tmp"
with open(tmp_path, "w", encoding="utf-8") as f:
    json.dump(chosen, f, indent=1)
    f.write("\n")
os.chmod(tmp_path, 0o600)
os.replace(tmp_path, out_path)
print(f"Wrote {out_path} (model_name={chosen.get('model_name')}, aliases={chosen.get('aliases')})")
PY

echo ""
echo "Done! Next:"
echo "  1. Ensure /etc/llm-gateway/config.yaml uses config/gem12gpu.yaml"
echo "  2. Restart the gateway: sudo systemctl restart llm-gateway"
