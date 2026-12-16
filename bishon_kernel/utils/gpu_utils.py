"""GPU detection utilities: config + availability. Single entry point for all GPU-aware components."""
import ctypes
import logging
import os

logger = logging.getLogger(__name__)


def preload_cublaslt():
    """Preload libcublasLt before faiss imports.

    libcublas.so.12 (CUDA 12.5+) depends on cublasLtGetEnvironmentMode from
    libcublasLt.so.12, but the loader may resolve them in the wrong order.
    Without this, ``import faiss`` fails with
    "undefined symbol: cublasLtGetEnvironmentMode".
    """
    try:
        import nvidia.cublas.lib as cublas_dir
        cublaslt_path = os.path.join(os.path.dirname(cublas_dir.__file__), "libcublasLt.so.12")
        if os.path.exists(cublaslt_path):
            ctypes.CDLL(cublaslt_path, mode=ctypes.RTLD_GLOBAL)
    except (ImportError, OSError) as e:
        logger.warning("libcublasLt preload skipped: %s", e)


# Run at import time so any subsequent ``import faiss`` succeeds.
preload_cublaslt()

# .env is loaded centrally by bishon_kernel.configs.model_config; do not reload here.


def _config_allows(env_key):
    """Check whether the env var permits GPU use. Defaults to allowed when unset."""
    return os.getenv(env_key, "true").lower() != "false"


def can_use_faiss_gpu():
    """True when config permits AND FAISS GPU is available."""
    if not _config_allows("VECTOR_DB_USE_GPU"):
        return False
    try:
        import faiss
        return faiss.get_num_gpus() > 0
    except Exception:
        return False


def can_use_torch_gpu():
    """True when config permits AND torch CUDA is available."""
    if not _config_allows("RERANK_USE_GPU"):
        return False
    try:
        import torch
        return torch.cuda.is_available()
    except ImportError:
        return False


# paddle 默认把显存池上限设成总显存的 92%（FLAGS_fraction_of_gpu_memory_to_use），
# 而且只涨不退。16 GB 卡上 OCR 一个人就能吃到 ~15 GB，把同机的 vLLM 挤死。
# 实测 A4 页面（1240x1754）det+rec+cls+doc_ori 推理峰值约 2.2 GB：15%（2.4 GB）会顶格
# 卡住，25%（16 GB 卡上约 4 GB）有余量且不与推理服务抢满。
PADDLE_GPU_MEMORY_FRACTION = 0.25
PADDLE_FRACTION_ENV = "BISHON_PADDLE_GPU_MEM_FRACTION"
_PADDLE_FLAG = "FLAGS_fraction_of_gpu_memory_to_use"


def configure_paddle_memory_pool(fraction=None):
    """Cap paddle's GPU memory pool before its CUDA context is created.

    Must run before the first paddle GPU allocation; afterwards the flag is inert
    (paddle has already sized its arena). Returns the applied fraction, or None
    when paddle is unavailable / setting failed.
    """
    raw = fraction if fraction is not None else os.getenv(PADDLE_FRACTION_ENV, PADDLE_GPU_MEMORY_FRACTION)
    try:
        target = float(raw)
    except (TypeError, ValueError):
        logger.warning("[GPU] paddle 显存池上限不是数字: %r，回退 %s", raw, PADDLE_GPU_MEMORY_FRACTION)
        target = PADDLE_GPU_MEMORY_FRACTION
    if not 0.0 < target <= 1.0:
        clamped = min(max(target, 0.01), 1.0)
        logger.warning("[GPU] paddle 显存池上限 %s 超出 (0, 1]，按 %s 处理", target, clamped)
        target = clamped

    try:
        import paddle
    except ImportError:
        return None
    try:
        before = paddle.get_flags([_PADDLE_FLAG])[_PADDLE_FLAG]
        paddle.set_flags({_PADDLE_FLAG: target})
        after = paddle.get_flags([_PADDLE_FLAG])[_PADDLE_FLAG]
    except Exception as exc:  # noqa: BLE001 - 任何 paddle 内部错误都不应阻断 OCR
        logger.warning("[GPU] paddle 显存池上限设置失败: %s", exc)
        return None

    # 走应用统一出口，容器里才能在 docker logs 里看到（标准 logging 默认 WARNING 级）。
    try:
        from bishon_kernel.utils.custom_log import debug_logger

        debug_logger.info("[GPU] paddle 显存池上限 %.2f -> %.2f（%.0f%% 显存）", before, after, after * 100)
    except Exception:  # noqa: BLE001 - 日志失败不影响显存设置
        logger.info("[GPU] paddle 显存池上限 %.2f -> %.2f（%.0f%% 显存）", before, after, after * 100)
    return after


def can_use_ocr_gpu():
    """True when config permits OCR GPU AND paddle is compiled with CUDA.

    顺便把 paddle 显存池上限压下来（此时还没建 CUDA 上下文，flag 才有效）。
    """
    if not _config_allows("OCR_USE_GPU"):
        return False
    try:
        import paddle
    except ImportError:
        return False
    if not paddle.device.is_compiled_with_cuda():
        return False
    configure_paddle_memory_pool()
    return True
