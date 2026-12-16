#!/usr/bin/env bash
# start.sh — start the Bishon V2 container on an installed host.
#
# Usage:
#   bash start.sh --host-dir <dir> [--network bridge|host]
#
# Reads the installed image tag from $HOST_DIR/.image-tag (written by install).
# Restarts cleanly if a same-name container already exists.
#
# 数据面：整个 <host-dir> 挂到容器 /data（BISHON_HOME），只读代码在镜像里。
# 配置面：--env-file <host-dir>/.env，进程环境优先于 .env 文件（C2 契约）。

set -euo pipefail

HOST_DIR=""
NETWORK=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --host-dir) HOST_DIR="$2"; shift 2 ;;
        --network)  NETWORK="$2"; shift 2 ;;
        -h|--help)
            cat <<EOF
start.sh — Start the Bishon V2 container.

Reads .image-tag / .accelerator from <host-dir>, runs the container with
-v <host-dir>:/data + --env-file <host-dir>/.env + GPU flags, then polls
/healthz up to 180s (cold-start budget for model loading).

USAGE
  bash $0 --host-dir <dir> [--network bridge|host]

FLAGS
  --host-dir <dir>   Directory created by install.sh. Must contain
                     .image-tag, .accelerator (optional, defaults to cuda),
                     and .env. Sub-dirs BISHON_DB/ logs/ models/ become the
                     container's /data/{BISHON_DB,logs,models}.
  --network <mode>   Docker network mode (default: bridge).
                     - bridge: port mapping via -p 8777:8777 (isolated).
                     - host:   share host network stack; no port mapping.
                       Useful when LLM/Embedding services run on the host
                       (e.g. Ollama on Windows via WSL2) and the container
                       needs to reach them via localhost.

EXAMPLES
  bash $0 --host-dir /var/lib/bishon
  bash $0 --host-dir /var/lib/bishon --network host
EOF
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 1 ;;
    esac
done

[ -n "$HOST_DIR" ] || { echo "usage: $0 --host-dir <dir>" >&2; exit 1; }

export BISHON_LOG_TAG=start
# shellcheck source=../common/utils.sh
source "$(dirname "$0")/../common/utils.sh"

log() { bishon_log "$@"; }
die() { bishon_die "$@"; }

HOST_DIR="$(readlink -f "$HOST_DIR")"
[ -f "$HOST_DIR/.image-tag" ] || die "$HOST_DIR/.image-tag missing. Run install.sh first."

IMAGE="$(cat "$HOST_DIR/.image-tag")"
ACC="$(cat "$HOST_DIR/.accelerator" 2>/dev/null || echo cuda)"
# Network mode: CLI --network overrides .network file, default is bridge.
NETWORK="${NETWORK:-$(cat "$HOST_DIR/.network" 2>/dev/null | tr -d '[:space:]' || echo bridge)}"

command -v docker >/dev/null || die "docker not found on PATH"
command -v curl >/dev/null   || die "curl not found on PATH"

[ -f "$HOST_DIR/.env" ] || die "$HOST_DIR/.env missing. Run install.sh first."

# 模型卷是必需的：OCR / Rerank 权重不在镜像里（1.3GB，且换模型不该重建镜像）。
if [ -z "$(ls -A "$HOST_DIR/models" 2>/dev/null)" ]; then
    die "$HOST_DIR/models is empty. Extract models first: tar -xzf bishon-models-<ver>.tar.gz -C $HOST_DIR"
fi

# --- 1. Remove any same-name container ---------------------------------------
if docker ps -a --format '{{.Names}}' | grep -qx bishon; then
    log "removing existing container 'bishon'"
    docker rm -f bishon >/dev/null
fi

# --- 2. Compose run flags ----------------------------------------------------
GPU_FLAGS=()
case "$ACC" in
    cuda)
        # Fail fast if the nvidia container runtime isn't registered. Running
        # `docker run --gpus all` without it produces a confusing daemon error
        # that surfaces only after the 180s health-check timeout below.
        if ! docker info 2>/dev/null | grep -qE 'Runtimes:.*nvidia|Default Runtime: nvidia'; then
            cat >&2 <<EOF
[start] FATAL: NVIDIA Container Toolkit not registered with Docker.
       Install it first:
         sudo apt install -y nvidia-container-toolkit
         sudo nvidia-ctk runtime configure --runtime=docker
         sudo systemctl restart docker
       Verify with: docker info | grep -i runtime
EOF
            exit 1
        fi
        GPU_FLAGS=(--gpus all)
        ;;
    *)
        die "unknown accelerator '$ACC' in $HOST_DIR/.accelerator"
        ;;
esac

