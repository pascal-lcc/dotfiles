#!/usr/bin/env bash
set -Eeuo pipefail

# ------------------------------------------------------------
# PVE WSL VHDX + ZFS pool setup
# Supports creating a NEW VHDX + pool, standalone VHDX disks,
# and creating a pool on explicitly selected, identity-mapped existing VHDXs.
# Never exports/destroys an existing pool or force-overwrites a VHDX.
# Registers VHDX in /etc/wsl-vhd-mounts.list and keeps the shared
# boot helper in /etc/wsl.conf.
# ------------------------------------------------------------

PROGRAM="${0##*/}"
DEFAULT_POOL="tank"
BASE_NAME="wsl-pve"
PS_EXE="/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe"
if (( EUID != 0 )); then
    exec sudo WSL_DISTRO_NAME="${WSL_DISTRO_NAME:-}" WSL_VHDX_DISTRO="${WSL_VHDX_DISTRO:-}" bash "$0" "$@"
fi

run_win32() {
    local exe="$1"
    shift
    [[ -x "$exe" ]] || return 127
    (
        cd /mnt/c || exit 1
        "$exe" "$@"
    )
}

run_ps() {
    local ps_exe="${PS_EXE:-/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe}"
    run_win32 "$ps_exe" -NoLogo -NoProfile -NonInteractive "$@"
}

run_ps_text() {
    run_ps -Command "$1" 2>/dev/null | python3 -c '
import sys
b = sys.stdin.buffer.read()
s = b.decode("utf-16-le", errors="ignore") if b"\x00" in b else b.decode("utf-8", errors="ignore")
sys.stdout.write(s.replace("\r", "").replace("\x00", ""))
'
}

detect_current_wsl_distro() {
    local probe_file="/tmp/.wsl-distro-probe-$$-${RANDOM}"
    : >"$probe_file" || return 1
    trap 'rm -f "$probe_file"' RETURN

    local wsl_exe="/mnt/c/Windows/System32/wsl.exe"
    [[ -x "$wsl_exe" ]] || wsl_exe="$(command -v wsl.exe 2>/dev/null || true)"
    [[ -n "$wsl_exe" ]] || return 1

    local running_raw d
    running_raw="$(run_ps_text '$ErrorActionPreference="SilentlyContinue"; & C:\Windows\System32\wsl.exe -l -q --running' || true)"

    while IFS= read -r d; do
        d="${d#"${d%%[![:space:]]*}"}"
        d="${d%"${d##*[![:space:]]}"}"
        [[ -n "$d" ]] || continue
        if run_win32 "$wsl_exe" -d "$d" -- test -e "$probe_file" >/dev/null 2>&1; then
            printf '%s\n' "$d"
            return 0
        fi
    done <<< "$running_raw"
    return 1
}

HELP_MODE=0
for arg in "$@"; do
    case "$arg" in
        -h|--help) HELP_MODE=1; break ;;
    esac
done

WSL_DISTRO="${WSL_VHDX_DISTRO:-${WSL_DISTRO_NAME:-}}"
if [[ -z "$WSL_DISTRO" ]] && (( HELP_MODE == 0 )); then
    WSL_DISTRO="$(detect_current_wsl_distro || true)"
fi
if [[ -z "$WSL_DISTRO" ]]; then
    if (( HELP_MODE == 1 )); then
        WSL_DISTRO="<distro>"
    elif [[ ! -x "${PS_EXE:-}" && ! -x /mnt/c/Windows/System32/wsl.exe ]] && ! command -v wsl.exe >/dev/null 2>&1; then
        echo "[ERROR] 偵測到非 WSL 環境且未設定 WSL_VHDX_DISTRO/WSL_DISTRO_NAME；若要看說明請用 --help。" >&2
        exit 1
    else
        echo "[ERROR] 無法取得 WSL_DISTRO_NAME，請改用 sudo -E 或指定 WSL_VHDX_DISTRO=<distro> 執行。" >&2
        exit 1
    fi
fi
WSL_CONF_PATH="/etc/wsl.conf"
VHDX_MOUNT_LIST="/etc/wsl-vhd-mounts.list"
VHDX_MOUNT_HELPER="/usr/local/sbin/pve-wsl-mount-vhd.sh"
VHDX_IDENTITY_LIB="/usr/local/lib/wsl-vhdx-identity.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Shared Page83-first identity resolver used by setup, destroy and boot mount.
# shellcheck source=lib/wsl-vhdx-identity.sh
source "$SCRIPT_DIR/lib/wsl-vhdx-identity.sh"

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

