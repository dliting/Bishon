#!/usr/bin/env bash
# make-release.sh — assemble the offline release bundle for Bishon V2.
#
# Produces under <repo-root>/dist/release-<version>/:
#   bishon-app-image-<ver>.tar     docker save of bishon-app:<ver>（代码+环境+前端都在里面）
#   bishon-models-<ver>.tar.gz     模型权重（不进镜像：换模型不该重建镜像）
#   bishon-deploy-<ver>.tar.gz     deploy.sh + scripts/ + .env.example + VERSION + README
#   *.sha256                       配套校验和
#
# 与旧发布包的区别：不再有源码包（bishon-release-*.tar.gz）与 Python 环境包
# （bishon-pyenv-*.tar.gz）—— 两者都已经在镜像里。部署机只需要：镜像 + 模型 + 部署脚本。
#
# Usage:
#   bash scripts/docker/make-release.sh [--version <ver>] [--image bishon-app:2.2.0]
#        [--skip-build] [--skip-models] [--skip-image] [--force]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

VERSION=""
CONDA_ROOT="${CONDA_ROOT:-/opt/miniconda3}"
OUTPUT_DIR=""
IMAGE_TAG=""
SKIP_BUILD=false
SKIP_MODELS=false
SKIP_IMAGE=false
FORCE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)     VERSION="$2";    shift 2 ;;
        --conda-root)  CONDA_ROOT="$2"; shift 2 ;;
        --output-dir)  OUTPUT_DIR="$2"; shift 2 ;;
        --image)       IMAGE_TAG="$2";  shift 2 ;;
        --force)       FORCE=true;      shift ;;
        --skip-build)  SKIP_BUILD=true; shift ;;
        --skip-models) SKIP_MODELS=true; shift ;;
        --skip-image)  SKIP_IMAGE=true; shift ;;
        -h|--help)
            cat <<EOF
Usage: $0 [--version <ver>] [--image <tag>] [--conda-root /opt/miniconda3] [flags]

SOURCE
  --version <ver>     版本号，默认读仓库根 VERSION 文件。
  --image <tag>       复用已构建好的镜像（默认 bishon-app:<ver>，不存在则调用 build-image.sh）。
  --conda-root <path> miniconda 根（仅用于生成 tiktoken 离线缓存，默认 /opt/miniconda3）。
  --output-dir <path> 产物目录（默认 <repo>/dist）。

FLAGS
  --skip-build        不构建镜像，要求 --image 指向的镜像已存在。
  --skip-image        不导出镜像 tar（只出模型包与部署包）。
  --skip-models       不打包模型。
  --force             覆盖已存在的 release-<ver>/ 目录。

产物：
  bishon-app-image-<ver>.tar    docker save 镜像
  bishon-models-<ver>.tar.gz    模型权重 + tiktoken 离线缓存
  bishon-deploy-<ver>.tar.gz    deploy.sh + scripts/ + .env.example + README
EOF
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 1 ;;
    esac
done

if [ -z "$VERSION" ]; then
    VERSION_FILE="$REPO_ROOT/VERSION"
    [ -f "$VERSION_FILE" ] || { echo "FATAL: $VERSION_FILE missing and --version not given" >&2; exit 1; }
    VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
    [ -n "$VERSION" ] || { echo "FATAL: VERSION file is empty" >&2; exit 1; }
fi

[ -n "$IMAGE_TAG" ] || IMAGE_TAG="bishon-app:$VERSION"
[ -n "$OUTPUT_DIR" ] || OUTPUT_DIR="$REPO_ROOT/dist"

DIST="$OUTPUT_DIR/release-$VERSION"
IMAGE_TAR="$DIST/bishon-app-image-$VERSION.tar"
MODELS_TGZ="$DIST/bishon-models-$VERSION.tar.gz"
DEPLOY_TGZ="$DIST/bishon-deploy-$VERSION.tar.gz"

export BISHON_LOG_TAG=release
# shellcheck source=../common/utils.sh
source "$(dirname "$0")/../common/utils.sh"

log() { bishon_log "$@"; }
die() { bishon_die "$@"; }

command -v docker >/dev/null || die "docker not found on PATH"

# --- 1. Stage directory ------------------------------------------------------
log "staging at $DIST"
if [ -d "$DIST" ] && ! $FORCE; then
    die "$DIST already exists. Use --force to overwrite."
fi
mkdir -p "$DIST"

