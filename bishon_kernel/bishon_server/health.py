"""编排系统用的探针端点：/healthz（存活）与 /readyz（就绪）。

与应用层 /api/health 的分工：
    /api/health  给人和运维看的面板：7 个子服务明细、队列深度、版本、运行时长，恒 200；
    /healthz     存活：进程还能调度请求就算活。只读内存，不触发探测、不 import 重依赖；
    /readyz      就绪：只看后台探测写下的状态快照（不主动探测），回答"现在能否接流量"。

为什么不复用 /api/health：
    它恒返回 200 —— 当存活探针用，等于探针永远成功，进程假死也不会被重启；
    当就绪探针用，启动瞬间 7 个服务全是 unknown 却仍返回 ok，会被过早放流量。
"""
import os

from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse

from bishon_kernel.monitoring.status_store import (
    ALL_SERVICES,
    SERVICE_LLM,
    STATUS_DISABLED,
    STATUS_HEALTHY,
    STATUS_UNKNOWN,
)

router = APIRouter()

# 就绪门禁是否把 llm 当必需项。默认不算：模型服务是外部依赖（vLLM / Ollama），
# 它挂了不代表本服务不能提供上传、解析、检索等非问答能力；GPU 节点上也常有
# "应用先起、模型后加载"的窗口。部署方需要严格门禁时设 BISHON_READY_REQUIRE_LLM=1。
REQUIRE_LLM_ENV = "BISHON_READY_REQUIRE_LLM"


def required_services() -> list[str]:
    """参与就绪判定的服务列表（默认排除 llm）。"""
    required = [name for name in ALL_SERVICES if name != SERVICE_LLM]
    if os.getenv(REQUIRE_LLM_ENV, "0").strip() == "1":
        required.append(SERVICE_LLM)
    return required


@router.get("/healthz")
async def healthz():
    """存活探针：能返回就说明事件循环还在正常调度请求。"""
    return {"status": "alive"}


@router.get("/readyz")
async def readyz(request: Request):
    """就绪探针：首轮探测完成、且必需服务无 unhealthy 时返回 200，否则 503。"""
    store = getattr(request.app.state, "monitor_store", None)
    if store is None:
        return JSONResponse(
            {"status": "not_ready", "reason": "monitoring not initialized"},
            status_code=503,
        )

    snapshot = store.get_all()
    required = required_services()
    pending = [name for name in required if snapshot[name].status == STATUS_UNKNOWN]
    failed = [
        name
        for name in required
        if snapshot[name].status not in (STATUS_HEALTHY, STATUS_UNKNOWN, STATUS_DISABLED)
    ]
    disabled = [name for name in required if snapshot[name].status == STATUS_DISABLED]

    if pending or failed:
        return JSONResponse(
            {"status": "not_ready", "pending": pending, "failed": failed, "disabled": disabled},
            status_code=503,
        )

    return {"status": "ready", "disabled": disabled}
