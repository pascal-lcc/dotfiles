#!/usr/bin/env bash
set -Eeuo pipefail

# Idempotently expose registered Windows VHDX files to this WSL distro.
# The identity map (Page83 + WWID) is authoritative; mount-list entries alone
# are never treated as proof that a disk is attached.

PROGRAM="${0##*/}"
WSL_DISTRO="${WSL_VHDX_DISTRO:-${WSL_DISTRO_NAME:-pve}}"
MOUNT_LIST="${WSL_VHDX_MOUNT_LIST:-/etc/wsl-vhd-mounts.list}"
IDENTITY_LIB="${WSL_VHDX_IDENTITY_LIB:-/usr/local/lib/wsl-vhdx-identity.sh}"
PS_EXE="${WSL_VHDX_POWERSHELL_EXE:-/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe}"
POLL_SECONDS="${WSL_VHDX_POLL_SECONDS:-30}"
POLL_INTERVAL="${WSL_VHDX_POLL_INTERVAL:-1}"

[[ "$WSL_DISTRO" =~ ^[A-Za-z0-9._-]+$ ]] || {
    printf '[%s] ERROR: 不合法的 WSL distro 名稱。\n' "$PROGRAM" >&2
    exit 2
}
[[ "$POLL_SECONDS" =~ ^[0-9]+$ && "$POLL_INTERVAL" =~ ^[1-9][0-9]*$ ]] || {
    printf '[%s] ERROR: Poll 秒數必須是非負整數，間隔必須是正整數。\n' "$PROGRAM" >&2
    exit 2
}

log() { printf '[%s] %s\n' "$PROGRAM" "$*" >&2; }
error() { log "ERROR: $*"; }

if [[ ! -r "$IDENTITY_LIB" ]]; then
    error "找不到共用 identity library：$IDENTITY_LIB"
    exit 1
fi
# shellcheck source=/usr/local/lib/wsl-vhdx-identity.sh
source "$IDENTITY_LIB"

[[ -r "$MOUNT_LIST" ]] || { log "Mount list 不存在，沒有 VHDX 需要 attach：$MOUNT_LIST"; exit 0; }

run_win32() {
    local exe="$1"
    shift
    [[ -x "$exe" ]] || return 127
    (
        cd /mnt/c || exit 1
        "$exe" "$@"
    )
}

run_wsl_mount() {
    local win_path="$1" ps_path
    [[ -x "$PS_EXE" ]] || { error "找不到或無法執行 PowerShell：$PS_EXE"; return 1; }
    # A PowerShell single-quoted literal; embedded apostrophes are doubled.
    ps_path="${win_path//\'/\'\'}"
    local -a invoke=(run_win32 "$PS_EXE" -NoLogo -NoProfile -NonInteractive -Command
        "\$ErrorActionPreference = 'Stop'; wsl.exe -d '$WSL_DISTRO' --mount --vhd '$ps_path' --bare")
    if [[ "${WSL_VHDX_TEST_MODE:-0}" == 1 ]]; then
        "${invoke[@]}" </dev/null
    else
        ( cd /mnt/c && "${invoke[@]}" ) </dev/null
    fi
}

validate_win_path() {
    [[ "$1" =~ ^[A-Za-z]:[/\\].*\.[Vv][Hh][Dd][Xx]$ ]]
}

attach_one() {
    local win_path="$1" page83_guid=""
    local status device elapsed=0 attach_rc=0

    validate_win_path "$win_path" || { error "不是有效的絕對 Windows VHDX 路徑：$win_path"; return 1; }
    page83_guid="$(read_vhdx_file_page83_guid "$win_path" 2>/dev/null)" || {
        error "無法讀取 VHDX Page 83 身分（檔案不存在或無法存取）：$win_path"
        return 1
    }

    if ! resolve_vhdx_page83_identity "$page83_guid"; then
        error "初始裝置身分查詢發生錯誤；拒絕 attach：$win_path"
        return 1
    fi
    status="$RESOLVED_STATUS"; device="$RESOLVED_DEVICE"
    case "$status" in
        ATTACHED)
            log "已 attach 並通過 Page83 驗證，略過重複掛載：$win_path -> $device"
            logger -p user.crit -t pve-wsl-mount-vhd "VHDX already attached; skipped duplicate mount after Page83 verification: $win_path ($device)" 2>/dev/null || true
            return 0
            ;;
        DETACHED) ;;
        AMBIGUOUS)
            error "目前裝置身分狀態為 AMBIGUOUS；拒絕 attach 以避免錯掛：$win_path"
            return 1
            ;;
        *)
            error "未知 identity 狀態 '$status'；拒絕 attach：$win_path"
            return 1
            ;;
    esac

    log "尚未 attach，執行 WSL bare attach：$win_path"
    run_wsl_mount "$win_path" || attach_rc=$?
    if (( attach_rc != 0 )); then
        log "wsl --mount 回傳非零狀態 ($attach_rc)；仍會短暫輪詢並以實際裝置身分確認結果。"
    fi

    while (( elapsed <= POLL_SECONDS )); do
        if ! resolve_vhdx_page83_identity "$page83_guid"; then
            error "Attach 後裝置身分查詢發生錯誤；停止等待並拒絕該磁碟：$win_path"
            return 1
        fi
        status="$RESOLVED_STATUS"; device="$RESOLVED_DEVICE"
        case "$status" in
            ATTACHED)
                log "Attach 驗證成功：$win_path -> $device (Page83=$page83_guid)"
                return 0
                ;;
            AMBIGUOUS)
                error "Attach 後裝置身分驗證失敗：AMBIGUOUS；停止，不再重試。VHDX=$win_path"
                return 1
                ;;
        esac
        sleep "$POLL_INTERVAL"
        elapsed=$((elapsed + POLL_INTERVAL))
    done

    error "等待 ${POLL_SECONDS}s 後仍未找到符合 Page83 ($page83_guid) 的裝置：$win_path (last status=$status)"
    return 1
}

failures=0
seen_paths='|'
while IFS= read -r raw_line <&3 || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "$line" && "$line" != \#* ]] || continue
    normalized="$(wsl_vhdx_normalize_path "$line")"
    if [[ "$seen_paths" == *"|$normalized|"* ]]; then
        log "重複 mount-list 路徑，略過第二筆：$line"
        continue
    fi
    seen_paths+="$normalized|"
    if ! attach_one "$line"; then failures=$((failures + 1)); fi
done 3< "$MOUNT_LIST"

if (( failures > 0 )); then
    error "完成時有 $failures 個 VHDX 未能安全 attach；請檢查上方訊息。"
    exit 1
fi
log "所有登記項目均已通過 attach/identity 檢查。"