# --- 2. Image ----------------------------------------------------------------
# 镜像必须与版本号对应：tag 与 VERSION 不一致会导致"发出去的包装的是别的代码"。
if ! $SKIP_IMAGE; then
    if ! docker image inspect "$IMAGE_TAG" >/dev/null 2>&1; then
        $SKIP_BUILD && die "image $IMAGE_TAG not found locally and --skip-build given"
        log "image $IMAGE_TAG not found — building it"
        bash "$(dirname "$0")/build-image.sh" --version "${IMAGE_TAG##*:}"
        docker image inspect "$IMAGE_TAG" >/dev/null 2>&1 || die "build finished but $IMAGE_TAG still missing"
    fi
    # 自包含自检：镜像里没代码/没前端产物的包发出去就是废包。
    docker run --rm --entrypoint sh "$IMAGE_TAG" -c '
        set -e
        [ -d /opt/bishon/app/bishon_kernel ] || { echo "missing bishon_kernel"; exit 1; }
        [ -f /opt/bishon/app/bishon_kernel/bishon_server/dist/bishon/index.html ] || { echo "missing frontend dist"; exit 1; }
        /opt/miniconda3/envs/bishon/bin/python -c "import bishon_kernel.configs.paths" 2>/dev/null \
            || { echo "missing C1 path contract"; exit 1; }
    ' || die "image $IMAGE_TAG self-check failed"

    log "exporting $IMAGE_TAG → $IMAGE_TAR (this takes minutes, ~4-6G)"
    docker save "$IMAGE_TAG" -o "$IMAGE_TAR"
    (cd "$DIST" && sha256sum "$(basename "$IMAGE_TAR")" > "$(basename "$IMAGE_TAR").sha256")
    log "image tar: $(du -h "$IMAGE_TAR" | cut -f1)"
else
    log "skipping image export (--skip-image)"
fi

# --- 3. Models ---------------------------------------------------------------
# 模型不进镜像：1.3GB 权重与代码解耦，换模型/换量化不该重建镜像。
if $SKIP_MODELS; then
    log "skipping models (--skip-models)"
else
    SRC_MODELS="${MODELS_SRC:-$REPO_ROOT/models}"
    [ -d "$SRC_MODELS" ] || die "models dir not found: $SRC_MODELS（用 MODELS_SRC=<dir> 指定）"
    log "copying models from $SRC_MODELS (~$(du -sh "$SRC_MODELS" 2>/dev/null | cut -f1))"
    rm -rf "$DIST/models"
    mkdir -p "$DIST/models"
    rsync -a --exclude '.git' "$SRC_MODELS/" "$DIST/models/"

    # tiktoken 首次使用会联网下载编码文件；离线部署必须预生成缓存。
    PYC="$CONDA_ROOT/envs/bishon/bin/python"
    if [ -x "$PYC" ]; then
        mkdir -p "$DIST/models/tiktoken_cache"
        if TIKTOKEN_CACHE_DIR="$DIST/models/tiktoken_cache" \
            "$PYC" -c "import tiktoken; tiktoken.get_encoding('cl100k_base')" 2>/dev/null; then
            log "  tiktoken cl100k_base cached ($(du -sh "$DIST/models/tiktoken_cache" | cut -f1))"
        else
            log "  WARNING: tiktoken cache generation failed (offline may break)"
        fi
    else
        log "  WARNING: $PYC 不存在，跳过 tiktoken 缓存；离线首次处理文档会失败"
    fi

    log "creating $MODELS_TGZ"
    tar -czf "$MODELS_TGZ" -C "$DIST" models
    (cd "$DIST" && sha256sum "$(basename "$MODELS_TGZ")" > "$(basename "$MODELS_TGZ").sha256")
    log "models tarball: $(du -h "$MODELS_TGZ" | cut -f1)"
    rm -rf "$DIST/models"
fi

# --- 4. Deploy bundle --------------------------------------------------------
# 部署侧只需要脚本 + .env 模板 + VERSION：代码不再落到部署机上。
log "staging deploy bundle"
DEPLOY_STAGE="$DIST/.deploy-stage"
rm -rf "$DEPLOY_STAGE"
mkdir -p "$DEPLOY_STAGE/scripts"

cp -a "$REPO_ROOT/scripts/common"     "$DEPLOY_STAGE/scripts/"
cp -a "$REPO_ROOT/scripts/docker"     "$DEPLOY_STAGE/scripts/"
cp -a "$REPO_ROOT/scripts/bare-metal" "$DEPLOY_STAGE/scripts/"
cp "$REPO_ROOT/scripts/run_all_tests.sh" "$DEPLOY_STAGE/scripts/"

cp "$REPO_ROOT/deploy.sh"           "$DEPLOY_STAGE/"
cp "$REPO_ROOT/start-docker.sh"     "$DEPLOY_STAGE/" 2>/dev/null || true
cp "$REPO_ROOT/stop-docker.sh"      "$DEPLOY_STAGE/" 2>/dev/null || true
cp "$REPO_ROOT/start-bare-metal.sh" "$DEPLOY_STAGE/" 2>/dev/null || true
cp "$REPO_ROOT/stop-bare-metal.sh"  "$DEPLOY_STAGE/" 2>/dev/null || true
cp "$REPO_ROOT/.env.example"        "$DEPLOY_STAGE/"
cp "$REPO_ROOT/VERSION"             "$DEPLOY_STAGE/"

