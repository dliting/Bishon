# Bishon 多形态部署适配设计（裸金属 / Docker / Kubernetes）

| 项目 | 内容 |
|---|---|
| 状态 | 草案（Draft），未实施 |
| 适用版本 | 2.2.0 |
| 目标读者 | 维护者、部署脚本开发者、K8s 使用者 |

## 概述

让同一份代码同时支持 **裸金属 / Docker / Kubernetes** 三种部署形态，三者共用一条主干，不产生三份平行实现。

本文只描述设计，不含代码改动。所有行号以 v2.2.0 的 `main` 分支为准。

### 三条硬约束

| # | 约束 | 判定方式 |
|---|---|---|
| 1 | 不破坏裸金属 | 不设任何新环境变量时，行为与今天完全一致 |
| 2 | 不破坏 Docker | `deploy.sh` 的 `docker-online` / `docker-offline` 流程照旧可用 |
| 3 | 应用零感知形态 | `bishon_kernel/` 内不出现任何"我是不是在 K8s 里"的判断 |

### 判别标准

> **新增一种部署形态时，只准写脚本和清单，不准改 `bishon_kernel/`。**

做不到，说明契约没抽干净，形态会重新分裂。

### 范围

**做**：路径契约、配置来源合并、健康探针端点、生命周期、日志出口、单实例保护、部署清单、三形态回归门禁。

**不做**：多副本共享存储、HA、多租户隔离、K8s 原生状态（CRD/Operator）、外部向量库替换。

---

## 1. 现状诊断

### 1.1 代码事实

| 位置 | 事实 | 问题 |
|---|---|---|
| `bishon_kernel/configs/model_config.py:17` | `UPLOAD_ROOT_PATH = root_path/BISHON_DB/content` | 数据落在代码根下 |
| `model_config.py:24` | `models_dir = os.getenv("MODELS_DIR", root_path/models)` | **已经是正确写法**，可作范式 |
| `bishon_kernel/connector/database/sqlite/sqlite_client.py:9` | `DB_DIR = root_path/BISHON_DB` | 同上 |
| `bishon_kernel/connector/database/faiss/faiss_client.py:36` | `FAISS_DIR = root_path/BISHON_DB/faiss` | 同上 |
| `bishon_kernel/utils/custom_log.py:10-11` | 日志目录 = `root_path/logs/{debug_logs,qa_logs}` | 同上 |
| `custom_log.py:31,42` | 两个 `TimedRotatingFileHandler` | 只写文件，无 stdout |
| `bishon_kernel/bishon_server/handler.py:80` | 唯一健康端点 `GET /api/health` | 永远返回 200 + body 报告 |
| `bishon_kernel/bishon_server/app.py:12` | `sys.path.append(root_dir)` | 依赖目录层级 |
| `app.py:78` | `executor.shutdown(wait=True)` | 停机无上界 |
| `app.py:116` | `uvicorn.run(..., port=8777)` | 端口硬编码 |
| `bishon_kernel/monitoring/health_checker.py:18` | `CHECK_INTERVAL_SECONDS = 60` | 周期硬编码 |
| `docker/entrypoint.sh:25-28` | 硬校验 `python-env/bin`、`.env`、`bishon_kernel`、`models` | 与 Docker 形态强绑定 |
| `scripts/bare-metal/start.sh:93` | `setsid nohup uvicorn ... --port 8777` | 无重启策略、端口硬编码 |
| `scripts/docker/start.sh:124,130` | `-p 8777:8777`、`--name bishon` | 容器名与端口硬编码 |
| `scripts/docker/start.sh` | 内嵌约 80 行健康检查（180s 轮询 + 静态资源校验） | 无法被其它形态复用 |

镜像 `bishon-cuda:2.2.0` 的事实：`Entrypoint=/launcher.sh`、`ExposedPorts=8777/tcp`、含 `/usr/bin/curl`。entrypoint 只装运行时，**代码、python-env、models 全在 hostPath**，靠 `upgrade.sh` 覆盖。

### 1.2 三类不足

#### A 类 · 跑不起来（P0）

| ID | 问题 | 后果 |
|---|---|---|
| A1 | 数据目录硬编码在代码根下 | 容器里写镜像层 → 启动失败或数据丢失；数据库与代码版本绑死 |
| A2 | 日志只走文件 handler | `kubectl logs` / `docker logs` 看不到应用日志（只有 uvicorn 启动信息），容器化后排障基本失明 |
| A3 | 没有 `/healthz`、`/readyz` | 探针只能探"永远 200"的端点，等于没有探针 |

#### B 类 · 探不准（P1）

