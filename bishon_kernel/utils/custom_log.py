"""应用日志：出口由 BISHON_LOG_SINKS 决定（设计文档 C6）。

sink 取值（逗号分隔）：
    file      默认。写 BISHON_LOG_PATH 下的 debug_logs/ 与 qa_logs/，按天轮转
    stdout    容器/编排环境。输出到标准输出，由 docker logs / kubectl logs 收集

qa_logger（问答审计）无条件保留 file sink：即使配置成 stdout，审计记录也不能因为
容器重建而消失。debug_logger 严格按 sinks 走，容器里只留 stdout 才不会双写。
"""
import logging
import os
import sys
from logging.handlers import TimedRotatingFileHandler

from bishon_kernel.configs.paths import BISHON_LOG_PATH

DEBUG_BACKUP_DAYS = 30
QA_BACKUP_DAYS = 60

_RAW_SINKS = os.getenv("BISHON_LOG_SINKS") or "file"
LOG_SINKS = {sink.strip().lower() for sink in _RAW_SINKS.split(",") if sink.strip()} or {"file"}
_UNKNOWN_SINKS = LOG_SINKS - {"file", "stdout"}

debug_log_folder = os.path.join(BISHON_LOG_PATH, "debug_logs")
qa_log_folder = os.path.join(BISHON_LOG_PATH, "qa_logs")

qa_logger = logging.getLogger("qa_logger")
debug_logger = logging.getLogger("debug_logger")
qa_logger.setLevel(logging.INFO)
debug_logger.setLevel(logging.INFO)

# Compat for the uvicorn worker environment
if "UVICORN_WORKER_ID" in os.environ:
    process_type = f'Worker-{os.environ["UVICORN_WORKER_ID"]}'
elif "SANIC_WORKER_NAME" in os.environ:
    process_type = os.environ["SANIC_WORKER_NAME"]
else:
    process_type = "MainProcess"

debug_formatter = logging.Formatter(
    f"%(asctime)s - [PID: %(process)d][{process_type}] - "
    f"[Function: %(funcName)s] - %(levelname)s - %(message)s"
)
qa_formatter = logging.Formatter("%(asctime)s %(message)s")


def _file_handler(folder: str, filename: str, backup_days: int, formatter) -> logging.Handler:
    os.makedirs(folder, exist_ok=True)
    handler = TimedRotatingFileHandler(
        os.path.join(folder, filename),
        when="midnight",
        interval=1,
        backupCount=backup_days,
        encoding="utf-8",
    )
    handler.setFormatter(formatter)
    return handler


def _stdout_handler(formatter, stream) -> logging.Handler:
    handler = logging.StreamHandler(stream)
    handler.setFormatter(formatter)
    return handler


if "stdout" in LOG_SINKS:
    # Windows 控制台默认 GBK，日志里有中文/符号时会抛 UnicodeEncodeError。
    # 只调整编码与错误策略，不改变流向（仍是 fd 1，容器日志驱动照常收集）。
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass
    debug_logger.addHandler(_stdout_handler(debug_formatter, sys.stdout))
    qa_logger.addHandler(_stdout_handler(qa_formatter, sys.stdout))

if _UNKNOWN_SINKS:
    debug_logger.warning("忽略未知 BISHON_LOG_SINKS 项: %s", sorted(_UNKNOWN_SINKS))

if "file" in LOG_SINKS:
    debug_logger.addHandler(
        _file_handler(debug_log_folder, "debug.log", DEBUG_BACKUP_DAYS, debug_formatter)
    )

# 审计日志恒定落盘，与 sinks 无关
qa_logger.addHandler(_file_handler(qa_log_folder, "qa.log", QA_BACKUP_DAYS, qa_formatter))
