# Bishon Python 环境基线与瘦身记录

| 项目 | 内容 |
|---|---|
| 状态 | 已完成第一轮瘦身 |
| 适用版本 | 2.2.0（`/opt/bishon-home/python-env`，Python 3.11.15） |
| 用途 | 为"代码进镜像"（多形态部署设计 C21）准备可复现、体积可控的运行时 |

## 概述

镜像里最大的东西是 Python 环境，不是代码。本文记录该环境的实际构成、已清理项与判据、以及进入镜像前的注意事项，避免下次凭感觉删包。

**结论**：`site-packages` 从 **11.0 GB 降到 9.94 GB**（净减约 1.0 GB），且这是一次"低风险清理"的上限——再往下就要动依赖结构本身（见第 4 节）。

## 1 环境构成

| 层 | 体积 | 说明 |
|---|---|---|
| `paddle/libs` | 2.9 GB | paddlepaddle-gpu 自带的 CUDA/cuDNN 运行库 |
| `nvidia/` | ~2.0 GB | pip 安装的 CUDA 12.6 wheels（cuBLAS/cuDNN/NCCL 等） |
| `torch` | 1.7 GB | 其中 `torch/lib` 1.5 GB |
| `paddle` 其余 | 0.5 GB | base / include / distributed |
| 其余 200 个包 | ~2.8 GB | transformers、pandas、opencv、pymupdf、faiss 等 |

一个不能忽略的事实：**paddle 与 torch 各自带一份 CUDA 运行库**，互相不共享。这是 6 GB 的来源，也是这个镜像的地板。

## 2 已清理项

判据：从 `requirements.txt` + `requirements-dev.txt` 出发做依赖可达性分析（**排除 extras**），再对候选包做全仓 import 引用检查，两者都不需要的才删。

| 清理项 | 体积 | 判据 |
|---|---|---|
| `triton` | 696 MB | 仅 `torch.compile` 使用；代码中无 `torch.compile` |
| `nvidia-cudnn-cu13` / `nvidia-cusparselt-cu13` / `nvidia-nccl-cu13` + 6 个 cu13 小包 | 净收益小 | 属 CUDA 13 wheel 残留，零依赖者（详见第 3 节注意事项） |
| `spacy` / `unstructured` / `unstructured-client` | 0（幽灵元数据） | 只有 `dist-info`、无源码目录；代码未导入 `unstructured` |
| spacy 语言栈：`blis` `thinc` `srsly` `confection` `weasel` `spacy-loggers` `spacy_legacy` `cymem` `preshed` `murmurhash` `wasabi` `catalogue` | ~22 MB | 随 spacy 卸载后零依赖者、零 import |
| `langdetect` `smart-open` `python-oxmsg` `python-iso639` `installer` | ~6 MB | 同上 |
| `concurrent-log-handler` / `portalocker` | 167 KB | 零依赖者 |
| `__pycache__` / `*.pyc` / `include/` / `tests/` | ~110 MB | 运行时不需要 |

**保留未删**（虽然"看起来无用"）：

| 包 | 原因 |
|---|---|
| `pypdf` `emoji` `cloudpathlib` | paddlex/paddleocr 侧存在真实 import |
| `numba` `llvmlite`（176 MB） | 仍被 `modelscope` 侧依赖 |
| `shapely` `pyclipper` `python-bidi` | paddleocr 文档方向/版面处理运行时需要 |
| `uvloop` `httptools` `watchfiles` `websockets` | `uvicorn[standard]` 的 extras，服务端运行时需要 |

## 3 三个必须记住的坑

### 3.1 `nvidia-*` wheels 共享 `nvidia/` 目录

`nvidia-cudnn-cu12` 与 `nvidia-cudnn-cu13`、`nvidia-nccl-cu12` 与 `-cu13` 都往 **同一个** `nvidia/cudnn/`、`nvidia/nccl/` 目录安装。用 `pip uninstall` 移除其中一个版本时，pip 会按自己的 RECORD 删文件，**连带删掉另一个版本仍在用的 `.so`**，症状是：

```
ImportError: libcudnn.so.9: cannot open shared object file
```

正确做法：要么不碰这两个版本共存的局面，要么用 `rm -rf` 精确删除某个版本独占的子目录，要么准备好 `pip install --no-deps --force-reinstall` 复原（本文实测有效）。

### 3.2 `$ENV/bin/pip` 的 shebang 可能指向别的环境

`/opt/bishon-home/python-env/bin/pip` 的第一行是：

```
#!/opt/miniconda3/envs/bishon/bin/python3.11
```

也就是说裸跑 `python-env/bin/pip uninstall` 操作的是 **conda 那份环境**，不是 python-env。凡是要改动某个具体环境，一律用 `\<该环境\>/bin/python -m pip`。

