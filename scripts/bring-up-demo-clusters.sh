#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> Bringing up serving cluster"
"$ROOT/scripts/bring-up-serving-automatic.sh"

echo
echo "==> Bringing up agents cluster"
"$ROOT/scripts/bring-up-agents-automatic.sh"

cat <<OUT

$(if [[ "${CHECK_ONLY:-false}" == "true" ]]; then
  echo "Preflight complete. No Azure resources were created."
else
  echo "Both demo clusters are up."
fi)

Useful tmux sessions:
  airunway-dashboard  -> AI Runway dashboard on http://localhost:3001
  phi4-mini-serving   -> Phi-4 endpoint on http://localhost:8000/v1
  openclaw-pf         -> OpenClaw dashboard on http://localhost:18789
OUT
