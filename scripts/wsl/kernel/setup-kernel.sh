#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
DEFAULT_BUILD_BASE="${WSL_KERNEL_BUILD_BASE:-$HOME/build-kernel}"

SRC_DIR=""
RUNTIME_DIR_ARG="${WSL_RUNTIME_DIR:-}"
ALL_DISTROS=0
SKIP_WSLCONFIG=0
FORCE=0
STATUS_ONLY=0
DRY_RUN=0
TARGET_DISTROS=()

usage() {
    cat <<'USAGE'
Usage: setup-kernel.sh [options]

Options:
  --from DIR         編譯產物目錄（需含 bzImage-*，可選含 module-*.tgz）
                     預設：自動找 $WSL_KERNEL_BUILD_BASE（預設 ~/build-kernel）或腳本目錄下最新 linux-msft-wsl-*
  --runtime-dir DIR  覆寫 Windows 端存放目錄（接受 D:\... 或 /mnt/d/...）
                     預設：D:\Wsl\kernel -> C:\Wsl\kernel（與 Update-PveZfsWslKernel.ps1 一致）
  --distro NAME      額外或指定安裝模組的 WSL2 distro（可重複指定）
  --all-distros      安裝模組到所有一般 WSL2 distro（排除 docker-desktop*）
  --skip-wslconfig   只複製檔案 / 安裝模組，不修改 .wslconfig
  --force            強制重新複製檔案並重新解壓模組
  --status           唯讀檢視目前 kernel、.wslconfig、runtime 目錄與 WSL2 distro 狀態
  --dry-run          只顯示預計動作，不修改檔案與 .wslconfig
  -h, --help         顯示本說明
USAGE
}

while (($# > 0)); do
    case "$1" in
        --from)           SRC_DIR="${2:?--from requires a directory}"; shift 2 ;;
        --runtime-dir)    RUNTIME_DIR_ARG="${2:?--runtime-dir requires a directory}"; shift 2 ;;
        --distro)         TARGET_DISTROS+=("${2:?--distro requires a name}"); shift 2 ;;
        --all-distros)    ALL_DISTROS=1; shift ;;
        --skip-wslconfig) SKIP_WSLCONFIG=1; shift ;;
        --force)          FORCE=1; shift ;;
        --status)         STATUS_ONLY=1; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        *)                echo "[ERROR] 未知參數: $1" >&2; usage >&2; exit 2 ;;
    esac
done

find_win_exe() {
    local name="$1"; shift
    local p
    for p in "$@"; do
        [[ -x "$p" ]] && { printf '%s\n' "$p"; return 0; }
    done
    command -v "$name" 2>/dev/null || true
}

PS_EXE="$(find_win_exe powershell.exe \
    /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe \
    /mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe)"
WSL_EXE="$(find_win_exe wsl.exe \
    /mnt/c/Windows/System32/wsl.exe \
    /mnt/c/WINDOWS/System32/wsl.exe)"

[[ -n "$PS_EXE" ]] || { echo "[ERROR] 找不到 powershell.exe（請確認 WSL interop 已開啟）" >&2; exit 1; }
command -v wslpath >/dev/null 2>&1 || { echo "[ERROR] 找不到 wslpath 指令" >&2; exit 1; }

ps_b64() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import base64,sys; sys.stdout.write(base64.b64encode(sys.stdin.read().encode("utf-16le")).decode("ascii"))'
    else
        iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n'
    fi
}

run_ps() {
    local enc
    enc="$(printf '%s' "$1" | ps_b64)"
    (cd /mnt/c 2>/dev/null || true; "$PS_EXE" -NoLogo -NoProfile -NonInteractive -EncodedCommand "$enc") </dev/null
}

to_win_path() {
    local p="$1"
    if [[ "$p" =~ ^[A-Za-z]:[/\\] ]]; then
        printf '%s\n' "${p//\//\\}"
        return 0
    fi
    local cur="$p" suffix=""
    while [[ ! -e "$cur" && "$cur" != "/" && "$cur" != "." ]]; do
        suffix="/$(basename -- "$cur")${suffix}"
        cur="$(dirname -- "$cur")"
    done
    local base_win
    base_win="$(wslpath -w "$cur")"
    printf '%s%s\n' "${base_win%\\}" "${suffix//\//\\}"
}

