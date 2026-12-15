#!/usr/bin/env bash
# 安装 Bishon 的 Python 依赖，支持 CPU（裸金属/无显卡默认）与 GPU（推理与 OCR 加速）两种形态。
#
#   bash scripts/common/install-requirements.sh            # CPU
#   bash scripts/common/install-requirements.sh --gpu      # GPU（WSL 或带显卡的 Linux）
#   BISHON_PY=/path/to/python bash .../install-requirements.sh --gpu
#
# 为什么不是一句 pip install：
#   requirements.txt 里是 CPU 版 paddlepaddle / faiss-cpu，PyPI 的 torch 又会解析到
#   CUDA 13 wheel。GPU 形态要替换三处，且必须"先卸后装"——opencv、paddle、nvidia-*
#   的多个变体共用同一个目录（cv2/、paddle/、nvidia/cudnn/），顺序颠倒会互删文件。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PY="${BISHON_PY:-python3}"
MODE="cpu"

for arg in "$@"; do
    case "$arg" in
        --gpu) MODE="gpu" ;;
        --cpu) MODE="cpu" ;;
        -h | --help)
            sed -n '2,9p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "未知参数: $arg" >&2
            exit 2
            ;;
    esac
done

echo "== 解释器 $("$PY" -V 2>&1) ($PY)"
echo "== 形态 $MODE"

echo "== 安装基础依赖"
"$PY" -m pip install -r "$ROOT_DIR/requirements.txt"

if [ "$MODE" = "gpu" ]; then
    echo "== 卸载与 GPU 变体冲突的包（顺序不可颠倒）"
    "$PY" -m pip uninstall -y faiss-cpu paddlepaddle opencv-python torch || true

    echo "== 安装 GPU 覆盖层"
    "$PY" -m pip install -r "$ROOT_DIR/requirements-gpu.txt"

    echo "== 清理 CUDA 13 残留（换成 cu126 torch 后旧 wheel 不会被自动移除）"
    if "$PY" -m pip show nvidia-cudnn-cu13 >/dev/null 2>&1; then
        "$PY" -m pip uninstall -y \
            nvidia-cudnn-cu13 nvidia-cusparselt-cu13 nvidia-nccl-cu13 \
            nvidia-cublas nvidia-cufft nvidia-cufile nvidia-curand \
            nvidia-cusolver nvidia-cusparse
        # cu12 与 cu13 的 wheel 共用 nvidia/ 目录，上面的卸载会连带删掉 cu12 的 .so，必须复原
        "$PY" -m pip install --no-deps --force-reinstall \
            nvidia-cudnn-cu12 nvidia-nccl-cu12 nvidia-cusparselt-cu12
    fi
fi

echo "== 校验"
"$PY" - <<'PYEOF'
import importlib
import sys

failed = []
for name in ("torch", "faiss", "cv2", "paddle", "transformers", "fastapi", "uvicorn"):
    try:
        importlib.import_module(name)
    except Exception as exc:  # noqa: BLE001 - 就是要汇总所有失败
        failed.append(f"{name}: {type(exc).__name__}: {exc}")

if failed:
    print("导入失败:")
    for line in failed:
        print("  " + line)
    sys.exit(1)

import torch

print(f"torch {torch.__version__} cuda={torch.cuda.is_available()}")

import faiss

print(f"faiss {faiss.__version__} gpus={getattr(faiss, 'get_num_gpus', lambda: 0)()}")

import paddle

print(f"paddle {paddle.__version__} cuda={paddle.device.is_compiled_with_cuda()}")

import cv2

print(f"cv2 {cv2.__version__}")
PYEOF

echo "== 完成"
