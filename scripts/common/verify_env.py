#!/usr/bin/env python
"""校验依赖是否装对：引擎唯一性 + 关键模块可导入。

单独成文件（而不是内联在 install-requirements.sh 里）是为了让镜像构建能把
"安装"和"校验"分成两层：改校验逻辑只重跑几秒的校验层，不重下载 4GB wheel。

用法：  python verify_env.py --mode gpu|cpu
"""
from __future__ import annotations

import argparse
import ctypes
import importlib
import importlib.util
import sys
import sysconfig
from importlib import metadata
from pathlib import Path


def check_engine_uniqueness(mode: str) -> list[str]:
    """同一引擎只允许存在一个 distribution：CPU/GPU 版共用目录，会互相覆盖文件。"""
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
    return problems


def cuda_driver_present() -> bool:
    try:
        ctypes.CDLL("libcuda.so.1")
        return True
    except OSError:
        return False


def check_imports(mode: str, have_driver: bool) -> tuple[list[str], list[str]]:
    """返回 (problems, log_lines)。

    镜像构建期没有 GPU 驱动（libcuda.so.1 由 nvidia-container-runtime 在运行时注入），
    paddle / paddleocr 的 import 必然失败。这种环境下只校验"包在、wheel 是 GPU 版"，
    不在构建期伪判失败；真机（有驱动）上仍然做完整 import。
    """
    problems: list[str] = []
    logs: list[str] = []
    driver_dependent = {"paddle", "paddleocr"}

    for name in ("torch", "faiss", "cv2", "paddle", "paddleocr", "transformers", "fastapi", "uvicorn"):
        if name in driver_dependent and not have_driver:
            if importlib.util.find_spec(name) is None:
                problems.append(f"{name}: 未安装（find_spec 找不到）")
            continue
        try:
            importlib.import_module(name)
        except Exception as exc:  # noqa: BLE001 - 汇总所有失败
            problems.append(f"{name}: {type(exc).__name__}: {exc}")

    if not have_driver:
        logs.append("(无 libcuda.so.1：构建期环境，paddle/paddleocr 跳过运行时导入校验)")

    import torch

    logs.append(f"torch {torch.__version__} cuda_build={torch.version.cuda}")
    if mode == "gpu" and not torch.version.cuda:
        problems.append("GPU 形态需要 CUDA 版 torch，当前是 CPU 版")

    if have_driver:
        import paddle

        compiled_with_cuda = paddle.device.is_compiled_with_cuda()
        logs.append(f"paddle {paddle.__version__} cuda_build={compiled_with_cuda}")
        if mode == "gpu" and not compiled_with_cuda:
            problems.append("GPU 形态需要 CUDA 版 paddle，当前是 CPU 版")
    else:
        dists = {d.metadata["Name"].lower().replace("_", "-") for d in metadata.distributions()}
        want = "paddlepaddle-gpu" if mode == "gpu" else "paddlepaddle"
        if want not in dists:
            problems.append(f"缺少 {want}（已装 paddle 系: {sorted(d for d in dists if d.startswith('paddle'))}）")
        site_packages = Path(sysconfig.get_paths()["purelib"])
        if not list(site_packages.glob("paddle/base/libpaddle*.so")):
            problems.append(f"paddle 核心库缺失：{site_packages}/paddle/base/libpaddle*.so")
        else:
            logs.append(f"{want} wheel 就位（构建期不做 import）")

    import faiss

    logs.append(f"faiss {faiss.__version__} gpus={getattr(faiss, 'get_num_gpus', lambda: 0)()}")

    import cv2

    logs.append(f"cv2 {cv2.__version__}")
    return problems, logs


def main() -> int:
    parser = argparse.ArgumentParser(description="校验 Bishon 的 Python 依赖")
    parser.add_argument("--mode", choices=("cpu", "gpu"), required=True)
    args = parser.parse_args()

    print("== 排他校验（同一引擎只允许存在一个 distribution）")
    problems = check_engine_uniqueness(args.mode)
    if problems:
        print("校验失败:")
        for line in problems:
            print("  - " + line)
        return 1
    print("  引擎分布正确")

    print("== 功能校验")
    have_driver = cuda_driver_present()
    problems, logs = check_imports(args.mode, have_driver)
    for line in logs:
        print("  " + line)

    if problems:
        print("校验失败:")
        for line in problems:
            print("  - " + line)
        return 1

    print(f"== 完成（{args.mode}）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