query_win_env() {
    local ps_out line
    ps_out="$(run_ps '
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$wslCfg = Join-Path ([Environment]::GetFolderPath("UserProfile")) ".wslconfig"
$hasDDrive = Test-Path -LiteralPath "D:\"
$curKernel = ""
if (Test-Path -LiteralPath $wslCfg) {
    $raw = [System.IO.File]::ReadAllText($wslCfg, [System.Text.Encoding]::UTF8)
    $sec = ""
    foreach ($ln in ($raw -split "\r?\n")) {
        if ($ln -match "^\s*\[([^\]]+)\]\s*$") {
            $sec = $Matches[1].Trim().ToLowerInvariant()
        } elseif ($sec -eq "wsl2" -and $ln -match "^\s*kernel\s*=\s*(.*)$") {
            $curKernel = $Matches[1].Trim()
            break
        }
    }
}
Write-Output ("WSLCONFIG=" + $wslCfg)
Write-Output ("HAS_D_DRIVE=" + $hasDDrive)
Write-Output ("CURRENT_KERNEL=" + $curKernel)
' | tr -d '\r')"

    WSLCONFIG_WIN="" HAS_D_DRIVE="" CURRENT_KERNEL=""
    while IFS= read -r line; do
        case "$line" in
            WSLCONFIG=*)      WSLCONFIG_WIN="${line#WSLCONFIG=}" ;;
            HAS_D_DRIVE=*)    HAS_D_DRIVE="${line#HAS_D_DRIVE=}" ;;
            CURRENT_KERNEL=*) CURRENT_KERNEL="${line#CURRENT_KERNEL=}" ;;
        esac
    done <<< "$ps_out"
}

list_wsl2_distros() {
    run_ps '
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$env:WSL_UTF8 = "1"
$lines = & wsl.exe --list --verbose 2>$null
foreach ($ln in $lines) {
    $clean = ($ln -replace "`0", "").Trim()
    if ($clean -match "^\*?\s*(.+?)\s+\S+\s+([12])\s*$") {
        $name = $Matches[1].Trim()
        $ver  = $Matches[2].Trim()
        if ($ver -eq "2" -and $name -notmatch "^docker-desktop") {
            Write-Output $name
        }
    }
}
' | tr -d '\r' | sed '/^$/d'
}

resolve_runtime_dir() {
    if [[ -n "$RUNTIME_DIR_ARG" ]]; then
        WIN_RUNTIME_DIR="$(to_win_path "$RUNTIME_DIR_ARG")"
    elif [[ "$HAS_D_DRIVE" == "True" ]]; then
        WIN_RUNTIME_DIR='D:\Wsl\kernel'
    else
        WIN_RUNTIME_DIR='C:\Wsl\kernel'
    fi
    WIN_RUNTIME_DIR="${WIN_RUNTIME_DIR%\\}"
    WSL_RUNTIME_DIR="$(wslpath -u "$WIN_RUNTIME_DIR")"
}

pick_source_dir() {
    if [[ -n "$SRC_DIR" ]]; then
        [[ -d "$SRC_DIR" ]] || { echo "[ERROR] 找不到來源目錄: $SRC_DIR" >&2; exit 1; }
        SRC_DIR="$(cd -- "$SRC_DIR" && pwd -P)"
        return 0
    fi
    local candidate=""
    if [[ -d "$DEFAULT_BUILD_BASE" ]]; then
        candidate="$(find "$DEFAULT_BUILD_BASE" -maxdepth 1 -mindepth 1 -type d -name 'linux-msft-wsl-*' | sort -V | tail -n 1 || true)"
    fi
    if [[ -z "$candidate" ]]; then
        candidate="$(find "$SCRIPT_DIR" -maxdepth 1 -mindepth 1 -type d -name 'linux-msft-wsl-*' | sort -V | tail -n 1 || true)"
    fi
    SRC_DIR="$candidate"
}

copy_with_verify() {
    local src="$1" dst="$2" label="$3"
    if [[ -f "$dst" && "$FORCE" -eq 0 ]] && cmp -s -- "$src" "$dst"; then
        echo "[SKIP] $label 已存在且內容一致: $dst"
        return 0
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] 複製 $label: $src -> $dst"
        return 10
    fi
    local tmp="${dst}.tmp.$$"
    cp -f -- "$src" "$tmp"
    if ! cmp -s -- "$src" "$tmp"; then
        rm -f -- "$tmp"
        echo "[ERROR] 複製後內容校驗失敗: $label ($dst)" >&2
        exit 1
    fi
    mv -f -- "$tmp" "$dst"
    echo "[OK] 已複製 $label -> $dst"
    return 10
}

