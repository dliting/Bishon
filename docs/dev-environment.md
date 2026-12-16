# Bishon V2 开发与部署

三种形态：**裸金属**（直接跑源码）、**Docker**（自包含镜像 + 挂载数据卷）、
**离线发布包**（镜像 tar + 模型 tar + 部署包）。日常改代码用裸金属，
交付前构建镜像。本文只讲怎么跑起来、怎么验证；排障细节见
[`docs/deployment.md`](./deployment.md)。

## 一、环境（一次性）

Linux 或 WSL2 Ubuntu 22.04（与镜像 base 一致，glibc 兼容）。Windows 下**必须**
把仓库放在 WSL 的 ext4 上：SQLite WAL 依赖共享内存和可写 mmap，`/mnt/c` 之类
的 9p 文件系统不支持，会直接 I/O 报错。

```bash
# Windows PowerShell
wsl --install -d Ubuntu-22.04

# WSL 内
wget https://mirrors.tuna.tsinghua.edu.cn/anaconda/miniconda/Miniconda3-latest-Linux-x86_64.sh
bash Miniconda3-latest-Linux-x86_64.sh -b -p /opt/miniconda3
source /opt/miniconda3/etc/profile.d/conda.sh
conda create -n bishon python=3.11 -y && conda activate bishon

git clone git@github.com:dliting/Bishon.git /opt/Bishon/V2
cd /opt/Bishon/V2
bash scripts/common/install-requirements.sh --gpu    # 无显卡用 --cpu
cp .env.example .env                                 # 填 OPENAI_API_BASE / EMBEDDING_API_BASE
bash scripts/common/download-models.sh               # Rerank + OCR，约 1.3 GB
```

目录约定：源码、`BISHON_DB/`、`logs/` 放 ext4；`models/` 只做只读 mmap，
可以符号链接到 Windows 省空间。`BISHON_DB` 一旦跨 9p 必然出 WAL 错误。

## 二、开发

### 改代码

| 改动位置 | 生效方式 |
|---|---|
| `bishon_kernel/`（后端） | 重启服务 |
| `front_end/`（前端） | `npm run build`，再把 `dist/` 拷到 `bishon_kernel/bishon_server/` |

```bash
cd front_end && npm ci --legacy-peer-deps && npm run build && cd ..
cp -r front_end/dist bishon_kernel/bishon_server/
```

### 装依赖

依赖只从 `requirements*.txt` 来，四份文件按形态组合：核心 + (`cpu` | `gpu`) +
`gpu-runtime`，由脚本选路径并校验。

```bash
bash scripts/common/install-requirements.sh --gpu              # 安装 + 校验
bash scripts/common/install-requirements.sh --gpu --verify-only # 只校验
```

**临时 `pip install` 的包必须写回 requirements**，否则本地跑得好好的，进镜像就
是 ImportError——这是这类项目最常见的上线事故。

### 运行

```bash
bash start-bare-metal.sh            # 前台
bash start-bare-metal.sh --daemon   # 后台，日志 logs/backend.log
bash stop-bare-metal.sh             # 停止

curl http://localhost:8777/api/health   # 存活
curl http://localhost:8777/bishon/      # 前端
```

LLM 与 Embedding 是外部服务（vLLM 等），地址配在 `.env` 的 `OPENAI_API_BASE`
/ `EMBEDDING_API_BASE`，启动方法和显存预算见 [`docs/vllm-deployment.md`](./vllm-deployment.md)。

### 测试

```bash
bash run_all_tests.sh                                   # 后端 + 前端 + shell + e2e

python -m pytest tests/backend/unit -q                  # 单跑后端单测
bats tests/scripts/test_docker_scripts.bats             # 单跑 shell 测试
```

e2e 依赖后端已在 8777 运行。

### 裸机还是容器

日常用裸机（热重载、秒级反馈），只有下面几类改动必须过一遍镜像：

