#!/usr/bin/env bash
# Mount namespace discovery, plan formatting, and unmount helpers (extracted from zfs-destroy-ns.sh).

decode_mountinfo_path() {
    printf -v DECODED_MOUNTPOINT '%b' "$1"
}

# Read Linux task state from /proc/PID/stat.
# The comm field is parenthesized and may itself contain spaces or ')', so
# strip through the final ') ' before reading field 3 (task state).
read_proc_state() {
    local proc_dir="$1"
    local stat_line rest

    [[ -r "$proc_dir/stat" ]] || return 1
    IFS= read -r stat_line < "$proc_dir/stat" || return 1
    rest="${stat_line##*) }"
    [[ "$rest" != "$stat_line" && -n "$rest" ]] || return 1
    printf '%s\n' "${rest%% *}"
}

# Scan every visible process mount table for ZFS sources in the destroy set.
# Output plan rows: namespace, representative PID, mount ID, escaped mountpoint, source.
# Return 0=no matches, 1=matches found, 2=scan incomplete.
scan_mount_namespaces() {
    local output_file="$1"
    local plan_file="$2"
    local dataset_file="$LOG_DIR/.mount-scan-datasets.txt"
    local raw_plan="$LOG_DIR/.mount-scan-plan-raw.tsv"
    local proc pid ns state tmp_matches mount_id escaped_mp fstype source key
    local scanned=0 vanished=0 dead_skipped=0 unreadable=0 matched_pids=0
    local -A seen_mount_entries=() seen_namespaces=()

    : >"$output_file" || return 2
    : >"$plan_file" || return 2
    : >"$dataset_file" || return 2
    : >"$raw_plan" || return 2
    printf '%s\n' "${MANIFEST_DATASETS[@]}" >"$dataset_file" || return 2

    {
        echo "Time: $(date --iso-8601=seconds)"
        echo "Method: scan /proc/PID/mountinfo across visible mount namespaces"
        echo "Scope: ZFS filesystem/volume objects in native destroy manifest"
        echo "Matching: exact planned ZFS source or descendant of planned dataset"
        echo
    } >>"$output_file"

    for proc in /proc/[0-9]*; do
        [[ -d "$proc" ]] || continue
        pid="${proc##*/}"

        # Zombie/dead tasks have already released their mm/files/nsproxy and
        # cannot retain a mount namespace. Their /proc/PID/mountinfo commonly
        # fails with EINVAL; treating that as an unreadable live namespace is
        # a false positive (for example, PID 11 [sh] <defunct> in this WSL host).
        state="$(read_proc_state "$proc" 2>/dev/null || true)"
        if [[ "$state" == "Z" || "$state" == "X" ]]; then
            ((dead_skipped++))
            printf 'SKIP dead/zombie PID=%s STATE=%s (no live mount namespace)\n' \
                "$pid" "$state" >>"$output_file"
            continue
        fi

        ns="$(readlink "$proc/ns/mnt" 2>/dev/null || true)"
        if [[ -z "$ns" ]]; then
            if [[ ! -d "$proc" ]]; then
                ((vanished++))
            else
                # Recheck state to tolerate exit-to-zombie between the first
                # stat read and the namespace symlink lookup.
                state="$(read_proc_state "$proc" 2>/dev/null || true)"
                if [[ "$state" == "Z" || "$state" == "X" ]]; then
                    ((dead_skipped++))
                    printf 'SKIP dead/zombie PID=%s STATE=%s (no live mount namespace)\n' \
                        "$pid" "$state" >>"$output_file"
                else
                    ((unreadable++))
                    printf 'UNREADABLE namespace PID=%s STATE=%s (process still present)\n' \
                        "$pid" "${state:-unknown}" >>"$output_file"
                fi
            fi
            continue
        fi

        tmp_matches="$LOG_DIR/.mount-match-${pid}.tmp"
        if awk -v dataset_file="$dataset_file" '
            BEGIN {
                while ((getline d < dataset_file) > 0) {
                    if (d != "") wanted[d] = 1
                }
                close(dataset_file)
            }
            {
                for (i = 7; i <= NF; i++) {
                    if ($i == "-") {
                        fstype = $(i + 1)
                        source = $(i + 2)
                        if (fstype == "zfs") {
                            for (d in wanted) {
                                if (source == d || index(source, d "/") == 1) {
                                    printf "%s\t%s\t%s\t%s\n", $1, $5, fstype, source
                                    break
                                }
                            }
                        }
                        break
                    }
                }
            }
        ' "$proc/mountinfo" >"$tmp_matches" 2>/dev/null; then
            ((scanned++))
        else
            rm -f -- "$tmp_matches"
            if [[ ! -d "$proc" ]]; then
                ((vanished++))
            else
                # The task may have become a zombie after namespace lookup but
                # before mountinfo was opened. Recheck before classifying it as
                # a genuinely unreadable live process.
                state="$(read_proc_state "$proc" 2>/dev/null || true)"
                if [[ "$state" == "Z" || "$state" == "X" ]]; then
                    ((dead_skipped++))
                    printf 'SKIP dead/zombie PID=%s STATE=%s (mountinfo unavailable after exit)\n' \
                        "$pid" "$state" >>"$output_file"
                else
                    ((unreadable++))
                    printf 'UNREADABLE mountinfo PID=%s NS=%s STATE=%s (process still present)\n' \
                        "$pid" "$ns" "${state:-unknown}" >>"$output_file"
                fi
            fi
            continue
        fi

        if [[ -s "$tmp_matches" ]]; then
            ((matched_pids++))
            seen_namespaces["$ns"]=1
            {
                echo
                echo "PID=$pid NS=$ns"
                ps -p "$pid" -o pid,ppid,user,comm,args 2>/dev/null || true
            } >>"$output_file"

            while IFS=$'\t' read -r mount_id escaped_mp fstype source; do
                [[ -n "$source" ]] || continue
                key="${ns}"$'\034'"${mount_id}"$'\034'"${escaped_mp}"$'\034'"${source}"
                if [[ -z "${seen_mount_entries[$key]+x}" ]]; then
                    seen_mount_entries["$key"]=1
                    printf '%s\t%s\t%s\t%s\t%s\n' \
                        "$ns" "$pid" "$mount_id" "$escaped_mp" "$source" >>"$raw_plan"
                fi
                printf 'MOUNT_ID=%s TARGET=%s SOURCE=%s FSTYPE=%s\n' \
                    "$mount_id" "$escaped_mp" "$source" "$fstype" >>"$output_file"
            done <"$tmp_matches"
        fi
        rm -f -- "$tmp_matches"
    done

    # Unmount children before parent mountpoints, within each namespace.
    if [[ -s "$raw_plan" ]]; then
        awk -F '\t' '{ p=$4; depth=gsub(/\//, "/", p); print depth "\t" $0 }' "$raw_plan" |
            sort -t $'\t' -k1,1nr |
            cut -f2- >"$plan_file" || return 2
    fi

    local planned_mounts
    planned_mounts="$(wc -l <"$plan_file" | tr -d ' ')"

    {
        echo
        echo "Readable mountinfo scanned: $scanned"
        echo "Processes vanished during scan: $vanished"
        echo "Zombie/dead processes skipped: $dead_skipped"
        echo "Unreadable/incomplete live process entries: $unreadable"
        echo "PIDs with matching ZFS mounts: $matched_pids"
        echo "Unique namespaces with matching ZFS mounts: ${#seen_namespaces[@]}"
        echo "Unique ZFS mount entries to unmount: $planned_mounts"
        echo
        echo "Namespace unmount plan (one row per mount entry):"
        while IFS=$'\t' read -r plan_ns plan_pid plan_id plan_mp plan_source; do
            [[ -n "$plan_ns" ]] || continue
            printf 'NS=%s PID=%s MOUNT_ID=%s TARGET=%s SOURCE=%s\n' \
                "$plan_ns" "$plan_pid" "$plan_id" "$plan_mp" "$plan_source"
        done <"$plan_file"
        echo
        echo "NOTE: /proc scanning sees namespaces attached to visible processes."
        echo "A namespace kept alive only by an nsfs handle may not have a PID here."
    } >>"$output_file"

    echo "mount-namespaces.txt saved"
    echo "Matching PIDs: $matched_pids"
    echo "Matching namespaces: ${#seen_namespaces[@]}"
    echo "Mount entries requiring umount: $planned_mounts"
    echo "Unreadable/incomplete entries: $unreadable"

    rm -f -- "$dataset_file" "$raw_plan"

    if ((unreadable > 0 || scanned == 0)); then
        echo "BLOCK: mount namespace scan was incomplete."
        return 2
    fi
    if ((planned_mounts > 0)); then
        return 1
    fi
    return 0
}

