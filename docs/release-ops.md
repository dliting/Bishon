# Bishon V2 发布包操作规范

本文档规范发布包的制作、传输、保留和部署操作流程。

## 目录结构

### 开发机（制作端）

```
dist/
└── release-<ver>/
    ├── bishon-app-image-<ver>.tar        # 自包含镜像：代码 + Python 环境 + 前端 (~6 GB)
    ├── bishon-app-image-<ver>.tar.sha256
    ├── bishon-models-<ver>.tar.gz        # 模型权重 + tiktoken 离线缓存 (~1 GB)
    ├── bishon-models-<ver>.tar.gz.sha256
    ├── bishon-deploy-<ver>.tar.gz        # deploy.sh + scripts/ + .env.example
    ├── bishon-deploy-<ver>.tar.gz.sha256
    ├── VERSION                           # 版本号
    └── README.md                         # 文件清单 + 快速指引
```

**保留策略**：`dist/release-<ver>/` 按版本号隔离，`make-release.sh` 不会删除旧版本。开发机保留最新完整发布包，以便随时 scp 到其他机器离线部署。**不要手动清理 `dist/` 目录**，除非磁盘空间紧张且确认旧版本不再需要。

### 目标机器（部署端）

```
/opt/bishon-release/
├── 2.2.0/                               ← 旧版本保留（回滚用）
│   ├── bishon-app-image-2.2.0.tar
│   ├── bishon-models-2.2.0.tar.gz
│   └── ...
└── 2.2.1/                               ← 新版本
    ├── bishon-app-image-2.2.1.tar
    └── ...
```

**保留策略**：按版本号子目录组织，不覆盖旧版本。旧版本的镜像 tar 就是回滚依据。

## 制作发布包

```bash
# 完整发布：构建镜像 + 导出 tar + 打包模型 + 打部署包
bash scripts/docker/make-release.sh

# 复用已构建好的镜像（不重新 build）
bash scripts/docker/make-release.sh --skip-build --image bishon-app:2.2.1

# 只更新部署脚本（模型与镜像都不变）
bash scripts/docker/make-release.sh --skip-image --skip-models
```

产出在 `dist/release-<ver>/`，按 `VERSION` 文件中的版本号命名。

## 传输到目标机器

```bash
# 首次部署：整个版本目录（镜像 tar 约 6G，模型约 1G）
scp -r dist/release-<ver>/ ubuntu@<target>:/opt/bishon-release/<ver>/

# 只换代码（镜像 tar + deploy 包，模型复用旧版本）
scp dist/release-<ver>/bishon-app-image-<ver>.tar \
    dist/release-<ver>/bishon-deploy-<ver>.tar.gz \
    ubuntu@<target>:/opt/bishon-release/<ver>/
```

**禁止覆盖已有发布包**：目标机器上 `/opt/bishon-release/<ver>/` 已存在时，用新的版本号子目录，不要 `scp` 覆盖。

## 部署操作

### 首次安装

```bash
cd /opt/bishon-release/<ver>/
bash deploy.sh --non-interactive \
  --mode docker-offline \
  --host-dir /opt/bishon-home \
  --image  bishon-app-image-<ver>.tar \
  --models bishon-models-<ver>.tar.gz
```

### 增量升级（换镜像 = 换代码）

代码与 Python 环境都在镜像里，所以"升级"就是换镜像：

```bash
bash /opt/bishon-home/scripts/docker/upgrade.sh \
  --host-dir /opt/bishon-home \
  --image /opt/bishon-release/<new-ver>/bishon-app-image-<new-ver>.tar
```

需要同时换模型：

```bash
bash /opt/bishon-home/scripts/docker/upgrade.sh \
  --host-dir /opt/bishon-home \
  --image  /opt/bishon-release/<new-ver>/bishon-app-image-<new-ver>.tar \
  --models /opt/bishon-release/<new-ver>/bishon-models-<new-ver>.tar.gz
```

upgrade.sh 结尾自动 stop + start；只切镜像不重启时加 `--no-restart`。
`.env`、`BISHON_DB/`、`logs/` 一律不动。

## 回滚

旧镜像默认保留，回滚就是把 `.image-tag` 写回旧 tag：

```bash
echo "bishon-app:<old-ver>" > /opt/bishon-home/.image-tag
bash /opt/bishon-home/scripts/docker/stop.sh  --host-dir /opt/bishon-home
bash /opt/bishon-home/scripts/docker/start.sh --host-dir /opt/bishon-home
```

数据目录与配置从不被 upgrade 触碰，因此回滚不丢数据。

## 校验文件完整性

```bash
cd /opt/bishon-release/<ver>/
for f in *.sha256; do sha256sum -c "$f"; done
```
