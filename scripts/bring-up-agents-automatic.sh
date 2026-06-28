#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

AGENTS_RG="${AGENTS_RG:-AI-on-AKS-agents}"
AGENTS_LOC="${AGENTS_LOC:-eastus2}"
AGENTS_CLUSTER="${AGENTS_CLUSTER:-ai-aks-agents-aks}"
SANDBOX="${SANDBOX:-brk222-agent}"
AOAI_DEPLOYMENT="${AOAI_DEPLOYMENT:-gpt-5.4-mini}"
AOAI_MODEL_VERSION="${AOAI_MODEL_VERSION:-2026-03-17}"
AOAI_CAPACITY="${AOAI_CAPACITY:-50}"
KARS_REPO="${KARS_REPO:-/home/ahmedmuhi/KARS}"
KARS_VERSION="${KARS_VERSION:-v0.1.22}"
KARS_CONTROLLER_TAG="${KARS_CONTROLLER_TAG:-aksauto-20260628}"
KARS_CONTROLLER_SOURCE_IMAGE="${KARS_CONTROLLER_SOURCE_IMAGE:-aiaksagents131436.azurecr.io/kars-controller:aksauto-20260628}"
OPENCLAW_PORT="${OPENCLAW_PORT:-18789}"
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

role_assign() {
  local assignee="$1"
  local role="$2"
  local scope="$3"
  az role assignment create \
    --assignee-object-id "$assignee" \
    --assignee-principal-type ServicePrincipal \
    --role "$role" \
    --scope "$scope" \
    -o none >/dev/null 2>&1 || true
}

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

acr_import() {
  local acr="$1"
  local source="$2"
  local target="$3"
  local required="${4:-true}"

  if az acr import --name "$acr" --source "$source" --image "$target" --force -o none >/dev/null 2>&1; then
    echo "  ok  $target"
    return 0
  fi

  if [[ "$required" == "true" ]]; then
    echo "  ERR $target from $source" >&2
    return 1
  fi
  echo "  skip $target"
  return 1
}

acr_attached_to_cluster() {
  local acr_id="$1"
  local kubelet_object_id
  kubelet_object_id="$(az aks show -g "$AGENTS_RG" -n "$AGENTS_CLUSTER" --query identityProfile.kubeletidentity.objectId -o tsv 2>/dev/null || true)"
  [[ -n "$kubelet_object_id" ]] || return 1

  [[ "$(az role assignment list \
    --assignee "$kubelet_object_id" \
    --scope "$acr_id" \
    --query "[?roleDefinitionName=='AcrPull'] | length(@)" \
    -o tsv 2>/dev/null)" != "0" ]]
}

acr_has_tag() {
  local acr="$1"
  local repository="$2"
  local tag="$3"

  [[ "$(az acr repository show-tags \
    --name "$acr" \
    --repository "$repository" \
    --query "[?@=='${tag}'] | length(@)" \
    -o tsv 2>/dev/null || echo 0)" != "0" ]]
}

ensure_kars_patches_present() {
  [[ -d "$KARS_REPO/.git" ]] || {
    echo "KARS_REPO does not point at a KARS checkout: $KARS_REPO" >&2
    exit 1
  }

  rg -q "KARS_DISABLE_EGRESS_GUARD" "$KARS_REPO/controller/src/reconciler/mod.rs" || {
    echo "KARS checkout is missing the AKS Automatic controller patch." >&2
    exit 1
  }
  rg -q "admission.devOnlyLabelImmutable.enabled" "$KARS_REPO/deploy/helm/kars/templates/admission-dev-only-label-immutable.yaml" || {
    echo "KARS Helm chart is missing the AKS Automatic admission toggle patch." >&2
    exit 1
  }
}

stable_suffix() {
  local value="$1"
  printf '%s' "$value" | sha1sum | cut -c1-6
}

