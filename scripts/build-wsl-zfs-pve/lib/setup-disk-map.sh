WSL_BACKUP_LOG="${WSL_BACKUP_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/wsl-vhdx-backups.log}"
finalize_or_keep_backup() {
    local backup_file="${1-}" target_file="${2-}" keep_on_success="${3:-0}"
    local log_path="${WSL_BACKUP_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/wsl-vhdx-backups.log}" log_dir lines sha ts
    [[ -n "$backup_file" && -f "$backup_file" ]] || return 0
    [[ "$keep_on_success" == "1" ]] && return 0
    ts="$(date -Iseconds 2>/dev/null || date)"
    lines="$(wc -l < "$backup_file" 2>/dev/null || echo 0)"
    sha="$(sha256sum "$backup_file" 2>/dev/null | awk "{print \$1}")"
    log_dir="$(dirname -- "$log_path")"
    if mkdir -p -- "$log_dir" 2>/dev/null; then
        { printf "[%s] target=%s backup=%s lines=%s sha256=%s\n" "$ts" "${target_file:-unknown}" "$(basename -- "$backup_file")" "$lines" "${sha:-unknown}"; if [[ "${target_file:-}" == /etc/wsl*.list || "${target_file:-}" == *wsl*list* ]]; then sed "s/^/  | /" -- "$backup_file" 2>/dev/null || true; fi; } >> "$log_path" 2>/dev/null || true
    fi
    rm -f -- "$backup_file" 2>/dev/null || true
}

#!/usr/bin/env bash
# Setup disk identity map and existing VHDX target helpers (extracted from setup-wsl-zpool.sh).

map_record_disk() {
    local win_path="$1" device="$2" identity byid wwid vpd_sha
    identity="$(read_live_disk_identity "$device")" || {
        echo "[ERROR] 無法讀取磁碟穩定身分：$device" >&2
        return 1
    }
    IFS='|' read -r vpd_sha wwid byid <<< "$identity"
    if [[ -z "$vpd_sha" && -z "$wwid" ]]; then
        echo "[ERROR] $device 同時缺少 Page83 與 scsi WWID；拒絕不可靠的身分。" >&2
        return 1
    fi
    [[ -n "$byid" ]] || echo "[WARN] $device 沒有 scsi-* by-id；將使用 Page83/WWID 識別。" >&2
    echo "[INFO] 磁碟穩定身分檢查通過（由 VHDX Page83 即時驗證）：$win_path"
}

