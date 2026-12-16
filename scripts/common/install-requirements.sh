#!/usr/bin/env bash
# 安装 Bishon 的 Python 依赖：核心依赖 + 一个形态变体（CPU 或 GPU）。
#
#   bash scripts/common/install-requirements.sh            # CPU：安装 + 校验
#   bash scripts/common/install-requirements.sh --gpu      # GPU（WSL 或带显卡的 Linux）
#   BISHON_PY=/path/to/python bash .../install-requirements.sh --gpu
#
# 为什么分层：paddle / faiss / torch 的 CPU 与 GPU 版是两个不同的 distribution，
# 装在同一环境里会各自往同一目录写文件（paddle/、cv2/、nvidia/），谁也说不清最后
# 留下的是哪一份。所以核心依赖与引擎变体分开，一次只装一种。
#
# GPU 形态分三步：运行时库（正常解析）→ 框架 wheel（--no-deps）→ 校验。
# 原因见 requirements-gpu.txt：三个框架对 cudnn / nccl / cusparselt 的硬 pin 互斥。
#
# --install-only / --verify-only 把两步拆开，供镜像构建复用缓存：
# 只有依赖清单变化才重装（几十分钟），改校验逻辑只重跑校验层（几秒）。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PY="${BISHON_PY:-python3}"
MODE="cpu"
PHASE="all"        # all | install | verify

for arg in "$@"; do
    case "$arg" in
        --gpu)          MODE="gpu" ;;
        --cpu)          MODE="cpu" ;;
        --install-only) PHASE="install" ;;
        --verify-only)  PHASE="verify" ;;
        -h | --help)
            sed -n '2,18p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "未知参数: $arg" >&2
            exit 2
            ;;
    esac
done

VARIANT_FILE="$ROOT_DIR/requirements-$MODE.txt"
GPU_RUNTIME_FILE="$ROOT_DIR/requirements-gpu-runtime.txt"
[ -f "$VARIANT_FILE" ] || { echo "缺少变体文件: $VARIANT_FILE" >&2; exit 1; }

echo "== 解释器 $(command -v "$PY" 2>/dev/null || echo "$PY")：$("$PY" -V 2>&1)"
echo "== 形态 $MODE，阶段 $PHASE"

# ---------------------------------------------------------------------------
# 安装
# ---------------------------------------------------------------------------
if [ "$PHASE" != "verify" ]; then
    if [ -z "${CONDA_PREFIX:-}${VIRTUAL_ENV:-}" ] && [ "$PHASE" = "all" ]; then
        echo "!! 警告：当前不在 conda / venv 内，依赖会装进该解释器所属的环境。" >&2
        echo "!! 请用 BISHON_PY=<env>/bin/python 指定，或先 conda activate。" >&2
    fi

    echo "== 安装核心依赖 (requirements.txt)"
    "$PY" -m pip install -r "$ROOT_DIR/requirements.txt"

    if [ "$MODE" = "gpu" ]; then
        [ -f "$GPU_RUNTIME_FILE" ] || { echo "缺少 GPU 运行时依赖文件: $GPU_RUNTIME_FILE" >&2; exit 1; }
        echo "== 安装 GPU 运行时库 (requirements-gpu-runtime.txt，走主镜像)"
        "$PY" -m pip install -r "$GPU_RUNTIME_FILE"
        echo "== 安装 GPU 框架 wheel (requirements-gpu.txt，--no-deps)"
        "$PY" -m pip install --no-deps -r "$ROOT_DIR/requirements-gpu.txt"
    else
        echo "== 安装 CPU 变体 (requirements-cpu.txt)"
        "$PY" -m pip install -r "$VARIANT_FILE"
    fi
fi

[ "$PHASE" = "install" ] && { echo "== 安装完成（未校验）"; exit 0; }

exec "$PY" "$ROOT_DIR/scripts/common/verify_env.py" --mode "$MODE"
