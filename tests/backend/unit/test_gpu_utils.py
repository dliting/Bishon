"""gpu_utils 的 GPU 池上限逻辑（用假 paddle 模块，不依赖真实 GPU）。"""

import sys
import types

import pytest

from bishon_kernel.utils import gpu_utils


def _install_fake_paddle(monkeypatch, cuda=True, initial=0.92, fail_set=False):
    """塞一个最小 paddle 到 sys.modules，返回它维护的 flag 状态。"""
    state = {gpu_utils._PADDLE_FLAG: initial}
    mod = types.ModuleType("paddle")

    def get_flags(keys):
        return {k: state[k] for k in keys}

    def set_flags(mapping):
        if fail_set:
            raise RuntimeError("boom")
        state.update(mapping)

    device = types.SimpleNamespace(
        is_compiled_with_cuda=lambda: cuda,
        set_device=lambda *a, **k: None,
    )
    mod.get_flags = get_flags
    mod.set_flags = set_flags
    mod.device = device
    monkeypatch.setitem(sys.modules, "paddle", mod)
    return state


@pytest.fixture(autouse=True)
def _clean_env(monkeypatch):
    monkeypatch.delenv(gpu_utils.PADDLE_FRACTION_ENV, raising=False)
    monkeypatch.delenv("OCR_USE_GPU", raising=False)


def test_defaults_to_module_constant(monkeypatch):
    state = _install_fake_paddle(monkeypatch)
    applied = gpu_utils.configure_paddle_memory_pool()
    assert applied == pytest.approx(gpu_utils.PADDLE_GPU_MEMORY_FRACTION)
    assert state[gpu_utils._PADDLE_FLAG] == pytest.approx(gpu_utils.PADDLE_GPU_MEMORY_FRACTION)


def test_env_var_overrides_default(monkeypatch):
    state = _install_fake_paddle(monkeypatch)
    monkeypatch.setenv(gpu_utils.PADDLE_FRACTION_ENV, "0.3")
    assert gpu_utils.configure_paddle_memory_pool() == pytest.approx(0.3)
    assert state[gpu_utils._PADDLE_FLAG] == pytest.approx(0.3)


def test_explicit_argument_beats_env(monkeypatch):
    _install_fake_paddle(monkeypatch)
    monkeypatch.setenv(gpu_utils.PADDLE_FRACTION_ENV, "0.3")
    assert gpu_utils.configure_paddle_memory_pool(0.05) == pytest.approx(0.05)


def test_non_numeric_env_falls_back_to_default(monkeypatch):
    _install_fake_paddle(monkeypatch)
    monkeypatch.setenv(gpu_utils.PADDLE_FRACTION_ENV, "not-a-number")
    assert gpu_utils.configure_paddle_memory_pool() == pytest.approx(
        gpu_utils.PADDLE_GPU_MEMORY_FRACTION
    )


@pytest.mark.parametrize("bad, expected", [(5.0, 1.0), (-1.0, 0.01), (0, 0.01)])
def test_out_of_range_is_clamped(monkeypatch, bad, expected):
    _install_fake_paddle(monkeypatch)
    assert gpu_utils.configure_paddle_memory_pool(bad) == pytest.approx(expected)


def test_set_flags_failure_does_not_raise(monkeypatch):
    _install_fake_paddle(monkeypatch, fail_set=True)
    assert gpu_utils.configure_paddle_memory_pool() is None


def test_missing_paddle_returns_none(monkeypatch):
    monkeypatch.setitem(sys.modules, "paddle", None)
    assert gpu_utils.configure_paddle_memory_pool() is None


def test_can_use_ocr_gpu_caps_pool_when_enabled(monkeypatch):
    state = _install_fake_paddle(monkeypatch)
    assert gpu_utils.can_use_ocr_gpu() is True
    assert state[gpu_utils._PADDLE_FLAG] == pytest.approx(gpu_utils.PADDLE_GPU_MEMORY_FRACTION)


def test_can_use_ocr_gpu_respects_disable_switch(monkeypatch):
    state = _install_fake_paddle(monkeypatch)
    monkeypatch.setenv("OCR_USE_GPU", "false")
    assert gpu_utils.can_use_ocr_gpu() is False
    assert state[gpu_utils._PADDLE_FLAG] == pytest.approx(0.92)  # 未被动过


def test_can_use_ocr_gpu_false_without_cuda(monkeypatch):
    state = _install_fake_paddle(monkeypatch, cuda=False)
    assert gpu_utils.can_use_ocr_gpu() is False
    assert state[gpu_utils._PADDLE_FLAG] == pytest.approx(0.92)
