#!/usr/bin/env bash
# build-image.sh — build the self-contained Bishon V2 image.
#
# Usage:
#   bash scripts/docker/build-image.sh [--version <ver>] [--cuda-base <image>]
#
# Output: bishon-app:<version> (+ bishon-app:latest)
#
# 为什么上下文是仓库根目录：镜像是自包含的 —— 代码（bishon_kernel）、
# requirements*.txt、安装脚本、前端源码都要进构建上下文，由 Dockerfile.app
# 分阶段装好。旧链路的上下文是 docker/（只有 Dockerfile 和 entrypoint），
# 代码靠 bind-mount 从宿主注入，镜像与代码内容无关。
#
# 这是开发者脚本，要求：本机 docker 可联网（apt / miniconda / pypi / npm）。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

VERSION=""
CUDA_BASE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)    VERSION="$2";   shift 2 ;;
        --cuda-base)  CUDA_BASE="$2"; shift 2 ;;
        -h|--help)
            cat <<EOF
Usage: $0 [--version <ver>] [--cuda-base <image>]

  --version <ver>       Image tag. Default: read from VERSION file in repo root.
  --cuda-base <image>   Override base image. Default: Dockerfile 内的
                        nvidia/cuda:12.6.3-runtime-ubuntu22.04（须与 torch/paddle
                        的 cu12x wheel 匹配，升级框架时同步改）。
EOF
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 1 ;;
    esac
done

# VERSION 文件是项目里唯一的版本真相源：发布流程改一次，所有脚本跟着走。
if [ -z "$VERSION" ]; then
    VERSION_FILE="$REPO_ROOT/VERSION"
    [ -f "$VERSION_FILE" ] || { echo "FATAL: $VERSION_FILE missing and --version not given" >&2; exit 1; }
    VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
    [ -n "$VERSION" ] || { echo "FATAL: VERSION file is empty" >&2; exit 1; }
fi

DOCKERFILE="$REPO_ROOT/docker/Dockerfile.app"

export BISHON_LOG_TAG=build
# shellcheck source=../common/utils.sh
source "$(dirname "$0")/../common/utils.sh"
log() { bishon_log "$@"; }
die() { bishon_die "$@"; }

[ -f "$DOCKERFILE" ] || die "$DOCKERFILE not found."

IMAGE="bishon-app:$VERSION"
# 先删旧 tag，避免 docker load 留下的旧 tag 指向另一份镜像造成"构建成功但跑的是旧码"。
docker rmi "$IMAGE" "bishon-app:latest" 2>/dev/null || true

GIT_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"

BUILD_ARGS=(--build-arg "GIT_SHA=$GIT_SHA" --build-arg "BISHON_VERSION=$VERSION")
[ -n "$CUDA_BASE" ] && BUILD_ARGS+=(--build-arg "CUDA_BASE=$CUDA_BASE")

log "Building $IMAGE from $DOCKERFILE (context=$REPO_ROOT, git=$GIT_SHA) ..."
docker build \
    -t "$IMAGE" \
    -t "bishon-app:latest" \
    -f "$DOCKERFILE" \
    "${BUILD_ARGS[@]}" \
    "$REPO_ROOT"

log "Built $IMAGE (+ tagged bishon-app:latest)"
SIZE_BYTES="$(docker image inspect "$IMAGE" --format '{{.Size}}')"
SIZE_GIB="$(awk -v b="$SIZE_BYTES" 'BEGIN{printf "%.1f", b/1073741824}')"
log "Size: ${SIZE_BYTES} bytes (~${SIZE_GIB} GiB)"
