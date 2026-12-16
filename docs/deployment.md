# Bishon V2 部署指南

Bishon 支持三种部署形态，同一份代码、同一套配置契约：

| 形态 | 代码位置 | 环境 | 适合 |
|---|---|---|---|
| 裸金属 | 仓库目录 / `--source-dir` | 宿主 conda/venv | 开发、单机调试 |
| Docker | **镜像内** | 镜像内 conda | 单机交付、内网 |
| Kubernetes | **镜像内** | 镜像内 conda | 多实例、编排（清单由使用方维护） |

应用不感知部署形态，只认三个契约：**路径**（`BISHON_HOME`）、**配置**（环境变量优先，`.env` 补缺）、**信号**（SIGTERM → draining → 退出）。设计见 [design/multimode-deployment-design.md](design/multimode-deployment-design.md)。

本文档讲 Docker 形态的实际操作；裸金属见 `scripts/bare-metal/`，K8s 清单不在仓库内。

## 快速开始

### 交互式（推荐首次部署）

```bash
# 部署机：解出部署脚本
tar -xzf bishon-deploy-<ver>.tar.gz -C /opt/bishon-deploy/deploy
cd /opt/bishon-deploy/deploy
bash deploy.sh
```

向导依次问：模式 → host-dir → 镜像来源 → 模型来源。

### 非交互式（CI / 批量）

```bash
bash deploy.sh --non-interactive \
  --mode docker-offline \
  --host-dir /opt/bishon-home \
  --image  bishon-app-image-2.2.0.tar \
  --models bishon-models-2.2.0.tar.gz
```

在线拉镜像（跳过 tar 包）：

```bash
bash deploy.sh --non-interactive \
  --mode docker-online --registry aliyun \
  --host-dir /opt/bishon-home \
  --models bishon-models-2.2.0.tar.gz
```

## 部署后的目录（host-dir）

整个 host-dir 挂到容器 `/data`（`BISHON_HOME`），容器重建不丢数据：

```
/opt/bishon-home/
├── BISHON_DB/          SQLite + FAISS + 上传文件（→ /data/BISHON_DB）
│   ├── bishon.db
│   ├── faiss/
│   └── content/
├── logs/               debug_logs/ + qa_logs/（→ /data/logs）
├── models/             模型权重（→ /data/models，必须非空）
├── .env                配置（--env-file 传入）
├── .image-tag          当前镜像 tag（回滚就是改这一行）
├── .accelerator        cuda
├── .network            bridge / host
└── scripts/            部署脚本副本
```

代码不在 host-dir 里——它在镜像里。备份这个目录就是备份全部业务数据与配置。

## 开发机：构建镜像

```bash
bash scripts/docker/build-image.sh                 # 默认读 VERSION
bash scripts/docker/build-image.sh --version 2.2.1
```

产物：`bishon-app:<ver>` + `bishon-app:latest`。

实测（RTX 3080 Laptop 16G / WSL2 / 缓存全空）：**13.4 GB，约 25 分钟**。耗时分布：pydeps 层约 18 分钟
（torch 843 MB + paddle 2 GB + cudnn 707 MB），`npm ci` + build 约 2 分钟，runtime 层 COPY 9.9 GB conda 环境约 4 分钟。
缓存命中后只改代码时约 40 秒。

镜像自包含，四个阶段：

| 阶段 | 内容 |
|---|---|
| `base` | `nvidia/cuda:12.6.3-runtime-ubuntu22.04` + torch/paddle/OCR 所需系统库 + 中文字体 |
| `pydeps` | miniconda + Python 3.11 env + `install-requirements.sh --gpu`（体积主要在这里） |
| `frontend` | `npm ci && npm run build`，产出 `dist/bishon` |
| `runtime` | 代码 + env + 前端产物 + `/entrypoint.sh`，`ENV BISHON_HOME=/data` |

体积构成与瘦身方向（13.4 GB 偏大，按收益排序）：

| 来源 | 约 | 可做 |
|---|---|---|
| conda 环境（torch / paddle / faiss 及依赖） | 9.9 GB | 去掉 conda 壳，改 venv/uv 只留 `site-packages`，省 1.5–2 GB |
| paddle 全家桶（含训练、测试期依赖） | ~2 GB | 只留推理所需，OCR 换 PP-OCR 推理包 |
| 14 个 nvidia CUDA 运行时库 | ~2.5 GB | 与 `nvidia/cuda` base 已带部分去重 |
| 前端产物 + 代码 | ~60 MB | — |

构建期不联网的限制：apt 走阿里云、pip 走清华源、npm 走 npmmirror、miniconda 走清华镜像，都可用 `--build-arg` 覆盖。完全离线构建需要把 miniconda 安装包和 wheel 缓存塞进构建上下文（未实现）。

