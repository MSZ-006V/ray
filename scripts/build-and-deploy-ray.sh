#!/usr/bin/env bash
# 改完 Ray 源码后运行此脚本：打 wheel → 打 Docker 镜像 → push 到 Artifact Registry（或其他 registry）
#
# 依赖：本机已能成功 pip install -e . --no-build-isolation，且已安装 docker
#
# 用法：
#   export RAY_IMAGE=ray-dev:latest
#   export DOCKER_REGISTRY=...  # 必填；例如 us-west1-docker.pkg.dev/<project>/<repo>/<image>
#   export DOCKER_TAG=latest    # 可选
#
# 示例：
#   DOCKER_REGISTRY=us-west1-docker.pkg.dev/ray-ar/ray-dev/ray-dev ./scripts/build-and-deploy-ray.sh
#
set -e

RAY_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$RAY_REPO_ROOT"

RAY_IMAGE="${RAY_IMAGE:-ray-dev:latest}"
DOCKER_REGISTRY="${DOCKER_REGISTRY:-}"
DOCKER_TAG="${DOCKER_TAG:-latest}"
PYTHON_VERSION="${PYTHON_VERSION:-}"
PYTHON_BIN="${PYTHON_BIN:-python}"

if [[ -z "$DOCKER_REGISTRY" ]]; then
  echo "ERROR: DOCKER_REGISTRY is required (e.g. us-west1-docker.pkg.dev/<project>/<repo>/<image>)"
  exit 1
fi

PY_DETECTED="$("$PYTHON_BIN" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
case "$PY_DETECTED" in
  3.8|3.9|3.10|3.11) ;;
  *)
    echo "ERROR: Detected Python $PY_DETECTED via PYTHON_BIN=$PYTHON_BIN; Ray build supports 3.8–3.11."
    echo "Tip: activate a py3.10/3.11 environment, or run with PYTHON_BIN=python3.10 (and optionally PYTHON_VERSION=3.10)."
    exit 1
    ;;
esac

echo "[1/3] Building wheel (python) ..."
rm -rf dist && mkdir -p dist
# 必须使用 Python 3.8–3.11（建议 conda activate ray-dev），否则 wheel 与镜像内 Python 3.9 不兼容
(cd python && "$PYTHON_BIN" -m pip wheel . --no-build-isolation -w ../dist)
echo "[2/3] Building Docker image ..."
if [[ -z "$PYTHON_VERSION" ]]; then
  # Match wheel tag (cp310, cp39, ...) by default.
  PYTHON_VERSION="$PY_DETECTED"
fi
echo "Using PYTHON_VERSION=$PYTHON_VERSION for docker base image"
docker build --build-arg "PYTHON_VERSION=$PYTHON_VERSION" -f docker/Dockerfile.ray-dev -t "$RAY_IMAGE" .

echo "[3/3] Tagging and pushing image ..."
FULL_IMAGE="$DOCKER_REGISTRY:$DOCKER_TAG"
docker tag "$RAY_IMAGE" "$FULL_IMAGE"
docker push "$FULL_IMAGE"

echo "Done. Pushed: $FULL_IMAGE"
