#!/usr/bin/env bash
# build-image.sh — build the self-contained Bishon V2 image.
#
# Usage:
#   bash scripts/docker/build-image.sh [--version <ver>] [--cuda-base <image>] [--deps-only]
#
# Output: bishon-app:<version> (+ bishon-app:latest)
#         以及依赖层镜像 bishon-pydeps:<version>（见下）
#
# 为什么单独固化依赖层：
#   本机 docker 是 legacy builder，它的"构建缓存"就是没有 tag 的中间层，而
#   `docker image prune` 会把这些层删掉。pydeps 层要装 4 GB wheel
#   （torch 843 MB、paddle 2 GB、cudnn 707 MB），层一没就要重新下载，
#   国内速度下 40 分钟起——这也是"清完磁盘再构建发现又在下载"的原因。
#   给该层打上 bishon-pydeps:<ver> tag 之后它不再是 dangling 镜像，prune 动不到它，
#   之后全量构建直接复用（几秒）。改依赖清单才需要重建它。
#
# 为什么先构建到临时 tag：
#   旧版在构建前就 `docker rmi bishon-app:<ver>`，一旦构建中途失败（限速、断网），
#   手上原本能用的镜像就没了。现在只有构建成功才动正式 tag。
#
# 这是开发者脚本，要求：本机 docker 可联网（apt / miniconda / pypi / npm）。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

VERSION=""
CUDA_BASE=""
DEPS_ONLY=0
DEV=0
VARIANT="gpu"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)    VERSION="$2";   shift 2 ;;
        --cuda-base)  CUDA_BASE="$2"; shift 2 ;;
        --deps-only)  DEPS_ONLY=1;    shift 1 ;;
        --dev)        DEV=1;          shift 1 ;;
        --cpu)        VARIANT="cpu";  shift 1 ;;
        -h|--help)
            cat <<EOF
Usage: $0 [--version <ver>] [--cuda-base <image>] [--deps-only]

  --version <ver>       Image tag. Default: read from VERSION file in repo root.
  --cuda-base <image>   Override base image. Default: Dockerfile 内的
                        nvidia/cuda:12.6.3-runtime-ubuntu22.04（须与 torch/paddle
                        的 cu12x wheel 匹配，升级框架时同步改）。
  --deps-only           只构建到 pydeps 阶段并打 tag bishon-pydeps:<ver>。
                        首次约 20-40 分钟（下载 4 GB wheel），之后全量构建
                        复用该层，不再重新下载。
  --dev                 构建开发镜像 bishon-dev:<ver>（target=dev）：含依赖、
                        不含代码，代码靠卷挂进 /opt/bishon/app。改代码即时生效。
  --cpu                 构建 CPU 变体（bishon-app-cpu:<ver>）。无显卡节点用这个：
                        kind 集群、边缘盒子、CI。GPU 版镜像的 paddle 在无驱动的
                        容器里连 import 都会失败，不会自动回落。

典型用法：
  bash $0 --deps-only            # 一次性：把 4 GB 依赖层固化下来
  bash $0                        # 日常：只重跑代码 / 前端层，五分钟出镜像
  bash $0 --dev                  # 开发调试：改代码不用重建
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

# CPU 变体单独一套 tag，和 GPU 版并存：同一版本号交付到有卡/无卡两类节点。
SUFFIX=""
[ "$VARIANT" = "cpu" ] && SUFFIX="-cpu"
IMAGE="bishon-app${SUFFIX}:$VERSION"
DEPS_IMAGE="bishon-pydeps${SUFFIX}:$VERSION"

GIT_SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"

BUILD_ARGS=(--build-arg "GIT_SHA=$GIT_SHA" --build-arg "BISHON_VERSION=$VERSION" \
            --build-arg "BISHON_VARIANT=$VARIANT")
[ -n "$CUDA_BASE" ] && BUILD_ARGS+=(--build-arg "CUDA_BASE=$CUDA_BASE")

# 依赖层单独成型：给它一个 tag，免得被 docker image prune 当 dangling 清掉。
build_deps_layer() {
    log "Building dependency layer $DEPS_IMAGE (target=pydeps) ..."
    docker build \
        --target pydeps \
        -t "$DEPS_IMAGE" \
        -f "$DOCKERFILE" \
        "${BUILD_ARGS[@]}" \
        "$REPO_ROOT"
    log "Dependency layer ready: $DEPS_IMAGE（image prune 不会删它）"
}

if [ "$DEPS_ONLY" = "1" ]; then
    build_deps_layer
    exit 0
fi

DEV_IMAGE="bishon-dev${SUFFIX}:$VERSION"
if [ "$DEV" = "1" ]; then
    log "Building $DEV_IMAGE (target=dev，代码不 COPY，运行时挂载) ..."
    docker build \
        --target dev \
        -t "$DEV_IMAGE" \
        -f "$DOCKERFILE" \
        "${BUILD_ARGS[@]}" \
        "$REPO_ROOT"
    log "Built $DEV_IMAGE"
    log "启动：docker run --rm --gpus all --network host \\"
    log "        -v $REPO_ROOT:/opt/bishon/app -v /opt/bishon-home:/data \\"
    log "        --env-file /opt/bishon-home/.env $DEV_IMAGE"
    exit 0
fi

if [ -z "$(docker images -q "$DEPS_IMAGE" 2>/dev/null)" ]; then
    log "提示：没有 $DEPS_IMAGE，本次会从零装依赖（4 GB wheel，国内约 25-40 分钟）。"
    log "      想先单独跑这一步、以后不再重下：bash $0 --deps-only"
fi

# 构建到临时 tag：失败时不动正式 tag，手上可用镜像不会被删。
TMP_TAG="bishon-app:pending-$$"
cleanup() { docker rmi "$TMP_TAG" >/dev/null 2>&1 || true; }
trap cleanup EXIT

log "Building $IMAGE from $DOCKERFILE (context=$REPO_ROOT, git=$GIT_SHA) ..."
# 必须显式 --target runtime：Dockerfile 末尾是 dev 阶段，不加 target 时 docker 会
# 构建"最后一个 stage"，产出一个没装代码的 dev 镜像，还照样打上 bishon-app tag。
docker build \
    --target runtime \
    -t "$TMP_TAG" \
    -f "$DOCKERFILE" \
    "${BUILD_ARGS[@]}" \
    "$REPO_ROOT"

docker tag "$TMP_TAG" "$IMAGE"
docker tag "$TMP_TAG" "bishon-app:latest"
cleanup
trap - EXIT

log "Built $IMAGE (+ tagged bishon-app:latest)"

# 全量构建的依赖层此刻只在缓存里（无 tag），顺手固化一份，避免下次 prune 后又重下。
if [ -z "$(docker images -q "$DEPS_IMAGE" 2>/dev/null)" ]; then
    build_deps_layer
fi

SIZE_BYTES="$(docker image inspect "$IMAGE" --format '{{.Size}}')"
SIZE_GIB="$(awk -v b="$SIZE_BYTES" 'BEGIN{printf "%.1f", b/1073741824}')"
log "Size: ${SIZE_BYTES} bytes (~${SIZE_GIB} GiB)"