# --- 3. Run ------------------------------------------------------------------
# WSL2 only: bind-mount the WSL GPU driver dir. nvidia-container-runtime
# cherry-picks which libs to mount and historically missed libnvdxgdmal.so.1
# (the DXG DMA helper). Without it, libcuda.so.1's proxy returns
# "Error 500: named symbol not found" on the first cuInit() call — even
# though nvidia-smi works. See docs/wsl-docker-gpu-pitfall.md.
WSL_DRIVER_FLAG=()
if grep -qi microsoft /proc/version 2>/dev/null && [ -d /usr/lib/wsl/drivers ]; then
    WSL_DRIVER_FLAG=(-v /usr/lib/wsl:/usr/lib/wsl:ro)
    log "WSL2 GPU driver mount: /usr/lib/wsl → /usr/lib/wsl (ro)"
fi

log "starting container 'bishon' (image=$IMAGE, acc=$ACC, network=$NETWORK)"

# --network host: no port mapping, container shares host network stack.
# --network bridge (default): map port 8777.
NET_FLAGS=()
case "$NETWORK" in
    bridge) NET_FLAGS=(-p 8777:8777) ;;
    host)   NET_FLAGS=(--network host) ;;
    *)      die "unknown network mode '$NETWORK' (use bridge or host)" ;;
esac

docker run -d \
    --name bishon \
    "${GPU_FLAGS[@]}" \
    "${NET_FLAGS[@]}" \
    --env-file "$HOST_DIR/.env" \
    -e BISHON_HOME=/data \
    -e MODELS_DIR=/data/models \
    -e BISHON_LOG_SINKS="${BISHON_LOG_SINKS:-stdout}" \
    -v "$HOST_DIR:/data" \
    "${WSL_DRIVER_FLAG[@]}" \
    --restart unless-stopped \
    "$IMAGE" \
    >/dev/null
log "container started"

# --- 4. Health check ---------------------------------------------------------
# Cold start is heavy: torch/paddle/transformers/faiss first imports ~20-40s,
# then init_cfg() loads Rerank + PaddleOCR models ~30-60s. Poll 180s before
# declaring failure. /healthz 只证明进程活着，不碰模型与 GPU。
log "waiting for /healthz (up to 180s) ..."
for i in $(seq 1 90); do
    if curl -fsS http://localhost:8777/healthz >/dev/null 2>&1; then
        log "Bishon is up (after $((i*2))s)"
        # 前端产物在镜像里，宿主上看不到文件，只能在容器内校验。
        if ! docker exec bishon test -f \
            /opt/bishon/app/bishon_kernel/bishon_server/dist/bishon/index.html; then
            die "镜像内缺前端产物 dist/bishon/index.html。/bishon/ 会 404 —— 检查 Dockerfile.app 的 frontend 阶段。"
        fi
        http_code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8777/bishon/ || true)"
        if [ "$http_code" != "200" ]; then
            die "/bishon/ returned HTTP $http_code although dist exists. Check container logs: docker logs bishon"
        fi
        log "UI assets served at /bishon/ (200 OK)"
        # Verify a JS asset is reachable (catches wrong base path where
        # index.html references /assets/... instead of /bishon/assets/...).
        asset_path="$(docker exec bishon sh -c 'grep -oE "src=\"/bishon/assets/[^\"]+" /opt/bishon/app/bishon_kernel/bishon_server/dist/bishon/index.html | head -1 | sed "s/src=\"//"' 2>/dev/null || true)"
        if [ -n "$asset_path" ]; then
            asset_code="$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:8777$asset_path" || true)"
            if [ "$asset_code" != "200" ]; then
                die "UI index.html OK but asset $asset_path returned HTTP $asset_code. Frontend base path may be wrong — check front_end/.env.production has VITE_APP_WEB_PREFIX=/bishon."
            fi
            log "UI asset $asset_path OK (200)"
        fi
        log ""
        log "✓ 服务已启动"
        log "  Web:    http://localhost:8777/bishon/"
        log "  探针:   http://localhost:8777/healthz  /readyz"
        log "  面板:   http://localhost:8777/api/health"
        log ""
        log "  日志:"
        log "    容器:  docker logs -f bishon"
        log "    应用:  tail -f $HOST_DIR/logs/debug_logs/debug.log"
        log "    问答:  tail -f $HOST_DIR/logs/qa_logs/qa.log"
        log ""
        log "  停止: bash $HOST_DIR/scripts/docker/stop.sh --host-dir $HOST_DIR"
        log "  升级: bash $HOST_DIR/scripts/docker/upgrade.sh --host-dir $HOST_DIR --image bishon-app:<new-ver>"
        exit 0
    fi
    sleep 2
done

# --- 5. Failure diagnostics --------------------------------------------------
die "Bishon did not become healthy within 180s. Last 50 log lines:
$(docker logs bishon 2>&1 | tail -50)"