| ID | 问题 | 后果 |
|---|---|---|
| B1 | 无排空（drain）语义 | 滚动更新/缩容时丢在途请求 |
| B2 | 单实例约束无代码保护 | 误配 `replicas: 2` → FAISS 索引与 SQLite 静默损坏 |
| B3 | 就绪判定中 LLM 的地位未定义 | 无法表达"LLM 挂了但检索仍可用"的降级 |
| B4 | 探针周期硬编码 60s | 依赖恢复后最长 60s 才回 Ready，调试时无法观察收敛 |
| B5 | `overall` 全 `unknown` 时报 `"ok"` | 启动瞬间的健康报告误报 |
| B6 | 无 `/metrics` | 只能做存活判定，做不了容量与延迟观测 |

#### C 类 · 架构不顺（P2）

| ID | 问题 | 后果 |
|---|---|---|
| C-a | 代码在 hostPath、不在镜像内 | `image:tag` 不代表任何代码内容；同 tag 可对应不同代码；`kubectl set image` 对新版本无效果 |
| C-b | 三条启动路径各自为政 | 改一处坏两处，且无回归护栏 |
| C-c | entrypoint 把"解释器来自 hostPath 的 python-env"写死 | python-env 一旦进镜像，校验直接失败 |

### 1.3 三条启动路径的差异

| 维度 | 裸金属 | Docker | K8s（目标） | 现状问题 |
|---|---|---|---|---|
| 解释器 | PATH 的 `uvicorn` | `/opt/miniconda3/envs/bishon/bin/python` | 同 Docker | 各自硬编码 |
| 数据位置 | `repo/BISHON_DB` | `$HOME/BISHON_DB`（`redirect_runtime_dirs` 用 bash 搬） | 无对应实现 | 要吃第三套逻辑 |
| 启动校验 | `preflight.sh`（检查 import） | `entrypoint.sh:25-28` 四项 `die` | 无 | 两套，即将变三套 |
| 日志 | `logs/*.log` | `logs/*.log` | `stdout` | 容器内取不到 |
| 停止 | `kill <pid>` | `docker stop` | preStop + SIGTERM | 语义不一致 |
| 守护 | `setsid nohup`（无重启） | `--restart unless-stopped` | kubelet | 裸机最弱 |

---

## 2. 设计原则

### 2.1 三个契约

应用只认三件事，其余归外壳：

| 契约 | 内容 | 载体 |
|---|---|---|
| **路径** | 代码根 / 运行时根 / 数据 / 日志 / 模型 | `BISHON_HOME` + 三个可选覆盖 |
| **配置** | 进程环境优先，`.env` 补缺，可完全缺省 | `os.environ` / `BISHON_ENV_FILE` |
| **信号** | SIGTERM → 排空 → 优雅退出 | 进程内实现，与形态无关 |

### 2.2 分层职责

| 层 | 负责 | 禁止 |
|---|---|---|
| 应用层 `bishon_kernel/` | 路径解析、配置合并、探针端点、信号处理、单实例锁 | 读 serviceaccount token、探 `KUBERNETES_SERVICE_HOST`、判断部署形态 |
| 入口层 `scripts/`、`docker/` | 选解释器、环境准备、`exec` 进程、健康轮询 | 写业务逻辑 |
| 清单层 `deploy/k8s/` | `runtimeClassName`、`nvidia.com/gpu`、PVC、探针参数、preStop | 改应用行为 |

### 2.3 反向约束

| 允许在应用层 | 必须在清单/脚本层 |
|---|---|
| 路径解析、配置合并、信号处理 | `runtimeClassName`、`nvidia.com/gpu`、PVC/PV |
| `/healthz`、`/readyz`、`/metrics` | `periodSeconds`、`failureThreshold`、`replicas`、`strategy` |
| 单实例文件锁 | `terminationGracePeriodSeconds`、preStop 的 `sleep` |
| 上游可达性检查 | Service / Endpoints / Ingress |

> `/healthz`、`/readyz` 是**通用探针**，不是 K8s 专属：Docker 的 `HEALTHCHECK`、systemd 的看护都能用同一套。这是它们应当待在应用层的根本理由。

---

## 3. 改造项

### 3.1 应用层

#### C1 · 路径契约统一（P0）

新增 `bishon_kernel/configs/paths.py` 作为唯一真相源：

```python
root_path                        # 代码根（沿用现有推导）
BISHON_HOME     = env or root_path
BISHON_DB_PATH  = env or BISHON_HOME/BISHON_DB
BISHON_LOG_PATH = env or BISHON_HOME/logs
MODELS_DIR      = env or BISHON_HOME/models
```

优先级：**显式单项变量 > `BISHON_HOME` > `root_path` 默认**。

| 形态 | `BISHON_HOME` |
|---|---|
| 裸金属 | 不设（一切落 repo 下，零配置） |
| Docker | `/opt/bishon-home` |
| K8s | `/data`（PVC 挂载点） |

