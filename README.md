# Running AI on your own Kubernetes — the honest path

A **reproducible** walkthrough of serving an open LLM on **your own AKS cluster** — and an honest log of every wall the "easy path" hits along the way.

Companion repo for a community talk inspired by Microsoft Build **BRK222 — "The honest practitioner's take on agentic AI on Kubernetes."** Managed Foundry is the easy path for most teams. This is for when you want to run the model yourself, on Kubernetes, and want to know what *actually* happens.

> **End state:** `microsoft/Phi-4-mini-instruct` serving on a single **NVIDIA T4** GPU on **AKS Automatic**, deployed through the **AI Runway** UI over the **KAITO** operator, callable as an **OpenAI-compatible endpoint** — and answering live in ~0.8 s.

---

## The honest-practitioner arc (why this isn't a one-liner)

Four walls, each a real "the easy path doesn't just work" lesson — in the order you actually hit them:

1. **AKS Automatic's guardrails block a naïve operator install.** Deployment Safeguards reject `:latest` images; `automatic-authz` forbids you from creating cluster-scoped mutating webhooks. Microsoft's *own* add-ons install privileged and clear that bar — a third-party operator doesn't.
2. **A managed operator can be older than the model.** The managed KAITO add-on (v0.9.4) rejects model architectures it predates (e.g. Gemma 4's `Gemma4ForConditionalGeneration`).
3. **A new model at full precision won't fit a small GPU.** Gemma 4 E4B in BF16 wants ~24 GB; a T4 is 16 GB (and Turing — no bf16). That's *why* the demo serves Phi-4-mini (and why the Gemma path needs W4A16 quantization — see [the detour](#gemma-4-detour-when-the-model-is-newer-than-the-operator)).
4. **Even a supported model needs hardware-specific runtime tuning.** On a T4, vLLM's FlashInfer backend JITs a kernel with `nvcc` that isn't in the serving image → force Triton; and trim the context window so the KV cache fits.

The payoff: it works, you understand *why* each step is there, and you can read a cloud cost estimator critically.

---

## What you'll build

```
AKS Automatic cluster
  └─ AI Runway (controller + dashboard + KAITO provider shim)   ← the platform UI
       └─ managed KAITO add-on (the engine)
            └─ KAITO Workspace  → vLLM  → Phi-4-mini on a T4    ← auto-provisioned on demand
                 └─ OpenAI-compatible /v1/chat/completions
```

## Prerequisites

- An Azure subscription with **GPU quota for 1× `Standard_NC4as_T4_v3`** (4 vCPU T4) in a region that has it. (T4 is region- and capacity-gated; `Japan West` worked for us. A10/A100/H100 quota is harder to get and not needed here.)
- `az` CLI, `kubectl`, `kubelogin`, `helm`, `git`. (`az aks install-cli` provides kubectl + kubelogin.)
- Cost: the T4 node is ≈ **US$0.77/hr**; the AKS Automatic system pool adds a few small CPU nodes. **Tear down when done.**

> **WSL note:** if `az` lives in WSL sharing `~/.azure` with a Windows install, a Windows-only extension can break the Linux CLI. Work around it with `export AZURE_EXTENSION_DIR="$HOME/.azure-cliext-linux"` before `az` calls.

---

## Phase A — the cluster

```bash
RG=AI-on-AKS-demo
LOC=japanwest          # a region where you hold T4 quota
CLUSTER=ai-aks-demo

az group create -n $RG -l $LOC
az aks create -g $RG -n $CLUSTER --sku automatic --location $LOC \
  --network-plugin azure --network-plugin-mode overlay \
  --enable-oidc-issuer --enable-workload-identity --generate-ssh-keys

az aks install-cli --install-location ~/.local/bin/kubectl --kubelogin-install-location ~/.local/bin/kubelogin
az aks get-credentials -g $RG -n $CLUSTER --overwrite-existing
~/.local/bin/kubelogin convert-kubeconfig -l azurecli     # non-interactive auth — no device-code popups mid-demo
kubectl get nodes
```

## Phase B — AI Runway on AKS Automatic

AKS Automatic fights a plain `kubectl apply` of a third-party operator. Here's the practitioner path through it.

```bash
git clone https://github.com/kaito-project/airunway.git && cd airunway
```

**1. Digest-pin every image.** Deployment Safeguards block `:latest` (Enforce-only on Automatic — you can exclude namespaces but can't set Warn cluster-wide). Resolve each `:latest` to an immutable digest (registry token API, or `docker manifest inspect`) and apply with the `@sha256:…` form.

**2. Drop the mutating webhook.** `automatic-authz` forbids creating a cluster-scoped `MutatingWebhookConfiguration` — even for the cluster creator. AI Runway's mutating webhook only *defaults* `ModelDeployment` CRs, so **omit it** and supply complete specs. (The validating webhook installs fine.) Apply, in order, digest-pinned: `deploy/controller.yaml` (minus the mutating webhook) → `providers/kaito/deploy/kaito.yaml` → `deploy/dashboard.yaml`.

**3. Install the engine — the managed KAITO add-on** (installs privileged, so it clears `automatic-authz`):

```bash
az aks update -g $RG -n $CLUSTER --enable-ai-toolchain-operator
```

**4. Tell the AI Runway provider which GPU to auto-provision** (it only injects an instance type in node-auto-provisioning mode *and* when the GPU SKU is set):

```bash
kubectl set env deploy/airunway-kaito-provider -n airunway-system \
  AIRUNWAY_KAITO_NODE_AUTO_PROVISIONING=true \
  AIRUNWAY_KAITO_GPU_INSTANCE_TYPE=Standard_NC4as_T4_v3
```

**Open the dashboard:** `kubectl port-forward -n airunway-system svc/airunway 3001:80` → <http://localhost:3001>.

## Phase C — serve Phi-4-mini

`microsoft/Phi-4-mini-instruct` is a clean fit: open weights, `Phi3ForCausalLM` (a KAITO-supported architecture), ~3.8 B params / ~7.7 GB — comfortable on a 16 GB T4. Deploy it the clean way (UI, or the CR in [`manifests/`](manifests/)):

```bash
kubectl apply -f manifests/phi-4-mini-modeldeployment.yaml
```

Then the three things you'll hit on a T4:

```bash
# 1. KAITO's downloader pod has no resource requests → Deployment Safeguards block it.
#    Exclude just the model namespace (keeps cluster-wide safeguards on), then nudge a reconcile.
az aks safeguards update -g $RG -n $CLUSTER --excluded-ns default
kubectl annotate workspace phi-4-mini -n default reconcile-at="manual" --overwrite

# 2. vLLM picks FlashInfer on the T4 and JITs a kernel with nvcc that isn't in the image
#    (RuntimeError: Could not find nvcc) → force the Triton backend.
kubectl set env statefulset/phi-4-mini -n default VLLM_ATTENTION_BACKEND=TRITON_ATTN

# 3. Trim the context so the KV cache fits 16 GB (patched on the generated StatefulSet).
#    --max-model-len 131072 → 4096
```

> ⚠️ Fixes #2/#3 live on the **KAITO-generated StatefulSet**, not the AI Runway `ModelDeployment` (the preset path doesn't pass these through). They survive normal reconciliation but **not** a StatefulSet recreate — reapply if KAITO recreates it.

**Be patient with the T4:** node auto-provisioning takes ~18 min and the `NodeClaim` sits `Unknown` for a long time. **Don't hand-create NodeClaims to "help"** — AKS agent-pool names must be ≤12 lowercase-alnum, and a failed manual pool consumes your only T4 vCPUs and blocks the real claim.

## Verify

```bash
kubectl port-forward -n default svc/phi-4-mini 8000:80 &
curl localhost:8000/v1/models      # → phi-4-mini-instruct
curl localhost:8000/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"model":"phi-4-mini-instruct","messages":[{"role":"user","content":"hi"}],"max_tokens":40}'
```

Or open the deployment in the AI Runway dashboard (**Deployments → phi-4-mini**) and use the built-in **Chat** panel — it streams token-by-token, ~0.8 s end to end, ~0.2 s to first token.

## Cost & time reality

| | |
|---|---|
| Phi-4-mini weights | **7.17 GiB** (two safetensors shards) |
| KAITO vLLM base image | **7.71 GiB** |
| First cold spin | **~15 GiB of pulls, ~25 min** end-to-end |
| T4 node | **≈ US$0.77/hr** |

The dashboard's "Estimated Cost" prices the **GPU pool you already have**, *not* the model you select. Click DeepSeek-R1 (671 B, ~1.5 TB VRAM, needs ~16× A100-80GB ≈ **$65–200/hr**) and it still shows the T4's $0.77 — which is exactly why you read cost estimators critically. (It also mislabels the T4 as a "V100" — same 16 GB, wrong name.)

## Gemma 4 detour (when the model is newer than the operator)

Want to serve **Gemma 4 E4B** instead? The managed KAITO add-on (v0.9.4) **rejects its `Gemma4ForConditionalGeneration` architecture** at the webhook, and full BF16 won't fit a T4. The workable path is Google's official **W4A16** quantized checkpoint (`google/gemma-4-E4B-it-qat-w4a16-ct`, ~9.8 GB) served via a **raw KAITO Workspace + a recent `vllm/vllm-openai` image** — see [`manifests/gemma-4-w4a16-kaito-workspace.yaml`](manifests/gemma-4-w4a16-kaito-workspace.yaml). Trade-off: it bypasses the AI Runway UI (the provider forbids raw container GPU resources), so it runs via `kubectl`, not the dashboard. Kept here as the "push-through when the catalog is behind" example.

## Phase D — agentic (planned)

The second half of the BRK222 story: **agents running *in* the cluster.** [Azure/KARS](https://github.com/Azure/KARS) (Agent Reference Stack for Kubernetes) runs AI agents in hardened per-agent sandboxes, **Foundry-aware**, talking to models over an API. **This needs the cluster but not the GPU** — the agents call a managed Foundry model, so you can tear the T4 down and keep the cluster for this part.

## Teardown

```bash
# Drop just the GPU (keep the cluster for the agentic part):
kubectl delete modeldeployment phi-4-mini -n default      # KAITO removes the T4 node pool → GPU billing stops

# Or tear everything down:
az group delete -n AI-on-AKS-demo --yes --no-wait         # also removes the MC_* node resource group
```

---

## Gotchas cheat-sheet

| Symptom | Cause | Fix |
|---|---|---|
| `admission webhook ... denied ... no latest tag` | Deployment Safeguards (Enforce-only on Automatic) | Digest-pin the image |
| `cannot create ... MutatingWebhookConfiguration ... (automatic-authz)` | Automatic blocks cluster-scoped mutating webhooks | Drop the (defaulting-only) webhook |
| `unsupported model architecture` | Managed KAITO older than the model | Newer engine, or a supported/quantized checkpoint |
| Workspace `Pending`, downloader pod blocked | Safeguards block the no-requests init container | `az aks safeguards update --excluded-ns <ns>` |
| `RuntimeError: Could not find nvcc` | FlashInfer JIT on T4, no CUDA toolkit in image | `VLLM_ATTENTION_BACKEND=TRITON_ATTN` |
| Model "does not fit" but runs anyway | UI estimates at full default context | Trim `--max-model-len` |
| `NodeClaim` stuck `Unknown` ~18 min | T4 auto-provisioning is just slow | Wait — don't hand-create NodeClaims |

*Built and verified on AKS Automatic (K8s 1.34, Azure Linux 3.0), AI Runway, managed KAITO v0.9.4, vLLM, NVIDIA T4.*
