#!/usr/bin/env bash
# Usage: ./scripts/server/install-basalt.sh
#
# Installs Basalt (Blackwell sm_120 inference engine) under ~/basalt, ensures
# CUDA 13 cuBLAS runtime libraries are present (system or ~/basalt/lib),
# downloads Qwen4-35B-A3B-NVFP4.basalt (with embedded IQ4_NL PLE, vision tower,
# and DFlash 2 drafter), and writes ~/.config/llm-gateway/basalt-<alias>.json
# tuned for 16 GB VRAM + 32 GB RAM (gem12 + RTX 5060 Ti eGPU) at 512K / 524,288 ctx.
#
# Run as the normal gateway user (never root). Environment overrides:
#   BASALT_RELEASE=latest              BASALT_UPDATE=0 (set 1 to update binaries)
#   BASALT_FORCE=0                     (set 1 to reinstall even if same tag)
#   BASALT_DIR=$HOME/basalt            BASALT_MODEL_REPO=jesdga/Qwen4-35B-A3B-Basalt
#   BASALT_MODEL_FILE=Qwen4-35B-A3B-NVFP4.basalt
#   BASALT_ALIAS=qwen-4-35b-a3b        BASALT_PORT=1235
#   BASALT_CONTEXT=524288              BASALT_KV=int8
#   BASALT_KV_RESIDENT=24576           BASALT_PLE_IO=direct
#   BASALT_VISION=dynamic              BASALT_MAX_RUNNING=1
#   BASALT_CONV_CACHE_MIB=4096         BASALT_CONV_DISK_MIB=12288
#   BASALT_CONV_MIN_FREE_MIB=512       BASALT_CONV_MIN_TOKENS=1024
#   BASALT_REASONING_EFFORT=high

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
	echo "ERROR: run as your normal gateway user (not root); Basalt installs under ~/basalt."
	exit 1
fi

BASALT_RELEASE="${BASALT_RELEASE:-latest}"
BASALT_UPDATE="${BASALT_UPDATE:-0}"
BASALT_FORCE="${BASALT_FORCE:-0}"
BASALT_DIR="${BASALT_DIR:-${HOME}/basalt}"
BASALT_MODEL_REPO="${BASALT_MODEL_REPO:-jesdga/Qwen4-35B-A3B-Basalt}"
BASALT_MODEL_FILE="${BASALT_MODEL_FILE:-Qwen4-35B-A3B-NVFP4.basalt}"
BASALT_ALIAS="${BASALT_ALIAS:-qwen-4-35b-a3b}"
BASALT_PORT="${BASALT_PORT:-1235}"
BASALT_CONTEXT="${BASALT_CONTEXT:-524288}"
BASALT_KV="${BASALT_KV:-int8}"
BASALT_KV_RESIDENT="${BASALT_KV_RESIDENT:-24576}"
BASALT_PLE_IO="${BASALT_PLE_IO:-direct}"
BASALT_VISION="${BASALT_VISION:-dynamic}"
BASALT_MAX_RUNNING="${BASALT_MAX_RUNNING:-1}"
BASALT_CONV_CACHE_MIB="${BASALT_CONV_CACHE_MIB:-4096}"
BASALT_CONV_DISK_MIB="${BASALT_CONV_DISK_MIB:-12288}"
BASALT_CONV_MIN_FREE_MIB="${BASALT_CONV_MIN_FREE_MIB:-512}"
BASALT_CONV_MIN_TOKENS="${BASALT_CONV_MIN_TOKENS:-1024}"
BASALT_REASONING_EFFORT="${BASALT_REASONING_EFFORT:-high}"

GATEWAY_CFG_DIR="${HOME}/.config/llm-gateway"
OUT_JSON="${GATEWAY_CFG_DIR}/basalt-${BASALT_ALIAS}.json"
MODEL_PATH="${BASALT_DIR}/models/${BASALT_MODEL_FILE}"
LIB_DIR="${BASALT_DIR}/lib"

mkdir -p "$BASALT_DIR" "$LIB_DIR" "${BASALT_DIR}/models" "$GATEWAY_CFG_DIR"

