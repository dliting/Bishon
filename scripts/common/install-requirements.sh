#!/usr/bin/env bash
# 安装 Bishon 的 Python 依赖：核心依赖 + 一个形态变体（CPU 或 GPU）。
#
#   bash scripts/common/install-requirements.sh            # CPU
#   bash scripts/common/install-requirements.sh --gpu      # GPU（WSL 或带显卡的 Linux）
#   BISHON_PY=/path/to/python bash .../install-requirements.sh --gpu
#
# 为什么分层：paddle / faiss / torch 的 CPU 与 GPU 版是两个不同的 distribution，
# 装在同一环境里会各自往同一目录写文件（paddle/、cv2/、nvidia/），谁也说不清最后
# 留下的是哪一份。所以核心依赖与引擎变体分开，一次只装一种。
#
# GPU 形态分三步：运行时库（正常解析）→ 框架 wheel（--no-deps）→ 校验。
# 原因见 requirements-gpu.txt：三个框架对 cudnn / nccl / cusparselt 的硬 pin 互斥。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PY="${BISHON_PY:-python3}"
MODE="cpu"

for arg in "$@"; do
    case "$arg" in
        --gpu) MODE="gpu" ;;
        --cpu) MODE="cpu" ;;
        -h | --help)
            sed -n '2,10p' "${BASH_SOURCE[0]}"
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
echo "== 形态 $MODE"
if [ -z "${CONDA_PREFIX:-}${VIRTUAL_ENV:-}" ]; then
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

echo "== 排他校验（同一引擎只允许存在一个 distribution）"
"$PY" - "$MODE" <<'PYEOF'
import sys
from importlib import metadata

mode = sys.argv[1]
pairs = [("paddlepaddle", "paddlepaddle-gpu"), ("faiss-cpu", "faiss-gpu-cu12")]
installed = {d.metadata["Name"].lower().replace("_", "-") for d in metadata.distributions()}
problems = []
for cpu_name, gpu_name in pairs:
    have = [n for n in (cpu_name, gpu_name) if n in installed]
    if len(have) > 1:
        problems.append(f"{cpu_name} 与 {gpu_name} 同时存在——两者共用目录，会互相覆盖文件")
    elif not have:
        problems.append(f"{cpu_name} / {gpu_name} 都不存在，{mode} 形态缺引擎")
    else:
        want = gpu_name if mode == "gpu" else cpu_name
        if have[0] != want:
            problems.append(f"{mode} 形态需要 {want}，实际是 {have[0]}")

if problems:
    print("校验失败:")
    for line in problems:
        print("  - " + line)
    sys.exit(1)
print("  引擎分布正确")
PYEOF

echo "== 功能校验"
"$PY" - "$MODE" <<'PYEOF'
import importlib
import sys

mode = sys.argv[1]
failed = []
for name in ("torch", "faiss", "cv2", "paddle", "paddleocr", "transformers", "fastapi", "uvicorn"):
    try:
        importlib.import_module(name)
    except Exception as exc:  # noqa: BLE001 - 汇总所有失败
        failed.append(f"{name}: {type(exc).__name__}: {exc}")

if failed:
    print("导入失败:")
    for line in failed:
        print("  " + line)
    sys.exit(1)

import torch

print(f"  torch {torch.__version__} cuda_build={torch.version.cuda}")
# 构建期没有 GPU，只能校验"编进了 CUDA"，不能校验 is_available()
if mode == "gpu" and not torch.version.cuda:
    failed.append("GPU 形态需要 CUDA 版 torch，当前是 CPU 版")

import paddle

compiled_with_cuda = paddle.device.is_compiled_with_cuda()
print(f"  paddle {paddle.__version__} cuda_build={compiled_with_cuda}")
if mode == "gpu" and not compiled_with_cuda:
    failed.append("GPU 形态需要 CUDA 版 paddle，当前是 CPU 版")

import faiss

print(f"  faiss {faiss.__version__} gpus={getattr(faiss, 'get_num_gpus', lambda: 0)()}")

import cv2

print(f"  cv2 {cv2.__version__}")

if failed:
    print("校验失败:")
    for line in failed:
        print("  " + line)
    sys.exit(1)
PYEOF

echo "== 完成（$MODE）"
