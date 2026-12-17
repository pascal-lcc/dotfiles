#!/usr/bin/env bash
# Self-tests for WWID, map/by-id, mount list, SCSI snapshot, and Page 83 mapping.

if [[ -n "${_LIB_SELFTEST_SCSI_VHDX_LOADED-}" ]]; then
    return 0
fi
_LIB_SELFTEST_SCSI_VHDX_LOADED=1

run_wwid_equivalence_mock_tests() {
    local failures=0 total=0

    section "WWID equivalence mock tests"

    total=$((total + 1))
    if _wsl_identity_wwid_matches \
        "36002248090b92d48bacca46a2419abd6" \
        "6002248090b92d48bacca46a2419abd6"; then
        printf '[PASS] A: SCSI designator matches equivalent NAA WWID\n'
    else
        printf '[FAIL] A: equivalent SCSI/NAA WWID rejected\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    if _wsl_identity_wwid_matches \
        "6002248090b92d48bacca46a2419abd6" \
        "36002248090b92d48bacca46a2419abd6"; then
        printf '[PASS] B: reverse SCSI/NAA equivalence accepted\n'
    else
        printf '[FAIL] B: reverse SCSI/NAA equivalence rejected\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    if ! _wsl_identity_wwid_matches \
        "36002248090b92d48bacca46a2419abd6" \
        "6002248090b92d48bacca46a2419abd7"; then
        printf '[PASS] C: genuinely different WWID rejected\n'
    else
        printf '[FAIL] C: different WWID incorrectly accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    if ! _wsl_identity_wwid_matches \
        "x36002248090b92d48bacca46a2419abd6" \
        "6002248090b92d48bacca46a2419abd6"; then
        printf '[PASS] D: arbitrary prefix is not accepted\n'
    else
        printf '[FAIL] D: arbitrary prefix incorrectly accepted\n'
        failures=$((failures + 1))
    fi

    printf 'WWID equivalence summary: %d total, %d failed\n' "$total" "$failures"
    (( failures == 0 ))
}

run_vhdx_map_byid_mock_tests() {
    local tmpdir byid_dir disk_a disk_b
    local failures=0 total=0

    tmpdir="$(mktemp -d)" || return 1
    byid_dir="$tmpdir/by-id"
    disk_a="$tmpdir/sde"
    disk_b="$tmpdir/sdd"

    mkdir -p "$byid_dir"
    : > "$disk_a"
    : > "$disk_b"

    ln -s "$disk_a" "$byid_dir/scsi-3600abcd"

    total=$((total + 1))
    if verify_map_byid_parent "scsi-3600abcd" "$disk_a" "$byid_dir"; then
        printf '[PASS] BY_ID A: correct symlink resolves to the expected parent disk\n'
    else
        printf '[FAIL] BY_ID A: correct symlink was rejected\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    if verify_map_byid_parent "scsi-3600missing" "$disk_a" "$byid_dir"; then
        printf '[FAIL] BY_ID B: missing symlink unexpectedly passed\n'
        failures=$((failures + 1))
    else
        printf '[PASS] BY_ID B: missing symlink is rejected\n'
    fi

    total=$((total + 1))
    if verify_map_byid_parent "scsi-3600abcd" "$disk_b" "$byid_dir"; then
        printf '[FAIL] BY_ID C: symlink to another disk unexpectedly passed\n'
        failures=$((failures + 1))
    else
        printf '[PASS] BY_ID C: symlink to another disk is rejected\n'
    fi

    total=$((total + 1))
    if verify_map_byid_parent "" "$disk_a" "$byid_dir"; then
        printf '[PASS] BY_ID D: empty BY_ID permits existing WWID/Page83 fallback\n'
    else
        printf '[FAIL] BY_ID D: empty BY_ID was unexpectedly rejected\n'
        failures=$((failures + 1))
    fi

    rm -rf "$tmpdir"
    printf 'BY_ID mock summary: %d total, %d failed\n' "$total" "$failures"
    (( failures == 0 ))
}