SUDO=()
ensure_sudo() {
    if (( EUID != 0 )) && ((${#SUDO[@]} == 0)); then
        command -v sudo >/dev/null 2>&1 || { echo "ERROR: 找不到 sudo" >&2; return 1; }
        sudo -v || return 1
        SUDO=(sudo)
    fi
}
run_sudo() { "${SUDO[@]}" "$@"; }

_SETUP_CLEANUP_DONE=0
_SETUP_CLEANUP_ACTIVE=0

cleanup_created_vhdx_on_failure() {
    if (( ${USE_EXISTING:-0} == 1 )); then
        return 0
    fi
    if (( ${_SETUP_CLEANUP_DONE:-0} == 1 || ${_SETUP_CLEANUP_ACTIVE:-0} == 1 )); then
        return 0
    fi
    local _win_len=0
    if declare -p FINAL_WIN_PATHS >/dev/null 2>&1; then
        _win_len="${#FINAL_WIN_PATHS[@]}"
    fi
    if (( _win_len == 0 )); then
        return 0
    fi

    _SETUP_CLEANUP_ACTIVE=1

    local wsl_bin="/mnt/c/Windows/System32/wsl.exe"
    local ps_bin="/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
    [[ -x "$wsl_bin" ]] || wsl_bin="$(command -v wsl.exe 2>/dev/null || true)"
    [[ -x "$ps_bin" ]] || ps_bin="$(command -v powershell.exe 2>/dev/null || true)"

    echo "[ROLLBACK] 偵測到建立流程失敗，開始清理本次新增的 ${#FINAL_WIN_PATHS[@]} 顆 VHDX..." >&2

    local vhdx_path win_slash ext_path
    for vhdx_path in "${FINAL_WIN_PATHS[@]-}"; do
        [[ -n "$vhdx_path" ]] || continue
        win_slash="${vhdx_path//\//}"
        ext_path="$(printf '\\\\?\\%s' "$win_slash" | tr '/' '\\')"

        if [[ -n "$wsl_bin" ]]; then
            "$wsl_bin" --unmount "$ext_path" >/dev/null 2>&1 || true
        fi

        if [[ -n "$ps_bin" ]]; then
            "$ps_bin" -NoProfile -Command - >/dev/null 2>&1 <<PS || true
$p = '${vhdx_path//'/''}'
if (Test-Path -LiteralPath $p) {
    Dismount-DiskImage -ImagePath $p -ErrorAction SilentlyContinue | Out-Null
    Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
}
PS
        fi

        echo "[ROLLBACK] 已處理清理：${vhdx_path}" >&2
    done

    _SETUP_CLEANUP_ACTIVE=0
    _SETUP_CLEANUP_DONE=1
}

ensure_qemu_img() {
    if command -v qemu-img >/dev/null 2>&1; then
        return 0
    fi

    if command -v apt-get >/dev/null 2>&1; then
        echo "[*] 偵測到缺少 qemu-img，嘗試安裝 qemu-utils..." >&2
        DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-utils
        return $?
    fi

    if command -v pacman >/dev/null 2>&1; then
        echo "[WARN] 找不到 qemu-img；請手動安裝 qemu-img（例如：pacman -S qemu-img）。" >&2
        return 1
    fi
    if command -v dnf >/dev/null 2>&1; then
        echo "[WARN] 找不到 qemu-img；請手動安裝 qemu-img（例如：dnf install qemu-img）。" >&2
        return 1
    fi
    if command -v apk >/dev/null 2>&1; then
        echo "[WARN] 找不到 qemu-img；請手動安裝 qemu-img（例如：apk add qemu-img）。" >&2
        return 1
    fi

    echo "[WARN] 找不到 qemu-img 且無支援的套件管理器，請手動安裝。" >&2
    return 1
}

die() {
    echo >&2
    echo "[!] ERROR: $*" >&2
    cleanup_created_vhdx_on_failure
    exit 1
}


show_help() {
    cat <<EOF
$PROGRAM — WSL VHDX / ZFS setup

Usage:
  $PROGRAM
      互動式建立 ZFS Pool（建立新的 VHDX、attach，再建立 Pool）

  $PROGRAM --create-disk
      只建立並 attach standalone VHDX，不執行 zpool create

  $PROGRAM --register-existing PATH
      將既有 VHDX 加入 WSL 開機掛載清單（/etc/wsl-vhd-mounts.list）；
      不 attach、不建立 Pool。

  $PROGRAM --create-pool-existing TARGET [TARGET ...]
      使用目前已 attach 的既有磁碟建立 ZFS Pool；不建立新 VHDX。
      TARGET 可指定 1～16 個 Linux 磁碟代號（例如 sde、/dev/sde、/dev/disk/by-id/...）
      或 Windows VHDX 絕對路徑。系統會即時比對 Page 83 反查對應的 VHDX，
      並自動轉換為穩定的 /dev/disk/by-id/... 路徑供 zpool create 使用。
      此模式預設 Pool 名稱為 tank-destroy-test。

  $PROGRAM --list-disks
      免 UAC，即時列出目前 lsblk 磁碟、大小、型號與 WWID。

  $PROGRAM --show-lsblk-vhd [DEVICE]
      以 lsblk 磁碟為主視角，即時比對 Page 83 對應的 Windows .vhdx。
      執行時可選擇：
        1. 查詢全部掛載中的 VHDX（含 swap / ext4，透過 UAC 查詢 Hyper-V Event）
        2. 只查詢 /etc/wsl-vhd-mounts.list 已登記的 VHDX（免 UAC）
      可選指定單一裝置（例如 sdd 或 /dev/sdd）。

  $PROGRAM --help | -h
      顯示本說明

Examples:
  # 登記既有 VHDX 的開機掛載路徑
  sudo ./$PROGRAM --register-existing 'D:/Wsl/disk/existing.vhdx'

  # 免 UAC 列出本機磁碟與 WWID
  ./$PROGRAM --list-disks

  # 互動選擇來源，反查 lsblk 磁碟對應的 Windows .vhdx
  ./$PROGRAM --show-lsblk-vhd
  ./$PROGRAM --show-lsblk-vhd sdd

  # 直接用 lsblk 代號建立 Single / Mirror Pool（自動反查 VHDX 並轉為 by-id）
  sudo ./$PROGRAM --create-pool-existing sde
  sudo ./$PROGRAM --create-pool-existing /dev/sde /dev/sdf

  # 也可直接傳入 Windows VHDX 絕對路徑
  sudo ./$PROGRAM --create-pool-existing 'D:/Wsl/disk/disk1.vhdx' 'D:/Wsl/disk/disk2.vhdx'

Pool topology:
  Single:  zpool create POOL DISK
  Stripe:  zpool create POOL DISK1 DISK2 [DISK3 ...]  (無冗餘)
  Mirror:  zpool create POOL mirror DISK1 DISK2 [mirror DISK3 DISK4 ...]

使用 --create-pool-existing 時，執行後會互動選擇拓撲及 Pool 名稱：
  Single  必須指定 1 個 TARGET；Stripe 至少 2 個 TARGET；Mirror 必須為偶數個 TARGET。
  Pool 名稱預設為 tank-destroy-test；可在提示時自行輸入其他名稱。
  此模式不詢問容量、不建立或 attach 新 VHDX，只使用指定的既有磁碟。

容量是「每顆 VHDX」容量。Windows Drive Letter 只代表 Volume 位置，
不能保證底層是不同實體磁碟或提供故障隔離。

Advanced ZFS examples（需理解各類型用途與限制；以下是 ZFS 管理示例，
不是本工具的 --create-pool-existing 參數）：
  zpool create tank raidz disk1 disk2 disk3
  zpool add tank cache disk1
  zpool add tank spare disk1
  zpool add tank log disk1
  zpool add tank special mirror disk1 disk2

安全原則：
- 不會自動 destroy / export 既有 Pool，也不會覆寫既有 VHDX。
- --create-pool-existing 只接受唯一對應且目前 ATTACHED 的磁碟，並自動轉為 by-id。
- 以 VHDX Page 83 為主要身分，並檢查即時 WWID；不以 /dev/sdX 名稱直接建池。
- 建立前會檢查 Pool 名稱、磁碟身分及磁碟／分割區簽章。
- 發現既有簽章、無法唯一辨識或身分不一致時，拒絕建立；不會自動 wipefs。
- 建立 Pool 前會顯示完整預覽，並要求輸入 Pool 名稱再次確認。
- 失敗時保留 VHDX，不自動 detach、刪除或重試 zpool create。
- 建立後將 VHDX 路徑登記到 mount list（身分由 VHDX Page 83 與裝置即時比對）。
EOF
}

SETUP_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${1-}" == "--show-lsblk-vhd" ]]; then
    shift
    target_dev="${1-}"
    declare -F section >/dev/null 2>&1 || section() { printf '\n=== %s ===\n' "$*"; }
    declare -F info >/dev/null 2>&1 || info() { printf '[INFO] %s\n' "$*"; }
    declare -F run_powershell >/dev/null 2>&1 || run_powershell() {
        local ps_command="${1:?PowerShell command is required}"
        [[ -x "$PS_EXE" ]] || { echo "ERROR: 找不到或無法執行 PowerShell：$PS_EXE" >&2; return 1; }
        ( cd /mnt/c || exit 1; "$PS_EXE" -NoLogo -NoProfile -NonInteractive -Command "\$ErrorActionPreference = 'Stop'; ${ps_command}" )
    }
    if ! declare -F ps_encode >/dev/null 2>&1; then
        ps_encode() {
            python3 -c 'import base64, sys; print(base64.b64encode(sys.stdin.read().encode("utf-16le")).decode("ascii"))'
        }
    fi
    eval "$(awk '/^show_lsblk_vhd_mapping\(\) \{/{flag=1} flag{print} /^}$/ && flag{exit}' "$SETUP_SCRIPT_DIR/lib/setup-disk-map.sh")"
    show_lsblk_vhd_mapping "$target_dev"
    exit $?
fi

source "$SETUP_SCRIPT_DIR/lib/setup-disk-map.sh"
source "$SETUP_SCRIPT_DIR/lib/setup-wsl-boot.sh"
source "$SETUP_SCRIPT_DIR/lib/setup-disk-verify.sh"
source "$SETUP_SCRIPT_DIR/lib/setup-result-boot.sh"


section "PVE VHDX & ZFS Pool 建立工具"

for cmd in zpool zfs lsblk comm awk grep sort readlink python3; do
    command -v "$cmd" >/dev/null 2>&1 || die "找不到必要工具：$cmd"
done
[[ -d /mnt/c ]] || die "/mnt/c 不存在，Windows C: 磁碟尚未掛載？"
[[ -x "$PS_EXE" ]] || die "找不到 Windows PowerShell：$PS_EXE"

# ------------------------------------------------------------
# Operation mode
# ------------------------------------------------------------
CREATE_DISK_ONLY=0
USE_EXISTING=0
EXISTING_VHDX_PATHS=()
if [[ "${1-}" == "--create-disk" ]]; then
    CREATE_DISK_ONLY=1
elif [[ "${1-}" == "--create-pool-existing" ]]; then
    USE_EXISTING=1
    shift
    EXISTING_VHDX_PATHS=("$@")
else
    echo "1. Create ZFS Pool（建立新的 VHDX）"
    echo "2. Create standalone VHDX disk(s) only（只建立磁碟）"
    read -rp "請選擇 [1-2，預設 1]: " OPERATION_CHOICE
    OPERATION_CHOICE="${OPERATION_CHOICE:-1}"
    case "$OPERATION_CHOICE" in
        1) CREATE_DISK_ONLY=0 ;;
        2) CREATE_DISK_ONLY=1 ;;
        *) die "無效的操作模式：$OPERATION_CHOICE" ;;
    esac
