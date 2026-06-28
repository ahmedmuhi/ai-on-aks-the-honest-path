# AI On AKS: The Honest Path

45 minute talk outline.

## 1. Title

**AI on AKS: the honest path**

Speaker note: The goal is not to claim everyone should self-host models. The goal is to show when AKS is the right substrate, and what a working path looks like.

## 2. The Spectrum

**Managed AI -> your own Kubernetes**

- Managed Foundry: fastest path to production.
- AKS: control over runtime, networking, identity, cost shape, and governance.
- The point is choosing deliberately.

Speaker note: Start by lowering the temperature. This is not Foundry versus AKS. It is a spectrum.

## 3. Three AI Workloads

**Train, serve, agent**

- Train: many GPUs, distributed jobs, checkpointing.
- Serve: one or more model endpoints, latency, scale, cost.
- Agent: tools, identity, policy, audit, sandboxing.

Speaker note: The demos cover serve and agent. Training is part of the map, not the live demo.

## 4. Why AKS Automatic

**The managed Kubernetes substrate**

- Cluster lifecycle is simplified.
- Node auto-provisioning gives the right nodes when workloads ask.
- Guardrails are on by default.
- Teams still get Kubernetes primitives.

Speaker note: This is why the demo stays on AKS Automatic. It is the version a platform team can hand to app teams.

## 5. Architecture: Serving

**AI Runway + KAITO + vLLM**

```text
AI Runway UI
  -> ModelDeployment
  -> KAITO Workspace
  -> AKS node auto-provisioning
  -> T4 GPU node
  -> vLLM OpenAI-compatible endpoint
```

Speaker note: Keep this simple. AI Runway is the experience, KAITO is the Kubernetes operator, vLLM is the serving engine.

## 6. Demo 1 Setup

**Deploy Phi-4-mini to a T4**

- Model: `microsoft/Phi-4-mini-instruct`
- GPU: `Standard_NC4as_T4_v3`
- Interface: AI Runway dashboard
- Endpoint: OpenAI-compatible chat completions

Speaker note: This is the "run the model yourself" proof point.

## 7. Demo 1 Live

**AI Runway dashboard -> live chat**

Show:

- ModelDeployment status.
- KAITO Workspace status.
- GPU pod running.
- Chat response in the dashboard or curl.

Speaker note: Do not over-explain the setup while live. Show the dashboard, ask one question, show the response.

## 8. Serving Reality Check

**Cost and fit are engineering decisions**

- Small open model on one T4 is practical.
- Large models change the cost and hardware story quickly.
- Model choice, context length, quantization, and cold start all matter.

Speaker note: This is the honest part, but keep it as principles, not a failure log.

## 9. Architecture: Agents

**KARS + OpenClaw + Azure OpenAI**

```text
KARS controller
  -> governed sandbox namespace
  -> OpenClaw runtime pod
  -> KARS inference router
  -> AgentMesh registry and relay
  -> Azure OpenAI / Foundry model
```

Speaker note: Agents are workloads too. They need sandboxing and governance more than they need a local GPU.

## 10. Why Agents Need Kubernetes

**Isolation, identity, policy, audit**

- Each agent gets a bounded runtime.
- Tool access is policy-controlled.
- Inference goes through the router.
- Identity is workload-bound.
- Activity is inspectable.

Speaker note: This is the bridge from AI demos to platform engineering.

## 11. Demo 2 Setup

**A governed OpenClaw agent on AKS Automatic**

- Sandbox: `brk222-agent`
- Runtime: OpenClaw
- Model: Azure OpenAI `gpt-5.4-mini`
- Mesh: AgentMesh registry and relay
- Cluster: AKS Automatic

Speaker note: Say clearly that the agent runs on AKS, while inference is hosted.

## 12. Demo 2 Live

**Ask the agent to prove it is online**

Show:

- KARS controller, AgentMesh, and sandbox deployments.
- `KarsSandbox` phase `Running`.
- Smoke prompt returning `AKS Automatic agent online.`
- Optional browser gateway.

Speaker note: The payload is intentionally simple. The value is the governed path, not a clever prompt.

## 13. What To Remember

**The decision frame**

- Use managed AI when speed matters most.
- Use AKS when runtime control, network control, or governance matter.
- Serving models and running agents are different platform problems.
- AKS Automatic can host both paths.

Speaker note: Close with the repo URL and the idea that this is a path people can run, not just a diagram.

## 14. Repo

**github.com/ahmedmuhi/ai-on-aks-the-honest-path**

- Smooth serving path.
- AKS Automatic scripts.
- Agentic demo guide.
- Demo run-of-show.

Speaker note: Point people to the repo, then invite discussion on their workload shape.

