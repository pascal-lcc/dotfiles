#!/usr/bin/env bash
# Setup live disk identity snapshot, new disk identification, and pool target verification (extracted from setup-wsl-zpool.sh).

snapshot_live_disk_identities() {
    local disk_list device identity sha wwid byid

    declare -gA BASELINE_PAGE83=()
    declare -gA BASELINE_WWID=()

    disk_list="$(lsblk -dnpo NAME)" || {
        echo "[ERROR] 無法取得 attach 前的磁碟清單。" >&2
        return 1
    }

    while IFS= read -r device; do
        [[ -n "$device" ]] || continue

        identity="$(read_live_disk_identity "$device")" || {
            echo "[ERROR] 無法讀取既有磁碟身分：$device" >&2
            return 1
        }

        IFS='|' read -r sha wwid byid <<<"$identity"

        [[ "$device" == /dev/loop* ]] && continue
        if [[ -z "$sha" && -z "$wwid" ]]; then
            echo "[ERROR] 既有磁碟缺少 Page83 與 WWID：$device" >&2
            return 1
        fi

        [[ -n "$sha" ]] && BASELINE_PAGE83["${sha,,}"]=1
        [[ -n "$wwid" ]] && BASELINE_WWID["${wwid,,}"]=1
    done <<<"$disk_list"

    echo "[PASS] 已建立 attach 前磁碟身分基準。" >&2
}