fi

if (( USE_EXISTING == 1 )); then
    load_existing_vhdx_targets "${EXISTING_VHDX_PATHS[@]}" || die "既有 VHDX 身分驗證失敗；尚未執行任何 ZFS 寫入。"
fi

if (( CREATE_DISK_ONLY == 0 )); then
# ------------------------------------------------------------
# 0. Pool-name checks
# ------------------------------------------------------------
if (( USE_EXISTING == 1 )); then
    EXISTING_DEFAULT_POOL="tank-destroy-test"
    read -rp "請輸入要建立的 ZFS Pool 名稱 [預設 ${EXISTING_DEFAULT_POOL}]: " INPUT_POOL_NAME
    POOL_NAME="${INPUT_POOL_NAME:-$EXISTING_DEFAULT_POOL}"
else
    _existing_pools="$(run_sudo zpool list -H -o name 2>/dev/null || true)"
    _suggested_pool=""
    if [[ -n "$_existing_pools" ]] && grep -Fxq -- "${DEFAULT_POOL}" <<< "$_existing_pools"; then
        _idx=2
        while grep -Fxq -- "${DEFAULT_POOL}${_idx}" <<< "$_existing_pools"; do
            _idx=$((_idx + 1))
        done
        _suggested_pool="${DEFAULT_POOL}${_idx}"
        echo "[i] 目前已存在 Pool '${DEFAULT_POOL}'；若需新建可改用名稱（例如 ${_suggested_pool}）。"
    fi
    read -rp "請輸入要建立的 ZFS Pool 名稱 [預設 ${DEFAULT_POOL}]: " INPUT_POOL_NAME
    POOL_NAME="${INPUT_POOL_NAME:-$DEFAULT_POOL}"
