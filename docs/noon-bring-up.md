# Noon Bring-Up

This is the ordered path for the talk-day rebuild. It creates two AKS
Automatic clusters:

- Serving cluster: AI Runway + managed KAITO + Phi-4-mini on a T4.
- Agents cluster: KARS + AgentMesh + OpenClaw sandbox + real web search.

## One Command

```bash
./scripts/bring-up-demo-clusters.sh
```

This path was proved end to end on 2026-06-28 against two AKS Automatic
clusters:

- Phi-4-mini answered through the AI Runway/vLLM endpoint on `localhost:8000`.
- OpenClaw answered through KARS/Azure OpenAI, and the Build 2026 prompt used
  `web_search -> web_fetch`.

Preflight the exact same inputs without creating resources:

```bash
CHECK_ONLY=true ./scripts/bring-up-demo-clusters.sh
```

## Serving Only

```bash
SERVING_RG=AI-on-AKS-demo \
SERVING_LOC=japanwest \
SERVING_CLUSTER=ai-aks-demo \
./scripts/bring-up-serving-automatic.sh
```

Outputs:

- AI Runway dashboard: `http://localhost:3001`
- Phi-4 endpoint: `http://localhost:8000/v1`
- Tunnels: `tmux` sessions `airunway-dashboard` and `phi4-mini-serving`

Set `DEPLOY_MODEL=false` to install AI Runway without provisioning the T4.

## Agents Only

```bash
AGENTS_RG=AI-on-AKS-agents \
AGENTS_LOC=eastus2 \
AGENTS_CLUSTER=ai-aks-agents-aks \
SANDBOX=brk222-agent \
./scripts/bring-up-agents-automatic.sh
```

Outputs:

- OpenClaw dashboard URL with the fresh gateway token.
- Real `web_search` enabled through OpenClaw's bundled DuckDuckGo provider.
- Gateway tunnel in `tmux` session `openclaw-pf`.

The script also applies the AKS Automatic fixes found in the proof run:
`--no-ssh-key`, retrying AKS post-create update locks, pinned AgentMesh image
tags, runtime Workload Identity federation for `kars-<sandbox>:sandbox`, and
direct kube-dns configuration for the sandbox pod.

## Demo Checks

Serving:

```bash
curl -s http://localhost:8000/v1/models | jq .
```

Agents:

```bash
./scripts/kars-agent-demo.sh smoke
```

Real search:

```bash
kubectl exec -n kars-brk222-agent deploy/brk222-agent -c openclaw -- \
  openclaw agent \
    --agent main \
    --session-id build-2026-demo \
    --message 'What are some highlights announced at Microsoft Build 2026? Use web_search and return three concise bullets with source URLs.' \
    --json \
    --timeout 240
```

Then ask OpenClaw:

```text
What are some of the highlights announced at Microsoft Build 2026?
```

Expected agent trace:

```text
web_search -> web_fetch -> Azure OpenAI reasoning -> cited summary
```

The useful security beat is the external-content wrapper around search results:
OpenClaw marks web content as external and untrusted before the model sees it.

## Recovery Commands

If a browser tunnel drops, restart only the tunnel:

```bash
tmux kill-session -t airunway-dashboard 2>/dev/null || true
tmux new-session -d -s airunway-dashboard \
  'kubectl port-forward -n airunway-system svc/airunway 3001:80'

tmux kill-session -t openclaw-pf 2>/dev/null || true
tmux new-session -d -s openclaw-pf \
  'kubectl port-forward -n kars-brk222-agent deploy/brk222-agent 18789:18789'
```

Refresh the OpenClaw token:

```bash
kubectl get secret gateway-token -n kars-brk222-agent \
  -o jsonpath='{.data.token}' | base64 -d; echo
```