改造点：`model_config.py:17`、`sqlite_client.py:9`、`faiss_client.py:36`、`custom_log.py:10-11` 全部改为从 `paths` 取值，禁止再各自 `os.path.join(root_path, ...)`。

**为什么是一个变量而不是三个**：三个独立变量允许三种互不一致的组合（DB 在 A、log 在 B、models 在 C），排查时要读三处配置。一个变量 + 可选单项覆盖，既简单又不失灵活。

**收益**：`docker/entrypoint.sh` 里 `redirect_runtime_dirs` 那段 bash 可整体删除，逻辑收敛进 Python，K8s 不必再写第三份等价实现。

**兼容性**：不设变量 = 当前裸金属行为，零影响。

#### C2 · 配置双源合并（P0）

```python
load_dotenv(os.getenv("BISHON_ENV_FILE", root_path/".env"), override=False)
```

三条规则：

1. **进程环境优先**，`.env` 只补缺（`override=False` 已是默认，需显式固定，防被误改）；
2. **`.env` 不存在就跳过**，不报错——K8s 用 `envFrom: configMapRef + secretRef`，不挂 `.env`；
3. 启动打印"每个关键配置来自哪里"（env / `.env` / 默认值）。

**为什么关键**：Secret 的意义是不落盘。若必须把 `.env` 烘进卷才能跑 K8s，Secret 就白用了。

#### C3 · 探针端点（P0）

新增 `bishon_kernel/bishon_server/probes.py`（独立 router，保持既有 API 契约不变）：

```python
GET /healthz   # liveness：只证明事件循环还能响应
GET /livez     # 同义别名
GET /readyz    # readiness：读缓存状态，返回 200/503
```

三个设计决定：

| 决定 | 理由 |
|---|---|
| `/healthz` 不碰依赖，不 import torch/paddle | `probe_gpu` 会真的 `cuInit()`，耗时数百毫秒且占用 GPU；liveness 挂 GPU 检查 = 显存抖动就重启 |
| `/readyz` **只读 `ServiceStatusStore`**，不触发 probe | 探针端点必须廉价、幂等、无副作用；真探测由后台 `HealthChecker` 负责 |
| `unknown` 算**未就绪** | 新 Pod 首次 probe 完成前不该接流量；配合 startupProbe 天然正确 |

就绪判定集合：

```python
CRITICAL = env("READYZ_CRITICAL_SERVICES", "embedding,faiss,sqlite").split(",")
```

**LLM 默认不进 critical**。这是产品决策：LLM 挂了，检索、浏览、文档管理仍可用；把它算进 readiness 会让整站 503。需要 fail-closed 的部署把它加进去即可。

#### C4 · drain 端点（P1）

```
POST   /api/drain   → app.state.draining = True   # readiness 立即 503
DELETE /api/drain   → 恢复
```

**为什么需要**：kubelet 发 SIGTERM 与 kube-proxy 摘 Endpoints 是**异步**的，中间存在几百毫秒到数秒的窗口。没有 drain，这段流量会打到正在关闭的进程——这是 K8s 中最常见的丢请求原因。

#### C5 · 生命周期统一（P1）

```
SIGTERM → 置 draining（readiness 立刻 503）
        → uvicorn 停止接受新请求
        → executor 有界等待在途任务
        → 退出
```

| 形态 | 触发者 | 额外配置 |
|---|---|---|
| 裸金属 | `systemctl stop` / `kill` | 无（当前是被直接杀，改后变优雅） |
| Docker | `docker stop` | `--stop-timeout 30` |
| K8s | kubelet | preStop 调 `/api/drain` + `sleep 8`（preStop **早于** SIGTERM） |

顺序差异要记住：preStop 负责"让代理先把我摘掉"，SIGTERM 处理负责"我自己不再接活"，两个都要有。

#### C6 · 日志 sink 列表（P0）

```
BISHON_LOG_SINKS=file            # 默认，裸金属行为不变
BISHON_LOG_SINKS=file,stdout     # Docker
BISHON_LOG_SINKS=stdout          # K8s
```

`qa_logger` **强制保留 file**——问答审计是产品能力，不能因形态丢失。

附带：`sink=stdout` 时不创建 `TimedRotatingFileHandler`（容器里按天轮转无意义，只会撑大可写层）。

**不要删文件 handler**：`qa.log` 是产品能力，`kubectl logs` 是运维能力，两者是不同消费者，双写才对。

#### C7 · 单实例保护（P1）

`BISHON_DB_PATH/.instance.lock` 启动时 `fcntl.flock` 排他锁，失败即 `die("另一个实例正在使用同一数据目录")`。

**价值**：`replicas: 2` 是本地练 K8s 最容易踩的错，而 FAISS 索引被两个进程同写会**静默损坏**而非报错。一个 flock 把"半夜发现搜不到东西"变成"Pod 起不来，一眼看到原因"。

**位置**：应用层。裸金属同样可能误起两个实例。

