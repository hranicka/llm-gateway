#!/usr/bin/env bash
# Usage: sudo ./scripts/server/install-qwen-image-sdcpp.sh
#
# Installs stable-diffusion.cpp's sd-server (single C++ binary with an
# embedded web UI and OpenAI-compatible images API) plus the Qwen-Image-2.1
# models into /opt/sdcpp, sized for a 16 GB VRAM GPU (RTX 5060 Ti) with 32 GB
# RAM. Then add the `qwen-image-2.1` (and `qwen-image-2.1-turbo`) models from
# config/gem12gpu.yaml to the gateway config — the gateway launches/kills
# sd-server like llama-server and proxies its web UI at /app/<model>.
#
# Base 40-step model (official weights, unsloth GGUF): installed by default as
# DIFFUSION_REPO=unsloth/Qwen-Image-2.1-GGUF DIFFUSION_QUANT=Q6_K_XL (6.7 GB;
# Q4_K_M 4.2 GB, Q5_K_M 5.4 GB, Q8_0 7.6 GB). Alternative:
# DIFFUSION_REPO=leejet/Qwen-Image-2.1-GGUF (Q4_0/Q6_K/Q8_0, underscore naming).
# Skip the base with DOWNLOAD_BASE=0.
# Turbo (8-step distilled, unsloth GGUF): installed by default as
# TURBO_QUANT=Q6_K_XL (6.7 GB; Q4_K_M 4.2 GB, Q8_0 7.6 GB). Skip it with
# DOWNLOAD_TURBO=0; point at another repo with TURBO_REPO.
# Set SKIP_MODELS=1 to only install/update sd-server (used by scripts/server/update.sh).
# Prompt processor (text encoder + mmproj, shared by base and Turbo):
# uncensored fine-tune by default, TE_REPO=HauhauCS/
# Qwen3VL-8B-Uncensored-HauhauCS-Aggressive TE_QUANT=Q4_K_M (5.0 GB, own
# mmproj-f16). Official encoder: TE_REPO=Qwen/Qwen3-VL-8B-Instruct-GGUF.
# Higher fidelity: TE_REPO=unsloth/Qwen3-VL-8B-Instruct-GGUF
# TE_QUANT=UD-Q5_K_XL (5.9 GB) — UD dynamic quants.

set -euo pipefail

INSTALL_DIR="/opt/sdcpp"
BIN_DIR="${INSTALL_DIR}/bin"
MODEL_DIR="${INSTALL_DIR}/models"
SRC_DIR="${INSTALL_DIR}/src"
CUDA_ARCH="${CUDA_ARCH:-120}"            # 5060 Ti = Blackwell sm_120
DIFFUSION_REPO="${DIFFUSION_REPO:-unsloth/Qwen-Image-2.1-GGUF}"
DIFFUSION_QUANT="${DIFFUSION_QUANT:-Q6_K_XL}"
TURBO_REPO="${TURBO_REPO:-unsloth/Qwen-Image-2.1-Turbo-GGUF}"
TURBO_QUANT="${TURBO_QUANT:-Q6_K_XL}"
TE_REPO="${TE_REPO:-HauhauCS/Qwen3VL-8B-Uncensored-HauhauCS-Aggressive}"
TE_QUANT="${TE_QUANT:-Q4_K_M}"
MMPROJ_REPO="${MMPROJ_REPO:-${TE_REPO}}"
DOWNLOAD_TURBO="${DOWNLOAD_TURBO:-1}"
DOWNLOAD_BASE="${DOWNLOAD_BASE:-1}"
SKIP_MODELS="${SKIP_MODELS:-0}"

# Pinned upstream release (supply chain): both the prebuilt download and the
# source build use this revision. SDCPP_RELEASE=latest (scripts/server/update.sh)
# picks the newest release tag; or bump deliberately, e.g.:
#   SDCPP_RELEASE=master-890-<sha> sudo -E ./scripts/server/install-qwen-image-sdcpp.sh
SDCPP_RELEASE="${SDCPP_RELEASE:-master-1187-5fdf590}"
# Optional sha256 the downloaded release zip must match (published per asset
# on the GitHub release page / API "digest" field).
SDCPP_SHA256="${SDCPP_SHA256:-}"

