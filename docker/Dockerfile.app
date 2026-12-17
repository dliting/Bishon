# Bishon V2 — 自包含运行时镜像（草案，未提交）
#
# 与 docker/Dockerfile.cuda 的根本差别：
#   旧：镜像只是"底座"（CUDA + miniconda 骨架），代码与 python-env 靠 bind-mount
#       从 /opt/bishon-home 注入 → image tag 与代码内容无关，换节点重建就丢代码。
#   新：代码 + python-env 都在镜像内，只有数据面（BISHON_DB / models）走卷。
#
# 硬前置：C1（BISHON_HOME 路径契约）与 C2（配置双源）必须先落地。
#   不做兼容——旧布局（数据落在代码目录下、配置只认落盘 .env）在新镜像里没有意义：
#   容器重建即丢数据，只读层上则直接写失败。entrypoint 会主动检查契约是否存在。
#
# 构建（构建上下文必须是仓库根目录，需要代码与 requirements）：
#   docker build -f docker/Dockerfile.app -t bishon-app:2.2.0 \
#       --build-arg GIT_SHA=$(git rev-parse --short HEAD) .
#
# 只想先固化 4 GB 依赖层（推荐，见 build-image.sh --deps-only）：
#   docker build -f docker/Dockerfile.app --target pydeps -t bishon-pydeps:2.2.0 .

ARG CUDA_BASE=nvidia/cuda:12.6.3-runtime-ubuntu22.04
ARG NODE_BASE=node:22-bookworm-slim

# ---------------------------------------------------------------------------
# base：系统依赖（pydeps 与 runtime 共用同一份，避免 apt 层重复）
# ---------------------------------------------------------------------------
FROM ${CUDA_BASE} AS base

# 后续 RUN 里有管道和 for 循环：dash 没有 pipefail，失败会被吞掉
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=Asia/Shanghai \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# torch / paddle / paddleocr / opencv 运行时需要的系统库；fonts-noto-cjk 供 OCR 中文渲染
RUN sed -i 's|http://archive.ubuntu.com|http://mirrors.aliyun.com|g; s|http://security.ubuntu.com|http://mirrors.aliyun.com|g' /etc/apt/sources.list \
    && apt-get update && apt-get install -y --no-install-recommends \
        libgomp1 \
        libgl1 \
        libglib2.0-0 \
        libsm6 \
        libxext6 \
        libxrender1 \
        fontconfig \
        fonts-noto-cjk \
        tzdata \
        ca-certificates \
        curl \
        bash \
        wget \
        bzip2 \
    && ln -snf /usr/share/zoneinfo/$TZ /etc/localtime \
    && echo $TZ > /etc/timezone \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# pydeps：Python 3.11 + GPU 依赖（体积主要在这一层，尽量少变动）
# ---------------------------------------------------------------------------
FROM base AS pydeps

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# pip 源默认腾讯云。同一台机器同一时刻拉 nvidia-cudnn-cu12（707 MB）实测：
#   腾讯 mirrors.cloud.tencent.com/pypi  7.8 MB/s
#   清华 pypi.tuna.tsinghua.edu.cn       5.4 MB/s
#   中科大 mirrors.ustc.edu.cn/pypi      索引可读但 wheel 抓取不稳定
#   阿里 mirrors.aliyun.com/pypi         当时只有约 1 MB/s，放弃
# 内网构建用 --build-arg PIP_INDEX_URL=<内部源> 覆盖。转成 ENV 才真正生效：
# pip 认 PIP_INDEX_URL 环境变量，光声明 ARG 不会改变解析源。
ARG PIP_INDEX_URL=https://mirrors.cloud.tencent.com/pypi/simple
ENV PIP_INDEX_URL=${PIP_INDEX_URL}

# torch 的 cu126 wheel 国内没有镜像：阿里 pytorch-wheels 只到 2.9.1，清华 cu126
# 目录 404。只能走 download.pytorch.org，实测约 1 MB/s —— 843 MB 要 15 分钟，
# 是全流程最慢的一段。requirements-gpu.txt 里保留官方 --extra-index-url 即因此。
# 代价可控的前提是这一层不被重复构建，见 scripts/docker/build-image.sh 的 --deps-only。

