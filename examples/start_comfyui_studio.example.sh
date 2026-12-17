#!/usr/bin/env bash
set -euo pipefail

COMFY_DIR="${COMFY_DIR:-$HOME/AI/ComfyUI}"
export PYTORCH_ENABLE_MPS_FALLBACK=1
export PYTORCH_MPS_HIGH_WATERMARK_RATIO=0.0

cd "$COMFY_DIR"
exec "$COMFY_DIR/.venv/bin/python" main.py \
  --listen 127.0.0.1 \
  --port 8188 \
  --use-pytorch-cross-attention \
  "$@"