if [ "$(id -u)" -ne 0 ]; then
	echo "ERROR: this script must be run as root."
	echo "       Usage: sudo $(basename "$0")"
	exit 1
fi

echo "======================================================"
echo " Qwen-Image-2.1 via sd-server (stable-diffusion.cpp)"
echo "------------------------------------------------------"
echo " Installs to ${INSTALL_DIR} (binary + ~20 GB of models: official"
echo " 40-step base (${DIFFUSION_QUANT}) and official Turbo (${TURBO_QUANT})"
echo " DiT + shared TE/mmproj/VAE)."
echo " Resident set ≈ 13.3 GB (DiT + TE ${TE_QUANT} + mmproj + VAE) —"
echo " fully in 16 GB VRAM; skip either DiT with DOWNLOAD_BASE=0 /"
echo " DOWNLOAD_TURBO=0, or all downloads with SKIP_MODELS=1."
echo "======================================================"
echo

# ── 0. NVIDIA check + build/download deps ─────────────────────────────────────
if ! nvidia-smi &>/dev/null; then
	echo "ERROR: no NVIDIA driver (nvidia-smi)."
	exit 1
fi
GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)
echo "GPU: ${GPU_NAME}"
echo

for dep in curl git cmake unzip; do
	if ! command -v "$dep" &>/dev/null; then
		if command -v apt-get &>/dev/null; then
			echo "Installing missing dependency: $dep"
			apt-get update -qq && apt-get install -y -qq "$dep"
		else
			echo "ERROR: '$dep' is required."
			exit 1
		fi
	fi
done

# nvcc_version <path> prints e.g. "12.4"; ver_ge <a> <b> returns 0 when a >= b.
nvcc_version() { "$1" --version 2>/dev/null | sed -n 's/.*release \([0-9.]*\).*/\1/p' | head -n1; }
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

# scan_nvcc fills NVCC/NVCC_VER with the best nvcc >= 12.8 (sm_120 / Blackwell
# requires CUDA 12.8+) and PTX_NVCC/PTX_VER with the best older one, which can
# still produce an sm_89 SASS+PTX build that the Blackwell driver JITs.
# Deliberately skips pip-layout nvcc copies (e.g. the vllm venv) — CMake's
# toolkit detection cannot use them.
scan_nvcc() {
	local cands=() c v
	command -v nvcc >/dev/null 2>&1 && cands+=("$(command -v nvcc)")
	for c in /usr/local/cuda*/bin/nvcc; do
		[ -x "$c" ] && cands+=("$c")
	done
	NVCC=""; NVCC_VER=""; PTX_NVCC=""; PTX_VER=""
	for c in "${cands[@]}"; do
		v="$(nvcc_version "$c")"
		[ -z "$v" ] && continue
		if ver_ge "$v" 12.8; then
			if [ -z "$NVCC_VER" ] || ver_ge "$v" "$NVCC_VER"; then
				NVCC="$c"; NVCC_VER="$v"
			fi
		elif [ -z "$PTX_VER" ] || ver_ge "$v" "$PTX_VER"; then
			PTX_NVCC="$c"; PTX_VER="$v"
		fi
	done
}

mkdir -p "$BIN_DIR" "$MODEL_DIR"

