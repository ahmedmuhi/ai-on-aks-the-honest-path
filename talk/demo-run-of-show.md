# Demo Run Of Show

Use this as the stage checklist. Keep terminals already authenticated and kubeconfig already set.

## Preflight

```bash
az account show -o table
kubectl config current-context
kubectl get nodes
```

## Demo 1: Serving On AKS Automatic

Open the AI Runway dashboard:

```bash
kubectl port-forward -n airunway-system svc/airunway 3001:80
```

Open:

```text
http://localhost:3001
```

Show status:

```bash
kubectl get modeldeployment phi-4-mini -n default
kubectl get workspace phi-4-mini -n default
kubectl get pods -n default -o wide
```

Optional curl path:

```bash
kubectl port-forward -n default svc/phi-4-mini 8000:80
```

```bash
curl -s http://localhost:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "phi-4-mini-instruct",
    "messages": [
      {"role": "user", "content": "Say hello from AI Runway on AKS Automatic in one short sentence."}
    ],
    "max_tokens": 50,
    "temperature": 0.2
  }' | jq -r '.choices[0].message.content'
```

## Demo 2: Agent On AKS Automatic

Show AKS Automatic:

```bash
az aks show -g AI-on-AKS-agents -n ai-aks-agents-aks \
  --query '{name:name,sku:sku.name,powerState:powerState.code,provisioningState:provisioningState}' \
  -o table
```

Show KARS and AgentMesh:

```bash
./scripts/kars-agent-demo.sh status
```

Run the agent:

```bash
./scripts/kars-agent-demo.sh smoke
```

Real web search is enabled by the bring-up script. Re-run only if the sandbox
pod was recreated:

```bash
./scripts/enable-openclaw-real-search.sh
```

Expected line in the JSON:

```text
AKS Automatic agent online.
```

Open the browser gateway:

```bash
./scripts/kars-agent-demo.sh open
```

Ask:

```text
What are some highlights announced at Microsoft Build 2026?
```

Expected tool path:

```text
web_search -> web_fetch -> cited summary
```

## Close

Repo URL:

```text
https://github.com/ahmedmuhi/ai-on-aks-the-honest-path
```

Final point:

```text
Managed AI is the fastest path. AKS is the control path. The job is knowing when each one is right.
```