#### C8 · 探针周期可配（P1）

```python
CHECK_INTERVAL_SECONDS = int(env("HEALTH_CHECK_INTERVAL_SECONDS", "60"))
```

调试设 10s 能看到 Ready 秒变；生产留 60s 省 CPU。

#### C9 · 修 `overall` 误报（P1）

`status_store.to_api_dict` 只把 `unhealthy` 判为 degraded，全 `unknown` 时返回 `"ok"`。改为三态 `ok / degraded / initializing`。

前端需同步兼容新枚举值。

#### C10 · 构建元信息（P2）

- 构建时把 `BISHON_BUILD_SHA`（git short sha）写入镜像 label 与环境变量；
- `/api/health`、`/healthz` 均输出 `version` + `build_sha`；
- 保证 `VERSION` 文件随代码进入镜像（`app.py:42` 从 `root_dir` 读它）。

**理由**：三种模式下"我跑的是哪份代码"必须能一句话回答。

#### C11 · `/metrics`（P2，可选）

Prometheus 文本格式：就绪状态、各 probe 延迟、队列深度、请求计数与延迟分位。

### 3.2 入口层

#### C12 · `bootstrap --check`（P0）

```
python -m bishon_kernel.bootstrap --check
```

输出"解析表"并校验：

| 检查 | 失败处理 |
|---|---|
| 打印代码根 / DB / logs / models / 解释器 / 配置来源 | — |
| 目录存在且可写 | exit 1 + 修复建议 |
| 模型文件存在 | exit 1 |
| 单实例锁可获取 | exit 1 |
| 上游地址可解析（LLM / Embedding） | **WARN**，不阻塞（可能延迟就绪） |

三个调用点，一套实现：

| 调用点 | 替换掉什么 |
|---|---|
| `scripts/bare-metal/start.sh` | 当前无校验 |
| `docker/entrypoint.sh:25-28` | 四项硬校验 |
| K8s **initContainer** | 让错误在 Init 阶段暴露，而不是 CrashLoop |

#### C13 · 统一 launcher（P1）

解释器探测顺序：

```
$BISHON_PY → /opt/miniconda3/envs/bishon/bin/python → PATH 的 python
```

三形态共用同一 launcher，裸金属不再单独维护 `uvicorn` 命令行。

#### C14 · `entrypoint.sh` 去硬校验（P0）

把 `docker/entrypoint.sh:25` 的 `[ -d "$DATA_ROOT/python-env/bin" ] || die` 换成"解释器可用即可"，四项校验交给 C12。这样 python-env 进镜像时不会失败。

#### C15 · `scripts/docker/start.sh` 变量化（P1）

| 现在 | 改成 |
|---|---|
| `:124` `-p 8777:8777` | `BISHON_PORT` |
| `:130` `--name bishon` | `BISHON_CONTAINER` |
| `/opt/bishon-home` | `BISHON_HOME` |
| 内嵌约 80 行健康检查 | 抽出 `scripts/common/healthcheck.sh`，三形态共用 |

#### C16 · 裸金属接入 launcher（P1）

`scripts/bare-metal/start.sh:93` 的 `setsid nohup uvicorn` 改为调 launcher。另附 `deploy/systemd/bishon.service` 模板（`Restart=always`、`TimeoutStopSec=30`），补上"无守护"这个最弱一环。

#### C17 · `app.py` `__main__` 读 env（P2）

`uvicorn.run(port=int(env("BISHON_PORT", 8777)), host=env("BISHON_HOST", "0.0.0.0"))`。仅调试入口，但与其它入口保持一致。

#### C18 · `scripts/ci/smoke.sh`（P1）

三形态冒烟，四项断言：

| 断言 | 判据 |
|---|---|
| 存活 | `curl -f :$PORT/healthz` → 200 |
| 就绪 | 依赖就绪后 `/readyz` → 200 |
| 优雅停机 | SIGTERM 后 10s 内退出，日志含 draining 记录 |
| 日志可达 | 按形态检查正确位置（文件 / `docker logs` / `kubectl logs`） |

**这是当前最大的缺口**：现有 `tests/` 与 `scripts/ci/shell-checks.sh` 只覆盖单元与脚本语法，没有部署形态回归——"改 K8s 悄悄弄坏 Docker"就是从这里发生的。

### 3.3 清单层

#### C19 · 清单结构（P1）

```
deploy/k8s/
├── base/
│   ├── deployment.yaml      # replicas:1 / strategy:Recreate
│   ├── service.yaml         # 80 → 8777
│   ├── configmap.yaml       # 非敏感配置
│   ├── secret.example.yaml  # API key（真实文件进 .gitignore）
│   ├── pvc.yaml             # BISHON_DB（RWO）+ models（可选 RWX）
│   └── kustomization.yaml
└── overlays/
    ├── wsl-single-node/     # hostPath + runtimeClassName:nvidia
    └── generic-gpu-node/    # PVC + device plugin
```

