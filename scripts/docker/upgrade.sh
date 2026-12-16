#!/usr/bin/env bash
# upgrade.sh — 在已安装的 host 上换镜像，并可选更新模型与部署脚本。
#
# Usage:
#   bash upgrade.sh --host-dir <dir> (--image <tar> | --pull [--tag ver] | --image-ref bishon-app:ver)
#       [--models <tar.gz>] [--no-restart]
#
# 与旧链路的差别：代码与 Python 环境都在镜像里，所以"升级代码"= 换镜像，
# 不再覆盖 $HOST_DIR/bishon、不再注入 python-env。旧镜像默认保留，回滚只需
# 把 .image-tag 写回旧值再重启。
#
# NEVER touched: .env / BISHON_DB/ / logs/ / models/（除显式 --models）/
#                .accelerator / .network

set -euo pipefail

HOST_DIR=""
IMAGE_TAR=""
IMAGE_REF=""
MODELS_TAR=""
IMAGE_SOURCE="existing"     # load | pull | existing
REGISTRY="ghcr"
TAG=""
NO_RESTART=false

REGISTRY_GHCR="ghcr.io/dliting"
REGISTRY_ALIYUN="crpi-cpr1xsemy1pzwjoc.cn-beijing.personal.cr.aliyuncs.com/dliting"
REGISTRY_ALIYUN_VPC="crpi-cpr1xsemy1pzwjoc-vpc.cn-beijing.personal.cr.aliyuncs.com/dliting"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --host-dir)   HOST_DIR="$2";   shift 2 ;;
        --image)      IMAGE_TAR="$2"; IMAGE_SOURCE="load"; shift 2 ;;
        --pull)       IMAGE_SOURCE="pull"; shift ;;
        --image-ref)  IMAGE_REF="$2";  shift 2 ;;
        --models)     MODELS_TAR="$2"; shift 2 ;;
        --tag)        TAG="$2";        shift 2 ;;
        --registry)   REGISTRY="$2";   shift 2 ;;
        --vpc)        REGISTRY="aliyun-vpc"; shift ;;
        --no-restart) NO_RESTART=true; shift ;;
        -h|--help)
            cat <<EOF
upgrade.sh — 换镜像升级（代码在镜像里，数据在 host-dir）。

USAGE
  bash $0 --host-dir <dir> (--image <tar> | --pull [--tag <ver>] | --image-ref <ref>)
          [--models <tar.gz>] [--no-restart]

FLAGS
  --host-dir <dir>     install.sh 创建的目录。
  --image <tar.gz>     docker save 出来的镜像包（离线升级）。
  --pull               从 registry 拉新镜像（需先 docker login）。
  --image-ref <ref>    本地已有镜像，如 bishon-app:2.2.1。
  --models <tar.gz>    需要同时换模型时提供。
  --no-restart         只切镜像与文件，不重启容器。

回滚：把 .image-tag 写回旧 tag，再 start.sh。
EOF
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 1 ;;
    esac
done

export BISHON_LOG_TAG=upgrade
# shellcheck source=../common/utils.sh
source "$(dirname "$0")/../common/utils.sh"

log() { bishon_log "$@"; }
die() { bishon_die "$@"; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

[ -n "$HOST_DIR" ] || { echo "usage: $0 --host-dir <dir> (--image <tar> | --pull | --image-ref <ref>)" >&2; exit 1; }
HOST_DIR="$(readlink -f "$HOST_DIR")"
[ -f "$HOST_DIR/.image-tag" ] || die "$HOST_DIR/.image-tag missing. Was install.sh ever run?"
[ -z "$MODELS_TAR" ] || [ -f "$MODELS_TAR" ] || die "models tar not found: $MODELS_TAR"

OLD_TAG="$(cat "$HOST_DIR/.image-tag")"

case "$REGISTRY" in
    ghcr)       REGISTRY_URL="$REGISTRY_GHCR" ;;
    aliyun)     REGISTRY_URL="$REGISTRY_ALIYUN" ;;
    aliyun-vpc) REGISTRY_URL="$REGISTRY_ALIYUN_VPC" ;;
    *)          REGISTRY_URL="$REGISTRY" ;;
esac

if [ -z "$TAG" ]; then
    VERSION_FILE="$REPO_ROOT/VERSION"
    [ -f "$VERSION_FILE" ] && TAG="$(tr -d '[:space:]' < "$VERSION_FILE")" || true
