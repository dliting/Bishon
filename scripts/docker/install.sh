#!/usr/bin/env bash
# install.sh — first-time install of Bishon V2 on a deploy host.
#
# Usage:
#   bash install.sh --host-dir <dir> (--image <tar> | --pull | --image-source existing) \
#       [--models <tar.gz>] [--accelerator cuda] [--tag <ver>] [--network bridge|host]
#
# 与旧链路的关键差别：镜像自带代码与 Python 环境，host-dir 只放"数据 + 配置 + 模型"。
# 所以不再需要 --release（源码包）、--pyenv（conda 环境包）、--node（前端工具链）。
#
# Idempotent: 重跑会重建目录骨架并重新落镜像标签，PRESERVES：
#   - .env        （只在缺失时创建）
#   - BISHON_DB/  （全部运行时数据）
#   - logs/
# 原地升级走 upgrade.sh。

set -euo pipefail

HOST_DIR=""
IMAGE_TAR=""
MODELS_TAR=""
ACCELERATOR="cuda"
IMAGE_SOURCE="load"     # load | pull | existing
REGISTRY="ghcr"         # ghcr | aliyun | aliyun-vpc | <custom-url>
TAG=""                  # image tag, default reads VERSION
NETWORK=""              # bridge | host，落到 $HOST_DIR/.network 供 start.sh 复用

# Well-known registries (used when --registry is one of the short names).
REGISTRY_GHCR="ghcr.io/dliting"
REGISTRY_ALIYUN="crpi-cpr1xsemy1pzwjoc.cn-beijing.personal.cr.aliyuncs.com/dliting"
REGISTRY_ALIYUN_VPC="crpi-cpr1xsemy1pzwjoc-vpc.cn-beijing.personal.cr.aliyuncs.com/dliting"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --host-dir)     HOST_DIR="$2";    shift 2 ;;
        --image)        IMAGE_TAR="$2";   shift 2 ;;
        --models)       MODELS_TAR="$2";  shift 2 ;;
        --accelerator)  ACCELERATOR="$2"; shift 2 ;;
        --pull)         IMAGE_SOURCE="pull"; shift ;;
        --image-source) IMAGE_SOURCE="$2"; shift 2 ;;
        --tag)          TAG="$2";         shift 2 ;;
        --registry)     REGISTRY="$2";    shift 2 ;;
        --network)      NETWORK="$2";     shift 2 ;;
        --vpc)          REGISTRY="aliyun-vpc"; shift ;;
        -h|--help)
            cat <<EOF
Usage: $0 --host-dir <dir> (--image <tar> | --pull | --image-source existing)
          [--models <tar.gz>] [--accelerator cuda] [--tag <ver>] [--network bridge|host]

--host-dir 下会准备这些（其余一切都在镜像里）：
  BISHON_DB/{faiss,content}  运行时数据（挂到容器 /data/BISHON_DB）
  logs/{debug_logs,qa_logs}  日志（挂到 /data/logs）
  models/                    模型权重（挂到 /data/models，必须非空才能启动）
  .env                       配置（--env-file 传给容器；进程环境优先）
  .image-tag / .accelerator / .network   start.sh 读的运行参数
  scripts/                   部署脚本副本（便于在 host 上直接重启/升级）

Image source modes:
  --image <tar>            Load image from a local docker save tarball (default).
  --pull                   Pull image from a remote registry (online).
  --image-source existing  Image already loaded/pulled; skip image step entirely.

When --pull is used:
  --registry <r>    ghcr (default) | aliyun | aliyun-vpc | <full-registry-url>
  --tag <ver>       Image tag. Default: read from VERSION in repo root.

Other:
  --models <tar.gz>    (Optional) Models tarball from make-release.sh.
  --accelerator <acc>  cuda (default). 其他加速卡尚未实现。
  --network <mode>     bridge (default) | host，写入 .network 供 start.sh 使用。
EOF
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 1 ;;
    esac
done

export BISHON_LOG_TAG=install
# shellcheck source=../common/utils.sh
source "$(dirname "$0")/../common/utils.sh"