ENV CONDA_DIR=/opt/miniconda3 \
    BISHON_PY=/opt/miniconda3/envs/bishon/bin/python \
    PIP_NO_CACHE_DIR=1 \
    PIP_TIMEOUT=120 \
    PIP_RETRIES=5 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN for url in \
        https://mirrors.tuna.tsinghua.edu.cn/anaconda/miniconda/Miniconda3-latest-Linux-x86_64.sh \
        https://repo.anaconda.com/miniconda/Miniconda3-latest-Linux-x86_64.sh; do \
        echo "trying $url" && wget -q --tries=3 --timeout=60 "$url" -O /tmp/miniconda.sh && break; \
    done \
    && bash /tmp/miniconda.sh -b -p "$CONDA_DIR" \
    && rm -f /tmp/miniconda.sh \
    && "$CONDA_DIR/bin/conda" clean -afy

# 只在 conda-forge 上建环境：miniconda 新版对默认渠道（repo.anaconda.com/pkgs/*）
# 强制要求交互式接受 ToS，非交互构建会直接 CondaToSNonInteractiveError 退出。
# --override-channels 把 default 渠道整体关掉，避免任何一次解析回头撞上 ToS。
RUN for ch in \
        https://mirrors.tuna.tsinghua.edu.cn/anaconda/cloud/conda-forge \
        https://conda.anaconda.org/conda-forge; do \
        echo "trying channel $ch" && \
        "$CONDA_DIR/bin/conda" create -y -q -p /opt/miniconda3/envs/bishon \
            --override-channels -c "$ch" python=3.11 && break; \
    done \
    && /opt/miniconda3/envs/bishon/bin/python -V \
    && "$CONDA_DIR/bin/conda" clean -afy

# 依赖 = 核心层 + 单一变体。四个文件都要进上下文：脚本按 --gpu/--cpu 选路径，
# GPU 路径会装「运行时库 → 框架 wheel」两轮，并断言另一种引擎没有混进来。
#
# BISHON_VARIANT：gpu（默认）| cpu。CPU 版给没有显卡的节点用（kind 集群、
# 边缘盒子、CI）：GPU 版镜像里 paddle 链接 libcuda.so.1，在无驱动的容器里连
# import 都会失败，不是"自动回落 CPU"能救的。
ARG BISHON_VARIANT=gpu

COPY requirements.txt requirements-cpu.txt requirements-gpu.txt requirements-gpu-runtime.txt /
COPY scripts/common/install-requirements.sh /scripts/common/install-requirements.sh

RUN chmod +x /scripts/common/install-requirements.sh \
    && BISHON_PY="$BISHON_PY" bash /scripts/common/install-requirements.sh --${BISHON_VARIANT} --install-only

# 校验单独成层，且只依赖 verify_env.py：改校验逻辑只重跑这几秒，不重下载 4GB wheel。
# 构建期没有 libcuda.so.1（运行时由 nvidia-container-runtime 注入），verify_env.py
# 会识别这种情况，对 paddle/paddleocr 只校验 wheel 与核心 .so，不做 import。
COPY scripts/common/verify_env.py /scripts/common/verify_env.py
RUN BISHON_PY="$BISHON_PY" bash /scripts/common/install-requirements.sh --${BISHON_VARIANT} --verify-only

RUN SP="$CONDA_DIR/envs/bishon/lib/python3.11/site-packages" \
    && find "$SP" -name __pycache__ -type d -prune -exec rm -rf {} + \
    && find "$SP" -name "*.pyc" -delete \
    && find "$SP" -maxdepth 3 -type d -name include -prune -exec rm -rf {} + \
    && find "$SP" -maxdepth 3 -type d \( -name test -o -name tests \) -prune -exec rm -rf {} +

# ---------------------------------------------------------------------------
# frontend：Vue3 产物（app.py 只在 bishon_server/dist/bishon 存在时才挂载 /bishon）
# ---------------------------------------------------------------------------
FROM ${NODE_BASE} AS frontend

# 国内默认走 npmmirror；内网构建用 --build-arg NPM_REGISTRY=<内部源> 覆盖
ARG NPM_REGISTRY=https://registry.npmmirror.com