BUILD_DATE="$(date +%Y-%m-%d)"
cat > "$DEPLOY_STAGE/README.md" <<EOREADME
# Bishon V2 离线部署包

版本: $VERSION
构建日期: $BUILD_DATE

## 文件清单

| 文件 | 说明 |
|------|------|
| \`bishon-app-image-$VERSION.tar\` | 自包含镜像：代码 + Python 环境 + 前端产物（docker save） |
| \`bishon-models-$VERSION.tar.gz\` | 模型权重（Reranker + PaddleOCR + tiktoken 缓存） |
| \`bishon-deploy-$VERSION.tar.gz\` | 部署脚本 + .env 模板（本包） |
| \`*.sha256\` | 各文件 SHA256 校验 |

代码与 Python 环境都在镜像里，部署机上不再保留源码目录。

## 环境要求

- **OS**: Ubuntu 22.04（WSL2 或原生 Linux），ext4 文件系统
- **GPU**: NVIDIA GPU + CUDA 12.6 驱动 + NVIDIA Container Toolkit
- **Docker**: 20.10+
- **磁盘**: 镜像约 6G + 模型约 1.3G，另留数据空间
- **推理服务**: OpenAI 兼容的 LLM + Embedding（vLLM / Ollama 等）

## 快速部署

\`\`\`bash
# 1. 解出部署脚本
tar -xzf bishon-deploy-$VERSION.tar.gz -C ./bishon-deploy

# 2. 交互式向导
cd ./bishon-deploy && bash deploy.sh
\`\`\`

## 非交互式部署

\`\`\`bash
bash deploy.sh --non-interactive \\
  --mode docker-offline \\
  --host-dir /opt/bishon-home \\
  --image  bishon-app-image-$VERSION.tar \\
  --models bishon-models-$VERSION.tar.gz
\`\`\`

## 部署后的目录（host-dir）

\`\`\`
BISHON_DB/   SQLite + FAISS 数据
logs/        应用日志
models/      模型权重
.env         配置（推理服务地址等）
scripts/     部署脚本副本
\`\`\`

整个 host-dir 挂到容器的 /data，容器重建不丢数据。

## 推理服务配置

\`\`\`bash
OPENAI_API_BASE=http://localhost:8000/v1
OPENAI_API_MODEL_NAME=Qwen3.5-4B
EMBEDDING_API_BASE=http://localhost:8001/v1/embeddings
EMBEDDING_MODEL_NAME=Qwen3-Embedding-0.6B
\`\`\`

> bridge 网络模式要把 localhost 换成 Docker 网桥 IP（如 \`http://172.17.0.1:8000/v1\`）；
> \`--network host\` 模式下可直接用 localhost。

## 常用操作

\`\`\`bash
bash start-docker.sh --host-dir /opt/bishon-home    # 启动
bash stop-docker.sh  --host-dir /opt/bishon-home    # 停止
docker logs -f bishon                               # 日志
curl http://localhost:8777/healthz                  # 存活探针
curl http://localhost:8777/readyz                   # 就绪探针
\`\`\`

## 校验完整性

\`\`\`bash
for f in *.sha256; do sha256sum -c "\$f"; done
\`\`\`
EOREADME

log "creating $DEPLOY_TGZ"
tar -czf "$DEPLOY_TGZ.tmp" -C "$DEPLOY_STAGE" . && mv "$DEPLOY_TGZ.tmp" "$DEPLOY_TGZ"
(cd "$DIST" && sha256sum "$(basename "$DEPLOY_TGZ")" > "$(basename "$DEPLOY_TGZ").sha256")
rm -rf "$DEPLOY_STAGE"
log "deploy bundle: $(du -h "$DEPLOY_TGZ" | cut -f1)"

# --- 5. Summary --------------------------------------------------------------
log "done. Artifacts:"
[ -f "$IMAGE_TAR" ] && log "  $IMAGE_TAR    ($(du -h "$IMAGE_TAR" | cut -f1))"
[ -f "$MODELS_TGZ" ] && log "  $MODELS_TGZ   ($(du -h "$MODELS_TGZ" | cut -f1))"
log "  $DEPLOY_TGZ   ($(du -h "$DEPLOY_TGZ" | cut -f1))"
log ""
log "发到部署机："
log "  scp $DIST/* user@target:/opt/bishon-deploy/"
log "在部署机上："
log "  tar -xzf bishon-deploy-$VERSION.tar.gz -C /opt/bishon-deploy/deploy && bash /opt/bishon-deploy/deploy/deploy.sh"