两个 overlay 只差**存储与 GPU 注入方式**，应用层完全一致——对应"WSL → 原生 Linux"的迁移路径。

#### C20 · initContainer（P1）

```yaml
initContainers:
- name: check
  image: bishon-cuda:2.2.0
  command: ["python", "-m", "bishon_kernel.bootstrap", "--check"]
```

#### C21 · 代码进镜像（P2，需决策）

当前"镜像不含代码"的形态，在 Docker 单机上为离线升级快而合理，但在 K8s 里造成三个问题：

1. `image: bishon-cuda:2.2.0` 不代表任何代码内容；
2. `kubectl set image` 换成同 tag 等于没更新，滚动更新无从谈起；
3. hostPath 让 Pod 绑死单机，换节点重建就丢代码。

目标形态：

| 内容 | 放哪 |
|---|---|
| `bishon_kernel` + `dist` | **镜像层**，随 tag 固化 |
| `python-env`（约 12G） | 镜像层（或独立第二镜像） |
| `models`（约 1.3G） | PVC（可 RWX 共享） |
| `BISHON_DB` | PVC（RWO，单写者） |
| `logs` | `emptyDir` 或 stdout |

改完后 `upgrade.sh` 演化为 `docker build && kubectl set image`，`deploy.sh` 的职责自然迁移到 Kustomize/Helm。

**旧镜像组已全部删除**（本轮完成；删除与「发布链切到新镜像」同一次提交，避免中间态两边都跑不起来）：

| 已删 | 原使用者 | 现状 |
|---|---|---|
| `docker/Dockerfile.cuda` | `build-image.sh` 按 `Dockerfile.$ACC` 选型 | 删除；`build-image.sh` 固定 `-f docker/Dockerfile.app`，上下文改为仓库根 |
| `docker/launcher.sh` | `Dockerfile.cuda` 的 `ENTRYPOINT` | 删除；`entrypoint.app.sh` 校验路径契约后直接 `exec uvicorn` |
| `docker/entrypoint.sh` + `docker/entrypoint_lib/` | `launcher.sh` 的 exec 目标、`frontend_rebuild.sh` | 删除；镜像自带 python-env 与前端产物，热重构路径随之取消 |
| `make-release` / `install` / `upgrade` 的 pyenv-tar 分支 | `deploy.sh` docker 模式 | 删除；升级语义变为"换镜像 tar"，`deploy.sh` 只传 `--image` / `--models` |

bats 断言已整块替换为负断言（确认旧产物、旧参数不再出现），33 项全绿。

原始删除顺序（留档，供理解为何要同批提交）：

| 待删 | 谁还在用 | 删除前置条件 |
|---|---|---|
| `docker/Dockerfile.cuda` | `scripts/docker/build-image.sh`（按 `Dockerfile.$ACC` 选型）、`tests/scripts/test_docker_scripts.bats` 5 条断言 | 新镜像链路能构建并通过冒烟 |
| `docker/launcher.sh` | `Dockerfile.cuda` 的 `ENTRYPOINT`、bats 2 条断言 | 同上 |
| `docker/entrypoint.sh` + `docker/entrypoint_lib/` | `launcher.sh` 的 exec 目标、bats 3 条断言、`frontend_rebuild.sh` 的单元测试 | 同上；`entrypoint.app.sh` 已覆盖其职责 |
| `scripts/docker/{make-release,install,upgrade}.sh` 的 pyenv-tar 分支 | `deploy.sh` docker 模式 | 镜像自带 python-env 后，hostPath 注入不再需要 |

先删镜像会让 `build-image.sh` 找不到 Dockerfile、bats 直接红，所以删除动作与「发布链切到新镜像」是同一次改动，
列在阶段 7，不在本轮范围内。

**影响面**：`deploy.sh`、`scripts/docker/upgrade.sh`、`scripts/docker/make-release.sh`、`docker/entrypoint.sh`。这是唯一需要维护者拍板才能推进的一项。

### 3.4 汇总

