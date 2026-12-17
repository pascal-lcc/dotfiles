#!/usr/bin/env bash
set -euo pipefail

REPO="${GH_REPO:-pascal-lcc/dotfiles}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
DEFAULT_BUILD_BASE="${WSL_KERNEL_BUILD_BASE:-$HOME/build-kernel}"

# 可指定目錄（例如 ./release-kernel.sh ~/build-kernel/linux-msft-wsl-6.18.64.2），未指定則先找 $DEFAULT_BUILD_BASE 再退回腳本目錄
if [[ -n "${1-}" ]]; then
    [[ -d "$1" ]] || { echo "[ERROR] 找不到指定目錄：$1" >&2; exit 1; }
    TARGET_DIR="$(cd -- "$1" && pwd -P)"
else
    TARGET_DIR=""
    if [[ -d "$DEFAULT_BUILD_BASE" ]]; then
        TARGET_DIR="$(find "$DEFAULT_BUILD_BASE" -maxdepth 1 -mindepth 1 -type d -name 'linux-msft-wsl-*' | sort -V | tail -n 1 || true)"
    fi
    if [[ -z "$TARGET_DIR" ]]; then
        TARGET_DIR="$(find "$SCRIPT_DIR" -maxdepth 1 -mindepth 1 -type d -name 'linux-msft-wsl-*' | sort -V | tail -n 1 || true)"
    fi
fi

if [[ -z "${TARGET_DIR:-}" || ! -d "$TARGET_DIR" ]]; then
    echo "[ERROR] 找不到編譯產物目錄（linux-msft-wsl-*），請確認 $DEFAULT_BUILD_BASE 或直接傳入目錄。" >&2
    exit 1
fi

DIR_NAME="$(basename -- "$TARGET_DIR")"
if [[ "$DIR_NAME" != linux-msft-wsl-* ]]; then
    echo "[ERROR] 目錄名稱必須以 linux-msft-wsl- 開頭：$DIR_NAME" >&2
    exit 1
fi

VER="${DIR_NAME#linux-msft-wsl-}"
TAG="v${VER}"

if ! command -v gh >/dev/null 2>&1; then
    echo "[ERROR] 找不到 gh 指令，請先安裝 GitHub CLI。" >&2
    exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "[ERROR] gh 尚未登入，請先執行：gh auth login" >&2
    exit 1
fi

shopt -s nullglob
bz_files=("$TARGET_DIR"/bzImage-*)
mod_files=("$TARGET_DIR"/module-*.tgz)
shopt -u nullglob

if (( ${#bz_files[@]} != 1 )); then
    echo "[ERROR] $TARGET_DIR 需剛好有 1 個 bzImage-*，目前找到 ${#bz_files[@]} 個。" >&2
    exit 1
fi
if (( ${#mod_files[@]} != 1 )); then
    echo "[ERROR] $TARGET_DIR 需剛好有 1 個 module-*.tgz，目前找到 ${#mod_files[@]} 個。" >&2
    exit 1
fi

BZIMAGE="${bz_files[0]}"
MODULE_TGZ="${mod_files[0]}"
if [[ ! -s "$BZIMAGE" || ! -s "$MODULE_TGZ" ]]; then
    echo "[ERROR] 產物檔案為空：$BZIMAGE / $MODULE_TGZ" >&2
    exit 1
fi

BZIMAGE_NAME="$(basename -- "$BZIMAGE")"
MODULE_NAME="$(basename -- "$MODULE_TGZ")"
REAL_VER="${MODULE_NAME#module-}"
REAL_VER="${REAL_VER%.tgz}"
if [[ ! "$REAL_VER" =~ ^[0-9A-Za-z._+-]+$ ]]; then
    echo "[ERROR] 不合法的 module 版本名稱：$REAL_VER" >&2
    exit 1
fi

echo "[*] 驗證壓縮檔完整性與目錄結構..."
gzip -t "$MODULE_TGZ"
if ! tar -tzf "$MODULE_TGZ" | awk -v v="$REAL_VER" 'index($0, v"/")==1 || index($0, "./"v"/")==1 {ok=1} END {exit !ok}'; then
    echo "[ERROR] $MODULE_NAME 內找不到預期的 ${REAL_VER}/ 目錄結構。" >&2
    exit 1
fi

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

view_err=""
release_exists=0
if view_err="$(gh release view "$TAG" -R "$REPO" --json tagName 2>&1 >/dev/null)"; then
    release_exists=1
elif printf '%s' "$view_err" | grep -qiE 'release not found|HTTP 404'; then
    release_exists=0
else
    echo "[ERROR] 查詢 Release '$TAG' 失敗（非單純不存在）：" >&2
    printf '%s\n' "$view_err" >&2
    exit 1
fi

if (( release_exists == 1 )); then
    echo "[*] Release '$TAG' 已存在，先上傳新產物 (--clobber)..."
    gh release upload "$TAG" "$BZIMAGE" "$MODULE_TGZ" "$SUM_FILE" -R "$REPO" --clobber

    # 清除同一版重編後檔名不同的舊 bzImage-* / module-*.tgz，避免下載端抓錯檔
    while IFS= read -r asset; do
        [[ -n "$asset" ]] || continue
        if [[ ( "$asset" == bzImage-* && "$asset" != "$BZIMAGE_NAME" ) || ( "$asset" == module-*.tgz && "$asset" != "$MODULE_NAME" ) ]]; then
            echo "[*] 移除過時的舊資產：$asset"
            gh release delete-asset "$TAG" "$asset" -R "$REPO" --yes
        fi
    done < <(gh release view "$TAG" -R "$REPO" --json assets -q '.assets[].name')

    echo "[*] 更新 Release 說明..."
    gh release edit "$TAG" -R "$REPO" --title "Kernel WSL ZFS PVE ${TAG}" --notes "$RELEASE_NOTES"
else
    echo "[*] 建立新 Release '$TAG' 並上傳產物..."
    gh release create "$TAG" "$BZIMAGE" "$MODULE_TGZ" "$SUM_FILE" \
        -R "$REPO" \
        --title "Kernel WSL ZFS PVE ${TAG}" \
        --notes "$RELEASE_NOTES"
fi

echo "[+] 發佈完成："
gh release view "$TAG" -R "$REPO" --json url -q '.url'
