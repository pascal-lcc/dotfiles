#!/usr/bin/env bash

run_win32() {
    local exe="$1"
    shift
    [[ -x "$exe" ]] || return 127
    (
        cd /mnt/c || exit 1
        "$exe" "$@"
    )
}
export -f run_win32

#
# destroy-wsl-zpool-v6.sh — V6.8.0 Page83-first + setup identity-map verification
#
# Discovery and safety checks are read-only. The explicit menu action can
# execute zpool destroy only after two safety checks and a yes/no confirmation.
# - After verified destroy, detach only the mapped VHDX and remove it from the mount list
# - VHDX deletion is optional and requires successful cleanup plus a fresh Page83 match.
#
# Windows Hyper-V event query can optionally request UAC elevation.

set -u

DISTRO="pve"
PS_EXE="/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe"
COMPUTE_LOG="Microsoft-Windows-Hyper-V-Compute-Operational"
VHDX_MOUNT_LIST="${WSL_VHD_MOUNT_LIST:-/etc/wsl-vhd-mounts.list}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Shared Page83-first identity resolver used by setup, destroy and boot mount.
# shellcheck source=lib/wsl-vhdx-identity.sh
source "$SCRIPT_DIR/lib/wsl-vhdx-identity.sh"
source "$SCRIPT_DIR/lib/destroy-pool-ops.sh"
source "$SCRIPT_DIR/lib/vhdx-identity-and-hv.sh"
source "$SCRIPT_DIR/lib/wsl-conf-editor.sh"
source "$SCRIPT_DIR/lib/destroy-main-discovery.sh"
# shellcheck source=lib/zpool-destroy-workflow.sh
source "$SCRIPT_DIR/lib/zpool-destroy-workflow.sh"
if [[ "${1-}" == "--self-test" ]]; then
    # shellcheck source=lib/selftest-conf-destroy.sh
    source "$SCRIPT_DIR/lib/selftest-conf-destroy.sh"
    # shellcheck source=lib/selftest-scsi-vhdx.sh
    source "$SCRIPT_DIR/lib/selftest-scsi-vhdx.sh"

    test_rc=0
    run_parser_self_tests || test_rc=1
    run_scsi_identity_mock_tests || test_rc=1
    run_multi_vdev_mock_tests || test_rc=1
    run_page83_mapping_mock_tests || test_rc=1
    run_destroy_mock_tests || test_rc=1
    run_cleanup_mock_tests || test_rc=1
    run_wwid_equivalence_mock_tests || test_rc=1
    run_mount_list_mock_tests || test_rc=1
    run_pool_detail_mock_tests || test_rc=1
    exit "$test_rc"
fi

pool_menu