# The browser UI is compiled INTO the binary (-DSD_SERVER_BUILD_FRONTEND=ON,
# needs Node >= 20 + pnpm >= 10 at build time). The plain-text fallback
# ("Stable Diffusion Server is running") is compiled in ONLY when the build
# lacked the UI, so searching the binary for that string is the ground truth
# for "UI embedded" — more reliable than marker files or generated headers.
# The marker exists only to remember that a prebuilt release asset ships a UI.
FRONTEND_MARKER="${BIN_DIR}/.from-release"
# Release the installed binary was built from; a different pin rebuilds.
RELEASE_MARKER="${BIN_DIR}/.release"
installed_release() { cat "${RELEASE_MARKER}" 2>/dev/null || true; }
binary_has_ui() {
	[ -f "$1" ] && ! grep -aqF 'Stable Diffusion Server is running' "$1"
}
# Replace the binary. A running sd-server holds its own executable (ETXTBSY,
# "Text file busy") — and that instance is supervised by the gateway, which
# reloads on the next request — so stop it and retry the copy.
install_new_binary() {
	local src="$1" dst="${BIN_DIR}/sd-server" i
	if cp -f "${src}" "${dst}" 2>/dev/null; then
		return 0
	fi
	echo "  sd-server is currently running (its executable is busy) — stopping it; the gateway reloads it on the next request."
	pkill -f "^${dst}( |$)" 2>/dev/null || true
	for i in $(seq 1 20); do
		if cp -f "${src}" "${dst}" 2>/dev/null; then
			return 0
		fi
		sleep 0.5
	done
	echo "ERROR: could not replace ${dst} — switch away from the image model (or restart the gateway) and re-run."
	return 1
}
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
ensure_frontend_toolchain() {
	command -v node >/dev/null 2>&1 || return 1
	[ "$(node --version | sed -n 's/^v\([0-9]*\).*/\1/p')" -ge 20 ] || return 1
	command -v pnpm >/dev/null 2>&1 && return 0
	# Prefer a real pnpm binary over corepack shims: CMake must find pnpm at
	# configure time, and a missing one only produces a soft warning plus a
	# UI-less binary.
	npm install -g pnpm@10 >/dev/null 2>&1 && command -v pnpm >/dev/null 2>&1 && return 0
	if command -v corepack >/dev/null 2>&1; then
		corepack enable >/dev/null 2>&1 && corepack prepare pnpm@10 --activate >/dev/null 2>&1 || true
	fi
	command -v pnpm >/dev/null 2>&1
}