existing_resource_name() {
  local type="$1"
  [[ "$(az group exists -n "$AGENTS_RG" 2>/dev/null)" == "true" ]] || return 1
  az resource list -g "$AGENTS_RG" --resource-type "$type" \
    --query 'sort_by([].{name:name}, &name)[0].name' -o tsv 2>/dev/null |
    sed -n '1p'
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
  require helm
  require jq
  require rg
  require sha1sum
  require tmux

  export AZURE_EXTENSION_DIR="${AZURE_EXTENSION_DIR:-$HOME/.azure-cliext-linux}"
  export PATH="$HOME/.local/bin:$PATH"
  ensure_aks_cli
  require kubectl
  require kubelogin
  ensure_kars_patches_present

  local sub_id suffix base acr_fallback kv_fallback aoai_fallback wi_fallback acr_name kv_name aoai_name wi_name discovered
  sub_id="$(az account show --query id -o tsv)"
  suffix="$(stable_suffix "$sub_id-$AGENTS_RG")"
  base="$(printf '%s' "$AGENTS_CLUSTER" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9' | cut -c1-14)"
  acr_fallback="${base}acr${suffix}"
  kv_fallback="${base}kv${suffix}"
  aoai_fallback="${base}aoai${suffix}"
  wi_fallback="${AGENTS_CLUSTER}-sandbox-wi"

  if [[ -n "${AGENTS_ACR_NAME:-}" ]]; then
    acr_name="$AGENTS_ACR_NAME"
  else
    discovered="$(existing_resource_name Microsoft.ContainerRegistry/registries || true)"
    acr_name="${discovered:-$acr_fallback}"
  fi

  if [[ -n "${AGENTS_KV_NAME:-}" ]]; then
    kv_name="$AGENTS_KV_NAME"
  else
    discovered="$(existing_resource_name Microsoft.KeyVault/vaults || true)"
    kv_name="${discovered:-$kv_fallback}"
  fi

  if [[ -n "${AOAI_ACCOUNT:-}" ]]; then
    aoai_name="$AOAI_ACCOUNT"
  else
    discovered="$(existing_resource_name Microsoft.CognitiveServices/accounts || true)"
    aoai_name="${discovered:-$aoai_fallback}"
  fi

  if [[ -n "${AGENTS_WI_NAME:-}" ]]; then
    wi_name="$AGENTS_WI_NAME"
  else
    discovered="$(existing_resource_name Microsoft.ManagedIdentity/userAssignedIdentities || true)"
    wi_name="${discovered:-$wi_fallback}"
  fi

  log "Agents cluster: $AGENTS_RG / $AGENTS_CLUSTER / $AGENTS_LOC"

  if [[ "$CHECK_ONLY" == "true" ]]; then
    cat <<OUT
Preflight only. No Azure resources will be created.
  Resource group:       $AGENTS_RG
  Location:             $AGENTS_LOC
  Cluster:              $AGENTS_CLUSTER
  ACR:                  $acr_name
  Key Vault:            $kv_name
  Azure OpenAI:         $aoai_name
  AOAI deployment:      $AOAI_DEPLOYMENT
  Workload identity:    $wi_name
  Sandbox:              $SANDBOX
  KARS repo:            $KARS_REPO
  KARS release:         $KARS_VERSION
  Controller tag:       $KARS_CONTROLLER_TAG
  OpenClaw port:        $OPENCLAW_PORT
OUT
    exit 0
  fi

  az group create -n "$AGENTS_RG" -l "$AGENTS_LOC" -o none

  if az aks show -g "$AGENTS_RG" -n "$AGENTS_CLUSTER" -o none >/dev/null 2>&1; then
    log "AKS Automatic agents cluster already exists"
  else
    log "Creating AKS Automatic agents cluster"
    az aks create -g "$AGENTS_RG" -n "$AGENTS_CLUSTER" --sku automatic --location "$AGENTS_LOC" \
      --network-plugin azure --network-plugin-mode overlay \
      --enable-oidc-issuer --enable-workload-identity --no-ssh-key \
      -o none
  fi

  log "Configuring kubeconfig"
  az aks get-credentials -g "$AGENTS_RG" -n "$AGENTS_CLUSTER" --overwrite-existing -o none
  kubelogin convert-kubeconfig -l azurecli
  local context
  context="$(kubectl config current-context)"

  log "Creating support resources"
  az acr show -n "$acr_name" -g "$AGENTS_RG" -o none >/dev/null 2>&1 ||
    az acr create -g "$AGENTS_RG" -n "$acr_name" -l "$AGENTS_LOC" --sku Premium --admin-enabled false -o none
  local acr_id
  acr_id="$(az acr show -n "$acr_name" -g "$AGENTS_RG" --query id -o tsv)"
  if acr_attached_to_cluster "$acr_id"; then
    echo "  ok  ACR already attached"
  else
    aks_update_retry "ACR attach" \
      az aks update -g "$AGENTS_RG" -n "$AGENTS_CLUSTER" --attach-acr "$acr_name" -o none
  fi

  az keyvault show -g "$AGENTS_RG" -n "$kv_name" -o none >/dev/null 2>&1 ||
    az keyvault create -g "$AGENTS_RG" -n "$kv_name" -l "$AGENTS_LOC" \
      --enable-rbac-authorization true --retention-days 7 -o none

  az cognitiveservices account show -g "$AGENTS_RG" -n "$aoai_name" -o none >/dev/null 2>&1 ||
    az cognitiveservices account create -g "$AGENTS_RG" -n "$aoai_name" -l "$AGENTS_LOC" \
      --kind OpenAI --sku S0 --custom-domain "$aoai_name" --yes -o none

  if az cognitiveservices account deployment show -g "$AGENTS_RG" -n "$aoai_name" --deployment-name "$AOAI_DEPLOYMENT" -o none >/dev/null 2>&1; then
    echo "  ok  AOAI deployment $AOAI_DEPLOYMENT"
  else
    az cognitiveservices account deployment create \
      -g "$AGENTS_RG" \
      -n "$aoai_name" \
      --deployment-name "$AOAI_DEPLOYMENT" \
      --model-format OpenAI \
      --model-name "$AOAI_DEPLOYMENT" \
      --model-version "$AOAI_MODEL_VERSION" \
      --sku-name GlobalStandard \
      --sku-capacity "$AOAI_CAPACITY" \
      -o none
  fi

  az identity show -g "$AGENTS_RG" -n "$wi_name" -o none >/dev/null 2>&1 ||
    az identity create -g "$AGENTS_RG" -n "$wi_name" -l "$AGENTS_LOC" -o none

  local acr_login aoai_endpoint aoai_id kv_id wi_client_id wi_principal_id oidc
  acr_login="$(az acr show -n "$acr_name" -g "$AGENTS_RG" --query loginServer -o tsv)"
  aoai_endpoint="$(az cognitiveservices account show -g "$AGENTS_RG" -n "$aoai_name" --query properties.endpoint -o tsv)"
  aoai_id="$(az cognitiveservices account show -g "$AGENTS_RG" -n "$aoai_name" --query id -o tsv)"
  kv_id="$(az keyvault show -g "$AGENTS_RG" -n "$kv_name" --query id -o tsv)"
  wi_client_id="$(az identity show -g "$AGENTS_RG" -n "$wi_name" --query clientId -o tsv)"
  wi_principal_id="$(az identity show -g "$AGENTS_RG" -n "$wi_name" --query principalId -o tsv)"
  oidc="$(az aks show -g "$AGENTS_RG" -n "$AGENTS_CLUSTER" --query oidcIssuerProfile.issuerUrl -o tsv)"

  log "Configuring Workload Identity and RBAC"
  for pair in \
    "kars-sandbox:system:serviceaccount:kars-system:kars-sandbox" \
    "kars-controller-sa:system:serviceaccount:kars-system:kars-controller" \
    "${SANDBOX}-sandbox:system:serviceaccount:kars-${SANDBOX}:sandbox"; do
    local fic_name="${pair%%:*}"
    local fic_subject="${pair#*:}"
    az identity federated-credential show -g "$AGENTS_RG" --identity-name "$wi_name" -n "$fic_name" -o none >/dev/null 2>&1 ||
      az identity federated-credential create \
        -g "$AGENTS_RG" \
        --identity-name "$wi_name" \
        -n "$fic_name" \
        --issuer "$oidc" \
        --subject "$fic_subject" \
        --audiences api://AzureADTokenExchange \
        -o none
  done
  role_assign "$wi_principal_id" "AcrPull" "$acr_id"
  role_assign "$wi_principal_id" "Cognitive Services OpenAI User" "$aoai_id"
  role_assign "$wi_principal_id" "Cognitive Services User" "$aoai_id"
  role_assign "$wi_principal_id" "Managed Identity Contributor" "$(az identity show -g "$AGENTS_RG" -n "$wi_name" --query id -o tsv)"
  role_assign "$wi_principal_id" "Key Vault Secrets User" "$kv_id"

  log "Importing KARS release images into ACR"
  acr_import "$acr_name" "ghcr.io/azure/kars-inference-router:$KARS_VERSION" "kars-inference-router:$KARS_VERSION"
  acr_import "$acr_name" "ghcr.io/azure/kars-inference-router:$KARS_VERSION" "kars-inference-router:latest"
  acr_import "$acr_name" "ghcr.io/azure/openclaw-sandbox:$KARS_VERSION" "openclaw-sandbox:$KARS_VERSION"
  acr_import "$acr_name" "ghcr.io/azure/openclaw-sandbox:$KARS_VERSION" "openclaw-sandbox:latest"
  acr_import "$acr_name" "ghcr.io/azure/kars-agentmesh-registry:$KARS_VERSION" "agentmesh-registry-agt:$KARS_VERSION"
  acr_import "$acr_name" "ghcr.io/azure/kars-agentmesh-registry:$KARS_VERSION" "agentmesh-registry-agt:latest"
  acr_import "$acr_name" "ghcr.io/azure/kars-agentmesh-relay:$KARS_VERSION" "agentmesh-relay-agt:$KARS_VERSION"
  acr_import "$acr_name" "ghcr.io/azure/kars-agentmesh-relay:$KARS_VERSION" "agentmesh-relay-agt:latest"

  log "Ensuring AKS Automatic-compatible KARS controller image"
  if acr_has_tag "$acr_name" "kars-controller" "$KARS_CONTROLLER_TAG"; then
    echo "  ok  kars-controller:$KARS_CONTROLLER_TAG"
  elif acr_import "$acr_name" "$KARS_CONTROLLER_SOURCE_IMAGE" "kars-controller:$KARS_CONTROLLER_TAG" false; then
    acr_import "$acr_name" "$KARS_CONTROLLER_SOURCE_IMAGE" "kars-controller:latest" false || true
  else
    echo "  building controller in ACR from $KARS_REPO"
    az acr build -r "$acr_name" \
      -t "kars-controller:$KARS_CONTROLLER_TAG" \
      -t "kars-controller:latest" \
      -f "$KARS_REPO/controller/Dockerfile.multistage" \
      "$KARS_REPO" \
      -o none
  fi

  log "Installing patched KARS chart"
  kubectl create namespace kars-system --dry-run=client -o yaml | kubectl apply -f -
  kubectl label namespace kars-system app.kubernetes.io/managed-by=Helm --overwrite
  kubectl annotate namespace kars-system \
    meta.helm.sh/release-name=kars \
    meta.helm.sh/release-namespace=kars-system \
    --overwrite

  helm upgrade --install kars "$KARS_REPO/deploy/helm/kars" \
    --namespace kars-system \
    --create-namespace \
    --set "controller.image.repository=${acr_login}/kars-controller" \
    --set "controller.image.tag=${KARS_CONTROLLER_TAG}" \
    --set "controller.extraEnv[0].name=KARS_DISABLE_EGRESS_GUARD" \
    --set-string "controller.extraEnv[0].value=true" \
    --set "inferenceRouter.image.repository=${acr_login}/kars-inference-router" \
    --set "inferenceRouter.image.tag=${KARS_VERSION}" \
    --set "inferenceRouter.azure.openai.endpoint=${aoai_endpoint}" \
    --set "inferenceRouter.azure.openai.deploymentName=${AOAI_DEPLOYMENT}" \
    --set "sandbox.image.repository=${acr_login}/openclaw-sandbox" \
    --set "sandbox.image.tag=${KARS_VERSION}" \
    --set "sandbox.seccompProfile=" \
    --set "sandbox.selinuxContext=" \
    --set "azure.workloadIdentity.enabled=true" \
    --set "azure.workloadIdentity.clientId=${wi_client_id}" \
    --set "azure.keyVaultCsi.enabled=true" \
    --set "azure.keyVaultCsi.keyVaultName=${kv_name}" \
    --set "mesh.provider=agt" \
    --set "meshPeer.enabled=true" \
    --set "meshPeer.clusterName=${AGENTS_CLUSTER}" \
    --set "fedcred.subscriptionId=${sub_id}" \
    --set "fedcred.identityName=${wi_name}" \
    --set "fedcred.identityResourceGroup=${AGENTS_RG}" \
    --set "fedcred.oidcIssuerUrl=${oidc}" \
    --set "admission.devOnlyLabelImmutable.enabled=false" \
    --set "admission.noPublicRouterExposure.enabled=false" \
    --set "admission.nullProviderBlock.enabled=false" \
    --set "admission.podExecBan.enabled=false" \
    --set "admission.sandboxPostureLock.enabled=false" \
    --set "admission.seccompAutoStamp.enabled=false" \
    --wait \
    --timeout 10m

  kubectl rollout status deploy/kars-controller -n kars-system --timeout=180s

  log "Deploying AgentMesh"
  sed \
    -e "s#karsacr.azurecr.io#${acr_login}#g" \
    -e "s#agentmesh-registry-agt:latest#agentmesh-registry-agt:${KARS_VERSION}#g" \
    -e "s#agentmesh-relay-agt:latest#agentmesh-relay-agt:${KARS_VERSION}#g" \
    "$KARS_REPO/deploy/agentmesh-agt.yaml" | kubectl apply -f -
  kubectl rollout status deploy/registry -n agentmesh --timeout=180s
  kubectl rollout status deploy/relay -n agentmesh --timeout=180s

  log "Applying sandbox CRs"
  cat <<YAML | kubectl apply -f -
apiVersion: kars.azure.com/v1alpha1
kind: InferencePolicy
metadata:
  name: ${SANDBOX}-inference
  namespace: kars-system
  labels:
    kars.azure.com/sandbox: ${SANDBOX}
spec:
  appliesTo:
    sandboxName: ${SANDBOX}
  modelPreference:
    primary:
      provider: azure-openai
      deployment: ${AOAI_DEPLOYMENT}
  contentSafety:
    requirePromptShields: false
  tokenBudget:
    dailyTokens: 500000
    perRequestTokens: 128000
---
apiVersion: kars.azure.com/v1alpha1
kind: KarsSandbox
metadata:
  name: ${SANDBOX}
  namespace: kars-system
  labels:
    kars.azure.com/sandbox: ${SANDBOX}
spec:
  runtime:
    kind: OpenClaw
    openclaw:
      image: ${acr_login}/openclaw-sandbox:${KARS_VERSION}
      version: "2026.3.13"
      config:
        agent:
          model: "azure/${AOAI_DEPLOYMENT}"
  sandbox:
    isolation: "standard"
    seccompProfile: "RuntimeDefault"
    selinuxContext: ""
    readOnlyRootFilesystem: true
    runAsNonRoot: true
    allowPrivilegeEscalation: false
    writablePaths:
      - /sandbox
      - /tmp
  inferenceRef:
    name: ${SANDBOX}-inference
  networkPolicy:
    defaultDeny: true
    egressMode: "Learn"
    allowedEndpoints:
      - host: "github.com"
        port: 443
      - host: "api.github.com"
        port: 443
  governance:
    enabled: true
    toolPolicyRef:
      name: kars-default
    registryMode: local
    trustThreshold: 500
  resources:
    requests:
      cpu: "500m"
      memory: "1Gi"
    limits:
      cpu: "2"
      memory: "4Gi"
YAML

  kubectl wait --for=jsonpath='{.status.phase}'=Running "karssandbox/${SANDBOX}" -n kars-system --timeout=10m
  kubectl rollout status "deploy/${SANDBOX}" -n "kars-${SANDBOX}" --timeout=10m

  local kube_dns_ip
  kube_dns_ip="$(kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}')"
  kubectl patch "deploy/${SANDBOX}" -n "kars-${SANDBOX}" --type merge -p "$(cat <<JSON
{
  "spec": {
    "template": {
      "spec": {
        "dnsPolicy": "None",
        "dnsConfig": {
          "nameservers": ["${kube_dns_ip}"],
          "searches": [
            "kars-${SANDBOX}.svc.cluster.local",
            "svc.cluster.local",
            "cluster.local"
          ],
          "options": [{"name": "ndots", "value": "5"}]
        }
      }
    }
  }
}
JSON
)"
  kubectl rollout status "deploy/${SANDBOX}" -n "kars-${SANDBOX}" --timeout=10m
  kubectl delete networkpolicy -n "kars-${SANDBOX}" --all --ignore-not-found=true

  log "Enabling OpenClaw real search"
  SANDBOX="$SANDBOX" RUNTIME_NS="kars-${SANDBOX}" "$ROOT/scripts/enable-openclaw-real-search.sh"

  log "Starting OpenClaw gateway tunnel"
  start_port_forward "openclaw-pf" "$context" "kars-${SANDBOX}" "deploy/${SANDBOX}" "${OPENCLAW_PORT}:18789"
  wait_http "http://127.0.0.1:${OPENCLAW_PORT}/healthz" 60 || true

  local token
  token="$(kubectl get secret gateway-token -n "kars-${SANDBOX}" -o jsonpath='{.data.token}' | base64 -d)"

  cat <<OUT

Agents cluster ready.
  AKS context:      $context
  Sandbox:          $SANDBOX
  OpenClaw UI:      http://localhost:${OPENCLAW_PORT}/#token=${token}
  Search provider:  duckduckgo
  Model:            ${AOAI_DEPLOYMENT}
  Port-forward:     tmux session openclaw-pf
OUT
}

main "$@"
