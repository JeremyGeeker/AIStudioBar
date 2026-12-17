#!/usr/bin/env bash
set -euo pipefail

eval "$(/opt/homebrew/bin/brew shellenv)"

exec splash serve \
  --model unsloth/Qwen4-35B-A3B-GGUF:UD-Q6_K_XL \
  --port 8000 \
  --persistent-cache \
  "$@"