# ── 1. Get sd-server: prebuilt CUDA release, else build from source ───────────
# "latest" resolves to the newest release tag, so it rebuilds only when
# upstream has published a newer one.
if [ "$SDCPP_RELEASE" = "latest" ]; then
	SDCPP_RELEASE="$(curl -fsSL https://api.github.com/repos/leejet/stable-diffusion.cpp/releases/latest \
		| grep -oE '"tag_name": *"[^"]+"' | cut -d'"' -f4)"
	[ -n "$SDCPP_RELEASE" ] || { echo "ERROR: cannot resolve the latest sd.cpp release."; exit 1; }
	echo "  Latest sd.cpp release: ${SDCPP_RELEASE}"
fi
if [ -x "${BIN_DIR}/sd-server" ] && binary_has_ui "${BIN_DIR}/sd-server" \
	&& [ "$(installed_release)" = "$SDCPP_RELEASE" ]; then
	echo "[1/3] sd-server ${SDCPP_RELEASE} already installed at ${BIN_DIR}/sd-server (web UI embedded) — skipping."
else
	if [ -x "${BIN_DIR}/sd-server" ] && binary_has_ui "${BIN_DIR}/sd-server"; then
		echo "[1/3] Upgrading sd-server $(installed_release || true) → ${SDCPP_RELEASE}..."
	elif [ -x "${BIN_DIR}/sd-server" ]; then
		echo "[1/3] Existing sd-server has no embedded web UI — rebuilding."
		rm -f "${FRONTEND_MARKER}"
	else
		echo "[1/3] Fetching sd-server..."
	fi
	RELEASE_API="https://api.github.com/repos/leejet/stable-diffusion.cpp/releases/tags/${SDCPP_RELEASE}"
	API_JSON=$(curl -sSf "$RELEASE_API")
	ASSET_URL=$(echo "$API_JSON" \
		| grep -oE '"browser_download_url": *"[^"]+"' \
		| cut -d'"' -f4 \
		| grep -i 'linux' | grep -i 'cuda' | head -n1 || true)

	if [ -n "$ASSET_URL" ]; then
		echo "  Downloading prebuilt CUDA release: $(basename "$ASSET_URL")"
		TMP_ZIP=$(mktemp --suffix=.zip)
		curl -fL --retry 3 -o "$TMP_ZIP" "$ASSET_URL"
		if [ -n "$SDCPP_SHA256" ]; then
			if ! echo "${SDCPP_SHA256}  ${TMP_ZIP}" | sha256sum -c --status -; then
				echo "ERROR: release zip sha256 mismatch (expected ${SDCPP_SHA256})."
				rm -f "$TMP_ZIP"
				exit 1
			fi
			echo "  sha256 verified."
		fi
		TMP_UNZIP=$(mktemp -d)
		unzip -q -o "$TMP_ZIP" -d "$TMP_UNZIP"
		NEW_BIN="$(find "$TMP_UNZIP" -name 'sd-server' -type f | head -n1)"
		[ -n "$NEW_BIN" ] || { echo "ERROR: sd-server not found in the release zip."; exit 1; }
		install_new_binary "$NEW_BIN" || exit 1
		rm -rf "$TMP_ZIP" "$TMP_UNZIP"
		if binary_has_ui "${BIN_DIR}/sd-server"; then
			touch "${FRONTEND_MARKER}"
		else
			echo "  WARN: prebuilt release asset lacks the web UI — / will show a placeholder."
		fi
	else
		echo "  No prebuilt Linux CUDA asset found — building from source (~5-10 min)."
		echo "  Linux assets in the release (for reference):"
		echo "$API_JSON" | grep -oE '"browser_download_url": *"[^"]+"' \
			| cut -d'"' -f4 | grep -i linux | head -n5 | sed 's/^/    /' || true
		if [ ! -d "$SRC_DIR/.git" ]; then
			git clone https://github.com/leejet/stable-diffusion.cpp "$SRC_DIR"
		fi
		# Build exactly the release tag (it embeds its commit, e.g.
		# master-1187-5fdf590).
		if ! git -C "$SRC_DIR" fetch --depth 1 origin "refs/tags/${SDCPP_RELEASE}" \
			|| ! git -C "$SRC_DIR" checkout --detach FETCH_HEAD; then
			echo "ERROR: cannot fetch release ${SDCPP_RELEASE} — check the tag exists."
			exit 1
		fi
		git -C "$SRC_DIR" submodule update --init --recursive

		# The embedded web UI needs Node >= 20 + pnpm >= 10; try to provision
		# them, but degrade gracefully (gateway + Open WebUI work without it).
		if ! ensure_frontend_toolchain && command -v apt-get >/dev/null 2>&1; then
			echo "  Node.js >= 20 not found — installing Node 22 from NodeSource (needed for the embedded web UI)..."
			curl -fsSL https://deb.nodesource.com/setup_22.x | bash - || true
			apt-get install -y nodejs || true
		fi
		HAS_FRONTEND=no
		if ensure_frontend_toolchain; then
			HAS_FRONTEND=yes
			echo "  Web UI toolchain ready: Node $(node --version), pnpm $(pnpm --version)."
		else
			echo "  WARN: Node.js >= 20 / pnpm unavailable — building WITHOUT the embedded web UI."
			echo "        sd-server will still serve images (gateway API + Open WebUI), but its own"
			echo "        browser page stays a plain-text placeholder. Install nodejs 20+ and"
			echo "        pnpm 10+, then re-run to embed the UI."
		fi

		# sm_120 (Blackwell, e.g. RTX 5060 Ti) needs nvcc >= 12.8; distro
		# toolchains are often older (Ubuntu 26.04 ships 12.0). Use the best
		# available, bootstrap CUDA 13 from NVIDIA's apt repo if needed, and
		# fall back to an sm_89 SASS+PTX build (the driver JITs it).
		scan_nvcc

		if [ -z "$NVCC" ] && command -v apt-get >/dev/null 2>&1; then
			# shellcheck disable=SC1091
			. /etc/os-release
			if [ "${ID:-}" = "ubuntu" ] && [ -n "${VERSION_ID:-}" ]; then
				DISTRO="${ID}${VERSION_ID//./}"   # e.g. ubuntu2604
				echo "  No nvcc >= 12.8 found (required for sm_120) — installing CUDA 13 toolkit bits from NVIDIA's ${DISTRO} repo..."
				KEYRING_URL="https://developer.download.nvidia.com/compute/cuda/repos/${DISTRO}/x86_64/cuda-keyring_1.1-1_all.deb"
				if curl -fsSL -o /tmp/cuda-keyring.deb "$KEYRING_URL" \
					&& dpkg -i /tmp/cuda-keyring.deb \
					&& apt-get update -qq; then
					apt-get install -y cuda-nvcc-13-0 cuda-cudart-dev-13-0 libcublas-dev-13-0 || true
				else
					echo "  WARN: NVIDIA CUDA repo unreachable for ${DISTRO} — falling back."
				fi
				scan_nvcc
			fi
		fi

		CMAKE_ARGS=(-DSD_CUDA=ON -DSD_CUBLAS=ON -DGGML_CUDA=ON)
		if [ -n "$NVCC" ]; then
			echo "  Using nvcc ${NVCC_VER} (${NVCC}) — native sm_${CUDA_ARCH} build."
			CMAKE_ARGS+=(-DCMAKE_CUDA_COMPILER="${NVCC}" -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCH}")
			export PATH="$(dirname "${NVCC}"):$PATH"
		elif [ -n "$PTX_NVCC" ]; then
			echo "  WARN: best nvcc is ${PTX_VER} (< 12.8) — building sm_89 SASS+PTX instead of native sm_${CUDA_ARCH}."
			echo "        The Blackwell driver JIT-compiles the PTX on first run (works, slightly slower start)."
			echo "        For a native build, install CUDA >= 12.8 (NVIDIA repo: cuda-nvcc-13-0) and re-run."
			CMAKE_ARGS+=(-DCMAKE_CUDA_COMPILER="${PTX_NVCC}" -DCMAKE_CUDA_ARCHITECTURES="89")
			export PATH="$(dirname "${PTX_NVCC}"):$PATH"
		else
			echo "ERROR: no nvcc found on the system. Install CUDA toolkit >= 12.8 and re-run."
			exit 1
		fi

		# SD_CUDA / SD_CUBLAS cover old and new build option names; extras are
		# harmless unused cache entries on whichever naming applies. Wipe any
		# stale build dir first — a failed configure (e.g. unsupported arch)
		# poisons the CMake cache and would fail again even with a fixed
		# toolchain.
		rm -rf "${SRC_DIR}/build"
		if [ "$HAS_FRONTEND" = yes ]; then
			CMAKE_ARGS+=(-DSD_SERVER_BUILD_FRONTEND=ON)
		fi
		cmake -B "${SRC_DIR}/build" -S "$SRC_DIR" "${CMAKE_ARGS[@]}" \
			-DCMAKE_BUILD_TYPE=Release
		cmake --build "${SRC_DIR}/build" --config Release -j"$(nproc)"
		# NB: `find -exec cp` would silently swallow a failed cp (e.g. ETXTBSY
		# when the old binary is running) — capture the path and copy loudly.
		NEW_BIN="$(find "${SRC_DIR}/build" -name 'sd-server' -type f | head -n1)"
		[ -n "$NEW_BIN" ] || { echo "ERROR: built sd-server binary not found."; exit 1; }
		install_new_binary "$NEW_BIN" || exit 1
		# Ground truth: the placeholder fallback string must NOT be in the
		# binary. CMake only WARNS ("pnpm not found; frontend build disabled")
		# and happily produces a UI-less binary otherwise.
		if binary_has_ui "${BIN_DIR}/sd-server"; then
			touch "${FRONTEND_MARKER}"
			echo "  Embedded web UI verified in the binary."
		else
			rm -f "${FRONTEND_MARKER}"
			echo "  WARN: built binary has NO embedded web UI — / will show a plain placeholder."
			if [ "$HAS_FRONTEND" != yes ]; then
				echo "        Reason: Node.js >= 20 / pnpm unavailable during the build."
			elif [ ! -f "${SRC_DIR}/examples/server/frontend/dist/gen_index_html.h" ]; then
				echo "        Reason: frontend build produced no dist/gen_index_html.h —"
				echo "                check the cmake output above for 'pnpm not found'."
			else
				echo "        Reason: header was generated but HAVE_INDEX_HTML did not reach the"
				echo "                compile — search the cmake output above for 'HAVE_INDEX_HTML'."
			fi
		fi
	fi
	[ -x "${BIN_DIR}/sd-server" ] || { echo "ERROR: sd-server binary not found after install."; exit 1; }
	echo "${SDCPP_RELEASE}" > "${RELEASE_MARKER}"
	echo "  Installed: ${BIN_DIR}/sd-server"
fi
echo

# ── 2. Download models ────────────────────────────────────────────────────────
# Downloads land in <file>.part and are renamed only when complete: an
# interrupted run is resumed by curl -C - next time instead of leaving a
# truncated model under its final name. -f fails loudly on a wrong filename.
fetch_model() {
	local url="$1" out="$2" optional="${3:-no}"
	if [ -s "$out" ]; then
		echo "  exists: $(basename "$out")"
		return 0
	fi
	echo "  $(basename "$out") ..."
	if curl -fL --retry 3 -C - -o "${out}.part" "$url"; then
		mv -f "${out}.part" "$out"
	else
		if [ "$optional" = "yes" ]; then
			echo "  WARN: optional download failed — ${url} (check the repo for the exact filename)"
			return 0
		fi
		echo "ERROR: download failed — verify the filename at:"
		echo "  ${url%\/*}"
		exit 1
	fi
}

# hf_resolve <repo> <grep -E pattern> <fallback> [exclude] prints the exact
# filename of the first file in the repo listing matching the pattern (and not
# matching the optional case-insensitive exclude regex), so renames on
# HuggingFace don't 404 the install. Falls back to the last verified name
# when the API is unreachable or nothing matches.
hf_resolve() {
	local repo="$1" pattern="$2" fallback="$3" exclude="${4:-}" resolved=""
	resolved="$(curl -fsSL "https://huggingface.co/api/models/${repo}" 2>/dev/null \
		| grep -oE '"rfilename": *"[^"]+"' \
		| cut -d'"' -f4 \
		| grep -E "${pattern}" \
		| if [ -n "$exclude" ]; then grep -Eiv "${exclude}"; else cat; fi \
		| head -n1 || true)"
	echo "${resolved:-${fallback}}"
}

