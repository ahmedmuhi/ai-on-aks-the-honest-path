#!/usr/bin/env bash
set -euo pipefail

SANDBOX="${SANDBOX:-brk222-agent}"
RUNTIME_NS="${RUNTIME_NS:-kars-$SANDBOX}"

usage() {
  cat <<USAGE
Usage: $0

Enables real web_search for the OpenClaw sandbox running on AKS by loading the
bundled DuckDuckGo search provider. No paid search API key is required.

Environment:
  SANDBOX     Sandbox/deployment name. Default: brk222-agent
  RUNTIME_NS  Runtime namespace. Default: kars-\$SANDBOX
USAGE
}

require() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

kexec() {
  kubectl exec -n "$RUNTIME_NS" deploy/"$SANDBOX" -c openclaw -- "$@"
}

kexec_i() {
  kubectl exec -i -n "$RUNTIME_NS" deploy/"$SANDBOX" -c openclaw -- "$@"
}

patch_openclaw_config() {
  kexec_i sh -lc "openclaw config patch --stdin >/tmp/openclaw-config-patch.log && (openclaw config unset plugins.entries.searxng >/dev/null 2>&1 || true) && openclaw config validate" <<'JSON'
{
  "tools": {
    "web": {
      "search": {
        "enabled": true,
        "provider": "duckduckgo",
        "maxResults": 5,
        "timeoutSeconds": 30
      }
    }
  },
  "plugins": {
    "allow": ["kars", "duckduckgo"],
    "entries": {
      "kars": { "enabled": true },
      "duckduckgo": {
        "enabled": true,
        "config": {
          "webSearch": {
            "region": "us-en",
            "safeSearch": "moderate"
          }
        }
      }
    }
  },
  "agents": {
    "defaults": {
      "systemPromptOverride": "You are kars, a secure sandboxed AI assistant running inside Azure Kubernetes Service (AKS) Automatic.\n\nRuntime: OpenClaw in a hardened KARS sandbox.\nInference path: OpenClaw -> local KARS inference router -> Azure OpenAI deployment gpt-5.4-mini.\nPrimary model: gpt-5.4-mini.\nSandbox ID: brk222-agent.\n\nThis sandbox is connected to an Azure OpenAI endpoint, not a full Azure AI Foundry project endpoint. Do not call Foundry project tools for deployments, connections, indexes, memory stores, agents, or web search unless FOUNDRY_PROJECT_ENDPOINT is configured.\n\nFor current web research, use the web_search tool. For a known URL, use web_fetch. Cite source URLs when summarizing live information.\n\nKeep answers concise, technically clear, and grounded in live tool results when tools are available."
    }
  }
}
JSON
}

stop_old_gateway() {
  kexec sh -lc '
    for p in /proc/[0-9]*/environ; do
      pid=$(basename "$(dirname "$p")")
      cmd=$(tr "\000" " " < /proc/$pid/cmdline 2>/dev/null || true)
      home=$(tr "\000" "\n" < "$p" 2>/dev/null | sed -n "s/^HOME=//p" | head -n 1)
      case "$cmd" in
        openclaw*)
          if [ "$home" = "/sandbox" ]; then
            kill "$pid" 2>/dev/null || true
          fi
          ;;
      esac
    done
  '
}

stop_old_shim() {
  kexec sh -lc '
    for p in /proc/[0-9]*/cmdline; do
      pid=$(basename "$(dirname "$p")")
      cmd=$(tr "\000" " " < "$p" 2>/dev/null || true)
      case "$cmd" in
        *openclaw-searxng-shim.py*)
          [ "$pid" != "$$" ] && kill "$pid" 2>/dev/null || true
          ;;
      esac
    done
  '
}

start_gateway() {
  kexec sh -lc '
    HTTPS_PROXY="http://127.0.0.1:8444" HTTP_PROXY="http://127.0.0.1:8444" \
      NO_PROXY="127.0.0.1,localhost" \
      NODE_OPTIONS="--require /usr/local/lib/proxy-bootstrap.js" \
      NODE_COMPILE_CACHE="/var/tmp/openclaw-compile-cache" \
      OPENCLAW_NO_RESPAWN=1 \
      OPENCLAW_GATEWAY_TOKEN="${OPENCLAW_GATEWAY_TOKEN:-$(cat /tmp/gateway-token 2>/dev/null || true)}" \
      nohup openclaw gateway --port 18789 >/tmp/gateway.log 2>&1 &

    for i in $(seq 1 80); do
      curl -sf http://127.0.0.1:18789/healthz >/dev/null 2>&1 && exit 0
      sleep 0.25
    done
    cat /tmp/gateway.log >&2 || true
    exit 1
  '
}

verify() {
  kexec sh -lc '
    openclaw agent \
      --agent main \
      --session-id "websearch-verify-$(date +%s)" \
      --message "Use web_search to find Microsoft Build 2026 highlights. Return one bullet with a source URL. Do not use Foundry tools." \
      --json \
      --timeout 240 \
      | jq -e ".result.meta.toolSummary.tools | index(\"web_search\")" >/dev/null
  '
}

main() {
  case "${1:-}" in
    -h|--help|help)
      usage
      exit 0
      ;;
  esac

  require kubectl
  patch_openclaw_config
  stop_old_shim
  stop_old_gateway
  sleep 1
  start_gateway
  verify

  echo "OpenClaw real web_search is enabled:"
  echo "  namespace: $RUNTIME_NS"
  echo "  deployment: $SANDBOX"
  echo "  provider: duckduckgo"
  echo "  model: gpt-5.4-mini"
}

main "$@"
