#!/usr/bin/env bash
set -euo pipefail

RG="${RG:-AI-on-AKS-demo}"
CLUSTER="${CLUSTER:-ai-aks-demo}"
NAMESPACE="${NAMESPACE:-default}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

require() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

require az
require kubectl
require python3

echo "Applying Phi-4-mini ModelDeployment..."
kubectl apply -f "$ROOT/manifests/phi-4-mini-modeldeployment.yaml"

echo "Configuring namespace '$NAMESPACE' for KAITO generated workloads..."
az aks safeguards update -g "$RG" -n "$CLUSTER" --excluded-ns "$NAMESPACE" -o none

echo "Nudging KAITO reconciliation..."
kubectl annotate workspace phi-4-mini -n "$NAMESPACE" "airunway.ai/reconcile-at=$(date -Is)" --overwrite >/dev/null 2>&1 || true

echo "Waiting for generated StatefulSet..."
for _ in $(seq 1 120); do
  if kubectl get statefulset phi-4-mini -n "$NAMESPACE" >/dev/null 2>&1; then
    break
  fi
  sleep 10
done

kubectl get statefulset phi-4-mini -n "$NAMESPACE" >/dev/null

echo "Applying T4 runtime profile..."
kubectl set env statefulset/phi-4-mini -n "$NAMESPACE" VLLM_ATTENTION_BACKEND=TRITON_ATTN

python3 - "$NAMESPACE" <<'PY'
import json
import re
import subprocess
import sys

namespace = sys.argv[1]
raw = subprocess.check_output([
    "kubectl", "get", "statefulset", "phi-4-mini", "-n", namespace, "-o", "json"
])
sts = json.loads(raw)
command = sts["spec"]["template"]["spec"]["containers"][0]["command"]
patched = []
changed = False
for item in command:
    new_item = re.sub(r"--max-model-len=\d+", "--max-model-len=4096", item)
    if new_item != item:
        changed = True
    patched.append(new_item)
if not changed:
    patched[-1] = patched[-1] + " --max-model-len=4096"
patch = [{"op": "replace", "path": "/spec/template/spec/containers/0/command", "value": patched}]
subprocess.check_call([
    "kubectl", "patch", "statefulset", "phi-4-mini", "-n", namespace,
    "--type=json", "-p", json.dumps(patch)
])
PY

echo "Waiting for serving pod. First cold start can take 20-30 minutes..."
kubectl rollout status statefulset/phi-4-mini -n "$NAMESPACE" --timeout=45m

echo "Ready. Test with: kubectl port-forward -n $NAMESPACE svc/phi-4-mini 8000:80"