if [ "${SKIP_MODELS}" = "1" ]; then
	echo "[2/3] Skipping model downloads (SKIP_MODELS=1)."
	echo
else
	echo "[2/3] Downloading models to ${MODEL_DIR} (resumable)..."

	DIFFUSION_NAME=""
	if [ "${DOWNLOAD_BASE}" = "1" ]; then
		DIFFUSION_NAME="$(hf_resolve "${DIFFUSION_REPO}" \
			'qwen[-_]image[-_]2\.1-[^"]*'"${DIFFUSION_QUANT}"'\.gguf' \
			"qwen-image-2.1-${DIFFUSION_QUANT}.gguf" \
			'turbo')"
		fetch_model \
			"https://huggingface.co/${DIFFUSION_REPO}/resolve/main/${DIFFUSION_NAME}" \
			"${MODEL_DIR}/${DIFFUSION_NAME}"
	fi

	# Optional: INT8 convrot safetensors — near-lossless quality, executed
	# natively by sd.cpp but not faster than GGUF at 1024² (upstream PR #1857
	# benchmark). Off by default (6.8 GB disk);
	# enable with DOWNLOAD_INT8=1 and point the gateway config's
	# --diffusion-model at qwen_image_2.1_int8_convrot.safetensors.
	if [ "${DOWNLOAD_INT8:-0}" = "1" ]; then
		fetch_model \
			"https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/diffusion_models/qwen_image_2.1_int8_convrot.safetensors" \
			"${MODEL_DIR}/qwen_image_2.1_int8_convrot.safetensors"
	fi

	# Turbo: 8-step distilled DiT (cfg 1.0, custom sigmas); reuses the text
	# encoder, mmproj and VAE below.
	TURBO_NAME=""
	if [ "${DOWNLOAD_TURBO}" = "1" ]; then
		TURBO_NAME="$(hf_resolve "${TURBO_REPO}" \
			'qwen-image-2\.1-turbo-'"${TURBO_QUANT}"'\.gguf' \
			"qwen-image-2.1-turbo-${TURBO_QUANT}.gguf")"
		fetch_model \
			"https://huggingface.co/${TURBO_REPO}/resolve/main/${TURBO_NAME}" \
			"${MODEL_DIR}/${TURBO_NAME}"
	fi

	# Flag diffusion files left over from a previous repo/quant (e.g. after
	# switching repos or quant tiers) so the user can reclaim the disk.
	for f in "${MODEL_DIR}"/qwen*image*2.1-*.gguf; do
		[ -e "$f" ] || continue
		[ -n "${DIFFUSION_NAME}" ] && [ "$(basename "$f")" = "${DIFFUSION_NAME}" ] && continue
		[ -n "${TURBO_NAME}" ] && [ "$(basename "$f")" = "${TURBO_NAME}" ] && continue
		echo "  NOTE: $(basename "$f") is no longer referenced by the config — delete it to reclaim disk."
	done

	# ^-anchored so a repo's mmproj-<quant> file (official Q8_0, unsloth UD-*)
	# can never match the TE pattern.
	TE_NAME="$(hf_resolve "${TE_REPO}" \
		'^[Qq]wen[^"]*'"${TE_QUANT}"'\.gguf$' \
		"Qwen3VL-8B-Instruct-${TE_QUANT}.gguf")"
	fetch_model \
		"https://huggingface.co/${TE_REPO}/resolve/main/${TE_NAME}" \
		"${MODEL_DIR}/${TE_NAME}"

	MMPROJ_NAME="$(hf_resolve "${MMPROJ_REPO}" \
		'mmproj[^"]*-[Ff]16\.gguf$' \
		'mmproj-Qwen3VL-8B-Instruct-F16.gguf')"
	fetch_model \
		"https://huggingface.co/${MMPROJ_REPO}/resolve/main/${MMPROJ_NAME}" \
		"${MODEL_DIR}/${MMPROJ_NAME}"

	VAE_NAME="$(hf_resolve 'Comfy-Org/Qwen-Image-2.1' \
		'vae/qwen_image_2\.1_vae_bf16\.safetensors' \
		'vae/qwen_image_2.1_vae_bf16.safetensors')"
	fetch_model \
		"https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/${VAE_NAME}" \
		"${MODEL_DIR}/$(basename "${VAE_NAME}")"
	echo