print_namespace_unmount_plan() {
    local plan_file="$1"
    local ns pid mount_id escaped_mp source comm
    local count=0

    while IFS=$'\t' read -r ns pid mount_id escaped_mp source; do
        [[ -n "$ns" ]] || continue
        decode_mountinfo_path "$escaped_mp"
        comm="$(ps -p "$pid" -o comm= 2>/dev/null || true)"
        comm="${comm#"${comm%%[![:space:]]*}"}"
        count=$((count + 1))
        printf '  %2d. NS=%s PID=%s PROCESS=%q SOURCE=%s TARGET=%q\n' \
            "$count" "$ns" "$pid" "$comm" "$source" "$DECODED_MOUNTPOINT"
    done <"$plan_file"
    ((count > 0)) || echo "  (no namespace mounts found)"
}

find_pid_for_namespace() {
    local wanted_ns="$1"
    local preferred_pid="$2"
    local proc pid current_ns

    if [[ -r "/proc/$preferred_pid/ns/mnt" ]]; then
        current_ns="$(readlink "/proc/$preferred_pid/ns/mnt" 2>/dev/null || true)"
        if [[ "$current_ns" == "$wanted_ns" ]]; then
            printf '%s\n' "$preferred_pid"
            return 0
        fi
    fi

    for proc in /proc/[0-9]*; do
        [[ -r "$proc/ns/mnt" ]] || continue
        current_ns="$(readlink "$proc/ns/mnt" 2>/dev/null || true)"
        if [[ "$current_ns" == "$wanted_ns" ]]; then
            pid="${proc##*/}"
            printf '%s\n' "$pid"
            return 0
        fi
    done
    return 1
}

