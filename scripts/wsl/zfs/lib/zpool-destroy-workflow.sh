#!/usr/bin/env bash
# ZFS pool inspection, pre-destroy safety checks, execution, and interactive menu.

if [[ -n "${_LIB_ZPOOL_DESTROY_WORKFLOW_LOADED-}" ]]; then
    return 0
fi
_LIB_ZPOOL_DESTROY_WORKFLOW_LOADED=1

# ------------------------------------------------------------

zpool_pool_exists() {
    local wanted="$1" names rc
    names="$(zpool list -H -o name 2>/dev/null)" || return 2
    printf '%s\n' "$names" | awk -v p="$wanted" '$0 == p { found=1 } END { exit !found }'
}
show_pool_details() {
    local pool="$1"
    local -a paths=()
    local _p=""

    while IFS= builtin read -r _p; do
        [[ -n "$_p" ]] && paths+=("$_p")
    done <<< "${POOL_VHDX_PATH[$pool]-}"

    section "Selected ZFS pool: $pool"
    printf '  Health          : %s\n' "${POOL_HEALTH[$pool]-UNKNOWN}"
    printf '  Vdev count      : %s\n' "${POOL_VDEV_COUNT[$pool]-0}"
    printf '  Mapped vdevs    : %s\n' "${POOL_MAPPED_COUNT[$pool]-0}"
    printf '  Page83 verified : %s\n' "${POOL_VERIFIED_COUNT[$pool]-0}"
    printf '  Mapping status  : %s\n' "${POOL_STATUS[$pool]-UNKNOWN}"

    if ((${#paths[@]} == 1)); then
        printf '  VHDX path       : %s\n' "${paths[0]}"
        printf '  VHDX Page83     : %s\n' "${VHDX_PAGE83[${paths[0]}]-unavailable}"
    elif ((${#paths[@]} > 1)); then
        printf '  VHDX paths (%d)  :\n' "${#paths[@]}"
        for _p in "${paths[@]}"; do
            printf '    - %s (Page83: %s)\n' "$_p" "${VHDX_PAGE83[$_p]-unavailable}"
        done
    else
        printf '  VHDX path       : (no unique mapping)\n'
    fi
    if ((${#paths[@]} > 0)) && declare -F inspect_parent_shared_usage >/dev/null 2>&1; then
        local _sp="" _usage="" _uline=""
        for _p in "${paths[@]}"; do
            _sp="$(find_parent_for_pool_vhdx "$pool" "$_p" 2>/dev/null || true)"
            if [[ -n "$_sp" ]] && _usage="$(inspect_parent_shared_usage "$pool" "$_sp")"; then
                warn "共用磁碟（SHARED）：$_p (/dev/$_sp) 尚有其他用途："
                while IFS= builtin read -r _uline; do
                    [[ -n "$_uline" ]] && printf '    * %s\n' "$_uline"
                done <<< "$_usage"
            fi
        done
    fi
    info "目前僅顯示辨識結果；不會執行卸載或銷毀操作。"
}

show_pool_storage_snapshot() {
    local pool="$1" pool_rc=0 status_rc=0

    # Never trust the discovery-time snapshot for a detail query.
    zpool_pool_exists "$pool" || pool_rc=$?
    case "$pool_rc" in
        0) ;;
        1)
            warn "Pool '$pool' 已不存在；略過 zpool status 與 zdb 查詢。"
            return 1
            ;;
        *)
            warn "無法確認 Pool '$pool' 是否存在；略過 zpool status 與 zdb 查詢。"
            return 1
            ;;
    esac

    section "ZFS status -P: $pool"
    if zpool status -P "$pool" 2>&1; then
        status_rc=0
    else
        status_rc=$?
    fi

    if ((status_rc != 0)); then
        # The pool may have disappeared between the existence check and
        # zpool status. Recheck and, importantly, never run zdb on a stale pool.
        pool_rc=0
        zpool_pool_exists "$pool" || pool_rc=$?
        case "$pool_rc" in
            1)
                warn "Pool '$pool' 已不存在（可能剛完成 Destroy）；略過 zdb 查詢。"
                ;;
            0)
                warn "Pool '$pool' 仍列於 zpool list，但 zpool status 讀取失敗；略過 zdb 查詢。"
                ;;
            *)
                warn "無法重新確認 Pool '$pool' 狀態；略過 zdb 查詢。"
                ;;
        esac
        return 1
    fi

    section "ZFS configuration (zdb -C): $pool"
    if ! sudo zdb -C "$pool" 2>&1; then
        warn "無法讀取 $pool 的 zdb configuration。"
        return 1
    fi
    return 0
}
preview_selected_pool() {
    local pool="$1"
    local -a paths=()
    local _p=""

    while IFS= builtin read -r _p; do
        [[ -n "$_p" ]] && paths+=("$_p")
    done <<< "${POOL_VHDX_PATH[$pool]-}"

    section "Read-only destroy preview: $pool"
    printf 'Pool              : %s\n' "$pool"
    printf 'Health            : %s\n' "${POOL_HEALTH[$pool]-UNKNOWN}"
    printf 'Vdev count        : %s\n' "${POOL_VDEV_COUNT[$pool]-0}"
    printf 'Mapped vdevs      : %s\n' "${POOL_MAPPED_COUNT[$pool]-0}"
    printf 'Page83 verified   : %s\n' "${POOL_VERIFIED_COUNT[$pool]-0}"
    printf 'Mapping status    : %s\n' "${POOL_STATUS[$pool]-UNKNOWN}"
    if ((${#paths[@]} == 1)); then
        printf 'VHDX path         : %s\n' "${paths[0]}"
    elif ((${#paths[@]} > 1)); then
        printf 'VHDX paths (%d)    :\n' "${#paths[@]}"
        for _p in "${paths[@]}"; do
            printf '  - %s\n' "$_p"
        done
    else
        printf 'VHDX path         : unknown\n'
    fi

    if [[ "${POOL_STATUS[$pool]-UNKNOWN}" != "VERIFIED" ]]; then
        warn "此 pool 的 VHDX 身分尚未達到 VERIFIED。"
        warn "請勿將此結果視為可執行的 Destroy 目標。"
    else
        info "Page 83 已完成 VHDX ↔ Linux SCSI 身分比對。"
        info "這裡只顯示唯讀預覽；本預覽不會執行任何破壞性操作。"
        printf '\n預計操作對象（僅預覽）：\n'
        printf '  ZFS pool : %s\n' "$pool"
        for _p in "${paths[@]}"; do
            printf '  VHDX     : %s\n' "$_p"
        done
    fi

    # Include the current vdev tree and full ZFS configuration in the preview.
    # Both commands are inspection-only; neither destroys nor unmounts anything.
    show_pool_storage_snapshot "$pool"

    # wsl.conf is displayed only as supplemental context. A target VHDX may
    # legitimately be absent from its boot command.
    show_wsl_conf_preview "${paths[0]-}"
}
# ------------------------------------------------------------
verify_live_scsi_snapshot() {
    local expected_parent="$1" current_parent="$2"
    local expected_wwid="$3" expected_lun="$4" expected_guid="$5"
    local expected_vpd_sha="$6" sysfs_root="${7:-/sys}"
    local sysdev device_path scsi_address live_lun live_guid live_wwid live_sha

    if [[ -z "$expected_parent" || -z "$current_parent" ||
          "$current_parent" != "$expected_parent" ]]; then
        printf '[BLOCKED] SCSI parent device name changed or unavailable (expected=%s current=%s).\n' \
            "${expected_parent:-UNKNOWN}" "${current_parent:-UNKNOWN}" >&2
        return 1
    fi

    sysdev="$sysfs_root/block/$current_parent"
    if [[ ! -e "$sysdev/device" ]]; then
        printf '[BLOCKED] %s sysfs device link is missing.\n' "$current_parent" >&2
        return 1
    fi

    device_path="$(readlink -f "$sysdev/device" 2>/dev/null || true)"
    scsi_address="${device_path##*/}"
    live_lun=""
    live_guid=""
    live_wwid=""
    live_sha=""

    if [[ "$scsi_address" =~ ^[0-9]+:[0-9]+:[0-9]+:([0-9]+)$ ]]; then
        live_lun="${BASH_REMATCH[1]}"
    fi
    if [[ "$device_path" =~ (MSFT1000:00|VMBUS:00)/([[:xdigit:]-]+)/host ]]; then
        live_guid="${BASH_REMATCH[1],,}"
    fi

    live_wwid="$(cat "$sysdev/device/wwid" 2>/dev/null || true)"
    live_wwid="${live_wwid#naa.}"
    live_wwid="${live_wwid,,}"

    if [[ -r "$sysdev/device/vpd_pg83" ]]; then
        live_sha="$(sha256sum "$sysdev/device/vpd_pg83" 2>/dev/null | awk '{print $1}')"
    fi

    if [[ -z "$device_path" || -z "$live_lun" || -z "$live_guid" ||
          -z "$live_wwid" || -z "$live_sha" ||
          "$live_lun" != "$expected_lun" ||
          "${live_guid//-/}" != "${expected_guid//-/}" ||
          "$live_wwid" != "${expected_wwid,,}" ||
          "$live_sha" != "$expected_vpd_sha" ]]; then
        printf '[BLOCKED] %s live SCSI identity differs from the startup snapshot (name/WWID/LUN/VMBUS/Page83).\n' \
            "$current_parent" >&2
        return 1
    fi

    return 0
}
post_destroy_cleanup() {
    local vhdx_path="$1" delete_vhdx="${2:-0}" expected_page83="${3:-}"
    local detach_rc=0 list_rc=0 delete_rc=0

    section "Post-destroy cleanup"
    detach_vhdx_from_wsl "$vhdx_path" || detach_rc=$?

    # Remove the exact VHDX from the boot list even if detach failed: this
    # prevents the shared boot helper from reattaching a destroyed pool disk.
    # The common helper and /etc/wsl.conf are intentionally left untouched.
    remove_vhdx_from_mount_list "$vhdx_path" || list_rc=$?

    if ((detach_rc == 0 && list_rc == 0)); then
        if [[ "$delete_vhdx" == "1" ]]; then
            delete_vhdx_file "$vhdx_path" "$expected_page83" || delete_rc=$?
            if ((delete_rc == 0)); then
                printf '\n[PASS] ZFS destroy、指定 VHDX detach、mount list cleanup 與 VHDX 刪除均完成。\n'
                return 0
            fi
            printf '\n[PARTIAL] ZFS pool 已銷毀，detach 與 mount list cleanup 已完成，但 VHDX 未能刪除。\n'
            warn "VHDX 檔案仍應保留；請依錯誤訊息人工檢查。不要重複執行 zpool destroy。"
            return 2
        fi

        printf '\n[PASS] ZFS destroy、指定 VHDX detach 與 mount list cleanup 均完成。\n'
        printf '[INFO] VHDX 檔案依照選擇保留：%s\n' "$vhdx_path"
        return 0
    fi

    printf '\n[PARTIAL] ZFS pool 已銷毀，但後續清理未全部完成。\n'
    ((detach_rc == 0)) || printf '[PENDING] VHDX 尚未確認 detach；請人工檢查。\n'
    ((list_rc == 0)) || printf '[PENDING] Mount list 尚未安全更新；請人工移除精確路徑，勿刪除其他項目。\n'
    warn "請依上述狀態人工處理；不要重複執行 zpool destroy。"
    return 2
}
# ------------------------------------------------------------
execute_pool_destroy() {
    local pool="$1"
    local delete_vhdx="${2:-0}"
    local -a vhdx_paths=()
    local _p=""
    local confirmation=""
    local destroy_output=""
    local expected_page83=""
    local destroy_rc=0
    local current_names=""
    local list_rc=0

    while IFS= builtin read -r _p; do
        [[ -n "$_p" ]] && vhdx_paths+=("$_p")
    done <<< "${POOL_VHDX_PATH[$pool]-}"

    section "DESTRUCTIVE OPERATION: zpool destroy $pool"

    if [[ "$delete_vhdx" != "0" && "$delete_vhdx" != "1" ]]; then
        warn "內部 Destroy 模式無效；拒絕執行。"
        return 1
    fi
    if [[ "${POOL_STATUS[$pool]-UNKNOWN}" != "VERIFIED" ||
          "${#vhdx_paths[@]}" -eq 0 ||
          "${POOL_VDEV_COUNT[$pool]-0}" -le 0 ||
          "${POOL_VERIFIED_COUNT[$pool]-0}" != "${POOL_VDEV_COUNT[$pool]-0}" ]]; then
        warn "Pool 未達完整 VERIFIED 條件，拒絕執行 Destroy。"
        return 1
    fi

    # Bash associative arrays reject an empty subscript. Resolve Page 83 only
    # after the verified mapping guard has established non-empty VHDX paths.
    for _p in "${vhdx_paths[@]}"; do
        if [[ -z "${VHDX_PAGE83[$_p]-}" ]]; then
            warn "找不到指定 VHDX 的 Page 83 身分資料（$_p），拒絕執行 Destroy。"
            return 1
        fi
    done

    local -A shared_vhdx_reason=()
    if declare -F inspect_parent_shared_usage >/dev/null 2>&1; then
        local _sp="" _usage=""
        for _p in "${vhdx_paths[@]}"; do
            _sp="$(find_parent_for_pool_vhdx "$pool" "$_p" 2>/dev/null || true)"
            if [[ -n "$_sp" ]] && _usage="$(inspect_parent_shared_usage "$pool" "$_sp")"; then
                shared_vhdx_reason["$_p"]="$_usage"
            fi
        done
    fi

    if [[ "$delete_vhdx" == "1" ]] && ((${#shared_vhdx_reason[@]} > 0)); then
        warn "偵測到目標 VHDX 尚有其他分割區使用中（SHARED），禁止執行「Destroy + 刪除 VHDX」："
        local _uline=""
        for _p in "${vhdx_paths[@]}"; do
            if [[ -n "${shared_vhdx_reason[$_p]-}" ]]; then
                printf '  VHDX: %s\n' "$_p"
                while IFS= builtin read -r _uline; do
                    [[ -n "$_uline" ]] && printf '    - %s\n' "$_uline"
                done <<< "${shared_vhdx_reason[$_p]}"
            fi
        done
        info "若僅需銷毀 ZFS Pool '$pool' 並保留磁碟與掛載，請改選「4) Destroy ZFS Pool（保留 VHDX）」。"
        return 1
    fi

    printf 'Pool name       : %s\n' "$pool"
    printf 'Pool GUID       : %s\n' "${POOL_GUID[$pool]-UNKNOWN}"
    printf 'Vdev count      : %s\n' "${POOL_VDEV_COUNT[$pool]-0}"
    if ((${#vhdx_paths[@]} == 1)); then
        printf 'VHDX path       : %s\n' "${vhdx_paths[0]}"
        printf 'VHDX Page83     : %s\n' "${VHDX_PAGE83[${vhdx_paths[0]}]-UNKNOWN}"
    else
        printf 'VHDX paths (%d)  :\n' "${#vhdx_paths[@]}"
        for _p in "${vhdx_paths[@]}"; do
            printf '  - %s (Page83: %s)\n' "$_p" "${VHDX_PAGE83[$_p]-UNKNOWN}"
        done
    fi
    printf '\n'
    warn "此操作會永久銷毀 ZFS pool '$pool' 及其資料。"
    if [[ "$delete_vhdx" == "1" ]]; then
        warn "本次選擇：Destroy Pool，並在清理成功及 Page83 再次吻合後刪除 VHDX。"
        for _p in "${vhdx_paths[@]}"; do
            warn "將刪除的 VHDX：$_p"
        done
    else
        info "本次選擇：Destroy Pool，但保留 VHDX 檔案。"
    fi
    if ((${#shared_vhdx_reason[@]} > 0)); then
        warn "偵測到共用磁碟（SHARED）：Destroy 成功後將保留共用 VHDX 掛載，不執行 unmount，也不會更動 /etc/wsl-vhd-mounts.list。"
    else
        info "Destroy 成功後會卸載指定 VHDX，並只從 /etc/wsl-vhd-mounts.list 移除對應路徑。"
    fi

    info "第一輪：執行唯讀 Destroy 前安全檢查。"
    if ! pre_destroy_safety_check "$pool"; then
        warn "安全檢查未通過，Destroy 已取消。"
        return 1
    fi

    printf '\n'
    if [[ "$delete_vhdx" == "1" ]]; then
        read -r -p "確定要銷毀 Pool '$pool' 並刪除上述 VHDX？ [y/N] " confirmation || confirmation=""
    else
        read -r -p "確定要銷毀 Pool '$pool'（保留 VHDX）？ [y/N] " confirmation || confirmation=""
    fi
    case "$confirmation" in
        y|Y|yes|YES) ;;
        *)
            info "使用者取消；未執行任何破壞性操作。"
            return 1
            ;;
    esac

    # Revalidate after yes/no confirmation, immediately before the destructive command.
    info "第二輪：確認後再次執行完整唯讀安全檢查。"
    if ! pre_destroy_safety_check "$pool"; then
        warn "第二輪安全檢查未通過，Destroy 已取消。"
        return 1
    fi

    printf '\n'
    warn "最後確認：即將執行 sudo zpool destroy '$pool'。"
    destroy_output="$(sudo zpool destroy "$pool" 2>&1)"
    destroy_rc=$?
    if [[ -n "$destroy_output" ]]; then
        printf '%s\n' "$destroy_output"
    fi

    # Verify actual pool presence independently of the command exit status.
    current_names="$(zpool list -H -o name 2>&1)"
    list_rc=$?
    if ((list_rc != 0)); then
        printf '[PARTIAL] zpool destroy exit code: %s\n' "$destroy_rc"
        warn "無法重新查詢 ZFS pool 清單，不能確認銷毀結果。"
        warn "請勿重複執行 Destroy；先人工確認 zpool list。"
        return 2
    fi

    if printf '%s\n' "$current_names" | awk -v p="$pool" '$0 == p {found=1} END {exit !found}'; then
        if ((destroy_rc == 0)); then
            warn "zpool destroy 回報成功，但 Pool 仍存在。"
        else
            warn "zpool destroy 失敗，且 Pool 仍存在。"
        fi
        return 1
    fi

    if ((destroy_rc != 0)); then
        warn "zpool destroy 回報非零，但 Pool 已不在清單中；結果需人工確認。"
        printf '[PARTIAL] Pool absence observed; command exit code was %s.\n' "$destroy_rc"
        return 2
    fi

    printf '\n'
    printf '[PASS] ZFS pool 已銷毀，且 zpool list 已確認該 Pool 不存在。\n'

    local cleanup_overall_rc=0 cleanup_one_rc=0 _uline=""
    for _p in "${vhdx_paths[@]}"; do
        if [[ -n "${shared_vhdx_reason[$_p]-}" ]]; then
            section "Post-destroy cleanup skipped (SHARED DISK)"
            info "保留共用 VHDX（未執行 unmount、未更動 /etc/ 清單、未刪檔）：$_p"
            while IFS= builtin read -r _uline; do
                [[ -n "$_uline" ]] && printf '  - 使用中分割區：%s\n' "$_uline"
            done <<< "${shared_vhdx_reason[$_p]}"
            continue
        fi
        cleanup_one_rc=0
        post_destroy_cleanup "$_p" "$delete_vhdx" "${VHDX_PAGE83[$_p]-}" || cleanup_one_rc=$?
        if ((cleanup_one_rc != 0)); then
            cleanup_overall_rc="$cleanup_one_rc"
        fi
    done
    return "$cleanup_overall_rc"
}
pool_menu() {
    local choice action pool selected_pool pool_rc

    while :; do
        refresh_known_pool_names || true
        if ((${#ZPOOL_NAMES[@]} == 0)); then
            warn "目前沒有可供選擇的 ZFS pool。"
            break
        fi

        printf '%-5s %-20s %-12s %-12s %-12s\n' \
            "NO." "POOL" "HEALTH" "VDEVS" "MAPPING"
        for i in "${!ZPOOL_NAMES[@]}"; do
            pool="${ZPOOL_NAMES[$i]}"
            printf '%-5s %-20s %-12s %-12s %-12s\n' \
                "$((i + 1))" "$pool" \
                "${POOL_HEALTH[$pool]-UNKNOWN}" \
                "${POOL_VDEV_COUNT[$pool]-0}" \
                "${POOL_STATUS[$pool]-UNKNOWN}"
        done

        printf '0     Exit\n\n'
        if ! read -r -p "請選擇要檢視／預覽的 pool [0-${#ZPOOL_NAMES[@]}]: " choice; then
            break
        fi
        [[ "$choice" == "0" ]] && break

        if [[ ! "$choice" =~ ^[0-9]+$ ]] ||
            ((choice < 1 || choice > ${#ZPOOL_NAMES[@]})); then
            warn "請輸入有效的選項。"
            continue
        fi

        selected_pool="${ZPOOL_NAMES[$((choice - 1))]}"
        while :; do
            pool_rc=0
            zpool_pool_exists "$selected_pool" || pool_rc=$?
            case "$pool_rc" in
                0) ;;
                1)
                    warn "Pool '$selected_pool' 已不存在；返回並更新 Pool 清單。"
                    break
                    ;;
                *)
                    warn "無法確認 Pool '$selected_pool' 是否存在；為避免使用過期資訊，返回 Pool 清單。"
                    break
                    ;;
            esac
            show_pool_details "$selected_pool"
            printf '\n1) 顯示 pool 詳細資訊\n'
            printf '2) 唯讀 destroy 操作預覽\n'
            printf '3) Destroy 前安全檢查（唯讀）\n'
            printf '4) Destroy ZFS Pool（保留 VHDX）\n'
            printf '5) Destroy ZFS Pool + 刪除 VHDX\n'
            printf '0) 返回 pool 清單\n'
            if ! read -r -p "請選擇 [0-5]: " action; then
                break
            fi

            case "$action" in
                1)
                    if ! show_pool_storage_snapshot "$selected_pool"; then
                        refresh_known_pool_names || true
                        break
                    fi
                    ;;
                2)
                    preview_selected_pool "$selected_pool"
                    ;;
                3)
                    pre_destroy_safety_check "$selected_pool" || true
                    ;;
                4)
                    execute_pool_destroy "$selected_pool" 0 || true
                    ;;
                5)
                    execute_pool_destroy "$selected_pool" 1 || true
                    ;;
                0)
                    break
                    ;;
                *)
                    warn "無效選項。"
                    ;;
            esac
        done
    done
}