run_mount_list_mock_tests() {
    local tmpdir list output rc failures=0 total=0
    tmpdir="$(mktemp -d)" || return 1
    list="$tmpdir/wsl-vhd-mounts.list"
    section "Shared VHDX mount-list cleanup tests (temporary files only)"

    printf '# retained comment\nD:/Wsl/disk/wsl-pve.vhdx\nD:\\Wsl\\disk\\wsl-pve-1.vhdx\n' > "$list"
    total=$((total + 1))
    rc=0
    output="$(
        sudo() { "$@"; }
        WSL_VHD_MOUNT_LIST_TEST_FILE="$list" remove_vhdx_from_mount_list 'd:\wsl\disk\Wsl-Pve.VHDX'
    )" || rc=$?
    if ((rc == 0)) &&
       ! grep -Eiq 'wsl-pve\.vhdx$' "$list" &&
       grep -Fq 'D:\Wsl\disk\wsl-pve-1.vhdx' "$list" &&
       grep -Fq '# retained comment' "$list" &&
       grep -Fq '[PASS] Removed exact VHDX path' <<< "$output"; then
        printf '[PASS] A: removes only the case/slash-insensitive exact target and preserves other entries/comments\n'
    else
        printf '[FAIL] A: exact mount-list removal (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    cp "$list" "$tmpdir/before"
    rc=0
    output="$(
        sudo() { "$@"; }
        WSL_VHD_MOUNT_LIST_TEST_FILE="$list" remove_vhdx_from_mount_list 'D:/not-present.vhdx'
    )" || rc=$?
    if ((rc == 0)) && cmp -s "$list" "$tmpdir/before" &&
       grep -Fq '[UNCHANGED]' <<< "$output"; then
        printf '[PASS] B: absent target leaves the mount list byte-for-byte unchanged\n'
    else
        printf '[FAIL] B: absent target modified the list (rc=%s)\n' "$rc"
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    output="$(
        sudo() { "$@"; }
        WSL_VHD_MOUNT_LIST_TEST_FILE="$tmpdir/missing.list" remove_vhdx_from_mount_list 'D:/missing.vhdx'
    )" || rc=$?
    if ((rc == 0)) && grep -Fq 'Mount list 不存在' <<< "$output"; then
        printf '[PASS] C: missing mount list is non-fatal and is not created or rewritten\n'
    else
        printf '[FAIL] C: missing-list handling (rc=%s)\n' "$rc"
        printf '%s\n' "$output" | sed 's/^/       /'
        failures=$((failures + 1))
    fi

    rm -rf "$tmpdir"
    printf '\nMount-list cleanup summary: %d total, %d failed\n' "$total" "$failures"
    ((failures == 0))
}

run_scsi_identity_mock_tests() {
    local tmpdir failures=0 total=0 guid="fd1d2cbd-ce7c-535c-966b-eb5f811c95f0"
    local devpath sysdev expected_sha rc
    tmpdir="$(mktemp -d)" || return 1
    devpath="$tmpdir/devices/VMBUS:00/$guid/host0/target0:0:3/0:0:0:3"
    sysdev="$tmpdir/sys/block/sdc"
    mkdir -p "$devpath" "$sysdev"
    printf '%s\n' '60022480d90287df2be40bbc235e8674' > "$devpath/wwid"
    printf '%s\n' 'mock-vpd-page-83-original' > "$devpath/vpd_pg83"
    ln -s "$devpath" "$sysdev/device"
    expected_sha="$(sha256sum "$devpath/vpd_pg83" | awk '{print $1}')"

    section "Live SCSI identity snapshot comparison tests"

    total=$((total + 1))
    if verify_live_scsi_snapshot sdc sdc 60022480d90287df2be40bbc235e8674 3 "$guid" "$expected_sha" "$tmpdir/sys" 2>/dev/null; then
        printf '[PASS] P: unchanged device name and SCSI identity are accepted\n'
    else
        printf '[FAIL] P: unchanged identity was rejected\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    verify_live_scsi_snapshot sdc sdd 60022480d90287df2be40bbc235e8674 3 "$guid" "$expected_sha" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] Q: changed /dev device name is blocked\n'
    else
        printf '[FAIL] Q: changed device name was accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    printf '%s\n' '60022480ffffffffffffffffffffffff' > "$devpath/wwid"
    rc=0
    verify_live_scsi_snapshot sdc sdc 60022480d90287df2be40bbc235e8674 3 "$guid" "$expected_sha" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] R: changed WWID is blocked\n'
    else
        printf '[FAIL] R: changed WWID was accepted\n'
        failures=$((failures + 1))
    fi
    printf '%s\n' '60022480d90287df2be40bbc235e8674' > "$devpath/wwid"

    total=$((total + 1))
    rc=0
    verify_live_scsi_snapshot sdc sdc 60022480d90287df2be40bbc235e8674 2 "$guid" "$expected_sha" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] S: changed LUN is blocked\n'
    else
        printf '[FAIL] S: changed LUN was accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    verify_live_scsi_snapshot sdc sdc 60022480d90287df2be40bbc235e8674 3 "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" "$expected_sha" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] T: changed VMBUS GUID is blocked\n'
    else
        printf '[FAIL] T: changed VMBUS GUID was accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    printf '%s\n' 'mock-vpd-page-83-changed' > "$devpath/vpd_pg83"
    rc=0
    verify_live_scsi_snapshot sdc sdc 60022480d90287df2be40bbc235e8674 3 "$guid" "$expected_sha" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] U: changed Page 83 bytes are blocked\n'
    else
        printf '[FAIL] U: changed Page 83 bytes were accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rm -f "$sysdev/device"
    rc=0
    verify_live_scsi_snapshot sdc sdc 60022480d90287df2be40bbc235e8674 3 "$guid" "$expected_sha" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] V: missing sysfs device is blocked\n'
    else
        printf '[FAIL] V: missing sysfs device was accepted\n'
        failures=$((failures + 1))
    fi

    rm -rf "$tmpdir"
    printf '\nSCSI identity mock summary: %d total, %d failed\n' "$total" "$failures"
    ((failures == 0))
}