identify_new_disk() {
    local disk_list device identity sha wwid byid
    local matched elapsed=0 candidate
    local -a candidates=()

    while ((elapsed <= 30)); do
        if command -v udevadm >/dev/null 2>&1; then
            udevadm settle 2>/dev/null || true
        fi

        disk_list="$(lsblk -dnpo NAME)" || return 1
        candidates=()

        while IFS= read -r device; do
            [[ -n "$device" ]] || continue

            identity="$(read_live_disk_identity "$device")" || continue
            IFS='|' read -r sha wwid byid <<<"$identity"

            [[ -n "$sha" || -n "$wwid" ]] || continue

            matched=0

            if [[ -n "$sha" ]]; then
                if [[ -n "${BASELINE_PAGE83[${sha,,}]:-}" ]]; then
                    matched=1
                elif [[ -n "$wwid" &&
                    -n "${BASELINE_WWID[${wwid,,}]:-}" ]]; then
                    echo "[ERROR] Page83 是新身分，但 WWID 與既有磁碟重複：$device" >&2
                    return 2
                fi
            elif [[ -n "$wwid" ]]; then
                [[ -n "${BASELINE_WWID[${wwid,,}]:-}" ]] && matched=1
            fi

            ((matched == 0)) && candidates+=("$device")
        done <<<"$disk_list"

        if ((${#candidates[@]} == 1)); then
            TARGET_DEV_PATH="${candidates[0]}"

            identity="$(read_live_disk_identity "$TARGET_DEV_PATH")" || return 1
            IFS='|' read -r sha wwid byid <<<"$identity"

            [[ -n "$sha" || -n "$wwid" ]] || {
                echo "[ERROR] 新磁碟缺少可靠身分：$TARGET_DEV_PATH" >&2
                return 2
            }

            FINAL_TARGET="$TARGET_DEV_PATH"
            for candidate in /dev/disk/by-id/scsi-*; do
                [[ -L "$candidate" ]] || continue
                if [[ "$(readlink -f "$candidate")" == "$(readlink -f "$TARGET_DEV_PATH")" ]]; then
                    FINAL_TARGET="$candidate"
                    break
                fi
            done

            echo "[+] 新磁碟：$TARGET_DEV_PATH"
            echo "[+] Page83 SHA256：${sha:--}"
            echo "[+] WWID：${wwid:--}"
            echo "[+] 穩定裝置路徑：$FINAL_TARGET"
            lsblk -dn -o NAME,SIZE,MODEL,SERIAL,WWN "$TARGET_DEV_PATH" || true
            return 0
        fi

        if ((${#candidates[@]} > 1)); then
            echo "[ERROR] 發現多顆不在 attach 前基準中的磁碟：" >&2
            printf '    %s\n' "${candidates[@]}" >&2
            echo "[PARTIAL] 無法唯一確認新 VHDX，拒絕猜測。" >&2
            return 2
        fi

        sleep 1
        elapsed=$((elapsed + 1))
    done

    echo "[ERROR] 等待 30 秒仍無法唯一辨識新磁碟。" >&2
    return 2
}

verify_pool_targets() {
    local i wanted_path map_byid map_wwid map_sha map_result
    local matched_count expected_real resolved_real
    local status nodes_output node sig_output
    local -a nodes=()

    section "FINAL DISK SAFETY CHECK"

    if ((${#FINAL_TARGETS[@]} == 0 || \
        ${#FINAL_TARGETS[@]} != ${#FINAL_WIN_PATHS[@]})); then
        echo "[ERROR] 目標磁碟與 VHDX 數量不一致。" >&2
        return 1
    fi

    command -v wipefs >/dev/null 2>&1 || {
        echo "[ERROR] 找不到 wipefs，無法檢查磁碟簽章。" >&2
        return 1
    }

    for ((i = 0; i < ${#FINAL_TARGETS[@]}; i++)); do
        wanted_path="${FINAL_WIN_PATHS[i]}"
        expected_real="$(readlink -f "${FINAL_TARGETS[i]}" 2>/dev/null)" || {
            echo "[ERROR] 無法解析目標裝置：${FINAL_TARGETS[i]}" >&2
            return 1
        }

        [[ -b "$expected_real" ]] || {
            echo "[ERROR] 目標不是有效 block device：$expected_real" >&2
            return 1
        }

        local page83_guid=""
        page83_guid="$(read_vhdx_file_page83_guid "$wanted_path" 2>/dev/null)" || {
            echo "[ERROR] 無法讀取 VHDX Page 83 身分：$wanted_path" >&2
            return 1
        }

        echo "[*] 重新驗證：$wanted_path (Page83=$page83_guid)"

        resolve_vhdx_page83_identity "$page83_guid"
        status="$RESOLVED_STATUS"

        if [[ "$status" != "ATTACHED" ]]; then
            echo "[ERROR] 磁碟身分驗證失敗：$wanted_path ($status)" >&2
            return 1
        fi

        resolved_real="$(readlink -f "$RESOLVED_DEVICE" 2>/dev/null)" || {
            echo "[ERROR] 無法解析重新辨識的裝置：$RESOLVED_DEVICE" >&2
            return 1
        }

        if [[ "$resolved_real" != "$expected_real" ]]; then
            echo "[ERROR] 磁碟身分與本次 attach 目標不一致。" >&2
            echo "        expected: $expected_real" >&2
            echo "        resolved: $resolved_real" >&2
            return 1
        fi

        echo "[PASS] Page83 / WWID 身分複驗：$expected_real"

        # Inspect the whole disk and all its partitions.
        nodes_output="$(lsblk -nrpo NAME "$expected_real")" || {
            echo "[ERROR] 無法列出磁碟及其分割區：$expected_real" >&2
            return 1
        }

        mapfile -t nodes <<<"$nodes_output"

        if ((${#nodes[@]} == 0)); then
            echo "[ERROR] 無法取得磁碟裝置清單：$expected_real" >&2
            return 1
        fi

        local mount_output parent_name
        mount_output="$(lsblk -nrpo MOUNTPOINTS "$expected_real")" || {
            echo "[ERROR] 無法檢查磁碟掛載狀態：$expected_real" >&2
            return 1
        }
        if [[ -n "${mount_output//[[:space:]]/}" ]]; then
            echo "[ERROR] 目標磁碟或分割區仍有掛載點：$expected_real" >&2
            printf '%s\n' "$mount_output" >&2
            return 1
        fi

        # Check holders on the whole disk and every partition.
        local node_name
        local -a holders=()

        for node in "${nodes[@]}"; do
            [[ -b "$node" ]] || {
                echo "[ERROR] 無效的 block device：$node" >&2
                return 1
            }

            node_name="${node##*/}"
            local had_nullglob=0
            shopt -q nullglob && had_nullglob=1
            shopt -s nullglob
            holders=("$BLOCK_SYSFS_ROOT/$node_name/holders/"*)
            ((had_nullglob)) || shopt -u nullglob

            if ((${#holders[@]} > 0)); then
                echo "[ERROR] 目標裝置仍被其他 block device 使用（holders）：$node" >&2
                printf '    %s\n' "${holders[@]}" >&2
                return 1
            fi
        done

        echo "[PASS] 磁碟及分割區均沒有 block device holders：$expected_real"

        # Refuse active swap on the target disk or any of its partitions.
        if [[ ! -r "$PROC_SWAPS_FILE" ]]; then
            echo "[ERROR] 無法讀取 /proc/swaps，拒絕繼續。" >&2
            return 1
        fi

        local swap_name swap_type swap_size swap_used swap_priority
        local swap_real node_real

        while read -r swap_name swap_type swap_size swap_used swap_priority; do
            [[ "$swap_name" == "Filename" ]] && continue
            [[ "$swap_name" == /dev/* ]] || continue

            swap_real="$(readlink -f -- "$swap_name" 2>/dev/null)" || {
                echo "[ERROR] 無法解析 active swap 裝置：$swap_name" >&2
                return 1
            }

            for node in "${nodes[@]}"; do
                node_real="$(readlink -f -- "$node" 2>/dev/null)" || {
                    echo "[ERROR] 無法解析目標裝置：$node" >&2
                    return 1
                }

                if [[ "$swap_real" == "$node_real" ]]; then
                    echo "[ERROR] 目標磁碟或分割區正在作為 swap 使用：$swap_name" >&2
                    echo "        resolved: $swap_real" >&2
                    return 1
                fi
            done
        done <"$PROC_SWAPS_FILE"

        echo "[PASS] 目標磁碟及分割區沒有 active swap：$expected_real"

        # Check existing signatures without modifying the devices.
        for node in "${nodes[@]}"; do
            sig_output="$(run_sudo wipefs --no-act --noheadings --output TYPE "$node" 2>&1)" || {
                echo "[ERROR] wipefs 唯讀檢查失敗：$node" >&2
                printf '%s\n' "$sig_output" >&2
                return 1
            }

            if [[ -n "${sig_output//[[:space:]]/}" ]]; then
                echo "[ERROR] 發現既有磁碟簽章：$node" >&2
                printf '%s\n' "$sig_output" >&2
                echo "[ERROR] 拒絕執行 zpool create，不會清除任何簽章。" >&2
                return 1
            fi
        done

        echo "[PASS] 磁碟及分割區未發現已知簽章：$expected_real"
    done

    echo "[PASS] 所有目標磁碟通過建立 Pool 前的安全檢查。"
    return 0
}
