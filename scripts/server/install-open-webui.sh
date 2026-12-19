#!/usr/bin/env bash
# Usage: sudo ./scripts/server/install-open-webui.sh
#
# Installs Open WebUI — a self-hosted ChatGPT-style front-end (chat history,
# accounts, streaming) — as its own systemd service on port 8080.
#
# Open WebUI is NOT managed by llm-gateway: it runs always-on, independent of
# model switching. It merely talks to the gateway's OpenAI-compatible API:
#   - chat models      → http://127.0.0.1:1234/v1  (llama-server models,
#                        loaded/killed on demand by the gateway)
#   - image generation → http://127.0.0.1:1234/v1/images/generations
#   - image editing    → http://127.0.0.1:1234/v1/images/edits (multipart)
#                        both with an sd-server model (default
#                        qwen-image-2.1-turbo, 8 steps)
# sd-server's own UI stays available for graph-style control:
#   http://<host>:1234/app/qwen-image-2.1-turbo
#
# Port override: OPEN_WEBUI_PORT=8081 sudo -E ./scripts/server/install-open-webui.sh
# Chat model:    DEFAULT_MODEL=qwen-4-35b-a3b (preselected in new chats)
# Image model:   IMAGE_MODEL=qwen-image-2.1-turbo (generation), IMAGE_EDIT_MODEL=...
# Open WebUI stores these as persistent settings: the env values seed the
# first start only; change later via Admin Settings → Images.
# Upgrade:      re-run the script (upgrades the package in place and restarts
#               the service); OPEN_WEBUI_VERSION=latest (scripts/server/update.sh)
#               installs the newest PyPI release.

set -euo pipefail

VENV_DIR="/opt/open-webui"
PYVER="3.11"
GATEWAY_API="${GATEWAY_API:-http://127.0.0.1:1234/v1}"
DEFAULT_MODEL="${DEFAULT_MODEL:-qwen-4-35b-a3b}"
IMAGE_MODEL="${IMAGE_MODEL:-qwen-image-2.1-turbo}"
IMAGE_EDIT_MODEL="${IMAGE_EDIT_MODEL:-${IMAGE_MODEL}}"
PORT="${OPEN_WEBUI_PORT:-8080}"
SERVICE_FILE="/etc/systemd/system/open-webui.service"

if [ "$(id -u)" -ne 0 ]; then
	echo "ERROR: this script must be run as root."
	echo "       Usage: sudo $(basename "$0")"
	exit 1
fi

# Run the service as the user who invoked sudo (same convention as the
# llm-gateway installer) so caches live in the right home directory.
RUN_USER="${SUDO_USER:-$(id -nu 1000)}"
RUN_HOME="$(getent passwd "$RUN_USER" | cut -d: -f6)"
if [ -z "$RUN_HOME" ]; then
	echo "ERROR: cannot resolve home directory for user ${RUN_USER}."
	exit 1
fi

echo "======================================================"
echo " Open WebUI — ChatGPT-style UI on top of llm-gateway"
echo "------------------------------------------------------"
echo " venv:   ${VENV_DIR}/venv (uv-managed Python ${PYVER})"
echo " data:   ${VENV_DIR}/data (persists chats/accounts)"
echo " API:    ${GATEWAY_API}  (models via llm-gateway, default ${DEFAULT_MODEL})"
echo " images: ${IMAGE_MODEL} (edit: ${IMAGE_EDIT_MODEL}) via the same gateway"
echo " UI:     http://<host>:${PORT}"
echo "======================================================"
echo

# ── uv (pinned, checksum-verified — never curl|sh as root) ───────────────────
UV_VERSION="0.13.12"
UV_SHA256="0bc2e0afabc7791518b20545e54bc5dec8c401b4063ce4b5060133a73210f8ee" # uv-x86_64-unknown-linux-gnu.tar.gz
install_uv() {
	if command -v uv &>/dev/null; then
		echo "uv found: $(uv --version)"
		return 0
	fi
	echo "Installing pinned uv ${UV_VERSION}..."
	local tmp
	tmp="$(mktemp -d)"
	if ! curl -fsSL --retry 3 -o "${tmp}/uv.tar.gz" \
		"https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz" \
		|| ! echo "${UV_SHA256}  ${tmp}/uv.tar.gz" | sha256sum -c --status -; then
		echo "ERROR: uv download or checksum failed."
		rm -rf "$tmp"
		exit 1
	fi
	tar -xzf "${tmp}/uv.tar.gz" -C "$tmp"
	install -m 0755 "${tmp}/uv-x86_64-unknown-linux-gnu/uv" "${tmp}/uv-x86_64-unknown-linux-gnu/uvx" /usr/local/bin
	rm -rf "$tmp"
}

# ── 1. uv ─────────────────────────────────────────────────────────────────────
install_uv

