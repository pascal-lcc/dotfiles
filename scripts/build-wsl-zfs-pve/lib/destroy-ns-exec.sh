#!/usr/bin/env bash
# Destroy execution and post-destroy verification helpers (extracted from zfs-destroy-ns.sh).

run_destroy_and_verify() {
    section "EXECUTE DESTROY"
    echo "Executing original native command:"
    print_command zfs destroy "${ARGS[@]}"

    if zfs destroy "${ARGS[@]}" >"$LOG_DIR/destroy-output.txt" 2>&1; then
        DESTROY_RC=0
    else
        DESTROY_RC=$?
    fi

    echo "Destroy exit status: $DESTROY_RC"
    if [[ -s "$LOG_DIR/destroy-output.txt" ]]; then
        cat "$LOG_DIR/destroy-output.txt"
    fi

    # ------------------------------------------------------------
    # 13. Verify every object from the complete destroy manifest is absent
    # ------------------------------------------------------------

    section "POST-DESTROY VERIFICATION"

    declare -A POST_POOL_FILES=()
    pool_index=0

    for pool in "${MANIFEST_POOLS[@]}"; do
        pool_index=$((pool_index + 1))
        pool_file="$LOG_DIR/post-pool-${pool_index}.txt"

        if zfs list -H -r -t all -o name "$pool" >"$pool_file" 2>&1; then
            POST_POOL_FILES["$pool"]="$pool_file"
            echo "Pool inventory: $pool PASS"
        else
            POST_POOL_FILES["$pool"]=""
            echo "WARNING: 無法讀取 pool inventory：$pool"
            POST_DESTROY_OK=0
        fi

    done

    while IFS=$'\t' read -r name expected_guid expected_type; do
        base="${name%%@*}"
        pool="${base%%/*}"
        pool_file="${POST_POOL_FILES[$pool]-}"

        if [[ -z "$pool_file" || ! -f "$pool_file" ]]; then
            echo "WARN: 無法確認物件是否已刪除：$name"
            POST_DESTROY_OK=0
        elif grep -Fxq -- "$name" "$pool_file"; then
            echo "WARNING: Object still exists: $name"
            POST_DESTROY_OK=0
        else
            echo "PASS: Object no longer exists: $name"
        fi
    done <"$DESTROY_MANIFEST_FILE"

    for pool in "${MANIFEST_POOLS[@]}"; do
        capture_optional "post-${pool//\//_}-pool-status.txt" zpool status -vP "$pool"
    done
}