| ID | 改造项 | 主要文件 | 裸金属 | Docker | K8s | 规模 |
|---|---|---|---|---|---|---|
| C1 | 路径契约 | `configs/paths.py`（新）+ 4 处调用 | 不变 | 简化 | 新增能力 | ~40 行 |
| C2 | 配置双源 | `model_config.py` | 不变 | 不变 | 新增能力 | ~15 行 |
| C3 | 探针端点 | `bishon_server/health.py`（新）+ `app.py` | 不变 | 可用 | 必需 | ~110 行 |
| C4 | drain 端点 | `probes.py` | 不变 | 可用 | 必需 | ~15 行 |
| C5 | 生命周期 | `app.py` lifespan | 变优雅 | 变优雅 | 必需 | ~20 行 |
| C6 | 日志 sink | `custom_log.py` | 不变 | 变完整 | 必需 | ~20 行 |
| C7 | 单实例锁 | `bootstrap`/`app.py` | 新增保护 | 新增保护 | 必需 | ~15 行 |
| C8 | 周期可配 | `health_checker.py` | 不变 | 不变 | 可调 | 1 行 |
| C9 | overall 三态 | `status_store.py` | 更准 | 更准 | 更准 | ~8 行 |
| C10 | 构建元信息 | `app.py` + Dockerfile | 新增 | 新增 | 必需 | ~15 行 |
| C11 | metrics | 新模块 | 可选 | 可选 | 可选 | ~80 行 |
| C12 | bootstrap | 新模块 + 3 调用点 | 新增校验 | 替换校验 | initContainer | ~120 行 |
| C13 | launcher | `docker/launcher.sh` | 接入 | 接入 | 复用 | ~30 行 |
| C14 | entrypoint 去硬校验 | `docker/entrypoint.sh` | — | −10 行 | 解除绑定 | ~10 行 |
| C15 | start.sh 变量化 | `scripts/docker/start.sh` | — | 参数化 | 复用 | ~50 行 |
| C16 | 裸金属接 launcher | `scripts/bare-metal/start.sh` | 换启动方式 | — | — | ~40 行 |
| C17 | 端口读 env | `app.py` | 不变 | 不变 | 一致 | 2 行 |
| C18 | smoke | `scripts/ci/smoke.sh` | 新增 | 新增 | 新增 | ~60 行 |
| C19 | 清单 | `deploy/k8s/**` | — | — | 新增 | 新目录 |
| C20 | initContainer | `deploy/k8s/base` | — | — | 新增 | 8 行 |
| C21 | 代码进镜像 | 构建链 | 不变 | 需重发版 | 必需 | 中等 |

P0 + P1 合计约 450 行（含新增文件），**不涉及任何数据迁移**。

---

## 4. 三形态契约矩阵

| 内容 | 裸金属 | Docker | K8s | 可写 | 生命周期 |
|---|---|---|---|---|---|
| 代码 | `repo/` | `$HOME/bishon` | 镜像层（C21 后） | 否 | 随版本 |
| python-env | 宿主 conda | `$HOME/python-env` | 镜像层（C21 后） | 否 | 随版本 |
| models | `repo/models` | `$HOME/models` | PVC | 只读 | 持久 |
| BISHON_DB | `repo/BISHON_DB` | `$HOME/BISHON_DB` | PVC（RWO） | 是 | 持久 |
| logs | `repo/logs` | `$HOME/logs` | stdout / emptyDir | 是 | 临时 |
| 配置来源 | `.env` | `.env` | ConfigMap + Secret | — | — |
| 守护者 | systemd（C16 后） | `--restart` | kubelet | — | — |
| 停止 | SIGTERM | `docker stop` | preStop → SIGTERM | — | — |
| 日志出口 | file | file + stdout | stdout | — | — |

这张表应作为 `bootstrap --check` 的校验依据，避免文档与代码漂移。

---

## 5. 探针与生命周期

### 5.1 端点语义

| 端点 | 类型 | 探什么 | 失败含义 |
|---|---|---|---|
| `/healthz` | liveness | 事件循环是否响应 | 进程卡死，只有重启能救 |
| `/readyz` | readiness | critical 依赖的缓存状态 | 摘流量，**不要重启** |
| `/api/health` | 报告 | 全部 7 个子服务 + 队列深度 | 供人与 UI 查看，不做探针 |

> `/api/health` 的形状（永远 200 + body）决定了它不能当探针：探针只懂 HTTP 状态码。把 `httpGet` 指向它会得到两个永不失败的假探针——这是真实项目中最常见的假安全。

### 5.2 参数与依据

| 探针 | 端点 | 参数 | 依据 |
|---|---|---|---|
| startup | `/healthz` | `period 10s × failureThreshold 30 = 300s` | `scripts/docker/start.sh` 注释写明冷启动 20~60s（torch/paddle import + Rerank/OCR 加载），留 5 倍余量 |
| readiness | `/readyz` | `period 10s, timeout 3s, failure 2` | 内部只读内存字典，3s 绰绰有余 |
| liveness | `/healthz` | `period 20s, timeout 5s, failure 5 = 100s` | 重启代价 60s+，必须显著高于偶发卡顿 |

### 5.3 readiness 的响应延迟

`HealthChecker._periodic_check` 在进入循环前会**立即执行一次** probe，因此 Pod 启动后数秒内即可 Ready；但依赖中途恢复时，最长需等 `CHECK_INTERVAL_SECONDS` 才回到 Ready。调试时把 C8 的周期设为 10。

### 5.4 停机时序