# ── 2. venv + package ─────────────────────────────────────────────────────────
# Pinned open-webui version (supply chain): upgrades are a deliberate bump,
# or "latest" for the newest PyPI release.
OPEN_WEBUI_VERSION="${OPEN_WEBUI_VERSION:-0.13.5}"
echo "[2/4] Installing open-webui ${OPEN_WEBUI_VERSION} into ${VENV_DIR}/venv (CPU torch, ~2 GB)..."
mkdir -p "${VENV_DIR}/venv" "${VENV_DIR}/data" "${VENV_DIR}/python"
# Keep the uv-managed interpreter INSIDE ${VENV_DIR}: uv otherwise installs it
# under the invoking user's home (root, when run via sudo), and the service
# runs as a normal user who cannot traverse /root — the venv's interpreter
# symlink then breaks and systemd reports an opaque 203/EXEC loop.
export UV_PYTHON_INSTALL_DIR="${VENV_DIR}/python"
if ! uv python list 2>/dev/null | grep -q "$PYVER"; then
	uv python install "$PYVER"
fi

# Repair path: an older run may have linked the venv into a home directory.
VENV_PY="${VENV_DIR}/venv/bin/python3"
if [ -L "$VENV_PY" ]; then
	case "$(readlink -f "$VENV_PY")" in
		"${VENV_DIR}"/*) ;;
		*)
			echo "  Existing venv links outside ${VENV_DIR} ($(readlink -f "$VENV_PY")) — recreating it."
			rm -rf "${VENV_DIR:?}/venv"
			;;
	esac
fi

if [ ! -e "${VENV_DIR}/venv/bin/activate" ]; then
	uv venv "${VENV_DIR}/venv" --python "$PYVER"
fi
source "${VENV_DIR}/venv/bin/activate"
# CPU torch is enough: the GPU work happens in the gateway's backends, and
# Open WebUI only uses torch for local RAG embeddings.
if [ "$OPEN_WEBUI_VERSION" = "latest" ]; then
	uv pip install --upgrade open-webui --torch-backend=cpu
else
	uv pip install "open-webui==${OPEN_WEBUI_VERSION}" --torch-backend=cpu
fi

[ -x "${VENV_DIR}/venv/bin/open-webui" ] || { echo "ERROR: open-webui not found in venv."; exit 1; }
chown -R "$RUN_USER" "$VENV_DIR"

# Prove the service user can actually run it — catches inaccessible
# interpreters here instead of as an opaque systemd 203/EXEC restart loop.
OWUI_VER="$(sudo -u "$RUN_USER" "${VENV_DIR}/venv/bin/open-webui" --help 2>&1)" || {
	echo "$OWUI_VER"
	echo "ERROR: ${RUN_USER} cannot execute ${VENV_DIR}/venv/bin/open-webui — check interpreter links and permissions."
	exit 1
}
echo "  Verified: ${RUN_USER} can run the venv's open-webui."

# ── 3. systemd service ────────────────────────────────────────────────────────
echo "[3/4] Installing systemd service (runs as ${RUN_USER})..."

# Secrets go into a 0600 EnvironmentFile, never into the unit file itself:
# unit files are world-readable, and WEBUI_SECRET_KEY signs Open WebUI's
# session tokens — any local user reading it could forge admin sessions.
# Values persist across upgrades; only the gateway API keys are refreshed
# (they track auth_token in /etc/llm-gateway/config.yaml).
ENV_FILE="${VENV_DIR}/data/gateway.env"
gateway_auth_token() {
	local cfg="/etc/llm-gateway/config.yaml"
	[ -r "$cfg" ] || return 0
	awk '/^auth_token:/ {sub(/^auth_token:[[:space:]]*/, ""); gsub(/^"|"$/, ""); print; exit}' "$cfg"
}
GATEWAY_TOKEN="$(gateway_auth_token)"
[ -n "$GATEWAY_TOKEN" ] || GATEWAY_TOKEN="sk-llm-gateway"

OLD_SECRET=""
if [ -r "$ENV_FILE" ]; then
	OLD_SECRET="$(sed -n 's/^WEBUI_SECRET_KEY=//p' "$ENV_FILE" | head -n1)"
fi
if [ -z "$OLD_SECRET" ] && [ -r "$SERVICE_FILE" ]; then
	# Migration from older unit files that kept WEBUI_SECRET_KEY inline.
	OLD_SECRET="$(sed -n 's/^Environment=WEBUI_SECRET_KEY=//p' "$SERVICE_FILE" | head -n1)"
fi
if [ -z "$OLD_SECRET" ] && [ -s "${VENV_DIR}/data/.webui_secret_key" ]; then
	# Migration from the pre-EnvironmentFile layout.
	OLD_SECRET="$(cat "${VENV_DIR}/data/.webui_secret_key")"
fi
if [ -z "$OLD_SECRET" ]; then
	OLD_SECRET="$(head -c 48 /dev/urandom | base64 | tr -d '\n')"
fi
umask 077
cat > "$ENV_FILE" <<EOF
WEBUI_SECRET_KEY=${OLD_SECRET}
OPENAI_API_KEY=${GATEWAY_TOKEN}
IMAGES_OPENAI_API_KEY=${GATEWAY_TOKEN}
IMAGES_EDIT_OPENAI_API_KEY=${GATEWAY_TOKEN}
EOF
umask 022
chmod 600 "$ENV_FILE"
chown "$RUN_USER" "$ENV_FILE"

