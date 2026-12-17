#!/usr/bin/env bash
# ZFS destroy manifest, identity verification, and share safety helpers (extracted from zfs-destroy-ns.sh).

get_guid() {
    zfs get -H -o value guid "$1"
}

get_type() {
    zfs get -H -o value type "$1"
}

get_property() {
    zfs get -H -o value "$2" "$1"
}

# Extract the exact object names emitted by `zfs destroy -n -v`.
extract_destroy_names() {
    local preview_file="$1"
    local names_file="$2"

    awk '
        /^would destroy / {
            name = substr($0, 15)
            print name
            found++
        }
        END {
            if (found == 0) exit 1
        }
    ' "$preview_file" >"$names_file"
}

# Convert a verbose dry-run into an ordered name/GUID/type manifest.
# Fail closed if any line cannot be resolved to a current ZFS object.
build_destroy_manifest() {
    local names_file="$1"
    local manifest_file="$2"
    local name guid object_type sorted_file

    [[ -s "$names_file" ]] || return 1

    sorted_file="${names_file}.sorted"
    sort -u "$names_file" >"$sorted_file" || return 1
    local original_count unique_count
    original_count="$(wc -l <"$names_file" | tr -d ' ')"
    unique_count="$(wc -l <"$sorted_file" | tr -d ' ')"
    rm -f -- "$sorted_file"
    if [[ "$original_count" != "$unique_count" ]]; then
        echo "ERROR: dry-run manifest contains duplicate object names." >&2
        return 1
    fi

    : >"$manifest_file" || return 1

    while IFS= read -r name; do
        [[ -n "$name" ]] || return 1
        [[ "$name" != *'#'* ]] || {
            echo "ERROR: bookmark appeared in destroy manifest: $name" >&2
            return 1
        }

        guid="$(get_guid "$name" 2>/dev/null)" || {
            echo "ERROR: cannot read GUID for planned object: $name" >&2
            return 1
        }
        [[ "$guid" =~ ^[0-9]+$ ]] || {
            echo "ERROR: invalid GUID for planned object: $name" >&2
            return 1
        }

        object_type="$(get_type "$name" 2>/dev/null)" || {
            echo "ERROR: cannot read type for planned object: $name" >&2
            return 1
        }

        case "$object_type" in
            filesystem|volume|snapshot) ;;
            *)
                echo "ERROR: unsupported planned object type '$object_type': $name" >&2
                return 1
                ;;
        esac

        printf '%s\t%s\t%s\n' \
            "$name" "$guid" "$object_type" >>"$manifest_file" || return 1
    done <"$names_file"

    [[ -s "$manifest_file" ]]
}

# Verify every planned object still has the same GUID and type.
verify_manifest_identity() {
    local manifest_file="$1"
    local name expected_guid expected_type current_guid current_type

    while IFS=$'\t' read -r name expected_guid expected_type; do
        [[ -n "$name" ]] || return 1

        current_guid="$(get_guid "$name" 2>/dev/null)" || {
            echo "FAIL: object missing or GUID unreadable: $name"
            return 1
        }
        current_type="$(get_type "$name" 2>/dev/null)" || {
            echo "FAIL: object type unreadable: $name"
            return 1
        }

        if [[ "$current_guid" != "$expected_guid" ||
              "$current_type" != "$expected_type" ]]; then
            echo "FAIL: identity changed: $name"
            echo "  Expected: GUID=$expected_guid TYPE=$expected_type"
            echo "  Current:  GUID=$current_guid TYPE=$current_type"
            return 1
        fi
    done <"$manifest_file"

    return 0
}

# Populate unique pools and the datasets that are actually being destroyed.
# Snapshot-only entries do not imply that their parent filesystem is destroyed.
load_manifest_scope() {
    local manifest_file="$1"
    local name guid object_type base pool
    local -A seen_datasets=()
    local -A seen_pools=()

    MANIFEST_DATASETS=()
    MANIFEST_POOLS=()

    while IFS=$'\t' read -r name guid object_type; do
        base="${name%%@*}"
        pool="${base%%/*}"

        if [[ -z "${seen_pools[$pool]+x}" ]]; then
            seen_pools["$pool"]=1
            MANIFEST_POOLS+=("$pool")
        fi

        if [[ "$object_type" == "filesystem" || "$object_type" == "volume" ]]; then
            if [[ -z "${seen_datasets[$name]+x}" ]]; then
                seen_datasets["$name"]=1
                MANIFEST_DATASETS+=("$name")
            fi
        fi
    done <"$manifest_file"
}

# Shares are not silently changed by this wrapper. Active share properties
# remain a hard stop; mountpoints themselves are explicitly unmounted below
# in each process mount namespace using nsenter + ordinary umount.
check_shares_disabled() {
    local output_file="$1"
    local dataset object_type sharenfs sharesmb mounted blocked=0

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

        if [[ "$sharenfs" != "off" || "$sharesmb" != "off" ]]; then
            echo "BLOCK: $dataset sharenfs=$sharenfs sharesmb=$sharesmb"
            blocked=1
        fi
    done

    ((blocked == 0))
}

# Decode the escaped mountpoint field from /proc/PID/mountinfo.
# Bash printf %b understands the kernel's octal escapes (\040, \011, etc.).
