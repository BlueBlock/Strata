#!/usr/bin/env bash
# Offline launcher for Strata's OpenAI/Anthropic API server (`terminal/serve/server.py`).
# Bypasses setup.py, strata_control, app/, and all auto-update / model-download paths,
# and forces --offline so remote image URLs and MCP subprocesses are disabled.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
PYTHON_BIN="${PYTHON_BIN:-python3}"

usage() {
  cat <<'EOF'
Usage: offline/serve-offline.sh --config <path/to/config.json> [server.py options...]

Example:
  offline/serve-offline.sh \
    --config /etc/strata/model.json \
    --host 0.0.0.0 \
    --port 8080 \
    --no-api-key

Environment overrides:
  PYTHON_BIN   Python 3 executable (default: python3)
EOF
}

if [[ $# -eq 0 ]]; then
  usage >&2
  exit 2
fi

for arg in "$@"; do
  if [[ "$arg" == "-h" || "$arg" == "--help" ]]; then
    usage
    exit 0
  fi
done

export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1
export HF_HUB_DISABLE_TELEMETRY=1
export DO_NOT_TRACK=1
export PIP_NO_INDEX=1
export PIP_DISABLE_PIP_VERSION_CHECK=1
export STRATA_OFFLINE=1
export STRATA_NO_UPDATE_CHECK=1
export STRATA_NO_PRESET="${STRATA_NO_PRESET:-1}"
export PYTHONPATH="$REPO_ROOT/terminal${PYTHONPATH:+:$PYTHONPATH}"

exec "$PYTHON_BIN" "$REPO_ROOT/terminal/serve/server.py" \
  --engine strata \
  --offline \
  "$@"