# Wait indefinitely for local models: the gateway may spend minutes loading
# weights before the first token arrives. AIOHTTP_CLIENT_TIMEOUT=0 disables
# the total request timeout (and future Open WebUI versions default it to
# 300s), the stream idle cap is disabled so a slow-loading model can't kill
# a pending stream, and the model-list probe gets a generous minute.
HTTP_TIMEOUT_ENV=$(cat <<'EOF'
Environment=AIOHTTP_CLIENT_TIMEOUT=0
Environment=AIOHTTP_CLIENT_STREAM_IDLE_TIMEOUT=0
Environment=AIOHTTP_CLIENT_TIMEOUT_MODEL_LIST=60
EOF
)

cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Open WebUI — ChatGPT-style front-end for llm-gateway
# Pure ordering: start after the gateway when it exists; Open WebUI works
# (and retries per request) even without it.
After=network-online.target llm-gateway.service
Wants=network-online.target

[Service]
Type=simple
User=${RUN_USER}
# Secrets (WEBUI_SECRET_KEY, API keys) live in the 0600 file below — not in
# this world-readable unit.
EnvironmentFile=${VENV_DIR}/data/gateway.env
Environment=DATA_DIR=${VENV_DIR}/data
Environment=HF_HOME=${RUN_HOME}/.cache/huggingface
Environment=OPENAI_API_BASE_URL=${GATEWAY_API}
Environment=ENABLE_OLLAMA_API=false
Environment=DEFAULT_MODELS=${DEFAULT_MODEL}
Environment=ENABLE_IMAGE_GENERATION=true
Environment=IMAGE_GENERATION_ENGINE=openai
Environment=IMAGES_OPENAI_API_BASE_URL=${GATEWAY_API}
Environment=IMAGE_GENERATION_MODEL=${IMAGE_MODEL}
Environment=IMAGE_SIZE=1024x1024
Environment=ENABLE_IMAGE_EDIT=true
Environment=IMAGE_EDIT_ENGINE=openai
Environment=IMAGES_EDIT_OPENAI_API_BASE_URL=${GATEWAY_API}
Environment=IMAGE_EDIT_MODEL=${IMAGE_EDIT_MODEL}
${HTTP_TIMEOUT_ENV}
# The gateway API key is the gateway's auth_token; re-run this installer
# (or edit ${ENV_FILE}) after changing auth_token.
ExecStart=${VENV_DIR}/venv/bin/open-webui serve --host 0.0.0.0 --port ${PORT}
# Hardening: chat data lives in ${VENV_DIR}/data and caches in the home
# directory — both stay writable under ProtectSystem=full.
NoNewPrivileges=yes
ProtectSystem=full
PrivateTmp=yes
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable open-webui.service
# restart, not start: a re-run must replace the old version that is running.
systemctl restart open-webui.service

# ── 4. Done ───────────────────────────────────────────────────────────────────
echo "[4/4] Service status:"
systemctl --no-pager --lines=3 status open-webui.service || true
echo
echo "Done!"
echo
echo " Open the UI at:  http://<host>:${PORT}"
echo " The first account you create becomes the admin."
echo
echo " Chat:    model picker lists every gateway model (qwen-4-35b-a3b,"
echo "          ...); the gateway loads/switches them on demand."
echo " Images:  in a chat, the image button (or /image <prompt>) generates via"
echo "          ${IMAGE_MODEL}; uploading an image and asking for a change edits it"
echo "          via ${IMAGE_EDIT_MODEL}. Pick any other sd-server model in Admin"
echo "          Settings → Images; resolution is there"
echo "          too (multiples of 32, default 1024x1024)."
echo " Picker:  the gateway also lists its image models (image_chat) — pick one in"
echo "          the model picker, describe the image, get the image back. Keep"
echo "          those chats separate from text chats (the image is inline)."
echo " Note:    these are first-start defaults — Open WebUI keeps its settings in"
echo "          its database, so an existing install keeps its stored values."
echo
echo " Manage:  systemctl {status|restart|stop} open-webui"
echo " Logs:    journalctl -u open-webui -f"
echo " Upgrade: sudo $(basename "$0")   (re-run)"
echo " Remove:  sudo systemctl disable --now open-webui &&"
echo "          sudo rm -f ${SERVICE_FILE} && sudo rm -rf ${VENV_DIR} && sudo systemctl daemon-reload"

# Common gotcha: ufw active but the UI port closed — the browser just times
# out while the service is perfectly healthy on the host.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
	if ! ufw status 2>/dev/null | grep -qE "^${PORT}/tcp +ALLOW"; then
		echo
		echo " NOTE: ufw is active but port ${PORT} is not open — the UI will time out from other"
		echo "       machines until you run:  sudo ufw allow ${PORT}/tcp"
	fi
fi