# Local aliases so existing `log`/`die` call sites work unchanged.
log() { bishon_log "$@"; }
die() { bishon_die "$@"; }

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# Validate args based on image source mode.
[ -n "$HOST_DIR" ] || { echo "usage: $0 --host-dir <dir> ..." >&2; exit 1; }
[ -z "$MODELS_TAR" ] || [ -f "$MODELS_TAR" ] || die "models tar not found: $MODELS_TAR"

case "$IMAGE_SOURCE" in
    load)
        [ -n "$IMAGE_TAR" ]   || die "--image <tar> required (or use --pull / --image-source existing)"
        [ -f "$IMAGE_TAR" ]   || die "image tar not found: $IMAGE_TAR"
        ;;
    pull)     : ;;   # IMAGE_TAR not needed; registry/tag determine the image ref.
    existing) : ;;   # caller has already docker pulled/loaded the image; just verify it exists
    *) die "unknown --image-source value: $IMAGE_SOURCE (use load|pull|existing)" ;;
esac

command -v docker >/dev/null || die "docker not found on PATH"
command -v curl >/dev/null   || die "curl not found on PATH (needed by start.sh health check)"

# Resolve registry URL from short name.
case "$REGISTRY" in
    ghcr)       REGISTRY_URL="$REGISTRY_GHCR" ;;
    aliyun)     REGISTRY_URL="$REGISTRY_ALIYUN" ;;
    aliyun-vpc) REGISTRY_URL="$REGISTRY_ALIYUN_VPC" ;;
    *)          REGISTRY_URL="$REGISTRY" ;;   # treat as full URL
esac

# Default tag from VERSION file if not specified (used by --pull and --existing).
if [ -z "$TAG" ] && [ "$IMAGE_SOURCE" != "load" ]; then
    VERSION_FILE="$REPO_ROOT/VERSION"
    if [ -f "$VERSION_FILE" ]; then
        TAG="$(tr -d '[:space:]' < "$VERSION_FILE")"
    fi
fi

HOST_DIR="$(readlink -f "$HOST_DIR")"
log "target host-dir: $HOST_DIR"

# --- 1. Filesystem sanity (避坑指南 #2: SQLite WAL on 9p/NTFS) ----------------
mkdir -p "$HOST_DIR"
# bishon_validate_host_dir_fs prints the fs_type to stdout on success (saves
# the caller from re-running df -T).
fs_type="$(bishon_validate_host_dir_fs "$HOST_DIR")" || exit 1
log "filesystem OK ($fs_type)"

# --- 2. Directory skeleton ---------------------------------------------------
# 数据面全部落在 host-dir：容器重建不丢数据，备份就是备份这个目录。
mkdir -p "$HOST_DIR"/BISHON_DB/{faiss,content}
mkdir -p "$HOST_DIR"/logs/{debug_logs,qa_logs}
mkdir -p "$HOST_DIR"/models

# --- 3. Image acquisition ----------------------------------------------------
case "$IMAGE_SOURCE" in
    load)
        log "loading image from $IMAGE_TAR ..."
        IMAGE_TAG="$(docker load -i "$IMAGE_TAR" | sed -n 's/^Loaded image: //p' | head -1)"
        [ -n "$IMAGE_TAG" ] || die "could not parse image tag from docker load output"
        log "image: $IMAGE_TAG"
        ;;
    pull)
        [ -n "$TAG" ] || die "--tag required with --pull (or place a VERSION file in repo root)"
        IMAGE_TAG="$REGISTRY_URL/bishon-app:$TAG"
        log "pulling image: $IMAGE_TAG"
        docker pull "$IMAGE_TAG" || die "docker pull failed (registry may require login: docker login $REGISTRY_URL)"
        # Tag it locally as bishon-app:<tag> so start.sh's .image-tag mechanism works uniformly.
        LOCAL_TAG="bishon-app:$TAG"
        docker tag "$IMAGE_TAG" "$LOCAL_TAG" || die "failed to tag pulled image as $LOCAL_TAG"
        IMAGE_TAG="$LOCAL_TAG"
        log "image: $IMAGE_TAG (tagged from $REGISTRY_URL)"
        ;;
    existing)
        [ -n "$TAG" ] || die "--tag required with --image-source existing (or place a VERSION file)"
        IMAGE_TAG="bishon-app:$TAG"
        docker image inspect "$IMAGE_TAG" >/dev/null 2>&1 || \
            die "image $IMAGE_TAG not present locally. Run docker pull first or use --pull / --image <tar>."
        log "image: $IMAGE_TAG (already present)"
        ;;