## 开发机：制作离线发布包

```bash
bash scripts/docker/make-release.sh                # 默认读 VERSION，镜像不存在会自动构建
bash scripts/docker/make-release.sh --skip-build --image bishon-app:2.2.0
```

产物（`dist/release-<ver>/`）：

| 文件 | 说明 |
|---|---|
| `bishon-app-image-<ver>.tar` | `docker save` 镜像（含代码 + 环境 + 前端） |
| `bishon-models-<ver>.tar.gz` | 模型权重 + tiktoken 离线缓存 |
| `bishon-deploy-<ver>.tar.gz` | deploy.sh + scripts/ + `.env.example` + README |
| `*.sha256` | 校验和 |

不再有源码包与 python-env 包——两者都在镜像里。

## 部署机：首次安装

```bash
bash scripts/docker/install.sh \
  --host-dir /opt/bishon-home \
  --image bishon-app-image-2.2.0.tar \
  --models bishon-models-2.2.0.tar.gz
```

install.sh 做五件事：

1. 文件系统校验 —— 拒绝 9p/drvfs/tmpfs/overlay/cifs（SQLite WAL 在上面会 I/O 错误）；
2. 建目录骨架（`BISHON_DB/`、`logs/`、`models/`）；
3. 落镜像（load / pull / existing 三选一）；
4. **镜像自检** —— 代码、前端产物、`/entrypoint.sh`、路径契约四项缺一就失败，避免拿到半成品镜像；
5. `.env` 初始化（已存在则保留）+ 写 `.image-tag` / `.accelerator` / `.network`。

## 部署机：启动与健康检查

```bash
bash scripts/docker/start.sh --host-dir /opt/bishon-home
bash scripts/docker/start.sh --host-dir /opt/bishon-home --network host   # 推理服务在宿主
```

三个端点分工不同：

| 端点 | 用途 | 行为 |
|---|---|---|
| `/healthz` | 存活探针 | 只回 `{"status":"alive"}`，不碰模型与 GPU，进程假死才失败 |
| `/readyz` | 就绪探针 | 读后台探测快照，`unknown` 算未就绪返回 503，`disabled` 不算失败 |
| `/api/health` | 人看的面板 | 7 个子服务明细、队列深度、版本、运行时长，恒 200 |

`/api/health` 恒 200，**不能当探针**——进程假死它也会回 ok。

start.sh 会等 `/healthz` 最多 180s（覆盖 torch/paddle 导入 + Rerank/OCR 权重加载），然后校验 `/bishon/` 200 与一个 JS 资源可达，失败自动打 `docker logs` 尾部。

冷启动阶段的 `/readyz` 返回 503 是正常的：

```bash
docker logs -f bishon              # 看 "BISHON_DB_PATH=..." 与 uvicorn 启动行
curl -s localhost:8777/healthz     # {"status":"alive"}
curl -s localhost:8777/readyz      # 冷启动期 503，模型就绪后 200
```

## 部署机：升级与回滚

```bash
# 离线换镜像
bash scripts/docker/upgrade.sh --host-dir /opt/bishon-home --image bishon-app-image-2.2.1.tar

# 在线拉取
bash scripts/docker/upgrade.sh --host-dir /opt/bishon-home --pull --tag 2.2.1

# 本地已有镜像
bash scripts/docker/upgrade.sh --host-dir /opt/bishon-home --image-ref bishon-app:2.2.1

# 同版本重跑（只改挂载/环境变量；tag 未变时会照样重建容器）
bash scripts/docker/upgrade.sh --host-dir /opt/bishon-home --image-ref bishon-app:2.2.0
```

升级只做三件事：换镜像 tag → 可选换 models → 重启。`.env`、`BISHON_DB/`、`logs/` 不碰。

回滚：

```bash
echo "bishon-app:2.2.0" > /opt/bishon-home/.image-tag
bash /opt/bishon-home/scripts/docker/start.sh --host-dir /opt/bishon-home
```

旧镜像默认保留，确认无需回滚后再 `docker rmi`。

## 部署机：卸载

```bash
bash scripts/docker/stop.sh --host-dir /opt/bishon-home      # 停容器
docker rmi bishon-app:2.2.0                                  # 删镜像
```

脚本不会 `rm -rf` 数据目录。彻底清除需人工确认后自己删：

```bash
# 确认已备份，再执行
rm -rf /opt/bishon-home
```

## 裸金属形态

```bash
bash deploy.sh --non-interactive --mode bare-metal \
  --source-dir /opt/Bishon/V2/main \
  --host-dir   /opt/bishon-home
```