# 1. Install or update Basalt binaries & Python .venv
installed=""
if [ -x "${BASALT_DIR}/bin/basalt" ]; then
	installed="$("${BASALT_DIR}/bin/basalt" --version 2>/dev/null | awk 'NF{print $1; exit}' || true)"
fi

if [ ! -x "${BASALT_DIR}/bin/basalt" ] || [ "$BASALT_UPDATE" = "1" ] || [ "$BASALT_FORCE" = "1" ]; then
	echo "[1/4] Checking Basalt release (${BASALT_RELEASE})..."
	api_url="https://api.github.com/repos/jesdga95/basalt/releases/latest"
	if [ "$BASALT_RELEASE" != "latest" ]; then
		api_url="https://api.github.com/repos/jesdga95/basalt/releases/tags/${BASALT_RELEASE}"
	fi
	read -r tag_name asset_url < <(curl -fsSL "$api_url" | python3 -c '
import json, sys
d = json.load(sys.stdin)
tag = d.get("tag_name", "")
url = next((a["browser_download_url"] for a in d.get("assets", []) if a.get("name", "").endswith("-linux-x64.tar.gz")), "")
print(tag, url)
')
	[ -n "$tag_name" ] && [ -n "$asset_url" ] || { echo "ERROR: no linux-x64 tarball found in Basalt release ${BASALT_RELEASE}"; exit 1; }

	if [ -x "${BASALT_DIR}/bin/basalt" ] && [ "$installed" = "$tag_name" ] && [ "$BASALT_FORCE" != "1" ]; then
		echo "[1/4] Basalt is already up to date (${installed})."
	else
		echo " -> Updating Basalt ${installed:-none} -> ${tag_name}..."
		tmp="$(mktemp -d)"
		trap 'rm -rf "$tmp"' EXIT
		curl -fL --connect-timeout 15 --max-time 300 "$asset_url" -o "${tmp}/basalt.tar.gz"

		# Stop any running Basalt server/engine owned by this user before overwriting binaries.
		mapfile -t bpids < <(ps -u "$(id -u)" -eo pid=,args= | awk -v d="${BASALT_DIR}" '
			$2 ~ ("^" d "/bin/basalt") || ($2 ~ /python/ && ($0 ~ (d "/serve/server\\.py") || ($2 ~ ("^" d "/\\.venv/bin/python") && $0 ~ /serve\\.server/))) { print $1 }
		')
		if [ "${#bpids[@]}" -gt 0 ]; then
			echo " -> Stopping running Basalt process(es) (${bpids[*]})..."
			kill -TERM "${bpids[@]}" 2>/dev/null || true
			for _ in $(seq 1 15); do
				alive=0
				for pid in "${bpids[@]}"; do
					kill -0 "$pid" 2>/dev/null && alive=1
				done
				[ "$alive" -eq 0 ] && break
				sleep 1
			done
		fi

		tar --unlink-first -xzf "${tmp}/basalt.tar.gz" --strip-components=1 -C "$BASALT_DIR"
		(cd "$BASALT_DIR" && uv sync)
		echo " -> Installed Basalt: $("${BASALT_DIR}/bin/basalt" --version)"
	fi
else
	echo "[1/4] Basalt found: ${installed}"
fi

# 2. Ensure CUDA 13 cuBLAS runtime libraries are available (system loader or ~/basalt/lib)
echo "[2/4] Checking CUDA 13 cuBLAS runtime..."
has_system_cublas13() {
	ldconfig -p 2>/dev/null | grep -q 'libcublas\.so\.13' && ldconfig -p 2>/dev/null | grep -q 'libcublasLt\.so\.13'
}
if [ ! -e "${LIB_DIR}/libcublas.so.13" ] || [ ! -e "${LIB_DIR}/libcublasLt.so.13" ]; then
	if ! has_system_cublas13; then
		echo " -> Fetching libcublas.so.13 & libcublasLt.so.13 from PyPI nvidia-cublas wheel into ${LIB_DIR}..."
		tmp_wl="$(mktemp -d)"
		python3 - "$tmp_wl" "$LIB_DIR" <<'PY'
import json, pathlib, shutil, sys, urllib.request, zipfile

tmp_dir = pathlib.Path(sys.argv[1])
lib_dir = pathlib.Path(sys.argv[2])
with urllib.request.urlopen("https://pypi.org/pypi/nvidia-cublas/json", timeout=30) as r:
    meta = json.load(r)
whl_url = next(
    (u["url"] for u in meta["urls"] if "manylinux" in u["filename"] and "x86_64" in u["filename"] and u["filename"].endswith(".whl")),
    None,
)
if not whl_url:
    raise SystemExit("ERROR: no x86_64 manylinux nvidia-cublas wheel found on PyPI")
whl_path = tmp_dir / "nvidia_cublas.whl"
with urllib.request.urlopen(whl_url, timeout=300) as r, whl_path.open("wb") as f:
    shutil.copyfileobj(r, f)
with zipfile.ZipFile(whl_path) as zf:
    for name in zf.namelist():
        base = pathlib.Path(name).name
        if base.startswith(("libcublas.so.13", "libcublasLt.so.13")):
            dst = lib_dir / base
            with zf.open(name) as src, dst.open("wb") as out:
                shutil.copyfileobj(src, out)
            dst.chmod(0o755)
            if base != "libcublas.so.13" and base.startswith("libcublas.so.13."):
                link = lib_dir / "libcublas.so.13"
                if not link.exists():
                    link.symlink_to(base)
            if base != "libcublasLt.so.13" and base.startswith("libcublasLt.so.13."):
                link = lib_dir / "libcublasLt.so.13"
                if not link.exists():
                    link.symlink_to(base)
PY
		rm -rf "$tmp_wl"
	fi
fi

# 3. Download Basalt pack if absent
if [ ! -f "$MODEL_PATH" ]; then
	echo "[3/4] Downloading ${BASALT_MODEL_REPO}/${BASALT_MODEL_FILE} into ${BASALT_DIR}/models..."
	uv tool run --from huggingface-hub hf download "$BASALT_MODEL_REPO" "$BASALT_MODEL_FILE" --local-dir "${BASALT_DIR}/models"
else
	echo "[3/4] Model pack found: ${MODEL_PATH} ($(du -h "$MODEL_PATH" | cut -f1))"
fi

# 4. Write & validate llm-gateway Basalt config
echo "[4/4] Writing & validating gateway Basalt config: ${OUT_JSON}..."
python3 - "$OUT_JSON" "$MODEL_PATH" "$BASALT_ALIAS" "$BASALT_PORT" \
	"$BASALT_CONTEXT" "$BASALT_KV" "$BASALT_KV_RESIDENT" "$BASALT_PLE_IO" \
	"$BASALT_VISION" "$BASALT_MAX_RUNNING" "$BASALT_CONV_CACHE_MIB" \
	"$BASALT_CONV_DISK_MIB" "$BASALT_CONV_MIN_FREE_MIB" "$BASALT_CONV_MIN_TOKENS" \
	"$BASALT_REASONING_EFFORT" <<'PY'
import json, pathlib, sys

(
    out_json, model_path, alias, port,
    ctx, kv, kv_resident, ple_io,
    vision, max_running, conv_mib,
    conv_disk_mib, conv_min_free, conv_min_tokens,
    reasoning_effort,
) = sys.argv[1:16]

cfg = {
    "version": 2,
    "models": [
        {
            "model": model_path,
            "alias": alias,
            "gpu": 0,
            "kv": kv,
            "kv-resident": int(kv_resident),
            "max-context": int(ctx),
            "max-running": int(max_running),
            "ple-io": ple_io,
            "vision": vision,
            "conversation-cache-mib": int(conv_mib),
            "conversation-cache-disk-mib": int(conv_disk_mib),
            "conversation-cache-min-free-mib": int(conv_min_free),
            "conversation-cache-min-tokens": int(conv_min_tokens),
            "reasoning-effort": reasoning_effort,
        }
    ],
    "server": {
        "host": "127.0.0.1",
        "port": int(port),
        "health-loading": 503,
    },
}
pathlib.Path(out_json).write_text(json.dumps(cfg, indent=2) + "\n")
PY

LD_LIBRARY_PATH="${LIB_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" "${BASALT_DIR}/bin/basalt" config check "$OUT_JSON"
echo "Done: ${OUT_JSON}"
