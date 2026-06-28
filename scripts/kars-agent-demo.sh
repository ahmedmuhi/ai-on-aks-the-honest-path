#!/usr/bin/env bash
set -euo pipefail

SANDBOX="${SANDBOX:-brk222-agent}"
KARS_NS="${KARS_NS:-kars-system}"
RUNTIME_NS="${RUNTIME_NS:-kars-$SANDBOX}"
LOCAL_PORT="${LOCAL_PORT:-18789}"

usage() {
  cat <<USAGE
Usage: $0 <status|smoke|open>

Environment:
  SANDBOX     Sandbox name. Default: brk222-agent
  KARS_NS     KARS control namespace. Default: kars-system
  RUNTIME_NS  Sandbox runtime namespace. Default: kars-\$SANDBOX
  LOCAL_PORT  Local gateway port. Default: 18789
USAGE
}

require() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

status() {
  kubectl get deploy -A | grep -E 'kars-controller|registry|relay|brk222-agent'
  kubectl get karssandbox "$SANDBOX" -n "$KARS_NS"
}

smoke() {
  kubectl exec -n "$RUNTIME_NS" deploy/"$SANDBOX" -c openclaw -- \
    openclaw agent \
      --agent main \
      --session-id "brk222-smoke-$(date +%s)" \
      --message 'Reply with exactly: AKS Automatic agent online.' \
      --json \
      --timeout 180
}

open_gateway() {
  local token
  token="$(kubectl get secret gateway-token -n "$RUNTIME_NS" -o jsonpath='{.data.token}' | base64 -d)"

  echo "Open this URL:"
  echo "http://localhost:${LOCAL_PORT}/#token=${token}"
  echo
  echo "Starting port-forward. Press Ctrl-C when done."
  kubectl port-forward -n "$RUNTIME_NS" deploy/"$SANDBOX" "${LOCAL_PORT}:18789"
}

main() {
  require kubectl

  case "${1:-}" in
    status)
      status
      ;;
    smoke)
      smoke
      ;;
    open)
      open_gateway
      ;;
    -h|--help|help|"")
      usage
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