与 Docker 形态共用 `BISHON_HOME` 路径契约：数据仍落 host-dir，代码跑在 `--source-dir`。依赖安装走 `scripts/common/install-requirements.sh --cpu|--gpu`。

## 避坑指南对照表

| # | 陷阱 | 本设计对策 | 实现位置 |
|---|---|---|---|
| 1 | `host.docker.internal` 在嵌套虚拟化（VMware / WSL2 原生 Docker Engine）只解析到 docker0 网桥，访问不到 Windows 主机 | 不依赖任何 host 别名。`.env` 里 `OPENAI_API_BASE` / `EMBEDDING_API_BASE` 由用户填部署机真实可达 URL；bridge 模式用网桥 IP（`http://172.17.0.1:8000/v1`），`--network host` 可用 localhost | `.env.example`、`wizard.sh` |
| 2 | WSL2 通过 9p 访问 NTFS，SQLite WAL（依赖 mmap / 共享内存）I/O 报错，容器无限重启 | install.sh mkdir 后立即 `df -T` 校验，拒绝 `/mnt/*`、`/media/*`、`/run/media/*` 与 9p/drvfs/tmpfs/overlay/cifs | `install.sh` 第 1 段 |
| 3 | 容器默认 UTC，业务用本地时间生成查询参数会与 UTC+8 数据错位 8 小时 | `apt install tzdata` + `ENV TZ=Asia/Shanghai` + `ln -snf /usr/share/zoneinfo/$TZ /etc/localtime` | `docker/Dockerfile.app` base 阶段 |
| 4-1 | 发布包带上开发机 `.env`，覆盖目标环境定制配置 | 发布包不含 `.env`；install.sh 仅在缺失时从 `.env.example` 创建；upgrade.sh 永不动 `.env` | `make-release.sh`、`install.sh`、`upgrade.sh` |
| 4-2 | 发布包遗漏静态资源，启动后 404 | 镜像内由 frontend 阶段构建并 COPY；install.sh 自检 `dist/bishon/index.html`；start.sh 再 `curl /bishon/` 验 200 | `Dockerfile.app`、`install.sh`、`start.sh` |
| 5 | 部署后不校验，容器起来了 ≠ 服务可用 | start.sh：① 等 `/healthz` 180s；② 校验 `/bishon/` 与 JS 资源；③ 失败自动 `docker logs \| tail -50` | `start.sh` 第 4–5 段 |
| 6 | 同卡跑 vLLM 时显存被预分配吃光：paddle 默认把池上限设成 92% 且只涨不退，`gpu-memory-utilization` 也常被设得过宽，容器一起来 vLLM 就从 0.3 s 退化到 >120 s | paddle 池上限压到 15%（`BISHON_PADDLE_GPU_MEM_FRACTION`）；推理侧 util 按实际 KV 用量收紧（见「显存预算」） | `bishon_kernel/utils/gpu_utils.py`、`.env.example` |

## 显存预算（同卡跑推理服务时）

Bishon 的 OCR / FAISS / rerank 与 vLLM 共卡时，显存要按"谁预分配了多少"算，不能只算权重。
本机（RTX 3080 Laptop 16 GB）实测：

| 进程 | 权重 | KV 池 / 池上限 | 说明 |
|---|---|---|---|
| vLLM `Qwen3.5-4B-AWQ` | 3.31 GiB | 5.86 GiB（util 0.6 + fp16 KV） | KV 实际使用率仅 3–5% |
| 同上，收紧后 | 3.31 GiB | 2.67 GiB（util 0.40 + `--kv-cache-dtype fp8`） | 容量 38,592 tokens，仍够 32768 单序列，省 3.2 GiB |
| vLLM `Qwen3-Embedding-0.6B` | 1.12 GiB | 3.56 → 2.0 GiB（util 0.3 → 0.2） | 8192 上下文只需约 0.9 GB KV |
| 容器内 paddle（OCR） | — | 默认上限 92% ≈ 15 GB，只涨不退；压到 25% ≈ 4 GB | 实测 A4（1240×1754）峰值约 2.2 GB，**压到 15%（2.4 GB）会卡在分配上** |
| 容器内 FAISS GPU | — | 10 万条 × 1024 维约 440 MB | 线性可预测 |
| 容器内 rerank（Qwen3-Reranker-0.6B） | 约 1.1 GiB | 约 1.5–2 GB | 仅 `RERANK_ENABLED=true` 时加载 |

实测结果：GPU 总占用 15.7 GB → 约 10.3 GB（容器未起）；容器全开 GPU 后约 14.6 GB，OCR 单页 20 s 内完成、
问答 47 s。再往上塞就会互相挤，所以 16 GB 卡上建议 **OCR 走 CPU**（`OCR_USE_GPU=false`，A4 单页几秒，
显存留给 LLM），`RERANK_ENABLED` 保持关闭。

