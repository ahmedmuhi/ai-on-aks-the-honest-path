# Agentic AI On AKS Automatic

This is the smooth path for the agentic half of the demo: a governed OpenClaw agent running in an AKS Automatic sandbox, with inference routed to Azure OpenAI / Foundry.

## What You Build

```text
AKS Automatic
  -> KARS controller
  -> AgentMesh registry and relay
  -> OpenClaw sandbox
  -> KARS inference router
  -> Azure OpenAI deployment
```

The agent runs on AKS. The model runs as a hosted Azure OpenAI deployment. No GPU is needed for this half.

## Demo Defaults

```bash
export RG=AI-on-AKS-agents
export LOC=eastus2
export CLUSTER=ai-aks-agents-aks
export SANDBOX=brk222-agent
export AOAI_ACCOUNT=<your-azure-openai-account>
export AOAI_DEPLOYMENT=gpt-5.4-mini
export AOAI_MODEL_VERSION=2026-03-17
```

Use an Azure OpenAI deployment with enough request headroom for the agent startup probes and the chat request. The demo used:

```bash
az cognitiveservices account deployment create \
  -g "$RG" \
  -n "$AOAI_ACCOUNT" \
  --deployment-name "$AOAI_DEPLOYMENT" \
  --model-format OpenAI \
  --model-name "$AOAI_DEPLOYMENT" \
  --model-version "$AOAI_MODEL_VERSION" \
  --sku-name GlobalStandard \
  --sku-capacity 50
```

## AKS Automatic Settings

The working AKS Automatic install uses these settings:

- AKS cluster SKU: `Automatic`
- KARS controller image: non-`latest` tag
- Runtime images: non-`latest` tags
- Sandbox posture: `RuntimeDefault` seccomp, empty SELinux context, non-root, read-only root filesystem
- KARS controller env: `KARS_DISABLE_EGRESS_GUARD=true`
- Sandbox DNS: `dnsPolicy: None` with the cluster `kube-dns` service IP

The bring-up script applies this DNS setting after KARS reconciles the sandbox,
then removes the generated sandbox NetworkPolicy for this demo. The generated
policy blocked public DNS on the proved AKS Automatic cluster; the control-plane
governance, Workload Identity, router, tool policy, and audit path remain in
place.

## Verify The Stack

```bash
az aks show -g "$RG" -n "$CLUSTER" \
  --query '{name:name,sku:sku.name,powerState:powerState.code,provisioningState:provisioningState}' \
  -o table

kubectl get deploy -A | grep -E 'kars-controller|registry|relay|brk222-agent'
kubectl get karssandbox "$SANDBOX" -n kars-system
```

Expected shape:

```text
kars-system          kars-controller   1/1
agentmesh            registry          1/1
agentmesh            relay             1/1
kars-brk222-agent    brk222-agent      1/1

NAME           PHASE     RUNTIME    INFERENCEPOLICY          ISOLATION
brk222-agent   Running   OpenClaw   brk222-agent-inference   standard
```

## Smoke Test

```bash
kubectl exec -n "kars-$SANDBOX" deploy/"$SANDBOX" -c openclaw -- \
  openclaw agent \
    --agent main \
    --session-id brk222-smoke \
    --message 'Reply with exactly: AKS Automatic agent online.' \
    --json \
    --timeout 180
```

Expected answer:

```text
AKS Automatic agent online.
```

The verified run completed in about two seconds end to end and returned:

```json
{
  "status": "ok",
  "summary": "completed",
  "result": {
    "payloads": [
      {
        "text": "AKS Automatic agent online."
      }
    ]
  }
}
```

## Real Web Search

```bash
./scripts/enable-openclaw-real-search.sh
```

Verified prompt:

```bash
kubectl exec -n "kars-$SANDBOX" deploy/"$SANDBOX" -c openclaw -- \
  openclaw agent \
    --agent main \
    --session-id build-2026-demo \
    --message 'What are some highlights announced at Microsoft Build 2026? Use web_search and return three concise bullets with source URLs.' \
    --json \
    --timeout 240
```

Expected tool path:

```text
web_search -> web_fetch -> Azure OpenAI reasoning
```

## Browser Gateway

```bash
TOKEN="$(kubectl get secret gateway-token -n "kars-$SANDBOX" -o jsonpath='{.data.token}' | base64 -d)"

kubectl port-forward -n "kars-$SANDBOX" deploy/"$SANDBOX" 18789:18789
```

Open:

```text
http://localhost:18789/#token=<TOKEN>
```

Or use:

```bash
./scripts/kars-agent-demo.sh open
```

## Talk Track

The message for the agentic half is:

- Agents are real workloads, so they need isolation, identity, policy, and audit.
- AKS Automatic hosts the control plane and sandboxed runtime.
- KARS gives each agent a governed Kubernetes sandbox.
- OpenClaw provides the agent runtime and tool surface.
- Azure OpenAI / Foundry supplies hosted inference, so this half does not need a GPU.