esac

# --- 4. Image self-check -----------------------------------------------------
# 自包含镜像必须自带代码与前端产物。缺任何一项都不许继续 —— 否则要等到
# start.sh 的 180s 健康检查超时才暴露，排查成本高得多。
docker run --rm --entrypoint sh "$IMAGE_TAG" -c '
    set -e
    [ -d /opt/bishon/app/bishon_kernel ] || { echo "missing bishon_kernel"; exit 1; }
    [ -f /opt/bishon/app/bishon_kernel/bishon_server/dist/bishon/index.html ] || { echo "missing frontend dist"; exit 1; }
    [ -x /entrypoint.sh ] || { echo "missing /entrypoint.sh"; exit 1; }
    /opt/miniconda3/envs/bishon/bin/python -c "import bishon_kernel.configs.paths" 2>/dev/null \
        || { echo "missing C1 path contract"; exit 1; }
' || die "image $IMAGE_TAG self-check failed（不是自包含镜像，或构建不完整）"
log "image self-check OK (code + dist + entrypoint + paths contract)"

# --- 5. Models ---------------------------------------------------------------
# 模型不进镜像：1.3GB 权重换版本不该重建镜像；镜像内也放不下多个模型组合。
if [ -n "$MODELS_TAR" ]; then
    log "extracting models from $MODELS_TAR"
    rm -rf "$HOST_DIR/models"
    tar -xzf "$MODELS_TAR" -C "$HOST_DIR"
    [ -d "$HOST_DIR/models" ] || die "models tarball did not produce a models/ directory"
else
    if [ -z "$(ls -A "$HOST_DIR/models" 2>/dev/null)" ]; then
        log "no models tarball provided; $HOST_DIR/models is empty."
        log "  解压模型包后再启动： tar -xzf bishon-models-${TAG:-<ver>}.tar.gz -C $HOST_DIR"
    else
        log "existing models/ preserved"
    fi
fi

# --- 6. Scripts copy + .env.example ------------------------------------------
mkdir -p "$HOST_DIR/scripts"
cp -a "$REPO_ROOT/scripts/." "$HOST_DIR/scripts/"
if [ -f "$REPO_ROOT/.env.example" ]; then
    cp "$REPO_ROOT/.env.example" "$HOST_DIR/.env.example"
fi

# --- 7. .env (避坑指南 #4 陷阱 1: never overwrite) ---------------------------
if [ ! -f "$HOST_DIR/.env" ]; then
    if [ -f "$HOST_DIR/.env.example" ]; then
        cp "$HOST_DIR/.env.example" "$HOST_DIR/.env"
        log "initialized .env from .env.example (edit before first start!)"
    else
        die "缺少 .env 且没有 .env.example 可复制。请从 $REPO_ROOT/.env.example 复制一份到 $HOST_DIR/.env"
    fi
else
    log ".env already exists — preserved"
fi

# --- 8. Record installed version ---------------------------------------------
echo "$IMAGE_TAG" > "$HOST_DIR/.image-tag"
echo "$ACCELERATOR" > "$HOST_DIR/.accelerator"
[ -n "$NETWORK" ] && echo "$NETWORK" > "$HOST_DIR/.network"

# --- 9. Next steps -----------------------------------------------------------
cat <<EOF
[install] Done. Installed to: $HOST_DIR
   image:       $IMAGE_TAG
   accelerator: $ACCELERATOR
   data:        $HOST_DIR/{BISHON_DB,logs} → 容器 /data/{BISHON_DB,logs}
   models:      $HOST_DIR/models → 容器 /data/models

Next steps:
  1. Edit $HOST_DIR/.env — set OPENAI_API_BASE and EMBEDDING_API_BASE.
     - Docker bridge mode: use Docker bridge IP (e.g. http://172.17.0.1:8000/v1)
     - Docker host mode (--network host): localhost works
  2. Start the service:
       bash $HOST_DIR/scripts/docker/start.sh --host-dir $HOST_DIR
     Add --network host if LLM/Embedding services run on the same host.
EOF
