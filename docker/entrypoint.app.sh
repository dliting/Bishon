#!/usr/bin/env bash
# Bishon 镜像内启动脚本（草案，未提交）
#
# 定位：镜像 = 代码 + Python 环境；卷 = 数据（BISHON_DB / models）。
# 不做任何形态兼容：不认 /opt/bishon-home、不认落盘 .env、不猜路径。
# 路径与配置一律来自环境变量（C1 / C2 契约）。
set -euo pipefail

log() { printf '[entrypoint] %s\n' "$*"; }
die() { printf '[entrypoint] FATAL: %s\n' "$*" >&2; exit 1; }

APP_ROOT="/opt/bishon/app"
export BISHON_HOME="${BISHON_HOME:-/data}"
export MODELS_DIR="${MODELS_DIR:-$BISHON_HOME/models}"
BISHON_PORT="${BISHON_PORT:-8777}"
PY="/opt/miniconda3/envs/bishon/bin/python"

cd "$APP_ROOT"

# --- 硬前置：代码必须实现路径契约，否则拒绝启动 ------------------------------
# 不提供符号链接垫片。旧布局（数据落在代码目录下）在新镜像里没有意义：
# 容器重建即丢失，只读层上则直接写入失败。缺契约就失败并指路。
[ -x "$PY" ] || die "解释器缺失: $PY"
[ -d "$APP_ROOT/bishon_kernel" ] || die "代码缺失: $APP_ROOT/bishon_kernel"
if ! "$PY" -c "import bishon_kernel.configs.paths" >/dev/null 2>&1; then
    die "代码未实现 C1 路径契约（缺 bishon_kernel/configs/paths.py）。本镜像不做旧布局兼容，请先落地 C1/C2，见 docs/design/multimode-deployment-design.md 3.1。"
fi

# --- 模型卷检查 --------------------------------------------------------------
if [ ! -d "$MODELS_DIR" ] || [ -z "$(ls -A "$MODELS_DIR" 2>/dev/null)" ]; then
    die "MODELS_DIR 为空: $MODELS_DIR（需挂载模型卷，约 1.3GB；OCR / Rerank 依赖其中权重）"
fi

# --- 路径解析交给应用本身（唯一真相源），顺手把结果写进日志 -------------------
# 同时验证数据目录可写：mkdir 失败即退出，而不是等业务写入时才炸。
"$PY" - <<'PYEOF' || die "路径解析或数据目录准备失败，见上方错误"
import os

from bishon_kernel.configs.paths import (
    BISHON_DB_PATH,
    BISHON_LOG_PATH,
    MODELS_DIR,
    UPLOAD_ROOT_PATH,
)

for path in (BISHON_DB_PATH, BISHON_LOG_PATH):
    os.makedirs(path, exist_ok=True)
    if not os.access(path, os.W_OK):
        raise SystemExit(f"目录不可写: {path}")

print(f"[entrypoint] BISHON_DB_PATH={BISHON_DB_PATH}")
print(f"[entrypoint] BISHON_LOG_PATH={BISHON_LOG_PATH}")
print(f"[entrypoint] UPLOAD_ROOT_PATH={UPLOAD_ROOT_PATH}")
print(f"[entrypoint] MODELS_DIR={MODELS_DIR}")
PYEOF

log "启动 uvicorn :$BISHON_PORT（PID 1，收 SIGTERM 优雅退出；draining 语义见 C5）"
exec "$PY" -m uvicorn bishon_kernel.bishon_server.app:app \
    --host 0.0.0.0 \
    --port "$BISHON_PORT"