要点：**vLLM 的 util 是上限不是用量**，按 KV 实际使用率的 5–10 倍留量即可；调低后必须确认日志里的
`GPU KV cache size` ≥ `max-model-len`，否则启动直接报错。

## 常见排障

### 启动后 `/healthz` 一直不通

```bash
docker logs bishon 2>&1 | tail -100
docker exec bishon ls /opt/bishon/app/bishon_kernel/bishon_server/dist/bishon/
docker exec bishon /opt/miniconda3/envs/bishon/bin/python -c "import torch; print(torch.cuda.is_available())"
docker exec bishon bash -lc 'echo LLM=$OPENAI_API_BASE; curl -sS -m 5 "$OPENAI_API_BASE/models" | head -c 200'
```

最后一条用单引号让 `$OPENAI_API_BASE` 在**容器内**展开。返回空说明容器访问不到推理服务——回到陷阱 #1。

### `/healthz` 通但 `/readyz` 一直 503

`/readyz` 读的是后台探测快照。看 `/api/health` 面板确认哪个子服务没就绪：

```bash
curl -s localhost:8777/api/health | python -m json.tool
```

`llm`/`embedding` 为 `unknown` 说明探测还没跑完或服务不可达；`M00N_SHOT` 之类 `disabled` 不算失败。确需"LLM 不就绪就不放流量"时设 `BISHON_READY_REQUIRE_LLM=1`。

### WSL2 部署：`torch.cuda.is_available()` 返回 False

容器里 `nvidia-smi` 正常但 torch/paddle 用不了，典型症状 `cuInit(0)` 返回 500（`CUDA_ERROR_SYMBOL_NOT_FOUND`）。根因是 `nvidia-container-runtime` 在 WSL 下 cherry-pick 驱动文件时漏掉 `libnvdxgdmal.so.1`。`start.sh` 已在 WSL 分支自动 bind-mount `/usr/lib/wsl:/usr/lib/wsl:ro`；手动 `docker run` 时要自己加这个挂载。完整清单见 [wsl-docker-gpu-pitfall.md](wsl-docker-gpu-pitfall.md)。

### 安装时报 "filesystem is 9p/drvfs"

把 `<host-dir>` 换成 WSL ext4 路径，如 `~/bishon-home` 或 `/var/lib/bishon`。不要用 `/mnt/c/...`。

### 升级后容器仍跑老代码

镜像 tag 与代码内容绑定，先确认容器实际在跑哪个 tag：

```bash
docker inspect bishon --format '{{.Config.Image}}'
cat /opt/bishon-home/.image-tag
docker exec bishon python -c "import bishon_kernel; print(bishon_kernel.__file__)"
```

三者不一致说明 upgrade.sh 没走完（被 `--no-restart` 打断或 start.sh 失败），重跑 `upgrade.sh` 或 `start.sh`。

### 镜像太大（>10 GB）

主体是 9.9 GB 的 conda 环境，`docker save` 的 tar 不压缩。带宽紧张时压缩传输：

```bash
docker save bishon-app:<ver> | zstd -19 -T0 > bishon-app-image-<ver>.tar.zst   # 约 6 GB
zstd -dc bishon-app-image-<ver>.tar.zst | docker load                          # 部署端
```

根治靠瘦身（见「构建镜像」下的体积构成表），属后续工作。

### 镜像构建慢 / 失败

耗时集中在两个下载：miniconda（~130MB）和 GPU wheel（torch 843MB + paddle 2GB + cudnn 707MB）。

- pip 默认走清华源；`pypi.nvidia.com` 直连约 0.1MB/s，不要用。
- `npm ci` 默认走 npmmirror。
- 浅克隆/代理环境下若 miniconda 两个源都失败，预先把安装包放进 `docker/` 并改 Dockerfile 为 `COPY`。
- 构建缓存：改了 `requirements*.txt` 会重跑 pydeps 层（十几分钟）；只改代码时重跑很快。

## 不在本文档范围

- **Ascend（CANN）镜像**：`docker/Dockerfile.ascend` 为占位文件，未实现。
- **Kubernetes 清单**：由使用方按 `docs/design/multimode-deployment-design.md` 的契约自行编写（`/healthz` 作 liveness、`/readyz` 作 readiness、`replicas: 1` + `strategy: Recreate`）。
- **docker-compose**：单容器 + 外部推理服务的设计不需要 compose。
- **CI 自动构建镜像**：当前人工构建。
- **Windows Docker Desktop**：主路径是 WSL/Linux。