run_multi_vdev_mock_tests() {
    local tmpdir failures=0 total=0 guid_a="fd1d2cbd-ce7c-535c-966b-eb5f811c95f0"
    local guid_b="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    local guid_c="11111111-2222-3333-4444-555555555555"
    local devpath name parent expected_sha rc
    local -a parents=(sdc sdd sde)
    local -A wwids=() luns=() guids=() shas=()

    tmpdir="$(mktemp -d)" || return 1

    make_fixture() {
        local parent="$1" guid="$2" lun="$3" wwid="$4" page="$5"
        local d="$tmpdir/devices/VMBUS:00/$guid/host0/target0:0:$lun/0:0:0:$lun"
        local b="$tmpdir/sys/block/$parent"
        mkdir -p "$d" "$b"
        printf '%s\n' "$wwid" > "$d/wwid"
        printf '%s\n' "$page" > "$d/vpd_pg83"
        ln -s "$d" "$b/device"
        wwids[$parent]="$wwid"
        luns[$parent]="$lun"
        guids[$parent]="$guid"
        shas[$parent]="$(sha256sum "$d/vpd_pg83" | awk '{print $1}')"
    }

    multi_check() {
        local count="$1" changed_name="${2-}"
        local p current result=0
        for p in "${parents[@]:0:count}"; do
            current="$p"
            [[ "$p" == "$changed_name" ]] && current="sdz"
            if ! verify_live_scsi_snapshot "$p" "$current" \
                "${wwids[$p]}" "${luns[$p]}" "${guids[$p]}" \
                "${shas[$p]}" "$tmpdir/sys" 2>/dev/null; then
                result=1
            fi
        done
        return "$result"
    }

    make_fixture sdc "$guid_a" 3 60022480d90287df2be40bbc235e8674 'page83-A'
    make_fixture sdd "$guid_b" 4 60022480aaaaaaaaaaaaaaaaaaaaaaaa 'page83-B'
    make_fixture sde "$guid_c" 5 60022480111111111111111111111111 'page83-C'

    section "Multi-vdev SCSI identity mock tests"

    total=$((total + 1))
    if multi_check 2; then
        printf '[PASS] W: two vdevs with matching identities are accepted\n'
    else
        printf '[FAIL] W: valid two-vdev set was rejected\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    if multi_check 3; then
        printf '[PASS] X: three vdevs with matching identities are accepted\n'
    else
        printf '[FAIL] X: valid three-vdev set was rejected\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    printf '%s\n' '60022480ffffffffffffffffffffffff' > "$tmpdir/devices/VMBUS:00/$guid_b/host0/target0:0:4/0:0:0:4/wwid"
    rc=0; multi_check 3 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] Y: one vdev WWID mismatch blocks the entire set\n'
    else
        printf '[FAIL] Y: one vdev WWID mismatch was accepted\n'
        failures=$((failures + 1))
    fi
    printf '%s\n' '60022480aaaaaaaaaaaaaaaaaaaaaaaa' > "$tmpdir/devices/VMBUS:00/$guid_b/host0/target0:0:4/0:0:0:4/wwid"

    total=$((total + 1))
    rc=0; verify_live_scsi_snapshot sdd sdd "${wwids[sdd]}" 9 "$guid_b" "${shas[sdd]}" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] Z: one vdev LUN mismatch is blocked\n'
    else
        printf '[FAIL] Z: one vdev LUN mismatch was accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0; verify_live_scsi_snapshot sde sde "${wwids[sde]}" 5 "$guid_b" "${shas[sde]}" "$tmpdir/sys" 2>/dev/null || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] AA: one vdev VMBUS GUID mismatch is blocked\n'
    else
        printf '[FAIL] AA: one vdev VMBUS GUID mismatch was accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    printf '%s\n' 'page83-C-modified' > "$tmpdir/devices/VMBUS:00/$guid_c/host0/target0:0:5/0:0:0:5/vpd_pg83"
    rc=0; multi_check 3 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] AB: one vdev Page 83 mismatch blocks the entire set\n'
    else
        printf '[FAIL] AB: one vdev Page 83 mismatch was accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0; multi_check 3 sdd || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] AC: one vdev device-name change blocks the entire set\n'
    else
        printf '[FAIL] AC: one vdev device-name change was accepted\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rm -f "$tmpdir/sys/block/sdd/device"
    rc=0; multi_check 3 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '[PASS] AD: one missing vdev sysfs identity blocks the entire set\n'
    else
        printf '[FAIL] AD: one missing vdev identity was accepted\n'
        failures=$((failures + 1))
    fi

    rm -rf "$tmpdir"
    printf '\nMulti-vdev mock summary: %d total, %d failed\n' "$total" "$failures"
    ((failures == 0))
}