# Return 0=matching mount still present, 1=mount absent, 2=namespace/proc unreadable.
namespace_mount_present() {
    local pid="$1"
    local wanted_ns="$2"
    local escaped_mp="$3"
    local source="$4"
    local current_ns

    [[ -r "/proc/$pid/ns/mnt" && -r "/proc/$pid/mountinfo" ]] || return 2
    current_ns="$(readlink "/proc/$pid/ns/mnt" 2>/dev/null || true)"
    [[ "$current_ns" == "$wanted_ns" ]] || return 2

    awk -v mp="$escaped_mp" -v src="$source" '
        $5 == mp {
            for (i = 7; i <= NF; i++) {
                if ($i == "-") {
                    if ($(i + 1) == "zfs" && $(i + 2) == src) found = 1
                    break
                }
            }
        }
        END { exit(found ? 0 : 1) }
    ' "/proc/$pid/mountinfo" 2>/dev/null
}

# Enter each affected mount namespace and use an ordinary umount. No -l/-f.
# Stops on first failure; already-completed unmounts are logged and not rolled back.
unmount_namespace_plan() {
    local plan_file="$1"
    local log_file="$2"
    local ns preferred_pid mount_id escaped_mp source pid mountpoint
    local index=0 rc present_rc

    : >"$log_file" || return 1

    while IFS=$'\t' read -r ns preferred_pid mount_id escaped_mp source; do
        [[ -n "$ns" ]] || continue
        index=$((index + 1))

        pid="$(find_pid_for_namespace "$ns" "$preferred_pid")" || {
            echo "FAIL: no live PID remains in namespace $ns" | tee -a "$log_file"
            return 1
        }

        if namespace_mount_present "$pid" "$ns" "$escaped_mp" "$source"; then
            :
        else
            present_rc=$?
            if ((present_rc == 1)); then
                echo "PASS: mount already disappeared (possibly propagated): NS=$ns SOURCE=$source" | tee -a "$log_file"
                continue
            fi
            echo "FAIL: cannot revalidate mount in namespace $ns" | tee -a "$log_file"
            return 1
        fi

        decode_mountinfo_path "$escaped_mp"
        mountpoint="$DECODED_MOUNTPOINT"
        local action_file="$LOG_DIR/ns-unmount-${index}.txt"

        echo
        echo "[$index] Unmount in namespace $ns (representative PID $pid)"
        print_command "$NSENTER_BIN" --target "$pid" --mount --root -- "$UMOUNT_BIN" -- "$mountpoint"

        if "$NSENTER_BIN" --target "$pid" --mount --root -- \
            "$UMOUNT_BIN" -- "$mountpoint" >"$action_file" 2>&1; then
            rc=0
        else
            rc=$?
        fi

        {
            echo "NS=$ns PID=$pid MOUNT_ID=$mount_id SOURCE=$source TARGET=$mountpoint"
            echo "Exit status: $rc"
            cat "$action_file"
        } >>"$log_file"

        if ((rc != 0)); then
            echo "FAIL: normal umount failed; no lazy/force fallback will be attempted."
            tail -n 8 "$action_file" 2>/dev/null || true
            return 1
        fi

        if namespace_mount_present "$pid" "$ns" "$escaped_mp" "$source"; then
            echo "FAIL: mount still exists after umount: NS=$ns TARGET=$mountpoint SOURCE=$source"
            return 1
        else
            present_rc=$?
            if ((present_rc != 1)); then
                echo "FAIL: unable to verify unmount in namespace $ns"
                return 1
            fi
        fi

        echo "PASS: unmounted $source at $mountpoint in $ns"
    done <"$plan_file"

    return 0
}

