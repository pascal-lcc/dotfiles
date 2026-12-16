#!/usr/bin/env bash
# Destroy common helpers, pool refresh, and pre-destroy safety check.

if [[ -n "${_LIB_DESTROY_POOL_OPS_LOADED-}" ]]; then
    return 0
fi
_LIB_DESTROY_POOL_OPS_LOADED=1

section() {
    printf '\n'
    printf '%s\n' '============================================================'
    printf ' %s\n' "$1"
    printf '%s\n' '============================================================'
}

info() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

# Convert PowerShell source into Windows PowerShell -EncodedCommand format.
ps_encode() {
    iconv -f UTF-8 -t UTF-16LE | base64 -w 0
}

refresh_known_pool_names() {
    local names rc pool
    local -a live_names=() refreshed=()
    names="$(zpool list -H -o name 2>/dev/null)" || {
        warn "無法重新查詢 ZFS pool 清單；暫時保留既有清單。"
        return 1
    }
    while IFS= read -r pool; do
        [[ -n "$pool" ]] && live_names+=("$pool")
    done <<< "$names"
    for pool in "${ZPOOL_NAMES[@]}"; do
        if printf '%s\n' "${live_names[@]}" | awk -v p="$pool" '$0 == p { found=1 } END { exit !found }'; then
            refreshed+=("$pool")
        else
            info "Pool '$pool' 已不存在，從目前選單移除。"
        fi
    done
    ZPOOL_NAMES=("${refreshed[@]}")
}

find_parent_for_pool_vhdx() {
    local pool="$1"
    local vhdx_path="$2"
    local target_p83="${VHDX_PAGE83[$vhdx_path]-}"
    local _vp="" _parent="" _t10=""

    target_p83="${target_p83,,}"
    [[ -n "$target_p83" ]] || return 1

    while IFS= builtin read -r _vp; do
        [[ -n "$_vp" ]] || continue
        _parent="${POOL_VDEV_PARENT[$pool|$_vp]-}"
        [[ -n "$_parent" ]] || continue
        _t10="${SCSI_VPD83_T10[$_parent]-}"
        if [[ "${_t10,,}" == "$target_p83" ]]; then
            printf '%s
' "$_parent"
            return 0
        fi
    done <<< "${POOL_VDEV_PATHS[$pool]-}"
    return 1
}