list_disk_map() {
    local filter="${1-}" mode="${2:-list}" dname dsize dmodel wwid fdev=""
    if [[ "$mode" == info && -n "$filter" ]]; then
        fdev="$(readlink -f "$filter" 2>/dev/null || true)"
        [[ -n "$fdev" ]] || fdev="$(readlink -f "/dev/${filter#/dev/}" 2>/dev/null || true)"
    fi
    printf '%-10s %-8s %-18s %s\n' "DEVICE" "SIZE" "MODEL" "WWID"
    while IFS= read -r dname; do
        [[ -n "$dname" ]] || continue
        if [[ "$mode" == info && -n "$filter" ]]; then
            [[ "/dev/$dname" == "$fdev" || "$dname" == "${filter#/dev/}" ]] || continue
        fi
        dsize="$(lsblk -dn -o SIZE "/dev/$dname" 2>/dev/null | xargs)"
        dmodel="$(lsblk -dn -o MODEL "/dev/$dname" 2>/dev/null | xargs)"
        wwid=""
        if [[ -r "/sys/block/$dname/device/wwid" ]]; then
            IFS= read -r wwid < "/sys/block/$dname/device/wwid" || true
        fi
        printf '%-10s %-8s %-18s %s\n' "/dev/$dname" "${dsize:--}" "${dmodel:--}" "${wwid:--}"
    done < <(lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk" {print $1}')
}

load_existing_vhdx_targets() {
    local arg dev_input dname dtype win_path page83_guid
    local identity live_sha live_wwid live_byid
    local resolved_real target_real cand_byid
    local sys_raw_hex cand_path cand_guid raw_line line hv_queried=0
    local win_prefix='\\?\'
    local -a matched_paths=()
    local -A seen_devices=() seen_page83=() seen_wwids=()
    local -A hv_p83_to_path=()

    FINAL_WIN_PATHS=()
    FINAL_TARGETS=()

    for arg in "$@"; do
        win_path=""
        page83_guid=""
        resolved_real=""

        if [[ "$arg" =~ ^[A-Za-z]:[/\\].*\.[Vv][Hh][Dd][Xx]$ ]]; then
            win_path="$arg"
            page83_guid="$(read_vhdx_file_page83_guid "$win_path" 2>/dev/null)" || {
                echo "[ERROR] 無法讀取 VHDX Page83 身分：$win_path" >&2
                return 1
            }
            resolve_vhdx_page83_identity "$page83_guid"
            [[ "$RESOLVED_STATUS" == "ATTACHED" && "$RESOLVED_DEVICE" != '-' ]] || {
                echo "[ERROR] VHDX 身分目前不是 ATTACHED：$win_path ($RESOLVED_STATUS)" >&2
                return 1
            }
            resolved_real="$(readlink -f "$RESOLVED_DEVICE" 2>/dev/null)" || return 1
        else
            dev_input="$arg"
            [[ "$dev_input" == /* ]] || dev_input="/dev/$dev_input"
            resolved_real="$(readlink -f "$dev_input" 2>/dev/null)" || {
                echo "[ERROR] 找不到裝置：$arg" >&2
                return 1
            }
            [[ -b "$resolved_real" ]] || {
                echo "[ERROR] 目標不是有效的 block device：$arg -> $resolved_real" >&2
                return 1
            }
            dtype="$(lsblk -ndo TYPE "$resolved_real" 2>/dev/null | head -n 1)"
            [[ "$dtype" == "disk" ]] || {
                echo "[ERROR] 請指定整顆磁碟（disk），不接受分割區或非磁碟裝置：$arg ($dtype)" >&2
                return 1
            }
            dname="$(basename "$resolved_real")"
            [[ -r "/sys/block/$dname/device/vpd_pg83" ]] || {
                echo "[ERROR] 無法讀取磁碟 sysfs VPD Page 83：$resolved_real" >&2
                return 1
            }
            sys_raw_hex="$(od -An -tx1 "/sys/block/$dname/device/vpd_pg83" 2>/dev/null | tr -d ' \n' | tr '[:upper:]' '[:lower:]')"
            [[ -n "$sys_raw_hex" ]] || {
                echo "[ERROR] 磁碟 sysfs VPD Page 83 為空：$resolved_real" >&2
                return 1
            }

            matched_paths=()
            if [[ -r "${VHDX_MOUNT_LIST:-/etc/wsl-vhd-mounts.list}" ]]; then
                while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
                    line="${raw_line%$'\r'}"
                    line="${line#"${line%%[![:space:]]*}"}"
                    line="${line%"${line##*[![:space:]]}"}"
                    [[ -n "$line" && "$line" != \#* ]] || continue
                    cand_guid="$(read_vhdx_file_page83_guid "$line" 2>/dev/null || true)"
                    if [[ -n "$cand_guid" && "$sys_raw_hex" == *"$cand_guid"* ]]; then
                        matched_paths+=("$line")
                        page83_guid="$cand_guid"
                    fi
                done < "${VHDX_MOUNT_LIST:-/etc/wsl-vhd-mounts.list}"
            fi

            if (( ${#matched_paths[@]} == 0 )); then
                echo "[INFO] $resolved_real 不在 ${VHDX_MOUNT_LIST:-/etc/wsl-vhd-mounts.list} 中，嘗試透過 Hyper-V 事件反查對應的 VHDX..."
                if (( hv_queried == 0 )); then
                    declare -F info >/dev/null 2>&1 || info() { printf '[INFO] %s\n' "$*"; }
                    if ! declare -F ps_encode >/dev/null 2>&1; then
                        ps_encode() {
                            python3 -c 'import base64, sys; print(base64.b64encode(sys.stdin.read().encode("utf-16le")).decode("ascii"))'
                        }
                    fi
                    if ! declare -F query_windows_events >/dev/null 2>&1; then
                        source "${SCRIPT_DIR:-$SETUP_SCRIPT_DIR}/lib/vhdx-identity-and-hv.sh"
                    fi
                    query_windows_events || true
                    hv_queried=1
                    if declare -p HV_ATTACHMENT_PATH >/dev/null 2>&1; then
                        for cand_path in "${HV_ATTACHMENT_PATH[@]}"; do
                            [[ -n "$cand_path" && "${cand_path,,}" == *.vhdx ]] || continue
                            cand_guid="$(read_vhdx_file_page83_guid "$cand_path" 2>/dev/null || true)"
                            if [[ -n "$cand_guid" ]]; then
                                hv_p83_to_path["$cand_guid"]="${cand_path#"$win_prefix"}"
                            fi
                        done
                    fi
                fi
                for cand_guid in "${!hv_p83_to_path[@]}"; do
                    if [[ "$sys_raw_hex" == *"$cand_guid"* ]]; then
                        matched_paths+=("${hv_p83_to_path[$cand_guid]}")
                        page83_guid="$cand_guid"
                    fi
                done
            fi

            if (( ${#matched_paths[@]} != 1 )); then
                echo "[ERROR] 無法唯一反查 $resolved_real 對應的 Windows VHDX（找到 ${#matched_paths[@]} 筆）。" >&2
                return 1
            fi
            win_path="${matched_paths[0]#"$win_prefix"}"
        fi

        [[ -b "$resolved_real" ]] || {
            echo "[ERROR] 解析結果不是有效 block device：$resolved_real" >&2
            return 1
        }

        identity="$(read_live_disk_identity "$resolved_real")" || {
            echo "[ERROR] 無法讀取已解析磁碟的即時身分：$resolved_real" >&2
            return 1
        }
        IFS='|' read -r live_sha live_wwid live_byid <<< "$identity"
        [[ -n "$live_sha" || -n "$live_wwid" ]] || {
            echo "[ERROR] 磁碟缺少即時 Page83 / WWID 身分：$win_path" >&2
            return 1
        }

        [[ -z "${seen_devices[$resolved_real]:-}" ]] || {
            echo "[ERROR] 多個目標指向同一顆實體 block device：$resolved_real" >&2
            return 1
        }
        [[ -z "${seen_page83[${live_sha,,}]:-}" && -z "${seen_wwids[${live_wwid,,}]:-}" ]] || {
            echo "[ERROR] 偵測到重複 Page83 / WWID；拒絕建立 Pool。" >&2
            return 1
        }
        seen_devices["$resolved_real"]=1
        [[ -n "$live_sha" ]] && seen_page83["${live_sha,,}"]=1
        [[ -n "$live_wwid" ]] && seen_wwids["${live_wwid,,}"]=1

        target_real=""
        if [[ -n "$live_byid" && -L "/dev/disk/by-id/$live_byid" && "$(readlink -f "/dev/disk/by-id/$live_byid" 2>/dev/null)" == "$resolved_real" ]]; then
            target_real="/dev/disk/by-id/$live_byid"
        else
            for cand_byid in /dev/disk/by-id/scsi-* /dev/disk/by-id/wwn-*; do
                [[ -L "$cand_byid" ]] || continue
                [[ "$cand_byid" == *-part* ]] && continue
                if [[ "$(readlink -f "$cand_byid" 2>/dev/null)" == "$resolved_real" ]]; then
                    target_real="$cand_byid"
                    break
                fi
            done
        fi
        [[ -n "$target_real" ]] || {
            echo "[ERROR] 找不到指向 $resolved_real 的穩定 /dev/disk/by-id 路徑；拒絕以 /dev/sdX 建池。" >&2
            return 1
        }

        FINAL_WIN_PATHS+=("$win_path")
        FINAL_TARGETS+=("$target_real")
        echo "[PASS] 磁碟身分與 VHDX 反查確認：$arg -> $win_path"
        echo "       Linux disk：$resolved_real"
        echo "       Page83 GUID：${page83_guid:-n/a}"
        echo "       WWID：$live_wwid"
        echo "       ZFS by-id：$target_real"
    done
}

if [[ "${1-}" == "--help" || "${1-}" == "-h" ]]; then show_help; exit 0; fi
if [[ "${1-}" == "--create-disk" && $# -ne 1 ]]; then echo "Usage: $PROGRAM --create-disk" >&2; exit 2; fi
if [[ "${1-}" == "--register-existing" ]]; then
    [[ $# -eq 2 && "${2-}" =~ ^[A-Za-z]:[/\\].*\.[Vv][Hh][Dd][Xx]$ ]] || {
        echo "Usage: $PROGRAM --register-existing 'D:/Wsl/disk/existing.vhdx'" >&2
        exit 2
    }
fi
if [[ "${1-}" == "--create-pool-existing" ]]; then
    (( $# >= 2 && $# <= 17 )) || {
        echo "Usage: $PROGRAM --create-pool-existing TARGET [TARGET ...]" >&2
        echo "       TARGET 可為 Linux 磁碟（例如 sde、/dev/sde、/dev/disk/by-id/...）或 Windows VHDX 路徑" >&2
        exit 2
    }
    for arg in "${@:2}"; do
        if [[ "$arg" =~ ^[A-Za-z]:[/\\].*\.[Vv][Hh][Dd][Xx]$ ]]; then
            continue
        elif [[ "$arg" =~ ^(/dev/)?[A-Za-z0-9._/-]+$ ]]; then
            continue
        else
            echo "[ERROR] 無效的磁碟或 VHDX 參數：$arg" >&2
            exit 2
        fi
    done
fi
if [[ "${1-}" == "--list-disks" ]]; then list_disk_map; exit 0; fi

show_lsblk_vhd_mapping() {
    local filter_dev="${1-}"
    local mode_choice="" target_disk=""
    local -a disks=()
    local dname dsize dtype pkname line raw_line
    local sys_raw_hex="" sys_p83_32="" matched_vhdx=""
    local vhdx_path="" p83_val=""
    local win_prefix='\\?\'
    local mount_list="${VHDX_MOUNT_LIST:-/etc/wsl-vhd-mounts.list}"
    local -A seen_vhdx=()
    local -A p83_to_vhdx=()

    echo "請選擇 VHDX 查詢來源："
    echo "  1. 查詢全部掛載中的 VHDX（含 swap / ext4，需透過 UAC 讀取 Hyper-V Event）"
    echo "  2. 只查詢 ${mount_list} 已登記的 VHDX（免 UAC）"
    read -rp "請選擇 [1-2，預設 2]: " mode_choice
    mode_choice="${mode_choice:-2}"

    case "$mode_choice" in
        1)
            if ! declare -F query_windows_events >/dev/null 2>&1; then
                source "${SCRIPT_DIR:-$SETUP_SCRIPT_DIR}/lib/vhdx-identity-and-hv.sh"
            fi
            query_windows_events || true
            if declare -p HV_ATTACHMENT_PATH >/dev/null 2>&1; then
                for vhdx_path in "${HV_ATTACHMENT_PATH[@]}"; do
                    [[ -n "$vhdx_path" && "${vhdx_path,,}" == *.vhdx ]] || continue
                    [[ -z "${seen_vhdx[$vhdx_path]-}" ]] || continue
                    seen_vhdx["$vhdx_path"]=1
                    p83_val="$(read_vhdx_file_page83_guid "$vhdx_path" 2>/dev/null || true)"
                    if [[ "$p83_val" =~ ^[0-9a-f]{32}$ ]]; then
                        p83_to_vhdx["$p83_val"]="${vhdx_path#"$win_prefix"}"
                    fi
                done
            fi
            ;;
        2)
            if [[ -r "$mount_list" ]]; then
                while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
                    vhdx_path="${raw_line%$'\r'}"
                    vhdx_path="${vhdx_path#"${vhdx_path%%[![:space:]]*}"}"
                    vhdx_path="${vhdx_path%"${vhdx_path##*[![:space:]]}"}"
                    [[ -n "$vhdx_path" && "$vhdx_path" != \#* ]] || continue
                    [[ -z "${seen_vhdx[$vhdx_path]-}" ]] || continue
                    seen_vhdx["$vhdx_path"]=1
                    p83_val="$(read_vhdx_file_page83_guid "$vhdx_path" 2>/dev/null || true)"
                    if [[ "$p83_val" =~ ^[0-9a-f]{32}$ ]]; then
                        p83_to_vhdx["$p83_val"]="${vhdx_path#"$win_prefix"}"
                    fi
                done < "$mount_list"
            else
                echo "[WARN] 找不到或無法讀取 ${mount_list}。" >&2
            fi
            ;;
        *)
            echo "[ERROR] 無效的選項：$mode_choice" >&2
            return 1
            ;;
    esac

    if [[ -n "$filter_dev" ]]; then
        [[ "$filter_dev" == /* ]] || filter_dev="/dev/$filter_dev"
        [[ -e "$filter_dev" ]] || { echo "[ERROR] 找不到裝置：$filter_dev" >&2; return 1; }
        dtype="$(lsblk -ndo TYPE "$filter_dev" 2>/dev/null | head -n 1)"
        if [[ "$dtype" == "disk" ]]; then
            target_disk="$(basename "$(readlink -f "$filter_dev")")"
        else
            pkname="$(lsblk -ndo PKNAME "$filter_dev" 2>/dev/null | head -n 1)"
            target_disk="${pkname:-$(basename "$(readlink -f "$filter_dev")")}"
        fi
        disks=("$target_disk")
    else
        while IFS= read -r dname; do
            [[ -n "$dname" ]] && disks+=("$dname")
        done < <(lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk" {print $1}')
    fi

    printf '\n%-10s %-8s %-32s %s\n' "LSBLK_DEV" "SIZE" "SYSFS_PAGE83" "LIVE_VHDX_PATH"
    for dname in "${disks[@]}"; do
        dsize="$(lsblk -dn -o SIZE "/dev/$dname" 2>/dev/null | xargs)"
        sys_raw_hex=""
        sys_p83_32="n/a"
        if [[ -r "/sys/block/$dname/device/vpd_pg83" ]]; then
            sys_raw_hex="$(od -An -tx1 "/sys/block/$dname/device/vpd_pg83" 2>/dev/null | tr -d ' \n' | tr '[:upper:]' '[:lower:]')"
            if [[ "$sys_raw_hex" =~ 4d53465420202020([[:xdigit:]]{32}) ]]; then
                sys_p83_32="${BASH_REMATCH[1]}"
            elif [[ ${#sys_raw_hex} -ge 32 ]]; then
                sys_p83_32="${sys_raw_hex:0:32}"
            elif [[ -n "$sys_raw_hex" ]]; then
                sys_p83_32="$sys_raw_hex"
            fi
        fi

        if [[ "$mode_choice" == "2" ]]; then
            matched_vhdx="(not in mount list)"
        else
            matched_vhdx="(no live VHDX Page83 match)"
        fi
        for p83_val in "${!p83_to_vhdx[@]}"; do
            if [[ -n "$sys_raw_hex" && "$sys_raw_hex" == *"$p83_val"* ]]; then
                matched_vhdx="${p83_to_vhdx[$p83_val]}"
                [[ "$sys_p83_32" == "n/a" || ${#sys_p83_32} -lt 32 ]] && sys_p83_32="$p83_val"
                break
            fi
        done

        printf '%-10s %-8s %-32s %s\n' "/dev/$dname" "${dsize:-?}" "$sys_p83_32" "$matched_vhdx"
        while IFS= read -r line; do
            [[ -n "$line" ]] && printf '  %s\n' "$line"
        done < <(lsblk -n -o NAME,SIZE,FSTYPE,MOUNTPOINT "/dev/$dname" 2>/dev/null | tail -n +2)
    done
}

# Always launch Windows PowerShell from /mnt/c to avoid WSL interop EINVAL
# when the current Linux directory is inaccessible to the Windows user.
