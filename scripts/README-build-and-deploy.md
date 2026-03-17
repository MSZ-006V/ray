# 从源码构建 Ray Docker，并部署到 GCE 多节点

用于「改源码 → 编译 → 构建 Docker → 推送到 Artifact Registry → 在 GCE 上拉取并启动 Ray 集群」的流程自动化。

**默认两机拓扑（GCE）**：`ray-head`（head）+ `ray-worker`（worker）。适合 cross_node_pull 等实验。

## 前提

- 本机已能成功从源码安装 Ray：`pip install -e . --no-build-isolation`（在 `ray/python` 或仓库根目录，且已激活对应 conda 环境）。
- 本机已安装 Docker。
- 已配置好 `gcloud`（project/region/zone）并能 `gcloud compute ssh` 到目标实例。
- GCE 实例已安装 Docker，且其 service account 具备拉取 Artifact Registry 镜像的权限（至少 Artifact Registry Reader）。

## 步骤概览

1. **打 wheel** → 2. **打镜像** → 3. **push 镜像到 Artifact Registry**（`scripts/build-and-deploy-ray.sh`）  
2. **GCE 两节点拉取镜像并启动 Ray head/worker**（`scripts/deploy-gce-ray-cluster.sh`）

## 用法

```bash
cd /path/to/ray
conda activate ray-dev

# 1) Build & push image (Artifact Registry)
PROJECT_ID=ray-ar \
DOCKER_REGISTRY=us-west1-docker.pkg.dev/ray-ar/ray-dev/ray-dev \
./scripts/build-and-deploy-ray.sh

# 2) Deploy to GCE and start a 2-node cluster
PROJECT_ID=ray-ar \
AR_LOCATION=us-west1 \
AR_REPO=ray-dev \
AR_IMAGE=ray-dev \
GCE_ZONE=us-west1-b \
./scripts/deploy-gce-ray-cluster.sh
```

## 环境变量

| 变量 | 含义 | 默认 |
|------|------|------|
| `RAY_IMAGE` | 本地镜像名（构建用） | `ray-dev:latest` |
| `DOCKER_REGISTRY` | 目标镜像前缀（必填） | 无 |
| `DOCKER_TAG` | 目标镜像 tag | `latest` |
| `PROJECT_ID` | GCP 项目 ID | 无 |
| `AR_LOCATION` | Artifact Registry location | `us-west1` |
| `AR_REPO` | Artifact Registry repository | `ray-dev` |
| `AR_IMAGE` | Artifact Registry image name | `ray-dev` |
| `GCE_ZONE` | GCE zone | `us-central1-a` |
| `HEAD_INSTANCE` | Head 实例名 | `rayhead` |
| `WORKER_INSTANCE` | Worker 实例名 | `rayworker` |
| `HEAD_INTERNAL_IP` | Head 内网 IP（worker join 用） | `10.128.0.2` |
| `RAY_PORT` | Ray GCS 端口 | `6379` |
| `DOCKER_SHM_SIZE` | 容器 /dev/shm 大小（避免对象存储落盘） | `2g` |
| `HEAD_NUM_CPUS` | Head 节点 Ray 可用 CPU 数 | `2` |
| `WORKER_NUM_CPUS` | Worker 节点 Ray 可用 CPU 数 | `2` |
| `FULL_IMAGE` | 完整镜像引用（覆盖 AR_* 拼接） | 空（自动拼接） |

## 手动执行（不跑脚本时）

```bash
# 1. 打 wheel
cd ray/python && pip wheel . --no-build-isolation -w ../dist && cd ../..

# 2. 打镜像
docker build -f docker/Dockerfile.ray-dev -t ray-dev:latest .

# 3. push（Artifact Registry）
docker tag ray-dev:latest us-west1-docker.pkg.dev/ray-ar/ray-dev/ray-dev:latest
docker push us-west1-docker.pkg.dev/ray-ar/ray-dev/ray-dev:latest

# 4. 在 GCE 上启动（示意，建议直接用 deploy-gce-ray-cluster.sh）
# head:
# docker run -d --name ray-head --network host <FULL_IMAGE> ray start --head --port=6379 --num-cpus=0 --block
# worker:
# docker run -d --name ray-worker --network host <FULL_IMAGE> ray start --address=<HEAD_INTERNAL_IP>:6379 --num-cpus=2 --block
```

连接集群：在 head 上 `ray.init(address="127.0.0.1:6379")`，或在能访问 head 的机器上 `ray.init(address="<HEAD_INTERNAL_IP>:6379")`。
