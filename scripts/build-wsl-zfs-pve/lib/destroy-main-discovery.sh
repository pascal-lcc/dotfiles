#!/usr/bin/env bash
# Host, SCSI, VHDX Page 83, and ZFS pool discovery stage.

if [[ -n "${_LIB_DESTROY_MAIN_DISCOVERY_LOADED-}" ]]; then
    return 0
fi
_LIB_DESTROY_MAIN_DISCOVERY_LOADED=1

if [[ "${1-}" != "--self-test" ]]; then

section "Environment"

info "WSL distro: $DISTRO"
info "Linux kernel: $(uname -r)"
info "Current user: $(id -un)"
info "Date: $(date --iso-8601=seconds)"

section "Linux SCSI devices"

printf '%-8s %-8s %-8s %-12s %-38s %-20s\n' \
    "DEVICE" "HOST" "LUN" "SIZE" "WWID" "MODEL"

for sysdev in /sys/block/sd*; do
    [[ -e "$sysdev/device" ]] || continue

    dev="${sysdev##*/}"
    device_path="$(readlink -f "$sysdev/device" 2>/dev/null || true)"
    scsi_address="${device_path##*/}"

    host="unknown"
    lun="unknown"

    if [[ "$scsi_address" =~ ^([0-9]+):[0-9]+:[0-9]+:([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        lun="${BASH_REMATCH[2]}"
    fi

    wwid="$(cat "$sysdev/device/wwid" 2>/dev/null || echo unknown)"
    model="$(cat "$sysdev/device/model" 2>/dev/null | xargs || echo unknown)"
    size="$(lsblk -dn -o SIZE "/dev/$dev" 2>/dev/null | xargs || echo unknown)"

    printf '%-8s %-8s %-8s %-12s %-38s %-20s\n' \
        "/dev/$dev" "$host" "$lun" "$size" "$wwid" "$model"
done

section "Windows VHDX attachment information"

query_windows_events || true

# Read Page 83 from every unique active Hyper-V ADD VHDX path.
# Hyper-V attachment history is the inventory; wsl.conf is not authoritative.
declare -A VHDX_PAGE83=()
declare -A VHDX_PAGE83_STATUS=()
declare -A scanned_vhdx_paths=()

section "Windows VHDX Metadata Page 83"

for attachment_key in "${!HV_ATTACHMENT_STATE[@]}"; do
    [[ "${HV_ATTACHMENT_STATE[$attachment_key]}" == "ADD" ]] || continue
    vhdx_path="${HV_ATTACHMENT_PATH[$attachment_key]-}"
    [[ -n "$vhdx_path" ]] || continue
    [[ -z "${scanned_vhdx_paths[$vhdx_path]+x}" ]] || continue
    scanned_vhdx_paths["$vhdx_path"]=1

    printf '\n'
    info "Reading VHDX Page 83: $vhdx_path"
    vhdx_output="$(read_vhdx_page83 "$vhdx_path" 2>&1)"
    vhdx_rc=$?
    page83_record="$(printf '%s\n' "$vhdx_output" | tr -d '\r' | grep '^@@VHDX|' | tail -n 1 || true)"

    if [[ "$page83_record" =~ ^@@VHDX\|OK\|([[:xdigit:]]{32})$ ]]; then
        VHDX_PAGE83["$vhdx_path"]="${BASH_REMATCH[1],,}"
        VHDX_PAGE83_STATUS["$vhdx_path"]="OK"
        info "Page 83: ${VHDX_PAGE83[$vhdx_path]}"
    else
        VHDX_PAGE83["$vhdx_path"]=""
        VHDX_PAGE83_STATUS["$vhdx_path"]="ERROR"
        warn "無法讀取此 VHDX 的 Page 83。"
        printf '%s\n' "$vhdx_output" | grep -v '^@@VHDX|' || true
        [[ -n "$page83_record" ]] && warn "$page83_record"
        [[ "$vhdx_rc" -eq 0 ]] || warn "PowerShell exit code: $vhdx_rc"
    fi
done

if ((${#scanned_vhdx_paths[@]} == 0)); then
    info "沒有可供讀取的 Hyper-V ADD VHDX 路徑。"
fi

section "ZFS pools"

ZPOOL_NAMES=()
declare -A POOL_STATUS=()
declare -A POOL_VDEV_COUNT=()
declare -A POOL_MAPPED_COUNT=()
declare -A POOL_VERIFIED_COUNT=()
declare -A POOL_VHDX_PATH=()
declare -A POOL_HEALTH=()
declare -A POOL_GUID=()
declare -A POOL_VDEV_PATHS=()
declare -A POOL_VDEV_PARENT=()
declare -A POOL_HV_ATTACHMENT_KEY=()

# ------------------------------------------------------------
# Build Linux SCSI device lookup
# ------------------------------------------------------------

declare -A SCSI_HOST=()
declare -A SCSI_LUN=()
declare -A SCSI_WWID=()
declare -A SCSI_VMBUS_GUID=()

# SCSI VPD Page 0x83
declare -A SCSI_VPD83_T10=()
declare -A SCSI_VPD83_NAA=()
declare -A SCSI_VPD83_STATUS=()
declare -A SCSI_VPD83_RAW_SHA=()

for sysdev in /sys/block/sd*; do
    [[ -e "$sysdev/device" ]] || continue

    dev="${sysdev##*/}"
    device_path="$(readlink -f "$sysdev/device" 2>/dev/null || true)"
    scsi_address="${device_path##*/}"

    [[ "$scsi_address" =~ ^([0-9]+):[0-9]+:[0-9]+:([0-9]+)$ ]] || continue

    host="${BASH_REMATCH[1]}"
    lun="${BASH_REMATCH[2]}"
    wwid="$(cat "$sysdev/device/wwid" 2>/dev/null || true)"

    vmbus_guid=""
    if [[ "$device_path" =~ (MSFT1000:00|VMBUS:00)/([[:xdigit:]-]+)/host ]]; then
        vmbus_guid="${BASH_REMATCH[1],,}"
    fi

    SCSI_HOST["$dev"]="$host"
    SCSI_LUN["$dev"]="$lun"
    SCSI_WWID["$dev"]="${wwid#naa.}"
    SCSI_VMBUS_GUID["$dev"]="$vmbus_guid"

    # ----------------------------------------------------------
    # Read SCSI VPD Page 0x83
    # ----------------------------------------------------------

    vpd_file="$sysdev/device/vpd_pg83"

    vpd_hex=""
    t10_id=""
    naa_id=""
    vpd_status="MISSING"

    if [[ -r "$vpd_file" ]]; then

        if vpd_hex="$(
            od -An -v -tx1 "$vpd_file" 2>/dev/null |
                tr -d '[:space:]'
        )" && [[ -n "$vpd_hex" ]]; then

            vpd_hex="${vpd_hex,,}"

            if [[ "$vpd_hex" =~ ^0083([0-9a-f]{4}) ]]; then

                page_len=$((16#${BASH_REMATCH[1]}))
                total_bytes=$((4 + page_len))
                total_hex_len=$((total_bytes * 2))

                if ((${#vpd_hex} >= total_hex_len)); then

                    offset=8
                    valid=1

                    while ((offset / 2 + 4 <= total_bytes)); do

                        desc_byte1=$((16#${vpd_hex:$((offset + 2)):2}))
                        desc_len=$((16#${vpd_hex:$((offset + 6)):2}))

                        desc_type=$((desc_byte1 & 15))
                        desc_assoc=$(((desc_byte1 >> 4) & 3))

                        desc_total_chars=$(((4 + desc_len) * 2))

                        if ((offset + desc_total_chars > total_hex_len)); then
                            valid=0
                            break
                        fi

                        # T10 Vendor ID descriptor:
                        # Association = Logical Unit
                        # Length = 24
                        # Vendor ID = MSFT
                        if ((desc_assoc == 0 && \
                            desc_type == 1 && \
                            desc_len == 24)); then

                            vendor_hex="${vpd_hex:$((offset + 8)):16}"

                            if [[ "$vendor_hex" == "4d53465420202020" ]]; then
                                t10_id="${vpd_hex:$((offset + 24)):32}"
                            fi

                        # NAA descriptor:
                        # Association = Logical Unit
                        # Designator type = 3
                        # Length = 16
                        elif ((desc_assoc == 0 && \
                            desc_type == 3 && \
                            desc_len == 16)); then

                            naa_id="${vpd_hex:$((offset + 8)):32}"
                        fi

                        offset=$((offset + desc_total_chars))
                    done

                    if ((valid == 1)); then
                        if [[ -n "$t10_id" || -n "$naa_id" ]]; then
                            vpd_status="OK"
                        else
                            vpd_status="NO_MATCHING_DESIGNATOR"
                        fi
                    else
                        vpd_status="INVALID_DESCRIPTOR"
                    fi

                else
                    vpd_status="TRUNCATED"
                fi

            else
                vpd_status="INVALID_HEADER"
            fi
        else
            vpd_status="READ_ERROR"
        fi
    fi

    SCSI_VPD83_T10["$dev"]="$t10_id"
    SCSI_VPD83_NAA["$dev"]="$naa_id"
    SCSI_VPD83_STATUS["$dev"]="$vpd_status"
    SCSI_VPD83_RAW_SHA["$dev"]="$(sha256sum "$vpd_file" 2>/dev/null | awk '{print $1}')"

done

# ------------------------------------------------------------
# Display Linux SCSI VPD Page 0x83
# ------------------------------------------------------------

section "Linux SCSI VPD Page 0x83"

printf '%-8s %-22s %-38s %-12s\n' \
    "DEVICE" "STATUS" "T10 PAGE83 DATA" "NAA"

for dev in "${!SCSI_HOST[@]}"; do

    printf '%-8s %-22s %-38s %-12s\n' \
        "/dev/$dev" \
        "${SCSI_VPD83_STATUS[$dev]-UNKNOWN}" \
        "${SCSI_VPD83_T10[$dev]:-unknown}" \
        "${SCSI_VPD83_NAA[$dev]:-unknown}"

done

# ------------------------------------------------------------
# Scan all ZFS pools
# ------------------------------------------------------------

if ! command -v zpool >/dev/null 2>&1; then
    warn "找不到 zpool command。"
else
    info "Scanning all ZFS pools..."

    if mapfile -t ZPOOL_NAMES < <(zpool list -H -o name 2>/dev/null); then
        :
    else
        warn "無法取得 ZFS pool 清單。"
    fi

    if [[ ${#ZPOOL_NAMES[@]} -eq 0 ]]; then
        warn "目前沒有找到任何 ZFS pool。"
    else
        printf '\n'
        printf '%-5s %-20s\n' "NO." "POOL"

        for i in "${!ZPOOL_NAMES[@]}"; do
            printf '%-5s %-20s\n' "$((i + 1))" "${ZPOOL_NAMES[$i]}"
        done

        section "ZFS pool → VHDX mapping"

        for pool in "${ZPOOL_NAMES[@]}"; do
            echo
            info "Analyzing pool: $pool"

            # Pool-level mapping aggregation.
            pool_vdev_count=0
            pool_mapped_count=0
            pool_verified_count=0
            pool_status="CANDIDATE"
            pool_vdev_paths=""
            declare -A pool_vhdx_paths=()
            declare -A pool_hv_attachment_keys=()

            status_output="$(sudo zpool status -P "$pool" 2>&1)"
            status_rc=$?
            pool_guid="$(sudo zpool get -H -o value guid "$pool" 2>/dev/null | tr -d '\r' | head -n 1)"

            if [[ "$status_rc" -ne 0 || ! "$pool_guid" =~ ^[0-9]+$ ]]; then
                warn "無法讀取 $pool 的 ZFS 狀態或 GUID。"
                POOL_STATUS["$pool"]="UNKNOWN"
                POOL_VDEV_COUNT["$pool"]=0
                POOL_MAPPED_COUNT["$pool"]=0
                POOL_VERIFIED_COUNT["$pool"]=0
                POOL_VHDX_PATH["$pool"]=""
                POOL_HEALTH["$pool"]="UNKNOWN"
                POOL_GUID["$pool"]=""
                POOL_VDEV_PATHS["$pool"]=""
                POOL_HV_ATTACHMENT_KEY["$pool"]=""
                continue
            fi

            vdev_list="$(printf '%s\n' "$status_output" | awk '
                BEGIN { in_cfg = 0 }
                /^[[:space:]]*config:/ { in_cfg = 1; next }
                in_cfg && /^[[:space:]]*errors:/ { exit }
                in_cfg && $1 ~ /^\// { print $1 }
            ')"

            while IFS= builtin read -r vdev_path; do
                [[ -n "$vdev_path" ]] || continue
                pool_vdev_paths+="${vdev_path}"$'\n'

                ((pool_vdev_count += 1))

                if [[ ! "$vdev_path" =~ ^/dev/ ]]; then
                    warn "$pool: 不支援的 vdev 路徑: $vdev_path"
                    pool_status="UNKNOWN"
                    continue
                fi

                parent_name="$(lsblk -ndo PKNAME "$vdev_path" 2>/dev/null | head -n 1)"
                if [[ -z "$parent_name" && "$(lsblk -ndo TYPE "$vdev_path" 2>/dev/null | head -n 1)" == "disk" ]]; then
                    parent_name="$(lsblk -ndo KNAME "$vdev_path" 2>/dev/null | head -n 1)"
                fi

                if [[ -z "$parent_name" ]]; then
                    warn "$pool: 無法辨識 vdev parent: $vdev_path"
                    pool_status="UNKNOWN"
                    continue
                fi

                POOL_VDEV_PARENT["$pool|$vdev_path"]="$parent_name"

                linux_wwid="${SCSI_WWID[$parent_name]-}"
                linux_host="${SCSI_HOST[$parent_name]-}"
                linux_lun="${SCSI_LUN[$parent_name]-}"
                linux_guid="${SCSI_VMBUS_GUID[$parent_name]-}"

                printf '  ZFS vdev       : %s\n' "$vdev_path"
                printf '  Parent device  : /dev/%s\n' "$parent_name"
                printf '  Linux WWID     : %s\n' "${linux_wwid:-unknown}"
                printf '  Linux VMBUS    : %s\n' "${linux_guid:-unknown}"
                printf '  Linux LUN      : %s\n' "${linux_lun:-unknown}"
                printf '  Linux SCSI Host: %s\n' "${linux_host:-unknown}"

                if [[ -z "$linux_wwid" || -z "$linux_lun" || -z "$linux_guid" ]]; then
                    warn "$pool: 無法完整讀取 Linux sysfs 身分（WWID/VMBUS/LUN）。"
                    pool_status="UNKNOWN"
                    continue
                fi

                vdev_path_wwid=""
                if [[ "$vdev_path" =~ /(scsi-3|wwn-0x)([[:xdigit:]]+)(-part[0-9]+)?$ ]]; then
                    vdev_path_wwid="${BASH_REMATCH[2],,}"
                fi
                if [[ -n "$vdev_path_wwid" && "$vdev_path_wwid" != "$linux_wwid" ]]; then
                    warn "$pool: ZFS vdev path WWID 與 Linux WWID 不一致。"
                    pool_status="UNKNOWN"
                    continue
                fi

                # Resolve by the actual SCSI Page 83 identity across every
                # active Hyper-V ADD path. Controller/Attachment numbers are
                # historical metadata and are not assumed to equal Host/LUN.
                linux_t10="${SCSI_VPD83_T10[$parent_name]-}"
                matched_attachment=""
                matched_attachment_key=""
                vhdx_path=""

                if find_vhdx_by_page83 "$linux_t10"; then
                    vhdx_path="$PAGE83_MATCH_PATH"
                    matched_attachment_key="$PAGE83_MATCH_KEY"
                    matched_attachment="${matched_attachment_key#*:}"
                    [[ -n "$matched_attachment_key" ]] && \
                        pool_hv_attachment_keys["$matched_attachment_key"]=1
                    ((pool_verified_count += 1))
                    info "$pool: VHDX Page 83 exactly matches Linux T10 Page 83."
                else
                    mapping_rc=$?
                    if [[ "$mapping_rc" -eq 2 ]]; then
                        warn "$pool: 多個不同 VHDX 的 Page 83 同時匹配此 SCSI 裝置；映射不唯一。"
                    else
                        warn "$pool: 所有 Hyper-V ADD VHDX 中都找不到相符的 Page 83。"
                    fi
                    pool_status="UNKNOWN"
                    continue
                fi

                printf '  Hyper-V attachment key: %s (supplemental)\n' \
                    "${matched_attachment_key:-MULTIPLE/UNKNOWN}"
                printf '  VHDX path             : %s\n' "$vhdx_path"
                info "$pool: VHDX mapping verified by Page 83 identity."

                ((pool_mapped_count += 1))
                pool_vhdx_paths["$vhdx_path"]=1

            done <<<"$vdev_list"
            # Finalize pool-level mapping status.
            if ((pool_vdev_count == 0)); then
                pool_status="UNKNOWN"
                warn "$pool: 找不到任何可辨識的 vdev path。"

            elif [[ "$pool_status" == "UNKNOWN" || "$pool_status" == "AMBIGUOUS" ]]; then
                :
            elif ((pool_mapped_count != pool_vdev_count)); then
                pool_status="UNKNOWN"
            elif ((pool_verified_count == pool_vdev_count && ${#pool_vhdx_paths[@]} >= 1 && ${#pool_vhdx_paths[@]} <= pool_vdev_count)); then
                pool_status="VERIFIED"
            elif ((${#pool_vhdx_paths[@]} > 1)); then
                pool_status="AMBIGUOUS"
            elif ((${#pool_vhdx_paths[@]} == 1)); then
                pool_status="CANDIDATE"
            else
                pool_status="UNKNOWN"
            fi

            pool_path_summary=""
            if ((${#pool_vhdx_paths[@]} == 1)); then
                for vhdx_path in "${!pool_vhdx_paths[@]}"; do
                    pool_path_summary="$vhdx_path"
                done
            elif ((${#pool_vhdx_paths[@]} > 1)) && [[ "$pool_status" == "VERIFIED" ]]; then
                pool_path_summary="$(printf '%s\n' "${!pool_vhdx_paths[@]}" | sort)"
            fi

            POOL_STATUS["$pool"]="$pool_status"
            POOL_VDEV_COUNT["$pool"]="$pool_vdev_count"
            POOL_MAPPED_COUNT["$pool"]="$pool_mapped_count"
            POOL_VERIFIED_COUNT["$pool"]="$pool_verified_count"
            POOL_VHDX_PATH["$pool"]="$pool_path_summary"
            POOL_GUID["$pool"]="$pool_guid"
            POOL_VDEV_PATHS["$pool"]="$pool_vdev_paths"
            POOL_HV_ATTACHMENT_KEY["$pool"]=""
            if ((${#pool_hv_attachment_keys[@]} == 1)); then
                for attachment_key in "${!pool_hv_attachment_keys[@]}"; do
                    POOL_HV_ATTACHMENT_KEY["$pool"]="$attachment_key"
                done
            fi
            POOL_HEALTH["$pool"]="$(zpool list -H -o health "$pool" 2>/dev/null | head -n 1)"
            [[ -n "${POOL_HEALTH[$pool]}" ]] || POOL_HEALTH["$pool"]="UNKNOWN"

            echo
            info "Pool mapping summary: $pool"
            printf '  Vdev count      : %s\n' "$pool_vdev_count"
            printf '  Mapped count    : %s\n' "$pool_mapped_count"
            printf '  Page83 verified : %s\n' "$pool_verified_count"
            printf '  Mapping status  : %s\n' "$pool_status"

            if ((${#pool_vhdx_paths[@]} == 1)); then
                for vhdx_path in "${!pool_vhdx_paths[@]}"; do
                    printf '  VHDX path      : %s\n' "$vhdx_path"
                done
            elif ((${#pool_vhdx_paths[@]} > 1)); then
                if [[ "$pool_status" == "VERIFIED" ]]; then
                    info "$pool: 多顆 vdev 均已通過 Page 83 驗證，對應 VHDX 清單："
                else
                    warn "$pool: vdev 對應到多個不同的 VHDX。"
                fi
                while IFS= read -r vhdx_path; do
                    [[ -n "$vhdx_path" ]] || continue
                    printf '    - %s\n' "$vhdx_path"
                done < <(printf '%s\n' "${!pool_vhdx_paths[@]}" | sort)
            fi
        done
    fi
fi

fi # end normal discovery; --self-test skips all host discovery
