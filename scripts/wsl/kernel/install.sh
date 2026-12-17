#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# 從 create-build.sh 讀取唯一來源的輸出路徑變數（不重複硬寫）
eval "$("${SCRIPT_DIR}/create-build.sh" --print-vars)"
LOG_FILE="${BUILD_OUT_BASE}/build.log"

gh auth status
WSL_KERNEL_BUILD_BASE="$BUILD_OUT_BASE" OUT_SCRIPT="$OUT_SCRIPT" "${SCRIPT_DIR}/create-build.sh"

mkdir -p -- "$BUILD_OUT_BASE"
rm -f -- "$LOG_FILE"
WSL_KERNEL_BUILD_BASE="$BUILD_OUT_BASE" "$OUT_SCRIPT" 2>&1 | tee "$LOG_FILE"

WSL_KERNEL_BUILD_BASE="$BUILD_OUT_BASE" "${SCRIPT_DIR}/release-kernel.sh"
