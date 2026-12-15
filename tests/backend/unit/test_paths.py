"""Tests for configs/paths.py — 路径契约（设计文档 C1）。"""
import importlib
import os
import sys

import pytest

from bishon_kernel.configs import paths as paths_mod

_PATH_VARS = ("BISHON_HOME", "BISHON_DB_PATH", "BISHON_LOG_PATH", "MODELS_DIR", "UPLOAD_ROOT_PATH")


def _clear_path_vars(monkeypatch):
    for key in list(os.environ):
        if key.startswith("BISHON_") or key in _PATH_VARS:
            monkeypatch.delenv(key, raising=False)


@pytest.fixture
def apply_env(monkeypatch):
    """按需设置环境变量并重新加载模块；测试结束后恢复原环境与原模块状态。"""
    original = {k: v for k, v in os.environ.items() if k.startswith("BISHON_") or k in _PATH_VARS}

    def _apply(**env):
        _clear_path_vars(monkeypatch)
        for key, value in env.items():
            monkeypatch.setenv(key, value)
        return importlib.reload(paths_mod)

    yield _apply

    _clear_path_vars(monkeypatch)
    for key, value in original.items():
        monkeypatch.setenv(key, value)
    importlib.reload(paths_mod)


class TestDefaults:
    """没有任何环境变量时，行为必须与改造前完全一致（数据落在代码目录下）。"""

    def test_home_defaults_to_code_root(self, apply_env):
        mod = apply_env()
        assert mod.BISHON_HOME == mod.ROOT_PATH

    def test_all_paths_under_code_root(self, apply_env):
        mod = apply_env()
        root = mod.ROOT_PATH
        assert mod.BISHON_DB_PATH == os.path.join(root, "BISHON_DB")
        assert mod.BISHON_LOG_PATH == os.path.join(root, "logs")
        assert mod.MODELS_DIR == os.path.join(root, "models")
        assert mod.UPLOAD_ROOT_PATH == os.path.join(root, "BISHON_DB", "content")
        assert mod.FAISS_DIR == os.path.join(root, "BISHON_DB", "faiss")

    def test_env_file_points_to_code_root(self, apply_env):
        mod = apply_env()
        assert mod.ENV_FILE == os.path.join(mod.ROOT_PATH, ".env")

    def test_root_path_ends_with_repo_markers(self, apply_env):
        mod = apply_env()
        assert mod.ROOT_PATH.endswith("main")
        assert os.path.isdir(os.path.join(mod.ROOT_PATH, "bishon_kernel"))


class TestBishonHome:
    """单变量统辖数据面：容器里只需要传 BISHON_HOME。"""

    def test_home_moves_entire_data_plane(self, apply_env, tmp_path):
        home = str(tmp_path / "data")
        mod = apply_env(BISHON_HOME=home)
        assert mod.BISHON_DB_PATH == os.path.join(home, "BISHON_DB")
        assert mod.BISHON_LOG_PATH == os.path.join(home, "logs")
        assert mod.MODELS_DIR == os.path.join(home, "models")
        assert mod.UPLOAD_ROOT_PATH == os.path.join(home, "BISHON_DB", "content")
        assert mod.FAISS_DIR == os.path.join(home, "BISHON_DB", "faiss")

    def test_home_does_not_move_code(self, apply_env, tmp_path):
        root_before = paths_mod.ROOT_PATH
        mod = apply_env(BISHON_HOME=str(tmp_path / "data"))
        assert mod.ROOT_PATH == root_before


