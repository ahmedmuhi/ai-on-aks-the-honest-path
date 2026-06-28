# AI on AKS Automatic with AI Runway

A smooth, reproducible path for serving an open LLM on your own AKS cluster.

This repo is the companion runbook for a community talk inspired by Microsoft Build BRK222, "The honest practitioner's take on agentic AI on Kubernetes." It gives you one working path:

> `microsoft/Phi-4-mini-instruct` serving on a single NVIDIA T4 GPU on AKS Automatic, deployed through AI Runway and KAITO, callable through an OpenAI-compatible endpoint.

## What You Build

```text
AKS Automatic
  -> AI Runway dashboard and controller
  -> managed KAITO add-on
  -> Phi-4-mini on an auto-provisioned T4
  -> OpenAI-compatible /v1/chat/completions
  -> KARS/OpenClaw governed agent sandbox
  -> Azure OpenAI / Foundry-backed agent inference
```

## Prerequisites

- Azure subscription with quota for one `Standard_NC4as_T4_v3` in your chosen region.
- `az`, `kubectl`, `kubelogin`, `git`, `python3`, and `jq`.
- A shell authenticated to Azure with the target subscription selected.

The example below uses Japan West because it had T4 quota during the demo.

```bash
export RG=AI-on-AKS-demo
export LOC=japanwest
export CLUSTER=ai-aks-demo
```

If Azure CLI in WSL shares `~/.azure` with Windows and an extension misbehaves, isolate Linux extensions:

```bash
export AZURE_EXTENSION_DIR="$HOME/.azure-cliext-linux"
```

## Fast Path

For talk-day rebuilds, use the push-button bring-up:

```bash
./scripts/bring-up-demo-clusters.sh
```

That creates both AKS Automatic clusters:

- Serving: AI Runway + managed KAITO + Phi-4-mini on T4.
- Agents: KARS + AgentMesh + OpenClaw + real web search.

See [docs/noon-bring-up.md](docs/noon-bring-up.md) for the exact checklist and recovery commands.

## 1. Create The Serving Cluster

```bash
az group create -n "$RG" -l "$LOC"

az aks create -g "$RG" -n "$CLUSTER" --sku automatic --location "$LOC" \
  --network-plugin azure --network-plugin-mode overlay \
  --enable-oidc-issuer --enable-workload-identity --generate-ssh-keys

az aks install-cli \
  --install-location "$HOME/.local/bin/kubectl" \
  --kubelogin-install-location "$HOME/.local/bin/kubelogin"

az aks get-credentials -g "$RG" -n "$CLUSTER" --overwrite-existing
"$HOME/.local/bin/kubelogin" convert-kubeconfig -l azurecli

kubectl get nodes
```

## 2. Install AI Runway And KAITO

Run the AKS Automatic-ready installer:

```bash
./scripts/install-airunway-automatic.sh
```

It installs:

- AI Runway controller
- AI Runway dashboard
- KAITO provider shim
- managed KAITO add-on
- KAITO provider settings for T4 node auto-provisioning

Open the dashboard:

```bash
kubectl port-forward -n airunway-system svc/airunway 3001:80
```

Then browse to <http://localhost:3001>.

## 3. Deploy Phi-4-mini

```bash
./scripts/deploy-phi4-mini.sh
```

This applies the `ModelDeployment`, configures the demo namespace for KAITO's generated model pod, and applies the T4 serving profile:

- `VLLM_ATTENTION_BACKEND=TRITON_ATTN`
- `--max-model-len=4096`

First cold start takes time. Expect the T4 node provision, model weight pull, and serving image pull to take roughly 20-30 minutes.

## 4. Verify

```bash
kubectl get modeldeployment phi-4-mini -n default
kubectl get workspace phi-4-mini -n default
kubectl get pods -n default -o wide
```

When the pod is `1/1 Running`, test the endpoint:

```bash
kubectl port-forward -n default svc/phi-4-mini 8000:80
```

In another terminal:

```bash
curl -s http://localhost:8000/v1/models | jq .

curl -s http://localhost:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "phi-4-mini-instruct",
    "messages": [
      {"role": "user", "content": "Say hello from AI Runway on AKS Automatic in one short sentence."}
    ],
    "max_tokens": 50,
    "temperature": 0.2
  }' | jq .
```

You can also use the AI Runway dashboard chat panel for the live demo.

## 5. Add The Agentic Demo

The serving demo uses your GPU. The agentic demo stays on AKS Automatic but calls a hosted Azure OpenAI / Foundry model:

```text
AKS Automatic
  -> KARS controller
  -> AgentMesh registry and relay
  -> OpenClaw sandbox pod
  -> KARS inference router
  -> Azure OpenAI deployment
```

See [docs/agentic-on-aks-automatic.md](docs/agentic-on-aks-automatic.md) for the exact AKS Automatic recipe and the demo commands.

For the smooth path, run the automated agentic bring-up:

```bash
./scripts/bring-up-agents-automatic.sh
```

Once KARS is installed and the sandbox is running, verify the live path:

```bash
./scripts/kars-agent-demo.sh smoke
```

Enable real web search in the OpenClaw dashboard:

```bash
./scripts/enable-openclaw-real-search.sh
```

Open the local OpenClaw gateway:

```bash
./scripts/kars-agent-demo.sh open
```

## Timings And Size

| Item | Demo value |
|---|---:|
| Phi-4-mini model artifact | 7.17 GiB |
| KAITO vLLM base image | 7.71 GiB |
| First cold start | about 20-30 minutes |
| Warm restart on same node | much faster, serving image cached |
| GPU node | 1x `Standard_NC4as_T4_v3` |

## What The Scripts Handle

AKS Automatic has stricter defaults than a plain AKS cluster. The helper scripts apply the compatible settings up front:

- Images are pinned to known digests instead of mutable `latest` tags.
- AI Runway is installed without its defaulting webhook; the deployment manifest supplies the needed settings directly.
- The managed KAITO add-on is used for the engine.
- The model namespace is configured so KAITO's generated model pod can start.
- The generated Phi-4-mini StatefulSet is patched for the T4 runtime profile.

The goal is to give people a path they can run and explain.

## Teardown

Stop only the GPU-backed model:

```bash
kubectl delete modeldeployment phi-4-mini -n default
```

Tear down the whole environment:

```bash
az group delete -n "$RG" --yes --no-wait
```

## Repo Layout

```text
manifests/
  phi-4-mini-modeldeployment.yaml
docs/
  noon-bring-up.md
  agentic-on-aks-automatic.md
scripts/
  bring-up-demo-clusters.sh
  bring-up-serving-automatic.sh
  bring-up-agents-automatic.sh
  install-airunway-automatic.sh
  deploy-phi4-mini.sh
  kars-agent-demo.sh
  enable-openclaw-real-search.sh
talk/
  slides-outline.md
  demo-run-of-show.md
```

Built and verified with AKS Automatic, AI Runway, managed KAITO, vLLM, NVIDIA T4, KARS, AgentMesh, OpenClaw, and Azure OpenAI.