fi
[[ "$POOL_NAME" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]] || die "Pool 名稱格式不正確：$POOL_NAME"
echo "[+] 確認使用的 ZFS Pool 名稱：${POOL_NAME}"

IMPORTED_POOLS="$(run_sudo zpool list -H -o name)" || die "無法讀取目前 imported pools"
if grep -Fxq -- "$POOL_NAME" <<< "$IMPORTED_POOLS"; then
    die "Pool '${POOL_NAME}' 已經 import。本程式不會自動 export/destroy。"
fi
if ! IMPORT_OUTPUT="$(run_sudo zpool import 2>&1)"; then
    printf '%s\n' "$IMPORT_OUTPUT" >&2
    die "無法列出可 import pools；為安全起見停止建立。"
fi
if awk -v pool="$POOL_NAME" '$1 == "pool:" && $2 == pool { found=1 } END { exit !found }' <<< "$IMPORT_OUTPUT"; then
    printf '%s\n' "$IMPORT_OUTPUT"
    die "磁碟上已有可 import 的同名 pool '${POOL_NAME}'；拒絕覆蓋。"
fi

# ------------------------------------------------------------
# 1. Select pool topology
# ------------------------------------------------------------
section "POOL TOPOLOGY"
echo "1. Single  (單顆磁碟)"
echo "2. Stripe  (多顆磁碟，無冗餘)"
echo "3. Mirror  (一組或多組 Mirror)"
read -rp "請選擇建立模式 [1-3，預設 1]: " TOPOLOGY_CHOICE
TOPOLOGY_CHOICE="${TOPOLOGY_CHOICE:-1}"