WORKDIR /build
COPY front_end/package.json front_end/package-lock.json ./
# lock 里 vue 3.3.13 + pinia 2.3.1 是开发机长期验证过的组合；但 pinia 2.3 声明的
# peer 是 vue ^3.5.11，npm 10 的 npm ci 默认严格校验会 ERESOLVE。放行 peer 校验，
# 装上的仍是 lock 锁定的版本，产物与开发机一致。
RUN npm ci --no-audit --no-fund --legacy-peer-deps --registry="$NPM_REGISTRY"
COPY front_end/ ./
RUN npm run build

# ---------------------------------------------------------------------------
# runtime：代码 + 环境 + 前端产物，全部固化在镜像里
# ---------------------------------------------------------------------------
FROM base AS runtime

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

COPY --from=pydeps /opt/miniconda3 /opt/miniconda3

WORKDIR /opt/bishon/app
COPY bishon_kernel ./bishon_kernel
COPY VERSION ./
COPY --from=frontend /build/dist/bishon ./bishon_kernel/bishon_server/dist/bishon
COPY docker/entrypoint.app.sh /entrypoint.sh

# CRLF 兜底：脚本在 Windows 下编辑过会带 \r，容器里报 "/usr/bin/env: 'bash\r'"
RUN sed -i 's/\r$//' /entrypoint.sh \
    && chmod +x /entrypoint.sh \
    && mkdir -p /data \
    && find /opt/bishon/app/bishon_kernel -name __pycache__ -type d -prune -exec rm -rf {} +

ENV PATH=/opt/miniconda3/envs/bishon/bin:$PATH \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    BISHON_HOME=/data \
    MODELS_DIR=/data/models \
    BISHON_PORT=8777 \
    BISHON_LOG_SINKS=stdout

ARG GIT_SHA=unknown
ARG BISHON_VERSION=2.2.0
LABEL org.opencontainers.image.title="bishon" \
      org.opencontainers.image.version="${BISHON_VERSION}" \
      org.opencontainers.image.revision="${GIT_SHA}" \
      org.opencontainers.image.description="Local-first knowledge base QA (FAISS + SQLite + FastAPI + Vue3)"

EXPOSE 8777

# /healthz 只证明进程能回包，不碰模型与 GPU；/api/health 恒 200，不能当探针。
# start-period 覆盖冷启动：torch/paddle/transformers import + Rerank/OCR 权重加载。
HEALTHCHECK --interval=30s --timeout=10s --start-period=180s --retries=3 \
    CMD curl -fsS http://localhost:8777/healthz >/dev/null || exit 1

ENTRYPOINT ["/entrypoint.sh"]

# ---------------------------------------------------------------------------
# dev：依赖层 + 挂载的代码，改代码不用重建镜像
#
#   docker build -f docker/Dockerfile.app --target dev -t bishon-dev:2.2.0 .
#   docker run --rm --gpus all --network host \
#       -v $(pwd):/opt/bishon/app -v /opt/bishon-home:/data \
#       --env-file /opt/bishon-home/.env bishon-dev:2.2.0
#
# 与 runtime 的唯一差别是"代码从哪来"：这里 /opt/bishon/app 不 COPY 代码，
# 由卷注入；依赖、entrypoint 校验（C1 契约、模型卷、端口）与生产镜像完全一致，
# 所以 dev 里跑通 = 生产镜像里能跑通。改依赖仍走 requirements + pydeps 重建。
# ---------------------------------------------------------------------------
FROM pydeps AS dev

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

WORKDIR /opt/bishon/app

COPY docker/entrypoint.app.sh /entrypoint.sh

RUN sed -i 's/\r$//' /entrypoint.sh \
    && chmod +x /entrypoint.sh \
    && mkdir -p /data

# 代码目录是宿主挂进来的：不写 .pyc，免得仓库里长出一堆 __pycache__
ENV PATH=/opt/miniconda3/envs/bishon/bin:$PATH \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    BISHON_HOME=/data \
    MODELS_DIR=/data/models \
    BISHON_PORT=8777 \
    BISHON_LOG_SINKS=stdout

EXPOSE 8777

ENTRYPOINT ["/entrypoint.sh"]