class TestPrecedence:
    """显式单项变量 > BISHON_HOME > 代码根目录。"""

    def test_db_path_overrides_home(self, apply_env, tmp_path):
        home = str(tmp_path / "data")
        db = str(tmp_path / "elsewhere" / "db")
        mod = apply_env(BISHON_HOME=home, BISHON_DB_PATH=db)
        assert mod.BISHON_DB_PATH == db
        # 派生项跟随被覆盖的 DB 路径
        assert mod.FAISS_DIR == os.path.join(db, "faiss")
        assert mod.UPLOAD_ROOT_PATH == os.path.join(db, "content")

    def test_log_path_overrides_home(self, apply_env, tmp_path):
        home = str(tmp_path / "data")
        logs = str(tmp_path / "var-log")
        mod = apply_env(BISHON_HOME=home, BISHON_LOG_PATH=logs)
        assert mod.BISHON_LOG_PATH == logs

    def test_models_dir_overrides_home(self, apply_env, tmp_path):
        home = str(tmp_path / "data")
        models = str(tmp_path / "shared-models")
        mod = apply_env(BISHON_HOME=home, MODELS_DIR=models)
        assert mod.MODELS_DIR == models

    def test_upload_root_path_overrides_derived(self, apply_env, tmp_path):
        upload = str(tmp_path / "uploads")
        mod = apply_env(BISHON_HOME=str(tmp_path / "data"), UPLOAD_ROOT_PATH=upload)
        assert mod.UPLOAD_ROOT_PATH == upload


class TestEnsureDirs:
    def test_creates_writable_directories(self, apply_env, tmp_path):
        home = tmp_path / "fresh"
        mod = apply_env(BISHON_HOME=str(home))
        mod.ensure_dirs()
        for path in (
            mod.BISHON_DB_PATH,
            mod.BISHON_LOG_PATH,
            mod.UPLOAD_ROOT_PATH,
            mod.FAISS_DIR,
        ):
            assert os.path.isdir(path), path

    def test_never_creates_models_dir(self, apply_env, tmp_path):
        """models 是输入（卷挂载，可能只读），不能由应用创建：只读卷上 makedirs 会失败。"""
        home = tmp_path / "fresh"
        mod = apply_env(BISHON_HOME=str(home))
        mod.ensure_dirs()
        assert not os.path.exists(mod.MODELS_DIR)

    def test_idempotent(self, apply_env, tmp_path):
        mod = apply_env(BISHON_HOME=str(tmp_path / "fresh"))
        mod.ensure_dirs()
        mod.ensure_dirs()  # 第二次不应抛异常


class TestEnvFile:
    """配置文件：不存在不报错，存在则补缺（C2）。"""

    def test_returns_none_when_file_missing(self, monkeypatch, tmp_path):
        monkeypatch.setenv("BISHON_ENV_FILE", str(tmp_path / "absent.env"))
        assert paths_mod.load_env_file() is None

    def test_loads_existing_file(self, monkeypatch, tmp_path):
        env_file = tmp_path / "test.env"
        env_file.write_text("BISHON_TEST_ONLY_KEY=value\n", encoding="utf-8")
        monkeypatch.setenv("BISHON_ENV_FILE", str(env_file))
        monkeypatch.delenv("BISHON_TEST_ONLY_KEY", raising=False)
        try:
            assert paths_mod.load_env_file() == str(env_file)
            assert os.environ["BISHON_TEST_ONLY_KEY"] == "value"
        finally:
            os.environ.pop("BISHON_TEST_ONLY_KEY", None)

    def test_missing_dotenv_does_not_crash(self, monkeypatch, tmp_path):
        """python-dotenv 缺失时降级为"只读环境变量"，不应中断启动。"""
        env_file = tmp_path / "test.env"
        env_file.write_text("X=1\n", encoding="utf-8")
        monkeypatch.setenv("BISHON_ENV_FILE", str(env_file))
        monkeypatch.setitem(sys.modules, "dotenv", None)
        assert paths_mod.load_env_file() is None


class TestDescribe:
    def test_contains_every_documented_key(self, apply_env, tmp_path):
        mod = apply_env(BISHON_HOME=str(tmp_path / "data"))
        info = mod.describe()
        for key in (
            "BISHON_HOME",
            "BISHON_DB_PATH",
            "BISHON_LOG_PATH",
            "MODELS_DIR",
            "UPLOAD_ROOT_PATH",
            "FAISS_DIR",
        ):
            assert info[key] == getattr(mod, key)

    def test_renders_without_exception(self, apply_env):
        mod = apply_env()
        text = mod.describe()
        assert "BISHON_DB_PATH" in str(text)
