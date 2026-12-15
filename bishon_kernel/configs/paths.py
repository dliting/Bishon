"""运行时路径契约 —— 所有运行时路径的唯一真相源（设计文档 C1）。

优先级：显式单项环境变量 > BISHON_HOME > 代码根目录默认值。
本模块不判断部署形态：裸金属、Docker、K8s 走同一套规则，形态差异全部由环境变量表达。

它同时负责加载配置文件（C2）：进程环境优先，`.env` 只补缺，文件不存在不报错。
放在这里是因为路径解析依赖配置，而调用方（sqlite / faiss / 日志）的 import 顺序不可控。
"""
from __future__ import annotations

import logging
import os

logger = logging.getLogger(__name__)

# 代码根：configs/paths.py → configs → bishon_kernel → 项目根
ROOT_PATH = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def load_env_file() -> str | None:
    """加载配置文件。返回实际加载的路径，未加载返回 None。"""
    env_file = os.getenv("BISHON_ENV_FILE") or os.path.join(ROOT_PATH, ".env")
    if not os.path.isfile(env_file):
        return None
    try:
        from dotenv import load_dotenv
    except ImportError:  # 理论上不会：python-dotenv 是必需依赖
        logger.warning("python-dotenv 未安装，跳过配置文件 %s", env_file)
        return None
    # override=False：进程环境优先，.env 只补缺。容器里配置全部来自 env，不该被文件覆盖。
    load_dotenv(env_file, override=False)
    return env_file


ENV_FILE = load_env_file()


def _resolve(env_name: str, default: str) -> str:
    raw = (os.getenv(env_name) or "").strip()
    return os.path.abspath(raw) if raw else os.path.abspath(default)


BISHON_HOME = _resolve("BISHON_HOME", ROOT_PATH)
BISHON_DB_PATH = _resolve("BISHON_DB_PATH", os.path.join(BISHON_HOME, "BISHON_DB"))
BISHON_LOG_PATH = _resolve("BISHON_LOG_PATH", os.path.join(BISHON_HOME, "logs"))
MODELS_DIR = _resolve("MODELS_DIR", os.path.join(BISHON_HOME, "models"))
UPLOAD_ROOT_PATH = _resolve("UPLOAD_ROOT_PATH", os.path.join(BISHON_DB_PATH, "content"))
FAISS_DIR = os.path.join(BISHON_DB_PATH, "faiss")


def ensure_dirs() -> None:
    """创建数据面目录。启动早期调用一次即可，重复调用无害。"""
    for path in (BISHON_DB_PATH, BISHON_LOG_PATH, UPLOAD_ROOT_PATH, FAISS_DIR):
        os.makedirs(path, exist_ok=True)


def describe() -> dict[str, str]:
    """路径解析结果，供启动日志与部署自检打印。"""
    return {
        "code root": ROOT_PATH,
        "config file": ENV_FILE or "(无，配置来自环境变量)",
        "BISHON_HOME": BISHON_HOME,
        "BISHON_DB_PATH": BISHON_DB_PATH,
        "BISHON_LOG_PATH": BISHON_LOG_PATH,
        "MODELS_DIR": MODELS_DIR,
        "UPLOAD_ROOT_PATH": UPLOAD_ROOT_PATH,
        "FAISS_DIR": FAISS_DIR,
    }


if __name__ == "__main__":  # python -m bishon_kernel.configs.paths
    width = max(len(k) for k in describe())
    for key, value in describe().items():
        print(f"{key:<{width}} : {value}")