fi

# ── 3. Done — print the gateway config snippet ────────────────────────────────
echo "[3/3] Done. Disk usage:"
du -sh "$MODEL_DIR" "$BIN_DIR"
df -h "$INSTALL_DIR" | tail -1
if [ "${SKIP_MODELS}" != "1" ]; then
	echo
	echo "Add these models to the gateway config (see config/gem12gpu.yaml):"
	print_entry() {
		local name="$1" file="$2"; shift 2
		echo "  ${name}:"
		echo "    kind: web"
		echo "    image_chat: true"
		echo "    command: |"
		echo "      ${BIN_DIR}/sd-server"
		echo "      --diffusion-model ${MODEL_DIR}/${file}"
		echo "      --llm ${MODEL_DIR}/${TE_NAME}"
		echo "      --llm_vision ${MODEL_DIR}/${MMPROJ_NAME}"
		echo "      --vae ${MODEL_DIR}/$(basename "${VAE_NAME}")"
		echo "      --fa --sage-attn --model-args qwen_image_2_1_prefix_cache_type=f16"
		echo "      --cfg-scale 1.0 --sampling-method euler"
		for line in "$@"; do echo "      ${line}"; done
		echo "      --listen-ip 127.0.0.1 --listen-port 1235"
		echo "    host: 127.0.0.1:1235"
		echo "    health_endpoint: /"
		echo "    ready_timeout: 30m"
	}
	FIRST_MODEL=""
	if [ -n "${TURBO_NAME}" ]; then
		print_entry qwen-image-2.1-turbo "${TURBO_NAME}" \
			"--sigmas 1.0,0.978453,0.95418,0.926626,0.89508,0.845148,0.704534,0.414568,0.0" \
			"--steps 8 --width 1024 --height 1024"
		FIRST_MODEL="qwen-image-2.1-turbo"
	fi
	if [ -n "${DIFFUSION_NAME}" ]; then
		print_entry qwen-image-2.1 "${DIFFUSION_NAME}" "--steps 40 --width 1024 --height 1024"
		FIRST_MODEL="${FIRST_MODEL:-qwen-image-2.1}"
	fi
	echo
	echo "Then restart the gateway and open:"
	echo "  Web UI: http://<gateway-host>:1234/  → click '${FIRST_MODEL}'"
	echo "  API:    POST /v1/images/generations  {\"model\": \"${FIRST_MODEL}\", \"prompt\": \"...\"}"
	echo
	echo "Editing is on: --llm_vision loads the mmproj. Steps, cfg and sampler come"
	echo "from the command line (the OpenAI endpoints only take prompt/size/n). sd.cpp"
	echo "auto-fit moves the text encoder to RAM when a larger quant or 2048 px needs VRAM."
fi
