#!/usr/bin/env bash
set -euo pipefail

REPO="${GH_REPO:-pascal-lcc/dotfiles}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# 可指定目錄（例如 ./release-kernel.sh linux-msft-wsl-6.6.123.2），未指定則自動抓最新一份
if [[ -n "${1-}" ]]; then
    TARGET_DIR="$(cd -- "$1" && pwd -P)"
else
    TARGET_DIR="$(find "$SCRIPT_DIR" -maxdepth 1 -mindepth 1 -type d -name 'linux-msft-wsl-*' | sort -V | tail -n 1)"
fi

if [[ -z "${TARGET_DIR:-}" || ! -d "$TARGET_DIR" ]]; then
    echo "[ERROR] 找不到編譯產物目錄（linux-msft-wsl-*）。" >&2
    exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
    echo "[ERROR] 找不到 gh 指令，請先安裝 GitHub CLI。" >&2
    exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "[ERROR] gh 尚未登入，請先執行：gh auth login" >&2
    exit 1
fi

DIR_NAME="$(basename -- "$TARGET_DIR")"
VER="${DIR_NAME#linux-msft-wsl-}"
TAG="v${VER}"

BZIMAGE="$(find "$TARGET_DIR" -maxdepth 1 -type f -name 'bzImage-*' | head -n 1)"
MODULE_TGZ="$(find "$TARGET_DIR" -maxdepth 1 -type f -name 'module-*.tgz' | head -n 1)"

if [[ -z "$BZIMAGE" || ! -s "$BZIMAGE" || -z "$MODULE_TGZ" || ! -s "$MODULE_TGZ" ]]; then
    echo "[ERROR] 目錄 $TARGET_DIR 中缺少完整的 bzImage-* 或 module-*.tgz。" >&2
    exit 1
fi

BZIMAGE_NAME="$(basename -- "$BZIMAGE")"
MODULE_NAME="$(basename -- "$MODULE_TGZ")"
REAL_VER="${MODULE_NAME#module-}"
REAL_VER="${REAL_VER%.tgz}"

SUM_FILE="${TARGET_DIR}/SHA256SUMS.txt"
(
    cd "$TARGET_DIR"
    sha256sum "$BZIMAGE_NAME" "$MODULE_NAME" > "$SUM_FILE"
)

RELEASE_NOTES="$(cat <<NOTE_EOF
# Kernel WSL ZFS PVE ${TAG}

Custom-built Linux Kernel (${TAG}) tailored for **WSL2** with native **ZFS** driver support and optimized for **Proxmox VE (PVE) / LXC / VM** homelab workflows.

---

## 📦 Assets Included

| File Name | Description | Target Path / Usage |
| :--- | :--- | :--- |
| \`${BZIMAGE_NAME}\` | Compiled WSL2 Linux Kernel Image | Put into Windows host path (e.g., \`C:\\Users\\<User>\\bzImage...\`) |
| \`${MODULE_NAME}\` | Matching Kernel Modules (ZFS & Network drivers) | Extract into WSL instance \`/lib/modules/\` |

---

## 🚀 Quick Setup Guide

### 1. Configure Kernel in Windows (\`.wslconfig\`)

Copy \`${BZIMAGE_NAME}\` to your Windows host directory and edit \`%USERPROFILE%\\.wslconfig\`:

\`\`\`ini
[wsl2]
kernel=C:\\\\Users\\\\YOUR_USERNAME\\\\${BZIMAGE_NAME}
\`\`\`

### 2. Install Kernel Modules in WSL2

\`\`\`bash
# Move downloaded tarball and extract to /lib/modules
sudo tar -xzvf ${MODULE_NAME} -C /lib/modules/

# Update module dependencies
sudo depmod -a ${REAL_VER}
\`\`\`

### 3. Restart WSL2 & Verify

From Windows PowerShell:

\`\`\`powershell
wsl --shutdown
\`\`\`

Reopen your WSL2 terminal and check kernel / ZFS status:

\`\`\`bash
uname -r
# Expected output: ${REAL_VER}

sudo modprobe zfs
zfs --version
\`\`\`
NOTE_EOF
)"

echo "[*] 目標 Repo   : $REPO"
echo "[*] Release Tag : $TAG (Module Release: $REAL_VER)"
echo "[*] 上傳檔案    :"
ls -lh "$BZIMAGE" "$MODULE_TGZ" "$SUM_FILE"

if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
    echo "[*] Release '$TAG' 已存在，更新說明並覆蓋上傳產物..."
    gh release edit "$TAG" -R "$REPO" --title "Kernel WSL ZFS PVE ${TAG}" --notes "$RELEASE_NOTES"
    gh release upload "$TAG" "$BZIMAGE" "$MODULE_TGZ" "$SUM_FILE" -R "$REPO" --clobber
else
    echo "[*] 建立新 Release '$TAG' 並上傳產物..."
    gh release create "$TAG" "$BZIMAGE" "$MODULE_TGZ" "$SUM_FILE" \
        -R "$REPO" \
        --title "Kernel WSL ZFS PVE ${TAG}" \
        --notes "$RELEASE_NOTES"
fi

echo "[+] 發佈完成："
gh release view "$TAG" -R "$REPO" --json url -q '.url'
