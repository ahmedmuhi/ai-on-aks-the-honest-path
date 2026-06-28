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
KAITO_PROVIDER_IMAGE="${KAITO_PROVIDER_IMAGE:-}"
KAITO_PROVIDER_PATCHED_TAG="${KAITO_PROVIDER_PATCHED_TAG:-aksauto-${AIRUNWAY_REF:0:12}}"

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
require sha1sum

aks_update_retry() {
  local label="$1"
  shift
  local max_attempts="${AKS_UPDATE_RETRY_ATTEMPTS:-60}"
  local delay_seconds="${AKS_UPDATE_RETRY_DELAY_SECONDS:-30}"
  local attempt log_file
  log_file="$(mktemp)"

  for attempt in $(seq 1 "$max_attempts"); do
    if "$@" >"$log_file" 2>&1; then
      rm -f "$log_file"
      return 0
    fi

    if grep -Eqi 'OperationNotAllowed|in progress .*managed cluster operation|in progress update managed cluster operation' "$log_file" &&
       (( attempt < max_attempts )); then
      echo "$label blocked by an in-progress AKS operation; retrying in ${delay_seconds}s (${attempt}/${max_attempts})..."
      sleep "$delay_seconds"
      continue
    fi

    cat "$log_file" >&2
    rm -f "$log_file"
    return 1
  done
}

stable_suffix() {
  local value="$1"
  printf '%s' "$value" | sha1sum | cut -c1-6
}

serving_acr_name() {
  local sub_id suffix
  sub_id="$(az account show --query id -o tsv)"
  suffix="$(stable_suffix "$sub_id-$RG")"
  printf 'aiaksdemoacr%s' "$suffix"
}

patch_kaito_provider_for_aks_automatic() {
  local transformer="$WORKDIR/providers/kaito/transformer.go"
  python3 - "$transformer" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
old = '''\tmatchLabels := map[string]interface{}{
\t\t"kubernetes.io/os": "linux",
\t}
'''
new = '''\tmatchLabels := map[string]interface{}{}
\tif !kaitoNodeAutoProvisioningEnabled() {
\t\tmatchLabels["kubernetes.io/os"] = "linux"
\t}
'''
if old in text:
    path.write_text(text.replace(old, new))
elif new not in text:
    raise SystemExit("could not patch KAITO provider transformer for AKS Automatic")
PY

  cat > "$WORKDIR/providers/kaito/Dockerfile.aksauto" <<'EOF'
FROM golang:1.25 AS builder
ARG TARGETOS=linux
ARG TARGETARCH=amd64

WORKDIR /workspace
ENV GOWORK=off

COPY controller/go.mod controller/go.sum controller/
COPY providers/kaito/go.mod providers/kaito/go.sum providers/kaito/
RUN cd providers/kaito && go mod download

COPY controller/ controller/
COPY providers/kaito/ providers/kaito/

RUN cd providers/kaito && go mod tidy
RUN cd providers/kaito && CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -a -o provider cmd/main.go

FROM gcr.io/distroless/static:nonroot
WORKDIR /
COPY --from=builder /workspace/providers/kaito/provider .
USER 65532:65532

ENTRYPOINT ["/provider"]
EOF
}

ensure_patched_kaito_provider_image() {
  local acr_name acr_login image_ref
  acr_name="${SERVING_ACR_NAME:-$(serving_acr_name)}"

  echo "Ensuring serving ACR $acr_name..."
  az acr show -g "$RG" -n "$acr_name" -o none >/dev/null 2>&1 ||
    az acr create -g "$RG" -n "$acr_name" -l "$(az group show -n "$RG" --query location -o tsv)" \
      --sku Premium --admin-enabled false -o none

  aks_update_retry "Serving ACR attach" \
    az aks update -g "$RG" -n "$CLUSTER" --attach-acr "$acr_name" -o none

  acr_login="$(az acr show -g "$RG" -n "$acr_name" --query loginServer -o tsv)"
  image_ref="$acr_login/airunway-kaito-provider:$KAITO_PROVIDER_PATCHED_TAG"

  if az acr repository show-tags -n "$acr_name" --repository airunway-kaito-provider \
      --query "[?@=='$KAITO_PROVIDER_PATCHED_TAG'] | [0]" -o tsv 2>/dev/null | grep -qx "$KAITO_PROVIDER_PATCHED_TAG"; then
    echo "Using existing patched KAITO provider image: $image_ref"
  else
    echo "Building patched KAITO provider image: $image_ref"
    az acr build -r "$acr_name" \
      -t "airunway-kaito-provider:$KAITO_PROVIDER_PATCHED_TAG" \
      -f "$WORKDIR/providers/kaito/Dockerfile.aksauto" \
      "$WORKDIR"
  fi

  printf '%s\n' "$image_ref"
}

mkdir -p "$(dirname "$WORKDIR")" "$RENDERED_DIR"

if [[ ! -d "$WORKDIR/.git" ]]; then
  git clone "$AIRUNWAY_REPO" "$WORKDIR"
fi

git -C "$WORKDIR" fetch --depth 100 origin main
git -C "$WORKDIR" checkout --detach "$AIRUNWAY_REF" >/dev/null

patch_kaito_provider_for_aks_automatic

if [[ -z "$KAITO_PROVIDER_IMAGE" ]]; then
  KAITO_PROVIDER_IMAGE="$(ensure_patched_kaito_provider_image | tail -1)"
fi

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
aks_update_retry "Managed KAITO enablement" \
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