```
kubelet                  kube-proxy                container
  │                          │                        │
  ├─ Pod → Terminating ──────►│                        │
  ├─ preStop: POST /api/drain┼───────────────────────►│ draining=True → /readyz 503
  │  sleep 8（等摘除收敛）     │◄── 摘除 endpoints ─────┤
  ├─ SIGTERM ────────────────┼───────────────────────►│ 停止接新请求
  │                          │                        ├─ 等待在途任务（有界）
  │                          │                        ├─ 退出 0
  │◄─────────── 容器退出 ─────┼────────────────────────┤
  └─ 超 terminationGracePeriodSeconds → SIGKILL
```

---

## 6. 备选方案与取舍

| 方案 | 做法 | 结论 | 理由 |
|---|---|---|---|
| 探针复用 `/api/health?deep=1` | 加查询参数，deep 时返回 503 | **否决** | 探针端点不应有分支；deep 分支必须探测依赖（含 `cuInit`），把 GPU 抖动引入 liveness |
| exec 探针 `curl \| grep` | 在 Pod 里解析 JSON 判定 | **仅作过渡** | 每次探测 fork 一个进程、依赖字符串匹配脆弱、镜像里必须有 curl/jq；适合"暂时不改代码"的场景 |
| sidecar 探针适配器 | 小容器读 `/api/health` 转成 200/503 | **否决为最终态** | 多一个容器、多一跳网络、两套健康逻辑并存；可作 C21 未完成前的临时补丁 |
| 直接上 Helm | 一步到位做 Chart | **暂缓** | 只有两个 overlay，模板化收益为零；Kustomize 更贴合"同一份 base、两处差异"的形态 |
| 外部 etcd / 多副本 HA | 改造成无状态服务 | **不做** | 需替换 FAISS 与 SQLite，属于产品架构级改动，超出本次范围 |
| 保留 hostPath、只做探针 | 最小改动上线 | **接受为阶段 6 的目标** | 先跑通链路，C21 再决定；两者不冲突 |

---

## 7. 实施计划

### 7.1 阶段与 PR 拆分

每个阶段独立可发布、可回滚，建议按 PR 粒度提交（符合仓库的 commitlint 约定）：

| 阶段 | 内容 | 涉及文件 | 预计规模 |
|---|---|---|---|
| 1 | C1 路径契约 + C2 配置双源 | `configs/paths.py`(新)、`model_config.py`、`sqlite_client.py`、`faiss_client.py`、`custom_log.py` | ~55 行 |
| 2 | C12 bootstrap + C13 launcher + C14 entrypoint | `bootstrap.py`(新)、`docker/launcher.sh`、`docker/entrypoint.sh`、`scripts/bare-metal/start.sh` | ~160 行 |
| 3 | C6 日志 sink | `custom_log.py` | ~20 行 |
| 4 | C3/C4/C5 探针 + drain + 生命周期 + C8/C9 | `health.py`(新)、`app.py`、`health_checker.py`、`status_store.py` | ~160 行 |
| 5 | C7 + C15/C16/C17 + C18 | `app.py`、`scripts/docker/start.sh`、`scripts/common/healthcheck.sh`(新)、`scripts/ci/smoke.sh`(新) | ~120 行 |
| 6 | C19/C20 清单 + 在 K3s 上跑通 | `deploy/k8s/**` | 新目录 |
| 7 | C21 代码进镜像（可选） | `deploy.sh`、`upgrade.sh`、`make-release.sh`、`entrypoint.sh` | 中等 |

**关键顺序约束**：阶段 5（smoke 护栏）必须在阶段 6（K8s 清单）之前。顺序反了会变成"K8s 上一套、Docker 上另一套"，两边都半吊子。

### 7.2 每阶段验收

| 阶段 | 验收 |
|---|---|
| 1 | 裸金属起一遍，`bootstrap` 打印的路径与今日一致；单元测试全绿 |
| 2 | 三形态各起一遍，解析表一致；`entrypoint` 不再因 python-env 缺失而失败 |
| 3 | 裸金属默认 `file` 行为不变；Docker 下 `docker logs` 能看到应用日志 |
| 4 | `curl /healthz` 200；停 Embedding 后 `/readyz` 503 且 `RESTARTS` 不变；`kill -TERM` 日志含 draining |
| 5 | `smoke.sh` 三形态 12 个断言全绿 |
| 6 | 六个故障实验（自愈、摘流量、CrashLoop、ImagePullBackOff、滚动卡住、PVC 缺失）表现符合预期 |
| 7 | 重建镜像后 `kubectl set image` 能真正换版本 |

### 7.3 落地进度