# Live-check whether any sibling partition on the same parent disk is used by
# another filesystem, swap, block holder, or another ZFS pool.
# Prints one usage line per active sibling partition and returns 0 if SHARED;
# returns 1 if EXCLUSIVE (safe to unmount / remove from lists / delete).
inspect_parent_shared_usage() {
    local pool="$1"
    local parent="$2"
    local -A own_parts=()
    local _vp="" _real="" _base=""
    local line="" pname="" ptype="" pfstype="" pmount="" pparttype=""
    local holders="" other_pool="" reasons=""
    local solaris_reserved_guid="6a945a3b-1dd2-11b2-99a6-080020736631"

    [[ -n "$parent" && -b "/dev/$parent" ]] || return 1

    while IFS= builtin read -r _vp; do
        [[ -n "$_vp" ]] || continue
        _real="$(readlink -f "$_vp" 2>/dev/null || printf '%s' "$_vp")"
        _base="${_real##*/}"
        [[ -n "$_base" ]] && own_parts["$_base"]=1
    done <<< "${POOL_VDEV_PATHS[$pool]-}"

    while IFS= builtin read -r line; do
        [[ -n "$line" ]] || continue
        pname=""; ptype=""; pfstype=""; pmount=""; pparttype=""
        [[ "$line" =~ NAME=\"([^\"]*)\" ]] && pname="${BASH_REMATCH[1]}"
        [[ "$line" =~ TYPE=\"([^\"]*)\" ]] && ptype="${BASH_REMATCH[1]}"
        [[ "$line" =~ FSTYPE=\"([^\"]*)\" ]] && pfstype="${BASH_REMATCH[1]}"
        [[ "$line" =~ MOUNTPOINT=\"([^\"]*)\" ]] && pmount="${BASH_REMATCH[1]}"
        [[ "$line" =~ PARTTYPE=\"([^\"]*)\" ]] && pparttype="${BASH_REMATCH[1]}"

        [[ "$ptype" == "part" && -n "$pname" ]] || continue
        [[ -n "${own_parts[$pname]-}" ]] && continue

        # Ignore ZFS whole-disk 8MB Solaris reserved partition (e.g. sdd9)
        if [[ "${pparttype,,}" == "$solaris_reserved_guid" && -z "$pfstype" && -z "$pmount" ]]; then
            continue
        fi

        holders=""
        if [[ -d "/sys/block/$parent/$pname/holders" ]]; then
            holders="$(ls -A "/sys/block/$parent/$pname/holders" 2>/dev/null || true)"
        fi

        if [[ -z "$pfstype" ]]; then
            pfstype="$(sudo -n blkid -o value -s TYPE "/dev/$pname" 2>/dev/null || blkid -o value -s TYPE "/dev/$pname" 2>/dev/null || true)"
        fi

        local -a part_reasons=()
        [[ -n "$pmount" ]] && part_reasons+=("mounted=${pmount}")
        [[ -n "$holders" ]] && part_reasons+=("holders=${holders//$'
'/,}")
        if [[ -n "$pfstype" ]]; then
            if [[ "$pfstype" == "zfs_member" ]]; then
                other_pool="$(sudo -n blkid -o value -s LABEL "/dev/$pname" 2>/dev/null || blkid -o value -s LABEL "/dev/$pname" 2>/dev/null || true)"
                if [[ -n "$other_pool" && "$other_pool" != "$pool" ]]; then
                    part_reasons+=("zfs_pool=${other_pool}")
                else
                    part_reasons+=("fstype=zfs_member")
                fi
            else
                part_reasons+=("fstype=${pfstype}")
            fi
        fi

        if ((${#part_reasons[@]} > 0)); then
            local joined=""
            joined="$(IFS=', '; printf '%s' "${part_reasons[*]}")"
            reasons+="${pname}: ${joined}"$'\n'
        fi
    done < <(lsblk -P -o NAME,TYPE,FSTYPE,MOUNTPOINT,PARTTYPE "/dev/$parent" 2>/dev/null)

    if [[ -n "$reasons" ]]; then
        printf '%s' "$reasons"
        return 0
    fi
    return 1
}

pre_destroy_safety_check() {
    local pool="$1" blockers=0
    local names health status_output status_rc status_p_output status_p_rc fresh_guid
    local fresh_paths="" path parent vpd_file fresh_sha
    local vhdx_path page_output page_record fresh_page83
    local expected_paths actual_paths current_count
    local expected_phys fresh_phys phys_guid phys_lun linux_guid linux_lun vdev_parent
    local expected_attachment expected_hv_path
    local hv_query_rc hv_evidence_rc hv_match_key
    local saved_key
    local local_sysdev live_device_path live_scsi_address live_guid live_lun live_wwid current_parent
    local -A saved_hv_controller=() saved_hv_state=() saved_hv_path=()

    section "Pre-destroy safety check (READ ONLY): $pool"
    info "重新讀取目前 Pool 狀態、ZFS 組態及磁碟識別資料。"
    info "本檢查不會執行 destroy、export、offline、unmount 或設定檔修改。"

    if ! command -v zpool >/dev/null 2>&1; then
        warn "找不到 zpool；安全檢查中止。"
        return 1
    fi
    names="$(zpool list -H -o name 2>/dev/null)" || {
        warn "無法重新取得 ZFS pool 清單。"
        return 1
    }
    if [[ "$(printf '%s\n' "$names" | awk -v p="$pool" '$0 == p {n++} END {print n+0}')" -ne 1 ]]; then
        warn "Pool 不存在或名稱不唯一：$pool"
        return 1
    fi

    health="$(zpool list -H -o health "$pool" 2>/dev/null | head -n 1)"
    printf 'Current pool health : %s\n' "${health:-UNKNOWN}"
    if [[ "$health" != "ONLINE" ]]; then
        warn "Pool health 不是 ONLINE。"
        blockers=$((blockers + 1))
    fi

    status_output="$(zpool status -P "$pool" 2>&1)"
    status_rc=$?
    if ((status_rc != 0)); then
        warn "重新讀取 zpool status 失敗。"
        blockers=$((blockers + 1))
    else
        printf '%s\n' "$status_output" | grep -E '^[[:space:]]*(pool:|state:|scan:|errors:)' || true
        if ! printf '%s\n' "$status_output" | grep -Eq '^[[:space:]]*state:[[:space:]]+ONLINE[[:space:]]*$'; then
            warn "zpool status 未回報 state: ONLINE。"
            blockers=$((blockers + 1))
        fi
        if printf '%s\n' "$status_output" | grep -Eiq 'scan:.*(in progress|resilvering)'; then
            warn "Pool 正在 scrub/resilver。"
            blockers=$((blockers + 1))
        fi
        if printf '%s\n' "$status_output" | grep -Eiq 'errors:.*(Permanent errors|errors found)'; then
            warn "zpool status 回報資料錯誤。"
            blockers=$((blockers + 1))
        fi
    fi

    fresh_guid="$(sudo zpool get -H -o value guid "$pool" 2>/dev/null | tr -d '\r' | head -n 1)"
    printf 'Original pool GUID : %s\n' "${POOL_GUID[$pool]-unknown}"
    printf 'Current pool GUID  : %s\n' "${fresh_guid:-unknown}"
    if [[ ! "$fresh_guid" =~ ^[0-9]+$ || "$fresh_guid" != "${POOL_GUID[$pool]-}" ]]; then
        warn "Pool GUID 與初始探索結果不同，或無法取得。"
        blockers=$((blockers + 1))
    fi

    status_p_output="$(sudo zpool status -P "$pool" 2>&1)"
    status_p_rc=$?
    if ((status_p_rc != 0)); then
        warn "重新讀取 zpool status -P 失敗。"
        blockers=$((blockers + 1))
    else
        fresh_paths="$(printf '%s\n' "$status_p_output" | awk '
            BEGIN { in_cfg = 0 }
            /^[[:space:]]*config:/ { in_cfg = 1; next }
            in_cfg && /^[[:space:]]*errors:/ { exit }
            in_cfg && $1 ~ /^\// { print $1 }
        ')"
        expected_paths="$(printf '%s' "${POOL_VDEV_PATHS[$pool]-}" | sed '/^$/d' | sort)"
        actual_paths="$(printf '%s' "$fresh_paths" | sed '/^$/d' | sort)"
        current_count="$(printf '%s\n' "$actual_paths" | sed '/^$/d' | wc -l | xargs)"
        printf 'Original vdev count: %s\n' "${POOL_VDEV_COUNT[$pool]-0}"
        printf 'Current vdev count : %s\n' "${current_count:-0}"
        if [[ -z "$actual_paths" || "$actual_paths" != "$expected_paths" ]]; then
            warn "目前 vdev 路徑清單與初始探索結果不同。"
            blockers=$((blockers + 1))
        fi

        # Revalidate live Linux sysfs SCSI identity for every original vdev.
        while IFS= builtin read -r path; do
            [[ -n "$path" ]] || continue
            vdev_parent="${POOL_VDEV_PARENT[$pool|$path]-}"
            if [[ -z "$vdev_parent" ]]; then
                warn "$path：初始探索未保存 parent device identity。"
                blockers=$((blockers + 1))
                continue
            fi

            current_parent="$(lsblk -ndo PKNAME "$path" 2>/dev/null | head -n 1)"
            if [[ -z "$current_parent" && "$(lsblk -ndo TYPE "$path" 2>/dev/null | head -n 1)" == "disk" ]]; then
                current_parent="$(lsblk -ndo KNAME "$path" 2>/dev/null | head -n 1)"
            fi

            if ! verify_live_scsi_snapshot \
                    "$vdev_parent" "$current_parent" \
                    "${SCSI_WWID[$vdev_parent]-}" \
                    "${SCSI_LUN[$vdev_parent]-}" \
                    "${SCSI_VMBUS_GUID[$vdev_parent]-}" \
                    "${SCSI_VPD83_RAW_SHA[$vdev_parent]-}"; then
                warn "$path：裝置名稱或即時 SCSI 身分與程式啟動時快照不一致。"
                blockers=$((blockers + 1))
            else
                info "$path：裝置名稱、WWID、LUN、VMBUS GUID、Page 83 均與啟動時快照一致。"
            fi
        done <<< "${POOL_VDEV_PATHS[$pool]-}"
    fi

    if [[ "${POOL_STATUS[$pool]-UNKNOWN}" != "VERIFIED" ||
          "${POOL_VDEV_COUNT[$pool]-0}" -le 0 ||
          "${POOL_MAPPED_COUNT[$pool]-0}" != "${POOL_VDEV_COUNT[$pool]-0}" ||
          "${POOL_VERIFIED_COUNT[$pool]-0}" != "${POOL_VDEV_COUNT[$pool]-0}" ||
          -z "${POOL_VHDX_PATH[$pool]-}" ]]; then
        warn "初始探索並未達到完整 VERIFIED 條件。"
        blockers=$((blockers + 1))
    fi

    # Hyper-V Event 2007 is historical evidence, not a live attachment API.
    # Reuse the startup Hyper-V snapshot by default to avoid repeated UAC prompts
    # (set HV_REQUERY_ON_CHECK=1 to force a fresh elevated query). Live verification
    # still re-reads ZFS state, sysfs SCSI VPD, and every VHDX Page 83 directly.
    expected_attachment="${POOL_HV_ATTACHMENT_KEY[$pool]-}"
    local -a target_vhdx_paths=()
    while IFS= builtin read -r _vp; do
        [[ -n "$_vp" ]] && target_vhdx_paths+=("$_vp")
    done <<< "${POOL_VHDX_PATH[$pool]-}"

    printf '\nHyper-V Attachment event evidence (supplemental)\n'
    printf 'Original attachment key : %s\n' "${expected_attachment:-MULTI/UNKNOWN}"
    if ((${#target_vhdx_paths[@]} == 1)); then
        printf 'Expected VHDX path      : %s\n' "${target_vhdx_paths[0]}"
    elif ((${#target_vhdx_paths[@]} > 1)); then
        printf 'Expected VHDX paths     : %d disk(s)\n' "${#target_vhdx_paths[@]}"
        for _vp in "${target_vhdx_paths[@]}"; do
            printf '  - %s\n' "$_vp"
        done
    else
        printf 'Expected VHDX path      : UNKNOWN\n'
    fi

    for saved_key in "${!HV_ATTACHMENT_CONTROLLER[@]}"; do
        saved_hv_controller["$saved_key"]="${HV_ATTACHMENT_CONTROLLER[$saved_key]}"
        saved_hv_state["$saved_key"]="${HV_ATTACHMENT_STATE[$saved_key]-}"
        saved_hv_path["$saved_key"]="${HV_ATTACHMENT_PATH[$saved_key]-}"
    done

    if ((${#target_vhdx_paths[@]} == 0)); then
        warn "沒有初始 VHDX 路徑；Page83 無法建立目標，安全檢查阻擋。"
        blockers=$((blockers + 1))
    else
        if ((${#HV_ATTACHMENT_STATE[@]} > 0)) && [[ "${HV_REQUERY_ON_CHECK:-0}" != "1" ]]; then
            hv_query_rc=0
            info "沿用啟動時已取得的 Hyper-V attachment 快照（免重複 UAC）；以下仍即時重驗 VHDX Page 83 與 Linux SCSI VPD。"
        else
            if query_windows_events; then
                hv_query_rc=0
            else
                hv_query_rc=$?
            fi
        fi

        for expected_hv_path in "${target_vhdx_paths[@]}"; do
            if hv_match_key="$(classify_hv_attachment_evidence "$expected_hv_path" "$hv_query_rc")"; then
                info "Hyper-V event 找到目標 VHDX 的 ADD：Attachment $hv_match_key（$expected_hv_path）。"
            else
                hv_evidence_rc=$?
                case "$hv_evidence_rc" in
                    1)
                        warn "Hyper-V event 對目標 VHDX（$expected_hv_path）只找到 REMOVE，未找到對應 ADD。"
                        warn "事件紀錄顯示可能已卸載；此項明確衝突，安全檢查阻擋。"
                        blockers=$((blockers + 1))
                        ;;
                    *)
                        warn "Hyper-V event（$expected_hv_path）查詢失敗或沒有足夠紀錄；此項僅標示 UNKNOWN，不單獨阻擋。"
                        ;;
                esac
            fi
        done
    fi

    # Restore original discovery data for subsequent menu/detail operations.
    HV_ATTACHMENT_CONTROLLER=()
    HV_ATTACHMENT_STATE=()
    HV_ATTACHMENT_PATH=()
    for saved_key in "${!saved_hv_controller[@]}"; do
        HV_ATTACHMENT_CONTROLLER["$saved_key"]="${saved_hv_controller[$saved_key]}"
        HV_ATTACHMENT_STATE["$saved_key"]="${saved_hv_state[$saved_key]}"
        HV_ATTACHMENT_PATH["$saved_key"]="${saved_hv_path[$saved_key]}"
    done

    if ((${#target_vhdx_paths[@]} > 0)); then
        local -A fresh_page83_by_hex=()
        local _expected_p83=""
        for vhdx_path in "${target_vhdx_paths[@]}"; do
            page_output="$(read_vhdx_page83 "$vhdx_path" 2>&1)"
            page_record="$(printf '%s\n' "$page_output" | tr -d '\r' | grep '^@@VHDX|' | tail -n 1 || true)"
            if [[ "$page_record" =~ ^@@VHDX\|OK\|([[:xdigit:]]{32})$ ]]; then
                fresh_page83="${BASH_REMATCH[1],,}"
                printf 'Fresh VHDX Page83  : %s (%s)\n' "$fresh_page83" "$vhdx_path"
                _expected_p83="${VHDX_PAGE83[$vhdx_path]-}"
                if [[ -n "$_expected_p83" && "$fresh_page83" != "${_expected_p83,,}" ]]; then
                    warn "目標 VHDX Page 83 與啟動時快照不一致：$vhdx_path"
                    blockers=$((blockers + 1))
                else
                    fresh_page83_by_hex["$fresh_page83"]="$vhdx_path"
                fi
            else
                warn "無法重新讀取目標 VHDX Page 83：$vhdx_path"
                blockers=$((blockers + 1))
            fi
        done

        while IFS= read -r path; do
            [[ -n "$path" ]] || continue
            parent="$(lsblk -ndo PKNAME "$path" 2>/dev/null | head -n 1)"
            if [[ -z "$parent" ]]; then
                warn "無法重新辨識 vdev parent：$path"
                blockers=$((blockers + 1))
                continue
            fi
            vpd_file="/sys/block/$parent/device/vpd_pg83"
            if [[ ! -r "$vpd_file" ]]; then
                warn "Linux $parent 的即時 VPD Page 83 不可讀。"
                blockers=$((blockers + 1))
                continue
            fi
            fresh_sha="$(sha256sum "$vpd_file" 2>/dev/null | awk '{print $1}')"
            if [[ -z "$fresh_sha" || "$fresh_sha" != "${SCSI_VPD83_RAW_SHA[$parent]-}" ]]; then
                warn "Linux $parent 的 VPD Page 83 無法讀取或內容已變更。"
                blockers=$((blockers + 1))
                continue
            fi
            local _t10="${SCSI_VPD83_T10[$parent]-}"
            if [[ -z "$_t10" || -z "${fresh_page83_by_hex[$_t10]-}" ]]; then
                warn "VHDX Page 83 與 Linux $parent T10 Page 83 不一致。"
                blockers=$((blockers + 1))
            else
                info "$path：Linux VPD 原始資料未變，且 T10 Page 83 與 ${fresh_page83_by_hex[$_t10]} 相符。"
            fi
        done <<< "${POOL_VDEV_PATHS[$pool]-}"
    fi

    if ((${#target_vhdx_paths[@]} > 0)); then
        printf '\nShared-disk sibling partition check (live)\n'
        local _sp="" _usage="" _uline=""
        for vhdx_path in "${target_vhdx_paths[@]}"; do
            _sp="$(find_parent_for_pool_vhdx "$pool" "$vhdx_path" 2>/dev/null || true)"
            if [[ -n "$_sp" ]] && _usage="$(inspect_parent_shared_usage "$pool" "$_sp")"; then
                warn "偵測到共用磁碟（SHARED）：$vhdx_path (/dev/$_sp)"
                while IFS= builtin read -r _uline; do
                    [[ -n "$_uline" ]] && printf '  - %s\n' "$_uline"
                done <<< "$_usage"
                warn "Destroy 後將跳過此 VHDX 的 unmount、/etc/ 清單移除，且禁止刪除 VHDX。"
            else
                info "磁碟獨佔（EXCLUSIVE）：$vhdx_path（未發現其他使用中的分割區）。"
            fi
        done
    fi

    printf '\n'
    if ((blockers == 0)); then
        printf '[PASS] Read-only pre-destroy safety checks passed.\n'
        info "這只代表本次唯讀檢查通過，不代表已授權或已執行 Destroy。"
        return 0
    fi
    printf '[BLOCKED] %d safety condition(s) failed.\n' "$blockers"
    info "禁止進入後續 Destroy 階段；請先調查上述項目。"
    return 1
}