| 差异点 | 裸机 | 镜像 |
|---|---|---|
| Python 环境 | `envs/bishon`，可被就地 `pip install` 改动 | 独立副本，只由 requirements 生成 |
| GPU | 直接用宿主驱动 | `nvidia-container-runtime` 注入；WSL 要挂 `/usr/lib/wsl` |
| 路径 | 默认 `$HOME` 下一套 | 强制 `BISHON_HOME=/data`，模型卷空就拒绝启动 |
| 前端产物 | 本地 `npm run build` | Dockerfile 内 node:22 构建 |

**不用构建镜像**：后端逻辑、prompt、前端源码。
**必须构建镜像**：依赖清单、entrypoint、路径契约、GPU / 显存设置、部署脚本。

需要写代码即时生效又要求环境与生产一致时，用开发镜像（代码挂载、依赖复用）：

```bash
bash scripts/docker/build-image.sh --dev
docker run --rm --gpus all --network host \
    -v /opt/Bishon/V2/main:/opt/bishon/app \
    -v /opt/bishon-home:/data --env-file /opt/bishon-home/.env \
    bishon-dev:2.2.0
```

## 三、部署

### 发布侧（开发机）

```bash
bash scripts/docker/build-image.sh --deps-only          # 首次：固化 4 GB 依赖层
bash scripts/docker/build-image.sh --version 2.2.0      # 日常：五分钟出镜像
bash scripts/docker/make-release.sh --version 2.2.0     # 镜像 tar + 模型 tar + 部署包
```

`--deps-only` 只需跑一次：它给依赖层打 `bishon-pydeps:<ver>` tag，
`docker image prune` 不会再删，之后全量构建直接复用，否则每次重建都要重下
4 GB wheel。

### 部署侧（部署机）

三种方式统一由 `deploy.sh` 入口，首次直接跑 `bash deploy.sh` 走向导。

| 形态 | 适用场景 | 命令 |
|---|---|---|
| 裸金属 | 无 Docker，直接跑源码 | `--mode bare-metal --source-dir <repo> --host-dir /opt/bishon-home` |
| Docker 在线 | 部署机能访问 registry | `--mode docker-online --registry aliyun --host-dir /opt/bishon-home --models <tar.gz>` |
| Docker 离线 | 内网，镜像走 tar | `--mode docker-offline --image <tar> --models <tar.gz> --host-dir /opt/bishon-home` |

```bash
# 例：离线部署
bash deploy.sh --non-interactive \
  --mode docker-offline \
  --host-dir /opt/bishon-home \
  --image  bishon-app-image-2.2.0.tar \
  --models bishon-models-2.2.0.tar.gz
```

三种形态共用同一份路径契约：数据全部落在 `--host-dir`（容器里挂成 `/data`），
代码不进 host-dir——Docker 形态在镜像里，裸金属形态在 `--source-dir` 里。
**备份 host-dir 就等于备份全部业务数据与配置。**

升级、回滚、卸载、排障见 [`docs/deployment.md`](./deployment.md)；发布链路细节见
[`docs/release-ops.md`](./release-ops.md)。

## 四、常见问题

- **镜像里跑的还是旧代码**：代码固化在镜像内，改动需要重建（`build-image.sh`，依赖层命中约五分钟），再用 `deploy.sh upgrade` 换镜像。
- **SQLite 报 WAL 错误**：`df -T BISHON_DB` 必须是 ext4（或 btrfs/xfs），不能是 9p/overlay/tmpfs。
- **WSL 连不上 Windows 上的服务**：NAT 模式下 `localhost` 指 WSL 自己，用 `ip route show default` 的网关 IP 配 `.env`，或改用镜像网络模式。
- **构建时又在下载 4 GB**：依赖层没有 tag，先跑 `--deps-only`；另外改 `requirements*.txt` 或 pydeps 段任何 `ENV` 都会让该层重建。