run_page83_mapping_mock_tests() {
    local failures=0 total=0 rc
    local -A HV_ATTACHMENT_CONTROLLER=() HV_ATTACHMENT_STATE=() HV_ATTACHMENT_PATH=()
    local -A VHDX_PAGE83=()

    section "Page 83-first VHDX mapping mock tests"
    HV_ATTACHMENT_STATE['9:8']='ADD'
    HV_ATTACHMENT_CONTROLLER['9:8']='9'
    HV_ATTACHMENT_PATH['9:8']='D:\\Mock\\disk-a.vhdx'
    VHDX_PAGE83['D:\\Mock\\disk-a.vhdx']='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'

    total=$((total + 1))
    if find_vhdx_by_page83 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' &&
       [[ "$PAGE83_MATCH_PATH" == 'D:\\Mock\\disk-a.vhdx' ]]; then
        printf '[PASS] AE: Page 83 finds the VHDX even when Attachment 8 differs from Linux LUN 3\n'
    else
        printf '[FAIL] AE: Page 83-first matching failed when Attachment and LUN differ\n'
        failures=$((failures + 1))
    fi

    total=$((total + 1))
    rc=0
    find_vhdx_by_page83 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' || rc=$?
    if [[ "$rc" -eq 1 ]]; then
        printf '[PASS] AF: missing Page 83 match is rejected\n'
    else
        printf '[FAIL] AF: missing Page 83 match was not rejected (rc=%s)\n' "$rc"
        failures=$((failures + 1))
    fi

    HV_ATTACHMENT_STATE['2:6']='ADD'
    HV_ATTACHMENT_CONTROLLER['2:6']='2'
    HV_ATTACHMENT_PATH['2:6']='D:\\Mock\\disk-b.vhdx'
    VHDX_PAGE83['D:\\Mock\\disk-b.vhdx']='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'

    total=$((total + 1))
    rc=0
    find_vhdx_by_page83 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' || rc=$?
    if [[ "$rc" -eq 2 ]]; then
        printf '[PASS] AG: duplicate Page 83 matches on different VHDX paths are ambiguous and blocked\n'
    else
        printf '[FAIL] AG: duplicate VHDX Page 83 matches were not blocked (rc=%s)\n' "$rc"
        failures=$((failures + 1))
    fi

    printf '\nPage 83 mapping mock summary: %d total, %d failed\n' "$total" "$failures"
    ((failures == 0))
}