fi

# --- 1. 取新镜像 -------------------------------------------------------------
case "$IMAGE_SOURCE" in
    load)
        log "loading image from $IMAGE_TAR ..."
        NEW_TAG="$(docker load -i "$IMAGE_TAR" | sed -n 's/^Loaded image: //p' | head -1)"
        [ -n "$NEW_TAG" ] || die "could not parse image tag from docker load output"
        ;;
    pull)
        [ -n "$TAG" ] || die "--tag required with --pull"
        REMOTE="$REGISTRY_URL/bishon-app:$TAG"
        LOCAL="bishon-app:$TAG"
        log "pulling $REMOTE ..."
        docker pull "$REMOTE" || die "docker pull failed (registry may require login)"
        docker tag "$REMOTE" "$LOCAL" || die "failed to tag $REMOTE as $LOCAL"
        NEW_TAG="$LOCAL"
        ;;
    existing)
        [ -n "$IMAGE_REF" ] || die "--image-ref required (e.g. bishon-app:2.2.1)"
        docker image inspect "$IMAGE_REF" >/dev/null 2>&1 || die "image $IMAGE_REF not present locally"
        NEW_TAG="$IMAGE_REF"
        ;;
esac

log "upgrade image: $OLD_TAG → $NEW_TAG"
[ "$OLD_TAG" = "$NEW_TAG" ] && log "NOTE: tag 未变，容器会按同一镜像重建（用于改挂载/环境变量）。"

# --- 2. 镜像自检（同 install.sh）---------------------------------------------
docker run --rm --entrypoint sh "$NEW_TAG" -c '
    set -e
    [ -d /opt/bishon/app/bishon_kernel ] || { echo "missing bishon_kernel"; exit 1; }
    [ -x /entrypoint.sh ] || { echo "missing /entrypoint.sh"; exit 1; }
    /opt/miniconda3/envs/bishon/bin/python -c "import bishon_kernel.configs.paths" 2>/dev/null \
        || { echo "missing C1 path contract"; exit 1; }
' || die "image $NEW_TAG self-check failed（不是自包含镜像）"
log "image self-check OK"

# --- 3. 模型（可选）----------------------------------------------------------
if [ -n "$MODELS_TAR" ]; then
    log "replacing models from $MODELS_TAR"
    BACKUP="$HOST_DIR/models.old.$(date +%Y%m%d-%H%M%S)"
    [ -d "$HOST_DIR/models" ] && mv "$HOST_DIR/models" "$BACKUP"
    tar -xzf "$MODELS_TAR" -C "$HOST_DIR"
    [ -d "$HOST_DIR/models" ] || die "models tarball did not produce a models/ directory"
    log "models replaced (old kept at $BACKUP)"
fi

# --- 4. 部署脚本（可选，负责让 host 上的副本与仓库一致）---------------------
if [ -d "$REPO_ROOT/scripts" ]; then
    mkdir -p "$HOST_DIR/scripts"
    cp -a "$REPO_ROOT/scripts/." "$HOST_DIR/scripts/"
    find "$HOST_DIR/scripts" -name '*.sh' -type f -exec sed -i 's/\r$//' {} +
    chmod +x "$HOST_DIR/scripts/docker/"*.sh "$HOST_DIR/scripts/bare-metal/"*.sh "$HOST_DIR/scripts/common/"*.sh 2>/dev/null || true
    log "scripts/ synced"
fi

# --- 5. 记录新 tag（回滚点）--------------------------------------------------
echo "$NEW_TAG" > "$HOST_DIR/.image-tag"

# --- 6. 重启 -----------------------------------------------------------------
if [ "$NO_RESTART" = true ]; then
    log "已切换 tag，未重启（--no-restart）。手动： stop.sh && start.sh"
else
    bash "$SCRIPT_DIR/start.sh" --host-dir "$HOST_DIR"
fi

cat <<EOF

[upgrade] Done.
   image:   $OLD_TAG → $NEW_TAG
   data:    $HOST_DIR/{BISHON_DB,logs,models} 未改动（除 --models）
   config:  .env 未改动

回滚到旧镜像：
   echo "$OLD_TAG" > $HOST_DIR/.image-tag
   bash $HOST_DIR/scripts/docker/start.sh --host-dir $HOST_DIR
（旧镜像未删除；确认无需回滚后再 docker rmi）
EOF
