#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

SERVING_RG="${SERVING_RG:-${RG:-AI-on-AKS-demo}}"
SERVING_LOC="${SERVING_LOC:-${LOC:-japanwest}}"
SERVING_CLUSTER="${SERVING_CLUSTER:-${CLUSTER:-ai-aks-demo}}"
DEPLOY_MODEL="${DEPLOY_MODEL:-true}"
AIRUNWAY_PORT="${AIRUNWAY_PORT:-3001}"
MODEL_PORT="${MODEL_PORT:-8000}"
CHECK_ONLY="${CHECK_ONLY:-false}"

require() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

log() {
  printf '\n==> %s\n' "$*"
}

start_port_forward() {
  local session="$1"
  local context="$2"
  local namespace="$3"
  local target="$4"
  local mapping="$5"
  local log_file="$ROOT/.work/${session}.log"

  mkdir -p "$ROOT/.work"
  if tmux has-session -t "$session" 2>/dev/null; then
    tmux kill-session -t "$session"
  fi
  : > "$log_file"
  tmux new-session -d -s "$session" \
    "kubectl --context '$context' port-forward -n '$namespace' '$target' '$mapping' 2>&1 | tee -a '$log_file'"
}

wait_http() {
  local url="$1"
  local timeout_seconds="${2:-60}"
  local end=$((SECONDS + timeout_seconds))
  while (( SECONDS < end )); do
    if curl -fsS "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

ensure_aks_cli() {
  if command -v kubectl >/dev/null 2>&1 && command -v kubelogin >/dev/null 2>&1; then
    log "kubectl and kubelogin already installed"
    return 0
  fi

  az aks install-cli \
    --install-location "$HOME/.local/bin/kubectl" \
    --kubelogin-install-location "$HOME/.local/bin/kubelogin" \
    >/dev/null
}

main() {
  require az
  require curl
  require git
  require jq
  require python3
  require tmux

  export AZURE_EXTENSION_DIR="${AZURE_EXTENSION_DIR:-$HOME/.azure-cliext-linux}"
  export PATH="$HOME/.local/bin:$PATH"
  ensure_aks_cli
  require kubectl
  require kubelogin

  log "Serving cluster: $SERVING_RG / $SERVING_CLUSTER / $SERVING_LOC"

  if [[ "$CHECK_ONLY" == "true" ]]; then
    cat <<OUT
Preflight only. No Azure resources will be created.
  Resource group:    $SERVING_RG
  Location:          $SERVING_LOC
  Cluster:           $SERVING_CLUSTER
  Deploy model:      $DEPLOY_MODEL
  AI Runway port:    $AIRUNWAY_PORT
  Model port:        $MODEL_PORT
  Installer:         $ROOT/scripts/install-airunway-automatic.sh
  Model deploy:      $ROOT/scripts/deploy-phi4-mini.sh
OUT
    exit 0
  fi

  az group create -n "$SERVING_RG" -l "$SERVING_LOC" -o none

  if az aks show -g "$SERVING_RG" -n "$SERVING_CLUSTER" -o none >/dev/null 2>&1; then
    log "AKS Automatic serving cluster already exists"
  else
    log "Creating AKS Automatic serving cluster"
    az aks create -g "$SERVING_RG" -n "$SERVING_CLUSTER" --sku automatic --location "$SERVING_LOC" \
      --network-plugin azure --network-plugin-mode overlay \
      --enable-oidc-issuer --enable-workload-identity --no-ssh-key \
      -o none
  fi

  log "Configuring kubeconfig"
  az aks get-credentials -g "$SERVING_RG" -n "$SERVING_CLUSTER" --overwrite-existing -o none
  kubelogin convert-kubeconfig -l azurecli
  local context
  context="$(kubectl config current-context)"

  log "Installing AI Runway + managed KAITO"
  RG="$SERVING_RG" CLUSTER="$SERVING_CLUSTER" "$ROOT/scripts/install-airunway-automatic.sh"

  log "Starting AI Runway dashboard tunnel"
  start_port_forward "airunway-dashboard" "$context" "airunway-system" "svc/airunway" "${AIRUNWAY_PORT}:80"
  wait_http "http://127.0.0.1:${AIRUNWAY_PORT}" 60 || true

  if [[ "$DEPLOY_MODEL" == "true" ]]; then
    log "Deploying Phi-4-mini on the T4"
    RG="$SERVING_RG" CLUSTER="$SERVING_CLUSTER" "$ROOT/scripts/deploy-phi4-mini.sh"

    log "Starting model endpoint tunnel"
    start_port_forward "phi4-mini-serving" "$context" "default" "svc/phi-4-mini" "${MODEL_PORT}:80"
    wait_http "http://127.0.0.1:${MODEL_PORT}/v1/models" 120 || true
  else
    log "Skipping model deployment because DEPLOY_MODEL=$DEPLOY_MODEL"
  fi

  cat <<OUT

Serving cluster ready.
  AKS context:      $context
  AI Runway UI:     http://localhost:${AIRUNWAY_PORT}
  Model endpoint:   http://localhost:${MODEL_PORT}/v1  (after DEPLOY_MODEL=true)
  Port-forwards:    tmux sessions airunway-dashboard, phi4-mini-serving
OUT
}

main "$@"
