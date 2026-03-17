#!/usr/bin/env bash
# Deploy a Ray Docker image to 2 GCE instances and start a simple cluster.
#
# Default topology:
#   - ray-head  (external: 34.56.218.111, internal: 10.128.0.2)  -> Ray head (GCS port 6379)
#   - ray-worker(external: 34.58.15.204,  internal: 10.128.0.3)  -> Ray worker joins head
#
# This script runs FROM YOUR LOCAL MACHINE and uses gcloud compute ssh to execute docker commands remotely.
#
# Prereqs:
#   - gcloud configured (correct project set)
#   - the two instances already exist and are reachable with gcloud compute ssh
#   - docker is installed on both instances (or install it once manually)
#   - the instances' service account can pull from Artifact Registry
#
# Usage:
#   export PROJECT_ID=ray-ar
#   export AR_LOCATION=us-west1
#   export AR_REPO=ray-dev
#   export AR_IMAGE=ray-dev
#   export DOCKER_TAG=latest
#   export GCE_ZONE=us-west1-b
#   ./scripts/deploy-gce-ray-cluster.sh
#
# Or provide an explicit image:
#   export FULL_IMAGE=us-west1-docker.pkg.dev/ray-ar/ray-dev/ray-dev:latest
#   ./scripts/deploy-gce-ray-cluster.sh

set -euo pipefail

RAY_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$RAY_REPO_ROOT"

GCE_ZONE="${GCE_ZONE:-us-central1-a}"
HEAD_INSTANCE="${HEAD_INSTANCE:-rayhead}"
WORKER_INSTANCE="${WORKER_INSTANCE:-rayworker}"

HEAD_INTERNAL_IP="${HEAD_INTERNAL_IP:-10.128.0.2}"
RAY_PORT="${RAY_PORT:-6379}"
DOCKER_SHM_SIZE="${DOCKER_SHM_SIZE:-2g}"
# For the default 2-node setup, both nodes should have CPUs so that experiments
# like cross_node_pull can pin data/compute on different nodes.
HEAD_NUM_CPUS="${HEAD_NUM_CPUS:-2}"
WORKER_NUM_CPUS="${WORKER_NUM_CPUS:-2}"

PROJECT_ID="${PROJECT_ID:-}"
AR_LOCATION="${AR_LOCATION:-us-west1}"
AR_REPO="${AR_REPO:-ray-dev}"
AR_IMAGE="${AR_IMAGE:-ray-dev}"
DOCKER_TAG="${DOCKER_TAG:-latest}"

FULL_IMAGE="${FULL_IMAGE:-}"
if [[ -z "$FULL_IMAGE" ]]; then
  if [[ -z "$PROJECT_ID" ]]; then
    echo "ERROR: set PROJECT_ID (or set FULL_IMAGE explicitly)."
    exit 1
  fi
  FULL_IMAGE="${AR_LOCATION}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}/${AR_IMAGE}:${DOCKER_TAG}"
fi

_require() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing required command: $1"; exit 1; }
}

_require gcloud

_gssh() {
  local instance="$1"
  shift
  gcloud compute ssh "$instance" --zone="$GCE_ZONE" --command "$*"
}

_ensure_docker() {
  local instance="$1"
  echo "Ensuring docker is installed on $instance ..."
  _gssh "$instance" "command -v docker >/dev/null 2>&1 && (sudo docker ps >/dev/null 2>&1 || true) && exit 0; \
    if command -v apt-get >/dev/null 2>&1; then \
      sudo apt-get update -y && sudo apt-get install -y docker.io && sudo systemctl enable --now docker; \
    elif command -v yum >/dev/null 2>&1; then \
      sudo yum install -y docker && sudo systemctl enable --now docker; \
    else \
      echo 'ERROR: unsupported OS (no apt-get/yum). Install docker manually.'; exit 1; \
    fi"
}

_docker_login_ar() {
  local instance="$1"
  local registry_host="$2"
  echo "Logging in to Artifact Registry on $instance ($registry_host) ..."
  # Use the instance service account token from the metadata server.
  _gssh "$instance" "TOKEN=\$(curl -sf -H 'Metadata-Flavor: Google' \
    'http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token' \
    | python3 -c 'import sys,json; print(json.load(sys.stdin)[\"access_token\"])'); \
    echo \"\$TOKEN\" | sudo docker login -u oauth2accesstoken --password-stdin \"https://${registry_host}\" >/dev/null"
}

_stop_rm() {
  local instance="$1"
  local name="$2"
  _gssh "$instance" "sudo docker stop '$name' >/dev/null 2>&1 || true; sudo docker rm '$name' >/dev/null 2>&1 || true"
}

echo "Using image: $FULL_IMAGE"
echo "Zone: $GCE_ZONE"
echo "Head: $HEAD_INSTANCE (internal $HEAD_INTERNAL_IP)"
echo "Worker: $WORKER_INSTANCE"

REGISTRY_HOST="$(echo "$FULL_IMAGE" | awk -F/ '{print $1}')"

echo "[1/4] Pull image on head and worker ..."
_ensure_docker "$HEAD_INSTANCE"
_ensure_docker "$WORKER_INSTANCE"
_docker_login_ar "$HEAD_INSTANCE" "$REGISTRY_HOST"
_docker_login_ar "$WORKER_INSTANCE" "$REGISTRY_HOST"
_gssh "$HEAD_INSTANCE" "sudo docker pull '$FULL_IMAGE'"
_gssh "$WORKER_INSTANCE" "sudo docker pull '$FULL_IMAGE'"

echo "[2/4] Start Ray head on $HEAD_INSTANCE ..."
_stop_rm "$HEAD_INSTANCE" "ray-head"
_gssh "$HEAD_INSTANCE" "sudo docker run -d --name ray-head --network host --shm-size='$DOCKER_SHM_SIZE' '$FULL_IMAGE' start --head --port='$RAY_PORT' --num-cpus='$HEAD_NUM_CPUS' --block"

echo "[3/4] Start Ray worker on $WORKER_INSTANCE (join $HEAD_INTERNAL_IP:$RAY_PORT) ..."
_stop_rm "$WORKER_INSTANCE" "ray-worker"
_gssh "$WORKER_INSTANCE" "sudo docker run -d --name ray-worker --network host --shm-size='$DOCKER_SHM_SIZE' '$FULL_IMAGE' start --address='$HEAD_INTERNAL_IP:$RAY_PORT' --num-cpus='$WORKER_NUM_CPUS' --block"

echo "[4/4] (Optional) Quick cluster check on head ..."
_gssh "$HEAD_INSTANCE" "sudo docker exec ray-head python - <<'PY'
import ray
ray.init(address='127.0.0.1:${RAY_PORT}')
print('cluster_resources=', ray.cluster_resources())
PY"

echo "Done."
echo "Connect from head: ray.init(address='127.0.0.1:${RAY_PORT}')"
echo "Or from anywhere that can reach head: ray.init(address='${HEAD_INTERNAL_IP}:${RAY_PORT}')"