### 3.3 用 `du -sb` 而不是 RECORD 求和

按 `RECORD` 累加得到的体积会比实际大 3 GB（硬链接/共享文件被重复计算）。判断瘦身效果只认 `du -sb`。

## 4 未处理，但会在镜像阶段处理的结构性问题

| 问题 | 体积 | 为什么不在这里动 | 镜像阶段怎么解 |
|---|---|---|---|
| `paddlepaddle`（CPU）与 `paddlepaddle-gpu` 双装，同版本 3.3.1，共用 `paddle/` 目录 | 3.4 GB（共享） | 卸载陷阱同 3.1，风险高于收益 | 干净重建时只装 `paddlepaddle-gpu` |
| `opencv-python`（4.13）与 `opencv-contrib-python`（4.10）双装，共用 `cv2/` | ~300 MB | 同上 | 只装 `opencv-contrib-python==4.10.0.84`（paddlex 指定版本） |
| pip 版 CUDA 12.6 wheels | ~2.0 GB | 与 torch 强绑定 | 用 `nvidia/cuda:12.6.x-cudnn-runtime` 作基础镜像，torch 以 `--no-deps` 安装复用系统 CUDA |

保守估计：三项都处理掉，`site-packages` 可再降 **2.5~3 GB**，落到 7 GB 左右。

## 5 对镜像构建的直接影响

| 建议 | 理由 |
|---|---|
| 依赖与代码分两层 | 依赖层几乎不变，代码层频繁变；现在 `upgrade.sh` 靠覆盖 hostPath，镜像 tag 与代码无关 |
| `pip install --no-cache-dir` | 构建期缓存不进层 |
| 构建末尾删 `**/tests`、`**/include`、`**/__pycache__`、`*.pyc` | 实测省 110 MB，零运行时影响 |
| `requirements-gpu.txt` 覆盖层 + 安装脚本（已落地，见 5.1） | 现有 `requirements.txt` 声明的是 CPU 版 `paddlepaddle` / `faiss-cpu`，与运行时实际使用的 GPU 版不一致，靠注释让人手工换包，不可复现 |
| 不要整份复制 conda 目录 | `conda-meta`、`bin`（33 MB）、`share`（20 MB）在运行时无用 |

### 5.1 已落地的文件

| 文件 | 作用 |
|---|---|
| `requirements-gpu.txt` | GPU 覆盖层：锁定 torch 2.12.0+cu126、faiss-gpu-cu12、paddlepaddle-gpu、opencv-contrib-python，并声明 cu126 两个索引源 |
| `scripts/common/install-requirements.sh` | 一键安装：装 base → 卸掉 CPU/重复变体 → 装 GPU 层 → 清 CUDA13 残留并复原 cu12 三件套 → 导入校验 |

```bash
bash scripts/common/install-requirements.sh            # CPU 形态
bash scripts/common/install-requirements.sh --gpu     # GPU 形态
BISHON_PY=/opt/bishon-home/python-env/bin/python \
  bash scripts/common/install-requirements.sh --gpu   # 指定已有环境
```

脚本解决的是两个不可省略的细节：**卸载必须排在安装之前**（3.1 的共享目录互删），以及**换成 cu126 torch 后旧 cu13 wheels 不会自动消失**，需要显式清理并把被连带删除的 cu12 三件套复原。

覆盖层让第 4 节的三项结构性问题在干净构建时自然消失：只有一份 GPU 变体，不再有双装。

## 6 复现方式

```bash
ENV=/opt/bishon-home/python-env
# 1. 快照（回滚依据）
$ENV/bin/python -m pip freeze > env-snapshot-$(date +%Y%m%d).txt
# 2. 体积基线
du -sb $ENV/lib/python3.11/site-packages
# 3. 依赖可达性分析（排除 extras 后找孤立包）
#    脚本见本文件附录，或按第 2 节判据自行实现
# 4. 清理后必须跑功能验证
cd <repo> && PYTHONPATH=. $ENV/bin/python -c \
  "import bishon_kernel.bishon_server.app as a; print('routes', len(a.app.routes))"
$ENV/bin/python -c "import torch, paddle, faiss; print(torch.cuda.is_available(), paddle.device.is_compiled_with_cuda(), faiss.get_num_gpus())"
```

验收标准：三条命令分别输出 `routes 19`、`True True 1`。

## 附录：分析脚本要点

依赖可达性分析的关键是**排除 extras**——`pkg.requires` 里带 `extra ==` 标记的行，默认安装时并不存在。不排除的话，`paddlex[genai-vllm-server]` 之类的可选依赖会被当成必需项，真正的孤立包全被掩盖（本文首轮分析因此漏掉了整条 spacy 语言栈）。
