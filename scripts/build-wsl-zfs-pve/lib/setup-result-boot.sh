#!/usr/bin/env bash
# WSL boot mount registration and final result summary helpers (extracted from setup-wsl-zpool.sh).

run_setup_boot_and_result() {
    # ------------------------------------------------------------
    # 6. Register all VHDXs + preserve the shared boot helper.
    # Registration is one atomic metadata operation for the path list.
    # ------------------------------------------------------------
    section "REGISTER VHDX PATHS AND UPDATE WSL BOOT"
    echo "[*] Mount list：${VHDX_MOUNT_LIST}"
    echo "[*] Shared helper：${VHDX_MOUNT_HELPER}"
    echo "[*] /etc/wsl.conf：${WSL_CONF_PATH}"
    register_vhdx_boot_mount "${FINAL_WIN_PATHS[@]}" || exit $?

    section "RESULT"
    if (( CREATE_DISK_ONLY == 0 )); then
        echo "[+] Pool：${POOL_NAME}"
        echo "[+] Topology：${TOPOLOGY}"
    else
        echo "[+] Standalone disks：${#FINAL_WIN_PATHS[@]}（未建立 ZFS Pool）"
    fi
    if (( USE_EXISTING == 1 )); then
        echo "[+] 每顆 VHDX：使用既有磁碟容量（未建立新 VHDX）"
        for target in "${FINAL_TARGETS[@]}"; do
            printf '    %s：' "$target"
            lsblk -dn -o SIZE "$target" 2>/dev/null || echo "unknown"
        done
    else
        echo "[+] 每顆 VHDX：${DISK_SIZE}"
    fi
    echo "[+] VHDX 數量：${#FINAL_WIN_PATHS[@]}"
    printf '    %s\n' "${FINAL_WIN_PATHS[@]}"
    echo "[+] Mount list：${VHDX_MOUNT_LIST}"
    echo "[+] Shared helper：${VHDX_MOUNT_HELPER}"
    echo "[+] 下次啟動 WSL 時，/etc/wsl.conf 會執行共用 helper。"
    echo "[!] 本程式沒有 export、destroy 或 force-overwrite 任何既有 pool。"
}