# Stable signature ignores the representative PID but detects namespace,
# mount ID, mountpoint or ZFS source changes while awaiting confirmation.
normalize_unmount_plan() {
    local input_file="$1"
    local output_file="$2"
    awk -F '\t' 'NF >= 5 { print $1 "\t" $3 "\t" $4 "\t" $5 }' "$input_file" |
        sort >"$output_file"
}

# After namespace cleanup, confirm every target filesystem is unmounted in
# the caller's view and no network share property remains enabled.
check_post_unmount_state() {
    local output_file="$1"
    local dataset object_type mounted sharenfs sharesmb blocked=0

    : >"$output_file" || return 1
    for dataset in "${MANIFEST_DATASETS[@]}"; do
        object_type="$(get_type "$dataset" 2>/dev/null)" || return 1
        printf '%s\ttype\t%s\n' "$dataset" "$object_type" >>"$output_file"
        [[ "$object_type" == "filesystem" ]] || continue

        mounted="$(get_property "$dataset" mounted 2>/dev/null)" || return 1
        sharenfs="$(get_property "$dataset" sharenfs 2>/dev/null)" || return 1
        sharesmb="$(get_property "$dataset" sharesmb 2>/dev/null)" || return 1

        printf '%s\tmounted\t%s\n' "$dataset" "$mounted" >>"$output_file"
        printf '%s\tsharenfs\t%s\n' "$dataset" "$sharenfs" >>"$output_file"
        printf '%s\tsharesmb\t%s\n' "$dataset" "$sharesmb" >>"$output_file"

        if [[ "$mounted" != "no" || "$sharenfs" != "off" || "$sharesmb" != "off" ]]; then
            echo "BLOCK: $dataset mounted=$mounted sharenfs=$sharenfs sharesmb=$sharesmb"
            blocked=1
        fi
    done
    ((blocked == 0))
}
