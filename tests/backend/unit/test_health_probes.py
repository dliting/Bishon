"""Tests for /healthz and /readyz probe endpoints (design doc C3/C4)."""
from fastapi import FastAPI
from fastapi.testclient import TestClient

from bishon_kernel.bishon_server import health as health_mod
from bishon_kernel.monitoring.status_store import (
    ALL_SERVICES,
    SERVICE_LLM,
    SERVICE_RERANK,
    SERVICE_SQLITE,
    STATUS_DISABLED,
    STATUS_HEALTHY,
    STATUS_UNHEALTHY,
    ServiceStatusStore,
)

REQUIRED_BY_DEFAULT = [name for name in ALL_SERVICES if name != SERVICE_LLM]


def build_client(with_store: bool = True) -> tuple[TestClient, ServiceStatusStore | None]:
    app   = FastAPI()
    store = ServiceStatusStore() if with_store else None
    app.include_router(health_mod.router)
    if store is not None:
        app.state.monitor_store = store
    return TestClient(app), store


def mark(store: ServiceStatusStore, services, status: str) -> None:
    for name in services:
        store.record_probe(name, status, detail=status)


class TestHealthz:
    """存活探针：只要进程能回包就算活，不依赖任何状态。"""

    def test_returns_alive(self):
        client, _ = build_client()
        resp = client.get("/healthz")
        assert resp.status_code == 200
        assert resp.json()["status"] == "alive"

    def test_works_without_monitor_store(self):
        client, _ = build_client(with_store=False)
        assert client.get("/healthz").status_code == 200

    def test_does_not_touch_probe_state(self):
        client, store = build_client()
        client.get("/healthz")
        assert all(svc.last_check == 0.0 for svc in store.get_all().values())


class TestReadyzNotReady:
    """未就绪：首轮探测没跑完、必需服务 unhealthy、或监控未初始化。"""

    def test_503_when_monitor_store_missing(self):
        client, _ = build_client(with_store=False)
        resp = client.get("/readyz")
        assert resp.status_code == 503
        assert resp.json()["status"] == "not_ready"

    def test_503_before_first_probe(self):
        """全新 store 全是 unknown：启动瞬间不能被判为就绪。"""
        client, _ = build_client()
        resp = client.get("/readyz")
        assert resp.status_code == 503
        assert sorted(resp.json()["pending"]) == sorted(REQUIRED_BY_DEFAULT)

    def test_503_when_required_service_unhealthy(self):
        client, store = build_client()
        mark(store, REQUIRED_BY_DEFAULT, STATUS_HEALTHY)
        mark(store, [SERVICE_SQLITE], STATUS_UNHEALTHY)
        resp = client.get("/readyz")
        assert resp.status_code == 503
        assert resp.json()["failed"] == [SERVICE_SQLITE]
        assert resp.json()["status"] == "not_ready"

    def test_503_when_llm_required_by_config(self, monkeypatch):
        client, store = build_client()
        mark(store, REQUIRED_BY_DEFAULT, STATUS_HEALTHY)
        mark(store, [SERVICE_LLM], STATUS_UNHEALTHY)
        monkeypatch.setenv(health_mod.REQUIRE_LLM_ENV, "1")
        resp = client.get("/readyz")
        assert resp.status_code == 503
        assert SERVICE_LLM in resp.json()["failed"]


class TestReadyzReady:
    def test_200_when_all_required_healthy(self):
        client, store = build_client()
        mark(store, REQUIRED_BY_DEFAULT, STATUS_HEALTHY)
        resp = client.get("/readyz")
        assert resp.status_code == 200
        assert resp.json()["status"] == "ready"

    def test_llm_not_required_by_default(self):
        """llm 是外部依赖，它 unhealthy 不应挡住上传/检索等能力。"""
        client, store = build_client()
        mark(store, REQUIRED_BY_DEFAULT, STATUS_HEALTHY)
        mark(store, [SERVICE_LLM], STATUS_UNHEALTHY)
        assert client.get("/readyz").status_code == 200

    def test_disabled_service_is_not_a_blocker(self):
        """RERANK_ENABLED=false 时 probe 记录 disabled，不应算失败。"""
        client, store = build_client()
        mark(store, REQUIRED_BY_DEFAULT, STATUS_HEALTHY)
        mark(store, [SERVICE_RERANK], STATUS_DISABLED)
        resp = client.get("/readyz")
        assert resp.status_code == 200
        assert resp.json()["disabled"] == [SERVICE_RERANK]

    def test_does_not_trigger_probes(self):
        """就绪判定只读缓存：一次成功判定不应刷新 last_check。"""
        client, store = build_client()
        mark(store, REQUIRED_BY_DEFAULT, STATUS_HEALTHY)
        for name in REQUIRED_BY_DEFAULT:
            store.get(name)  # 仅为保证状态写入完成
        before = {name: svc.last_check for name, svc in store.get_all().items()}
        client.get("/readyz")
        after = {name: svc.last_check for name, svc in store.get_all().items()}
        assert before == after


class TestRequiredServices:
    def test_default_excludes_llm(self, monkeypatch):
        monkeypatch.delenv(health_mod.REQUIRE_LLM_ENV, raising=False)
        assert SERVICE_LLM not in health_mod.required_services()

    def test_flag_adds_llm(self, monkeypatch):
        monkeypatch.setenv(health_mod.REQUIRE_LLM_ENV, "1")
        assert SERVICE_LLM in health_mod.required_services()

    def test_explicit_zero_keeps_llm_out(self, monkeypatch):
        monkeypatch.setenv(health_mod.REQUIRE_LLM_ENV, "0")
        assert SERVICE_LLM not in health_mod.required_services()


class TestAppWiring:
    """真实应用必须挂上这两个端点（防止只在测试 app 里存在）。

    按 HTTP 行为断言，不看 app.routes：FastAPI 0.168 起 include_router 改为惰性注册，
    routes 列表里只剩 _IncludedRouter 包装对象，按结构断言会随版本漂移。
    """

    def test_real_app_serves_probe_routes(self):
        from bishon_kernel.bishon_server.app import app

        client = TestClient(app)
        assert client.get("/healthz").status_code == 200
        # lifespan 未跑 → 监控未初始化 → 503，但能回 503 就说明路由存在（不是 404）
        assert client.get("/readyz").status_code == 503

    def test_api_health_reports_initializing_when_monitoring_absent(self):
        """/api/health 在监控未初始化时必须报 503 initializing，不能假报 200 ok。"""
        from bishon_kernel.bishon_server.app import app

        resp = TestClient(app).get("/api/health")
        assert resp.status_code == 503
        assert resp.json()["status"] == "initializing"
