#!/usr/bin/env bash
set -euo pipefail

RG="${RG:-AI-on-AKS-demo}"
CLUSTER="${CLUSTER:-ai-aks-demo}"
AIRUNWAY_REPO="${AIRUNWAY_REPO:-https://github.com/kaito-project/airunway.git}"
AIRUNWAY_REF="${AIRUNWAY_REF:-fe3b0d1ee31e670a425398f165d95723c1e60504}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKDIR="${WORKDIR:-$ROOT/.work/airunway}"
RENDERED_DIR="$ROOT/.work/rendered"

CONTROLLER_IMAGE="ghcr.io/kaito-project/airunway/controller@sha256:d1ae0569b7ce7099e45277bb4963ed96154a19d11443ec310507d92265deca22"
DASHBOARD_IMAGE="ghcr.io/kaito-project/airunway/dashboard@sha256:62568a3dca3a33fb1f20b081aa2478bcf21f4300500fb913c298e95919341493"
KAITO_PROVIDER_IMAGE="ghcr.io/kaito-project/airunway/kaito-provider@sha256:ab1c7bc3d178f407922b156e637e1ced57ec1e77618304ab2c712079cb1ad113"

require() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

require az
require git
require kubectl
require python3

mkdir -p "$(dirname "$WORKDIR")" "$RENDERED_DIR"

if [[ ! -d "$WORKDIR/.git" ]]; then
  git clone "$AIRUNWAY_REPO" "$WORKDIR"
fi

git -C "$WORKDIR" fetch --depth 100 origin main
git -C "$WORKDIR" checkout --detach "$AIRUNWAY_REF" >/dev/null

python3 - "$WORKDIR/deploy/controller.yaml" "$RENDERED_DIR/controller-automatic.yaml" "$CONTROLLER_IMAGE" <<'PY'
import re
import sys
from pathlib import Path

src, dst, controller_image = sys.argv[1:]
text = Path(src).read_text()
docs = re.split(r"(?m)^---\s*$", text)
kept = []
for doc in docs:
    if re.search(r"(?m)^kind:\s*MutatingWebhookConfiguration\s*$", doc):
        continue
    kept.append(doc.strip())
rendered = "\n---\n".join(doc for doc in kept if doc)
rendered = rendered.replace("ghcr.io/kaito-project/airunway/controller:latest", controller_image)
Path(dst).write_text(rendered + "\n")
PY

sed \
  -e "s#ghcr.io/kaito-project/airunway/dashboard:latest#$DASHBOARD_IMAGE#g" \
  "$WORKDIR/deploy/dashboard.yaml" > "$RENDERED_DIR/dashboard-automatic.yaml"

sed \
  -e "s#ghcr.io/kaito-project/airunway/kaito-provider:latest#$KAITO_PROVIDER_IMAGE#g" \
  "$WORKDIR/providers/kaito/deploy/kaito.yaml" > "$RENDERED_DIR/kaito-provider-automatic.yaml"

if [[ "${RENDER_ONLY:-false}" == "true" ]]; then
  echo "Rendered manifests in $RENDERED_DIR"
  exit 0
fi

echo "Installing managed KAITO add-on..."
az aks update -g "$RG" -n "$CLUSTER" --enable-ai-toolchain-operator -o none

echo "Installing AI Runway controller..."
kubectl apply -f "$RENDERED_DIR/controller-automatic.yaml"

echo "Installing KAITO provider shim..."
kubectl apply -f "$RENDERED_DIR/kaito-provider-automatic.yaml"

echo "Installing AI Runway dashboard..."
kubectl apply -f "$RENDERED_DIR/dashboard-automatic.yaml"

echo "Configuring KAITO provider for AKS Automatic T4 node provisioning..."
kubectl set env deploy/airunway-kaito-provider -n airunway-system \
  AIRUNWAY_KAITO_NODE_AUTO_PROVISIONING=true \
  AIRUNWAY_KAITO_GPU_INSTANCE_TYPE=Standard_NC4as_T4_v3

echo "Waiting for AI Runway deployments..."
kubectl rollout status deploy/airunway-controller-manager -n airunway-system --timeout=180s
kubectl rollout status deploy/airunway-kaito-provider -n airunway-system --timeout=180s
kubectl rollout status deploy/airunway -n airunway-system --timeout=180s

echo "Done. Dashboard: kubectl port-forward -n airunway-system svc/airunway 3001:80"