| 项 | 状态 | 落点 |
|---|---|---|
| C1 路径契约 | 已落地 | `configs/paths.py`；`model_config.py` / `sqlite_client.py` / `faiss_client.py` 已改为从契约取值 |
| C2 配置双源 | 已落地 | `paths.ENV_FILE`；`load_dotenv(override=False)`，环境变量优先于 `.env` |
| C6 日志 sink | 已落地 | `custom_log.py` 支持 `BISHON_LOG_SINKS=file\,stdout`；qa 审计日志恒落盘 |
| C3 探针端点 | 已落地 | `bishon_server/health.py`：`/healthz`（不碰依赖）、`/readyz`（只读缓存，`unknown` 算未就绪） |
| C9 overall 三态 | 部分落地 | `/api/health` 在监控未初始化时返回 `503 initializing`（原来会抛 `AttributeError`，且呈现为 200 ok）；`status_store` 的 `unknown` 归类仍未改 |
| C4 drain 端点 | 未做 | 与 C5 生命周期一起做才有意义 |
| C5 生命周期 | 未做 | 仍是 `lifespan` + `executor.shutdown(wait=True)` |
| C21 代码进镜像 | **已落地（实测）** | 自包含镜像 `bishon-app:2.2.0`：13.4 GB / 全量构建约 25 分钟 / 缓存命中约 40 秒。冒烟：`/healthz` 200、`/readyz` `ready`、`/api/health` 200、`/bishon/` 200、`torch.cuda.is_available()=True`、真实问答 `code=200` 41.8 s。构建期无驱动 → `verify_env.py` 对 paddle 降级为分布名 + `.so` 存在性校验 |
| C19/C20 K8s 清单 | 未做 | 按维护者要求留作本机练习，不在本次改造内实施 |

验收基线（已实测）：全新 venv 从 `requirements*.txt` 装 GPU 形态 → `302 unit passed`；
开发环境 `354 passed, 4 skipped`（跳过项均为需要真实 LLM/Embedding 服务）。
干净环境 FastAPI 0.168 与开发环境 0.136 行为一致，证明不依赖 `app.routes` 结构。

`/readyz` 的 critical 集合由 `BISHON_READY_REQUIRE_LLM`（默认 `0`）控制，默认不含 `llm`——对应附录 B 第 2 项。

### 7.4 迁移说明

- 现有 `/opt/bishon-home` 数据**无需迁移**：C1 的默认值等价于当前路径，Docker 形态只需设置 `BISHON_HOME=/opt/bishon-home`；
- `.env` 现有内容继续有效；仅需按实际后端修正 `OPENAI_API_BASE` / `EMBEDDING_API_BASE`；
- C21 实施时才需要把数据从 hostPath 迁到 PVC，届时另写迁移脚本。

---

## 8. 风险与不做的事

| 项 | 说明 |
|---|---|
| `sys.path.append(root_dir)`（`app.py:12`） | 依赖目录层级，C21 改变代码在镜像中的位置时要同步调整 |
| `executor.shutdown(wait=True)`（`app.py:78`） | 收到 SIGTERM 会等在途任务，长文档解析时可能挂住；靠 `terminationGracePeriodSeconds` 兜底 SIGKILL，不要设太小（建议 30s） |
| 单卡 GPU | `replicas: 1` + `strategy: Recreate` 是铁律，不是保守：RollingUpdate 会先起新 Pod，抢不到显存导致更新永久卡住 |
| `/mnt` 下的 9p 挂载 | 只能当安装源，绝不能当 PV（README 已注明磁盘须为 ext4） |
| 多副本共享 | 不支持。FAISS + SQLite 是进程内状态 + 单写者，做 HA 需替换后端，超出范围 |
| 多租户隔离 | 不做，保持单实例多 `user_id` |
| 前端兼容 | C9 引入 `initializing` 状态，前端状态映射需同步，否则显示为未知 |

---

## 附录 A · 本机验证环境（仅供参考，非通用要求）

| 项 | 值 |
|---|---|
| 系统 | WSL2 Ubuntu 22.04 |
| GPU | RTX 3080 Laptop，16384 MiB |
| 磁盘 | 26G 可用（90% 已用） |
| 镜像 | `bishon-cuda:2.2.0` 3.28G，`Entrypoint=/launcher.sh`，含 curl |
| 集群 | kind 用于学概念；k3s 计划用于 GPU 单节点 |
| 外部推理 | vLLM 跑在 WSL 宿主（非集群内），经静态 Endpoints 注册 |

冷启动实测 20~60s，是 5.2 中 startupProbe 300s 预算的来源。

## 附录 B · 待决策

| # | 问题 | 选项 |
|---|---|---|
| 1 | C21 代码进镜像 | **已定：现在做**（应用层与镜像层，K8s 清单不在范围内） |
| 2 | `/readyz` 是否把 `llm` 算作 critical | **已定：默认不含**，需要严格门禁时设 `BISHON_READY_REQUIRE_LLM=1` |
| 3 | 裸金属是否引入 systemd unit | 引入（C16）/ 保持 `setsid nohup` |