update_wslconfig() {
    local target_win_kernel="$1"
    local target_esc
    target_esc="$(printf '%s' "$target_win_kernel" | sed 's/\\/\\\\/g')"

    echo "[*] 目前 .wslconfig kernel=: ${CURRENT_KERNEL:-"(未設定)"}"
    echo "[*] 目標 .wslconfig kernel=: $target_esc"

    if [[ "$CURRENT_KERNEL" == "$target_esc" && "$FORCE" -eq 0 ]]; then
        echo "[SKIP] .wslconfig 已指向目標核心，無需修改。"
        return 0
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] 將更新 $WSLCONFIG_WIN 的 [wsl2] kernel=$target_esc（備份至 .wslconfig.bak）"
        return 10
    fi

    local ps_esc="${target_esc//\'/\'\'}"
    local result
    result="$(run_ps "
\$ErrorActionPreference = 'Stop'
\$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
\$wslCfg = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.wslconfig'
\$targetEsc = '$ps_esc'
\$utf8NoBom = New-Object System.Text.UTF8Encoding(\$false)
\$newLine = \"kernel=\$targetEsc\"
\$existed = Test-Path -LiteralPath \$wslCfg
\$raw = if (\$existed) { [System.IO.File]::ReadAllText(\$wslCfg, [System.Text.Encoding]::UTF8) } else { '' }
\$lines = @()
if (-not [string]::IsNullOrEmpty(\$raw)) {
    \$lines = (\$raw -replace \"(\\r?\\n)+\$\", '') -split \"\\r?\\n\"
}
\$out = New-Object System.Collections.Generic.List[string]
\$sec = ''
\$foundWsl2 = \$false
\$updatedKey = \$false
\$changed = \$false
foreach (\$ln in \$lines) {
    if (\$ln -match '^\\s*\\[([^\\]]+)\\]\\s*\$') {
        if (\$sec -eq 'wsl2' -and -not \$updatedKey) {
            \$out.Add(\$newLine); \$updatedKey = \$true; \$changed = \$true
        }
        \$sec = \$Matches[1].Trim().ToLowerInvariant()
        if (\$sec -eq 'wsl2') { \$foundWsl2 = \$true }
        \$out.Add(\$ln)
        continue
    }
    if (\$sec -eq 'wsl2' -and \$ln -match '^(?<ind>\\s*)kernel\\s*=\\s*(?<val>.*)\$') {
        if (-not \$updatedKey) {
            if (\$Matches['val'].Trim() -eq \$targetEsc) {
                \$out.Add(\$ln)
            } else {
                \$out.Add(\"\$(\$Matches['ind'])# [overridden by setup-kernel] \$(\$ln.Trim())\")
                \$out.Add(\"\$(\$Matches['ind'])\$newLine\")
                \$changed = \$true
            }
            \$updatedKey = \$true
        } else {
            \$out.Add(\"\$(\$Matches['ind'])# [duplicate disabled by setup-kernel] \$(\$ln.Trim())\")
            \$changed = \$true
        }
        continue
    }
    \$out.Add(\$ln)
}
if (\$foundWsl2 -and -not \$updatedKey) {
    \$out.Add(\$newLine); \$changed = \$true
} elseif (-not \$foundWsl2) {
    if (\$out.Count -gt 0 -and \$out[\$out.Count - 1] -ne '') { \$out.Add('') }
    \$out.Add('[wsl2]'); \$out.Add(\$newLine); \$changed = \$true
}
if (-not \$changed) {
    Write-Output 'UNCHANGED'
} else {
    if (\$existed) { Copy-Item -LiteralPath \$wslCfg -Destination \"\$wslCfg.bak\" -Force }
    [System.IO.File]::WriteAllText(\$wslCfg, ((\$out -join \"\`n\") + \"\`n\"), \$utf8NoBom)
    Write-Output 'UPDATED'
}
" | tr -d '\r' | tail -n 1)"

    if [[ "$result" == "UPDATED" ]]; then
        echo "[OK] 已更新 $WSLCONFIG_WIN（UTF-8 無 BOM + LF；原檔備份為 .wslconfig.bak）"
        return 10
    fi
    echo "[SKIP] .wslconfig 無變化。"
    return 0
}

install_modules_to_distro() {
    local dname="$1" mod_file="$2" real_ver="$3"
    local cur_distro="${WSL_DISTRO_NAME:-}"
    local is_local=0
    [[ -z "$dname" || ( -n "$cur_distro" && "$dname" == "$cur_distro" ) ]] && is_local=1

    if (( is_local == 1 )); then
        if [[ "$FORCE" -eq 0 && -f "/lib/modules/${real_ver}/modules.dep" ]]; then
            echo "[SKIP] [${cur_distro:-local}] /lib/modules/${real_ver}/modules.dep 已存在"
            return 0
        fi
        if [[ "$DRY_RUN" -eq 1 ]]; then
            echo "[DRY-RUN] [${cur_distro:-local}] 解壓 $mod_file 至 /lib/modules 並執行 depmod -a $real_ver"
            return 10
        fi
        echo "[*] [${cur_distro:-local}] 安裝模組 $real_ver ..."
        sudo mkdir -p /lib/modules
        sudo tar --no-same-owner -xzf "$mod_file" -C /lib/modules
        sudo env PATH="/usr/local/sbin:/usr/sbin:/sbin:$PATH" depmod -a "$real_ver"
        echo "[OK] [${cur_distro:-local}] 模組 $real_ver 安裝完成"
        return 10
    fi

    [[ -n "$WSL_EXE" ]] || { echo "[WARN] 找不到 wsl.exe，略過遠端 distro: $dname" >&2; return 0; }
    if [[ "$FORCE" -eq 0 ]]; then
        if (cd /mnt/c 2>/dev/null || true; "$WSL_EXE" -d "$dname" -u root test -f "/lib/modules/${real_ver}/modules.dep") </dev/null 2>/dev/null; then
            echo "[SKIP] [$dname] /lib/modules/${real_ver}/modules.dep 已存在"
            return 0
        fi
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[DRY-RUN] [$dname] 透過 stdin 解壓 $mod_file 並執行 depmod -a $real_ver"
        return 10
    fi
    echo "[*] [$dname] 透過 stdin 安裝模組 $real_ver ..."
    local rc=0
    (cd /mnt/c 2>/dev/null || true; "$WSL_EXE" -d "$dname" -u root sh -c '
export PATH="/usr/local/sbin:/usr/sbin:/sbin:$PATH"
mkdir -p /lib/modules
tar --no-same-owner -xzf - -C /lib/modules || exit 1
if command -v depmod >/dev/null 2>&1; then
    depmod -a "$1" || exit 1
else
    echo "[WARN] depmod not found (install kmod); modules extracted only." >&2
    exit 3
fi
' _ "$real_ver") < "$mod_file" || rc=$?
    if (( rc == 0 )); then
        echo "[OK] [$dname] 模組 $real_ver 安裝完成"
        return 10
    elif (( rc == 3 )); then
        echo "[WARN] [$dname] 模組已解壓但缺少 depmod（請在該 distro 安裝 kmod）" >&2
        return 10
    else
        echo "[ERROR] [$dname] 模組安裝失敗 (rc=$rc)" >&2
        return 1
    fi
}

query_win_env
resolve_runtime_dir
pick_source_dir

if [[ "$STATUS_ONLY" -eq 1 ]]; then
    echo "=== WSL Kernel Status ==="
    echo "Running kernel : $(uname -r)"
    echo "Current distro : ${WSL_DISTRO_NAME:-unknown}"
    echo ".wslconfig     : $WSLCONFIG_WIN"
    echo "kernel=        : ${CURRENT_KERNEL:-"(未設定)"}"
    echo "Runtime dir    : $WIN_RUNTIME_DIR  ($WSL_RUNTIME_DIR)"
    echo "Default source : ${SRC_DIR:-"(未找到 linux-msft-wsl-*)"}"
    if [[ -d "$WSL_RUNTIME_DIR" ]]; then
        echo "--- Runtime dir contents ---"
        ls -lh "$WSL_RUNTIME_DIR"
    fi
    echo "--- WSL2 distros ---"
    list_wsl2_distros | while IFS= read -r d; do
        echo "  - $d"
    done
    exit 0
fi

[[ -n "$SRC_DIR" && -d "$SRC_DIR" ]] || {
    echo "[ERROR] 找不到編譯產物目錄（請用 --from DIR 指定，或確認 $DEFAULT_BUILD_BASE）" >&2
    exit 1
}

shopt -s nullglob
bz_files=("$SRC_DIR"/bzImage-*)
mod_files=("$SRC_DIR"/module-*.tgz)
shopt -u nullglob

(( ${#bz_files[@]} == 1 )) || {
    echo "[ERROR] 來源目錄需剛好有 1 個 bzImage-*，目前找到 ${#bz_files[@]} 個: $SRC_DIR" >&2
    exit 1
}
(( ${#mod_files[@]} <= 1 )) || {
    echo "[ERROR] 來源目錄找到多個 module-*.tgz（${#mod_files[@]} 個），請先清理: $SRC_DIR" >&2
    exit 1
}

BZIMAGE_SRC="${bz_files[0]}"
BZIMAGE_NAME="$(basename -- "$BZIMAGE_SRC")"
HAS_MOD=0
MOD_SRC="" MOD_NAME="" REAL_VER=""
if (( ${#mod_files[@]} == 1 )); then
    HAS_MOD=1
    MOD_SRC="${mod_files[0]}"
    MOD_NAME="$(basename -- "$MOD_SRC")"
    REAL_VER="${MOD_NAME#module-}"
    REAL_VER="${REAL_VER%.tgz}"
    [[ "$REAL_VER" =~ ^[0-9A-Za-z._+-]+$ ]] || {
        echo "[ERROR] 不合法的 module 版本名稱: $REAL_VER" >&2
        exit 1
    }
    gzip -t "$MOD_SRC" || { echo "[ERROR] module 壓縮檔損毀: $MOD_SRC" >&2; exit 1; }
fi

echo "=== Plan ==="
echo "Source dir  : $SRC_DIR"
echo "Runtime dir : $WIN_RUNTIME_DIR ($WSL_RUNTIME_DIR)"
echo "bzImage     : $BZIMAGE_NAME"
echo "Modules     : ${MOD_NAME:-"(無)"}"

if [[ "$DRY_RUN" -eq 0 ]]; then
    mkdir -p -- "$WSL_RUNTIME_DIR"
fi

NEED_RESTART=0
rc=0; copy_with_verify "$BZIMAGE_SRC" "${WSL_RUNTIME_DIR}/${BZIMAGE_NAME}" "bzImage" || rc=$?
(( rc == 10 )) && NEED_RESTART=1

if (( HAS_MOD == 1 )); then
    rc=0; copy_with_verify "$MOD_SRC" "${WSL_RUNTIME_DIR}/${MOD_NAME}" "modules" || rc=$?
    (( rc == 10 )) && NEED_RESTART=1
fi
if [[ -f "${SRC_DIR}/SHA256SUMS.txt" ]]; then
    copy_with_verify "${SRC_DIR}/SHA256SUMS.txt" "${WSL_RUNTIME_DIR}/SHA256SUMS.txt" "SHA256SUMS.txt" || true
fi

if (( SKIP_WSLCONFIG == 0 )); then
    rc=0; update_wslconfig "${WIN_RUNTIME_DIR}\\${BZIMAGE_NAME}" || rc=$?
    (( rc == 10 )) && NEED_RESTART=1
fi

if (( HAS_MOD == 1 )); then
    declare -a distros=()
    if (( ALL_DISTROS == 1 )); then
        while IFS= read -r d; do
            distros+=("$d")
        done < <(list_wsl2_distros)
    elif (( ${#TARGET_DISTROS[@]} > 0 )); then
        distros=("${TARGET_DISTROS[@]}")
    else
        distros=("${WSL_DISTRO_NAME:-}")
    fi

    for d in "${distros[@]}"; do
        rc=0; install_modules_to_distro "$d" "$MOD_SRC" "$REAL_VER" || rc=$?
        (( rc == 10 )) && NEED_RESTART=1
        (( rc == 1 )) && exit 1
    done
fi

if (( NEED_RESTART == 1 && DRY_RUN == 0 )); then
    echo ""
    echo "[!] 已變更核心、.wslconfig 或模組。請在 Windows PowerShell 執行："
    echo "    wsl --shutdown"
    echo "    重開 WSL 後驗證：uname -r && sudo modprobe zfs && zfs --version"
fi