DISK_COUNT=1
MIRROR_GROUP_SIZES=()
case "$TOPOLOGY_CHOICE" in
    1)
        TOPOLOGY="single"
        DISK_COUNT=1
        if (( USE_EXISTING == 1 && ${#EXISTING_VHDX_PATHS[@]} != 1 )); then
            die "Single 必須且只能指定一個既有 VHDX PATH。"
        fi
        ;;
    2)
        TOPOLOGY="stripe"
        if (( USE_EXISTING == 1 )); then
            DISK_COUNT="${#EXISTING_VHDX_PATHS[@]}"
            (( DISK_COUNT >= 2 && DISK_COUNT <= 16 )) || die "Stripe 必須指定 2–16 個既有 VHDX PATH。"
        else
            read -rp "Stripe 磁碟數量（至少 2 顆）: " DISK_COUNT
            [[ "$DISK_COUNT" =~ ^[0-9]+$ ]] || die "磁碟數量必須是整數。"
            DISK_COUNT=$((10#$DISK_COUNT))
            (( DISK_COUNT >= 2 && DISK_COUNT <= 16 )) || die "Stripe 磁碟數量必須介於 2–16。"
        fi
        ;;
    3)
        TOPOLOGY="mirror"
        if (( USE_EXISTING == 1 )); then
            DISK_COUNT="${#EXISTING_VHDX_PATHS[@]}"
            (( DISK_COUNT >= 2 && DISK_COUNT <= 16 && DISK_COUNT % 2 == 0 )) || die "Mirror 必須指定偶數個既有 VHDX PATH（2–16 個）。"
            MIRROR_GROUP_COUNT=$((DISK_COUNT / 2))
        else
            read -rp "Mirror 組數（1–8）: " MIRROR_GROUP_COUNT
            [[ "$MIRROR_GROUP_COUNT" =~ ^[0-9]+$ ]] || die "Mirror 組數必須是整數。"
            MIRROR_GROUP_COUNT=$((10#$MIRROR_GROUP_COUNT))
            (( MIRROR_GROUP_COUNT >= 1 && MIRROR_GROUP_COUNT <= 8 )) || die "Mirror 組數必須介於 1–8。"
            DISK_COUNT=$((MIRROR_GROUP_COUNT * 2))
        fi
        for ((group=1; group<=MIRROR_GROUP_COUNT; group++)); do MIRROR_GROUP_SIZES+=(2); done
        echo "[+] 每組 Mirror 固定使用兩顆 VHDX；共 ${DISK_COUNT} 顆。"
        echo "[i] 建議：每一組 Mirror 最好分散在不同實體磁碟（Windows 磁碟機代號僅供參考，實際實體磁碟分布請由您自行判斷）。"
        ;;
    *)
        die "無效的建立模式：${TOPOLOGY_CHOICE}"
        ;;
esac

echo "[+] 建立模式：${TOPOLOGY}"
echo "[+] VHDX 數量：${DISK_COUNT}"
if [[ "$TOPOLOGY" == "mirror" ]]; then
    printf '[+] Mirror 組成：'
    printf '%s 顆 ' "${MIRROR_GROUP_SIZES[@]}"
    echo
fi

else
    section "STANDALONE VHDX DISKS"
    TOPOLOGY="standalone"
    read -rp "要建立幾顆 standalone VHDX（1–16）: " DISK_COUNT
    [[ "$DISK_COUNT" =~ ^[0-9]+$ ]] || die "磁碟數量必須是整數。"
    DISK_COUNT=$((10#$DISK_COUNT))
    (( DISK_COUNT >= 1 && DISK_COUNT <= 16 )) || die "Standalone VHDX 數量必須介於 1–16。"
    POOL_NAME="(no pool)"
fi

if (( USE_EXISTING == 0 )); then
# ------------------------------------------------------------
# 2. Per-VHDX capacity (new VHDX mode only)
# ------------------------------------------------------------
section "VHDX CAPACITY"
read -rp "請輸入每一顆 VHDX 的容量 (例如 100 或 100G) [預設 100G]: " RAW_SIZE
RAW_SIZE="${RAW_SIZE:-100G}"
if [[ "$RAW_SIZE" =~ ^([0-9]+)([Gg])?$ ]]; then
    SIZE_GB="${BASH_REMATCH[1]}"
    SIZE_GB=$((10#$SIZE_GB))
    DISK_SIZE="${SIZE_GB}G"
else
    die "容量格式不正確。請使用整數 GB，例如 100、500 或 500G。"
fi
(( SIZE_GB >= 1 && SIZE_GB <= 1000 )) || die "輸入容量 ${DISK_SIZE} 超出範圍（1G–1000G）。"
echo "[+] 每顆 VHDX 容量：${DISK_SIZE}"
echo "[+] VHDX 總數：${DISK_COUNT}"
echo "[+] VHDX 虛擬總容量：約 $((10#$SIZE_GB * DISK_COUNT))G（Mirror 可用容量會依拓撲降低）"
if [[ "$TOPOLOGY" == "stripe" ]]; then
    echo "[!] 注意：Stripe 沒有冗餘，任一成員磁碟故障都可能令整個 pool 無法使用。"
elif [[ "$TOPOLOGY" == "mirror" ]]; then
    echo "[+] 每組 Mirror 的成員容量相同；不同 Mirror 組目前使用相同的單顆容量設定。"
fi

echo
echo "===== 建立前確認 ====="
if (( CREATE_DISK_ONLY == 0 )); then echo "Pool：${POOL_NAME}"; fi
echo "Operation：${TOPOLOGY}"
echo "每顆 VHDX：${DISK_SIZE}"
echo "VHDX 數量：${DISK_COUNT}"
read -rp "確認建立以上配置？輸入 yes 繼續: " CREATE_CONFIRM
[[ "$CREATE_CONFIRM" == "yes" ]] || die "使用者取消。尚未建立或 attach 任何 VHDX。"

# ------------------------------------------------------------
# 3. Detect writable Windows volumes; choose a location per VHDX
# ------------------------------------------------------------
section "WINDOWS VHDX LOCATION"
DRIVE_PS="$(cat <<'PS'
$letters = @(Get-CimInstance Win32_LogicalDisk | Where-Object { $_.DriveType -eq 3 } | ForEach-Object {
    $root = $_.DeviceID + [char]92
    $targetDir = Join-Path $root 'Wsl\disk'
    try {
        if (-not (Test-Path -LiteralPath $targetDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
        }
        $test = Join-Path $targetDir ('.wsl-vhdx-write-test-' + [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($test, 'test')
        Remove-Item -LiteralPath $test -Force
        $_.DeviceID.Substring(0,1)
    } catch {}
})
$ordered = @(@('D','C') | Where-Object { $_ -in $letters }) + @($letters | Where-Object { $_ -notin @('D','C') } | Sort-Object)
$ordered | Select-Object -Unique
PS
)"
mapfile -t AVAILABLE_DRIVES < <(run_powershell "$DRIVE_PS" | tr -d '\r\000') || die "無法偵測 Windows 可寫入的磁碟區"
((${#AVAILABLE_DRIVES[@]} > 0)) || die "找不到可用且可寫入的 Windows 磁碟區。"
printf '[+] 可用 Windows 磁碟區（預設順序）：%s\n' "${AVAILABLE_DRIVES[*]}"
# Use indexed arrays instead of associative arrays under Bash set -u.
DRIVE_USE_COUNT=()
for ((i=0; i<${#AVAILABLE_DRIVES[@]}; i++)); do
    DRIVE_USE_COUNT[i]=0
done

# ------------------------------------------------------------
# 4. Create and attach VHDXs one at a time
# ------------------------------------------------------------
# Every attach is bracketed by its own lsblk snapshot. The script
# proceeds only when exactly one new whole disk appears.
section "CREATE AND ATTACH VHDX DISKS"
FINAL_WIN_PATHS=()
FINAL_TARGETS=()
COUNTER=0

# Snapshot all currently attached whole disks by stable identity.
# Page83 is primary; WWID is used as a fallback and cross-check.


for ((disk_index=1; disk_index<=DISK_COUNT; disk_index++)); do
    section "VHDX ${disk_index}/${DISK_COUNT}"

    default_index=0
    best_count=999999
    for ((drive_index=0; drive_index<${#AVAILABLE_DRIVES[@]}; drive_index++)); do
        count="${DRIVE_USE_COUNT[drive_index]}"
        if (( count < best_count )); then
            best_count="$count"
            default_index="$drive_index"
        fi
    done
    default_drive="${AVAILABLE_DRIVES[default_index]}"

    echo "可選磁碟區：${AVAILABLE_DRIVES[*]}"
    read -rp "第 ${disk_index} 顆 VHDX 放在哪個 Drive Letter [${default_drive}]: " chosen_drive
    chosen_drive="${chosen_drive:-$default_drive}"
    chosen_drive="${chosen_drive^^}"
    [[ " ${AVAILABLE_DRIVES[*]} " == *" ${chosen_drive} "* ]] || die "不可用或不可寫入的 Drive Letter：${chosen_drive}"

    chosen_index=-1
    for ((drive_index=0; drive_index<${#AVAILABLE_DRIVES[@]}; drive_index++)); do
        if [[ "${AVAILABLE_DRIVES[drive_index]}" == "$chosen_drive" ]]; then
            chosen_index="$drive_index"
            break
        fi
    done
    (( chosen_index >= 0 )) || die "找不到磁碟區索引：${chosen_drive}"
    DRIVE_USE_COUNT[chosen_index]=$((DRIVE_USE_COUNT[chosen_index] + 1))
    WIN_DISK_DIR="${chosen_drive}:\\Wsl\\disk"
    run_powershell "if (-not (Test-Path -LiteralPath '${WIN_DISK_DIR}' -PathType Container)) { New-Item -ItemType Directory -Force -Path '${WIN_DISK_DIR}' | Out-Null }" || die "無法建立 Windows 儲存目錄：${WIN_DISK_DIR}"

    while true; do
        if (( COUNTER == 0 )); then
            VHD_NAME="${BASE_NAME}.vhdx"
        else
            VHD_NAME="${BASE_NAME}-${COUNTER}.vhdx"
        fi
        CANDIDATE_WIN_PATH="${WIN_DISK_DIR}\\${VHD_NAME}"
        PATH_STATE="$(run_powershell "if (Test-Path -LiteralPath '${CANDIDATE_WIN_PATH}') { 'EXISTS' } else { 'MISSING' }" | tr -d '\r\000')" || die "無法確認 VHDX 是否已存在：${CANDIDATE_WIN_PATH}"
        if [[ "$PATH_STATE" == "MISSING" ]]; then break; fi
        [[ "$PATH_STATE" == "EXISTS" ]] || die "PowerShell 回傳非預期的檔案檢查結果：${PATH_STATE}"
        COUNTER=$((COUNTER + 1))
    done
    COUNTER=$((COUNTER + 1))

    TMP_NAME="${BASE_NAME}-tmp-${BASHPID}-${disk_index}.vhdx"
    FINAL_WIN_PATH="$CANDIDATE_WIN_PATH"
    TMP_WIN_PATH="${WIN_DISK_DIR}\\${TMP_NAME}"
    DRIVE_LETTER="${WIN_DISK_DIR:0:1}"
    DRIVE_LETTER="${DRIVE_LETTER,,}"
    SUB_PATH="${WIN_DISK_DIR:3}"
    SUB_PATH="${SUB_PATH//\\//}"
    FINAL_WSL_PATH="/mnt/${DRIVE_LETTER}/${SUB_PATH}/${VHD_NAME}"
    TMP_WSL_PATH="/mnt/${DRIVE_LETTER}/${SUB_PATH}/${TMP_NAME}"

    TMP_PATH_STATE="$(run_powershell "if (Test-Path -LiteralPath '${TMP_WIN_PATH}') { 'EXISTS' } else { 'MISSING' }" | tr -d '\r\000')" || die "無法確認暫存 VHDX 是否已存在：${TMP_WIN_PATH}"
    [[ "$TMP_PATH_STATE" == "MISSING" ]] || die "暫存 VHDX 已存在或檢查結果異常（${TMP_PATH_STATE}），拒絕覆寫。"

    echo "[*] 建立暫存 VHDX：${TMP_WSL_PATH} (${DISK_SIZE})"
    ensure_qemu_img || die "缺少 qemu-img 且無法自動安裝 qemu-utils"
    qemu-img create -f vhdx "$TMP_WSL_PATH" "$DISK_SIZE" || die "qemu-img 建立失敗；目前已建立的 VHDX：${FINAL_WIN_PATHS[*]:-無}"
    [[ -s "$TMP_WSL_PATH" ]] || die "qemu-img 沒有產生有效的暫存 VHDX：$TMP_WSL_PATH"

    echo "[*] 複製至最終路徑：${FINAL_WIN_PATH}"
    run_powershell "Copy-Item -LiteralPath '${TMP_WIN_PATH}' -Destination '${FINAL_WIN_PATH}'" || die "Windows Copy-Item 失敗；暫存 VHDX 保留：${TMP_WIN_PATH}"
    run_powershell "if (-not (Test-Path -LiteralPath '${FINAL_WIN_PATH}' -PathType Leaf)) { throw 'Final VHDX was not created' }" || die "找不到複製後的 VHDX：${FINAL_WIN_PATH}"
    run_powershell "& fsutil.exe sparse setflag '${FINAL_WIN_PATH}'; if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }" || die "fsutil sparse setflag 失敗：${FINAL_WIN_PATH}"
    run_powershell "Remove-Item -LiteralPath '${TMP_WIN_PATH}' -Force" || die "無法移除暫存 VHDX：${TMP_WIN_PATH}"

    snapshot_live_disk_identities || die "無法建立 attach 前的磁碟身分基準。"
    echo "[*] Attach VHDX：${FINAL_WIN_PATH}"
    run_powershell "& wsl.exe -d '${WSL_DISTRO}' --mount --vhd '${FINAL_WIN_PATH}' --bare; if (\$LASTEXITCODE -ne 0) { exit \$LASTEXITCODE }" || {
        echo "[PARTIAL] wsl --mount 失敗。VHDX 保留：${FINAL_WIN_PATH}" >&2
        echo "[PARTIAL] 先前已 attach 的磁碟：${FINAL_TARGETS[*]:-無}" >&2
        exit 2
    }

    identify_new_disk || {
        echo "[PARTIAL] 本次 VHDX 已建立/可能已 attach：${FINAL_WIN_PATH}" >&2
        echo "[PARTIAL] 不會自動 detach 或刪除任何 VHDX。" >&2
        exit 2
    }
    map_record_disk "$FINAL_WIN_PATH" "$TARGET_DEV_PATH" || {
        echo "[PARTIAL] VHDX 已 attach，但 WWID 對照表寫入失敗；請勿重複建立。" >&2
        cleanup_created_vhdx_on_failure
        exit 2
    }
    FINAL_WIN_PATHS+=("$FINAL_WIN_PATH")
    FINAL_TARGETS+=("$FINAL_TARGET")
    echo "[PASS] VHDX ${disk_index}/${DISK_COUNT} 建立、attach 與裝置辨識完成。"
done
else
    section "EXISTING VHDX TARGETS"
    echo "[PASS] 使用既有 VHDX；本模式不會建立、複製或 attach 新 VHDX。"
    echo "[+] VHDX 數量：${#FINAL_WIN_PATHS[@]}"
    for ((i=0; i<${#FINAL_WIN_PATHS[@]}; i++)); do
        printf '    %s -> %s\n' "${FINAL_WIN_PATHS[i]}" "${FINAL_TARGETS[i]}"
    done
fi

if (( CREATE_DISK_ONLY == 0 )); then
# ------------------------------------------------------------

# ------------------------------------------------------------
# Final safety check before zpool create.
# Re-resolve every target from the identity map, then inspect
# the whole disk and its partitions without modifying them.
# ------------------------------------------------------------
# Safety-check paths; override only for isolated tests.
BLOCK_SYSFS_ROOT="${BLOCK_SYSFS_ROOT:-/sys/class/block}"
PROC_SWAPS_FILE="${PROC_SWAPS_FILE:-/proc/swaps}"


# 5. Build zpool create arguments from selected topology
# ------------------------------------------------------------
section "CREATE ZFS POOL"
ZPOOL_OPTS=(-o ashift=12 -o autotrim=on -O compression=lz4 -O xattr=sa -O atime=off)
CREATE_ARGS=("$POOL_NAME")
case "$TOPOLOGY" in
    single)
        CREATE_ARGS+=("${FINAL_TARGETS[0]}")
        ;;
    stripe)
        CREATE_ARGS+=("${FINAL_TARGETS[@]-}")
        ;;
    mirror)
        target_index=0
        for members in "${MIRROR_GROUP_SIZES[@]}"; do
            CREATE_ARGS+=(mirror)
            for ((member=0; member<members; member++)); do
                CREATE_ARGS+=("${FINAL_TARGETS[target_index]}")
                target_index=$((target_index + 1))
            done
        done
        ;;
esac

verify_pool_targets || die "建立 Pool 前的磁碟安全檢查失敗。"

echo "[*] Pool：${POOL_NAME}"
echo "[*] Topology：${TOPOLOGY}"
echo "[*] zpool create command arguments："
printf '    %q' zpool create "${ZPOOL_OPTS[@]}" "${CREATE_ARGS[@]}"
echo
printf '[*] VHDX paths:\n'
printf '    %s\n' "${FINAL_WIN_PATHS[@]-}"

if (( USE_EXISTING == 1 )); then
    echo
    echo "[WARNING] 下一步會在上述既有 VHDX 上寫入新的 ZFS labels 並建立 Pool。"
    echo "[WARNING] 此操作不是唯讀；不會執行 wipefs，也不會自動清除任何既有簽章。"
    read -rp "最後確認：輸入 Pool 名稱 '${POOL_NAME}' 才會執行 zpool create: " FINAL_CONFIRM
    [[ "$FINAL_CONFIRM" == "$POOL_NAME" ]] || die "最後確認不符；已取消，尚未執行 zpool create。"
fi

run_sudo zpool create "${ZPOOL_OPTS[@]}" "${CREATE_ARGS[@]}" || {
    echo "[PARTIAL] zpool create 失敗。所有已建立的 VHDX 均予以保留：" >&2
    printf '          %s\n' "${FINAL_WIN_PATHS[@]-}" >&2
    cleanup_created_vhdx_on_failure
    exit 2
}
echo "=================================================="
echo "[+] ZFS Pool 建立成功：${POOL_NAME}"
echo "=================================================="
run_sudo zpool status "$POOL_NAME"

else
    section "STANDALONE VHDX RESULT"
    echo "[PASS] 已建立並 attach ${#FINAL_WIN_PATHS[@]} 顆 standalone VHDX；未執行 zpool create。"
fi

run_setup_boot_and_result
_SETUP_CLEANUP_DONE=1
