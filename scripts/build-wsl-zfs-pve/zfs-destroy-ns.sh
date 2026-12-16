#!/usr/bin/env bash
#
# zfs-destroy-ns.sh
#
# Safety/evidence wrapper around native `zfs destroy`.
#
# Supported options: -d -n -p -R -r -v
# -f is rejected. Multiple targets, bookmarks and snapshot ranges/lists
# are rejected so every planned object can be identified by GUID.
#
# The preview always uses native `zfs destroy -n -v` (without -p) so its
# "would destroy" list can be parsed. The actual command retains the exact
# original arguments. Namespace-local mounts are removed with nsenter +
# ordinary umount only after explicit DESTROY confirmation.
#
# Before a real destroy, discover ZFS mounts in every visible process mount
# namespace. After explicit DESTROY confirmation, use nsenter + normal umount
# in each affected namespace, verify cleanup, then run native zfs destroy.
# No lazy/force unmount, process kill, service restart, reboot, or pool-clear.
#

set -uo pipefail
export LC_ALL=C

PROGRAM="${0##*/}"
LOG_DIR=""

ARGS=()
TARGETS=()
PREVIEW_ARGS=()
MANIFEST_DATASETS=()
MANIFEST_POOLS=()

DRY_RUN_ONLY=0
TARGET_SEEN=0
TARGET=""
TARGET_DATASET=""
TARGET_POOL=""
TARGET_GUID=""
DESTROY_RC=0
POST_DESTROY_OK=1

# ------------------------------------------------------------
# Common helpers
# ------------------------------------------------------------

die() {
    echo >&2
    echo "ERROR: $*" >&2
    exit 1
}

section() {
    echo
    echo "===== $* ====="
}

print_command() {
    printf '%q' "$1"
    shift
    for arg in "$@"; do
        printf ' %q' "$arg"
    done
    echo
}

on_signal() {
    echo
    echo "收到中斷訊號，停止 wrapper。"
    exit 130
}

trap 'on_signal' INT TERM HUP

capture() {
    local file="$1"
    shift
    local output="$LOG_DIR/$file"
    local rc

    if "$@" >"$output" 2>&1; then
        rc=0
    else
        rc=$?
    fi

    printf '%-40s %s\n' "$file" \
        "$([[ $rc -eq 0 ]] && echo PASS || echo FAIL)"

    if ((rc != 0)); then
        echo "命令失敗，輸出末尾："
        tail -n 8 "$output" 2>/dev/null || true
        return "$rc"
    fi
    return 0
}

capture_optional() {
    local file="$1"
    shift
    local output="$LOG_DIR/$file"
    local rc

    if "$@" >"$output" 2>&1; then
        rc=0
    else
        rc=$?
    fi

    printf '%-40s %s\n' "$file" \
        "$([[ $rc -eq 0 ]] && echo PASS || echo WARN)"
    return 0
}

capture_history_tail() {
    local pool="$1"
    local file="$2"
    local raw="$LOG_DIR/.${file}.raw"
    local output="$LOG_DIR/$file"

    if zpool history "$pool" >"$raw" 2>&1; then
        tail -n 40 "$raw" >"$output" || return 1
        rm -f -- "$raw"
        printf '%-40s %s\n' "$file" "PASS (last 40 lines)"
    else
        tail -n 40 "$raw" >"$output" 2>/dev/null || true
        rm -f -- "$raw"
        printf '%-40s %s\n' "$file" "WARN"
    fi
    return 0
}

NS_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$NS_SCRIPT_DIR/lib/destroy-ns-manifest.sh"
source "$NS_SCRIPT_DIR/lib/destroy-ns-mount.sh"
source "$NS_SCRIPT_DIR/lib/destroy-ns-exec.sh"

# ------------------------------------------------------------
# 1. Environment
# ------------------------------------------------------------

[[ $EUID -eq 0 ]] || die "請使用 sudo 執行"

for cmd in zfs zpool nsenter umount sha256sum tee mktemp realpath awk sort grep tail head cmp diff cp rm ps readlink cat cut wc tr; do
    command -v "$cmd" >/dev/null 2>&1 || die "找不到必要命令：$cmd"
done

NSENTER_BIN="$(command -v nsenter)"
UMOUNT_BIN="$(command -v umount)"

(($# > 0)) || die "Usage: $PROGRAM [zfs destroy options] dataset|snapshot"

# ------------------------------------------------------------
# 2. Parse arguments; preserve original arguments exactly
# ------------------------------------------------------------

ARGS=("$@")

for arg in "${ARGS[@]}"; do
    if [[ "$arg" == "--" ]]; then
        die "不接受 --；請直接提供 ZFS 目標"
    fi

    if [[ "$arg" == -* ]]; then
        ((TARGET_SEEN == 0)) || die "不接受放在目標之後的選項：$arg"

        flags="${arg#-}"
        [[ -n "$flags" ]] || die "無效選項：$arg"

        for ((i = 0; i < ${#flags}; i++)); do
            flag="${flags:i:1}"
            case "$flag" in
                d|p|R|r|v) ;;
                n) DRY_RUN_ONLY=1 ;;
                f) die "-f 被禁止：本 wrapper 不允許強制卸載" ;;
                *) die "不支援的選項：-$flag" ;;
            esac
        done
    else
        TARGET_SEEN=1
        TARGETS+=("$arg")
    fi
done

((${#TARGETS[@]} == 1)) || die "原生 zfs destroy 一次只接受一個目標，請分次執行"

TARGET="${TARGETS[0]}"

[[ "$TARGET" != *'#'* ]] || die "目前不支援 bookmark 目標（#）；請先使用原生命令另行評估"
[[ "$TARGET" != *'%'* ]] || die "目前不支援 snapshot range（%）；請指定單一 snapshot"

if [[ "$TARGET" == *@* ]]; then
    snapshot_part="${TARGET#*@}"
    [[ -n "$snapshot_part" && "$snapshot_part" != *'@'* && "$snapshot_part" != *','* ]] ||
        die "目前只支援單一 snapshot 名稱，不支援逗號清單或多段 selector"
fi

TARGET_DATASET="${TARGET%%@*}"
[[ -n "$TARGET_DATASET" ]] || die "無效的 ZFS 目標：$TARGET"
TARGET_POOL="${TARGET_DATASET%%/*}"
[[ -n "$TARGET_POOL" ]] || die "無法判斷目標 pool：$TARGET"

# ------------------------------------------------------------
# 3. Temporary working directory (auto-removed on exit)
# ------------------------------------------------------------

umask 077
LOG_DIR="$(mktemp -d --tmpdir "zfs-destroy-ns.XXXXXX")" || die "無法建立暫存工作目錄"
cleanup_tmp() { [[ -n "${LOG_DIR:-}" && -d "$LOG_DIR" ]] && rm -rf -- "$LOG_DIR" 2>/dev/null || true; }
trap cleanup_tmp EXIT

# ------------------------------------------------------------
# 4. Header
# ------------------------------------------------------------

section "ZFS-DESTROY-NS"
echo "Time:     $(date --iso-8601=seconds)"
echo "Host:     $(hostname)"
echo "Target:   $TARGET"
echo
echo "Native command:"
print_command zfs destroy "${ARGS[@]}"

# ------------------------------------------------------------
# 5. Global and target evidence
# ------------------------------------------------------------

section "GLOBAL EVIDENCE"

capture zfs-version.txt zfs version || die "zfs version 證據失敗"
capture pool-list.txt zpool list -H -o name,health,size,alloc,free || die "pool list 證據失敗"
capture pool-status.txt zpool status -vP || die "pool status 證據失敗"

if awk '$2 != "ONLINE" { bad=1 } END { exit !bad }' "$LOG_DIR/pool-list.txt"; then
    echo "WARNING: 至少一個 pool 不是 ONLINE，請檢查 pool-status.txt"
fi

section "TARGET EVIDENCE"
echo "Target: $TARGET"

capture target-list.txt \
    zfs list -r -t all -o name,type,used,refer,avail,mountpoint "$TARGET_DATASET" ||
    die "目標清單讀取失敗：$TARGET_DATASET"

capture target-properties.txt \
    zfs get -r -o name,property,value,source \
    guid,type,mountpoint,mounted,canmount,origin,used,refer,usedbysnapshots,usedbychildren \
    "$TARGET_DATASET" || die "目標屬性讀取失敗：$TARGET_DATASET"

capture target-pool-status.txt zpool status -vP "$TARGET_POOL" ||
    die "目標 pool 狀態讀取失敗：$TARGET_POOL"

capture_history_tail "$TARGET_POOL" target-history-last-40.txt

TARGET_GUID="$(get_guid "$TARGET" 2>/dev/null)" || die "無法取得目標 GUID：$TARGET"
[[ "$TARGET_GUID" =~ ^[0-9]+$ ]] || die "目標 GUID 格式異常：$TARGET"
echo "Target GUID: $TARGET_GUID"

# ------------------------------------------------------------
# 6. Build a parseable native preview command
# ------------------------------------------------------------

# -n and -v are always injected exactly once. -p is omitted from preview
# because it changes output to a machine-oriented format; actual ARGS remain
# untouched and are passed to the final native destroy command.
PREVIEW_ARGS=(-n -v)
for arg in "${ARGS[@]}"; do
    if [[ "$arg" == -* ]]; then
        flags="${arg#-}"
        kept=""
        for ((i = 0; i < ${#flags}; i++)); do
            flag="${flags:i:1}"
            case "$flag" in
                n|p|v) ;;
                *) kept+="$flag" ;;
            esac
        done
        [[ -n "$kept" ]] && PREVIEW_ARGS+=("-$kept")
    else
        PREVIEW_ARGS+=("$arg")
    fi
done

# ------------------------------------------------------------
# 7. Initial native dry-run and complete destroy manifest
# ------------------------------------------------------------

section "DESTROY DRY-RUN"
echo "Preview command (adds -n -v; omits preview-only -p formatting):"
print_command zfs destroy "${PREVIEW_ARGS[@]}"

if zfs destroy "${PREVIEW_ARGS[@]}" >"$LOG_DIR/dry-run.txt" 2>&1; then
    PREVIEW_RC=0
else
    PREVIEW_RC=$?
fi

echo "Preview exit status: $PREVIEW_RC"
echo "Preview output saved: dry-run.txt"

((PREVIEW_RC == 0)) || {
    tail -n 12 "$LOG_DIR/dry-run.txt"
    die "dry-run 失敗，取消 destroy"
}

DESTROY_NAMES_FILE="$LOG_DIR/destroy-manifest.names"
DESTROY_MANIFEST_FILE="$LOG_DIR/destroy-manifest.tsv"

if ! extract_destroy_names "$LOG_DIR/dry-run.txt" "$DESTROY_NAMES_FILE"; then
    tail -n 20 "$LOG_DIR/dry-run.txt"
    die "dry-run 沒有可解析的 'would destroy' 清單；拒絕繼續"
fi

if ! grep -Fxq -- "$TARGET" "$DESTROY_NAMES_FILE"; then
    die "dry-run 清單沒有包含指定目標：$TARGET"
fi

if ! build_destroy_manifest "$DESTROY_NAMES_FILE" "$DESTROY_MANIFEST_FILE"; then
    die "無法為完整 dry-run 清單建立 GUID manifest；拒絕繼續"
fi

TARGET_MANIFEST_GUID="$(awk -F '\t' -v target="$TARGET" '$1 == target { print $2; exit }' "$DESTROY_MANIFEST_FILE")"
[[ -n "$TARGET_MANIFEST_GUID" && "$TARGET_MANIFEST_GUID" == "$TARGET_GUID" ]] ||
    die "目標 GUID 與 destroy manifest 不一致"

load_manifest_scope "$DESTROY_MANIFEST_FILE"

DESTROY_COUNT="$(wc -l <"$DESTROY_MANIFEST_FILE" | tr -d ' ')"
echo "Planned destroy objects: $DESTROY_COUNT"
echo "Manifest saved: destroy-manifest.tsv"
echo "完整預覽："
cat "$LOG_DIR/dry-run.txt"

# Save origin/type details for every filesystem/volume in the deletion set.
MANIFEST_DATASET_PROPERTIES="$LOG_DIR/manifest-dataset-properties.txt"
: >"$MANIFEST_DATASET_PROPERTIES"
for dataset in "${MANIFEST_DATASETS[@]}"; do
    zfs get -H -o name,property,value,source guid,type,origin "$dataset" \
        >>"$MANIFEST_DATASET_PROPERTIES" 2>&1 ||
        die "無法保存計畫刪除 dataset 的 GUID/type/origin：$dataset"
done

# Active NFS/SMB sharing is not changed automatically. Namespace-local mounts
# are handled explicitly after the operator confirms the displayed plan.
section "SHARE SAFETY CHECK"
if check_shares_disabled "$LOG_DIR/dataset-share-properties-initial.txt"; then
    echo "PASS: 計畫刪除的 filesystem 未啟用 sharenfs/sharesmb"
else
    if ((DRY_RUN_ONLY)); then
        echo "WARNING: share properties are enabled or unreadable; real destroy will be blocked"
    else
        die "計畫刪除範圍內有啟用或無法確認的 NFS/SMB share；此 wrapper 不會自動 unshare"
    fi
fi

# Discover mount references in every visible process namespace. These will
# be unmounted via nsenter only after DESTROY confirmation.
section "MOUNT NAMESPACE DISCOVERY"
MOUNT_FILE="$LOG_DIR/mount-namespaces.txt"
INITIAL_UNMOUNT_PLAN="$LOG_DIR/namespace-unmount-plan.tsv"
if scan_mount_namespaces "$MOUNT_FILE" "$INITIAL_UNMOUNT_PLAN"; then
    echo "PASS: no matching ZFS namespace mounts found"
    INITIAL_MOUNT_SCAN_RC=0
else
    INITIAL_MOUNT_SCAN_RC=$?
    if ((INITIAL_MOUNT_SCAN_RC == 1)); then
        echo "FOUND: namespace mounts need normal umount before zfs destroy"
        print_namespace_unmount_plan "$INITIAL_UNMOUNT_PLAN"
    elif ((DRY_RUN_ONLY)); then
        echo "WARNING: namespace scan incomplete; dry-run only continues"
    else
        die "mount namespace 掃描不完整，無法安全執行 nsenter/umount"
    fi
fi

# Native dry-run only: evidence is saved; never ask for DESTROY.
if ((DRY_RUN_ONLY)); then
    section "DRY-RUN ONLY"
    echo "原始參數包含 -n，不會執行實際 destroy。"
    exit 0
fi

# ------------------------------------------------------------
# 9. Explicit confirmation
# ------------------------------------------------------------

section "CONFIRM DESTROY"
echo "即將執行原生命令："
print_command zfs destroy "${ARGS[@]}"
echo
echo "Target: $TARGET"
echo "Target GUID: $TARGET_GUID"
echo "Planned objects (including dependent clones, if any): $DESTROY_COUNT"
echo "Namespace mount entries to unmount: $(wc -l <"$INITIAL_UNMOUNT_PLAN" | tr -d ' ')"
if [[ -s "$INITIAL_UNMOUNT_PLAN" ]]; then
    echo "將在以下 namespace 使用 nsenter + 一般 umount（不使用 -l/-f）："
    print_namespace_unmount_plan "$INITIAL_UNMOUNT_PLAN"
    echo "注意：這會讓上述 namespace 內的程序失去該掛載路徑；不會停止或重啟服務。"
fi
echo
echo "輸入 DESTROY 才會繼續。"

[[ -t 0 ]] || die "stdin 不是互動終端，拒絕執行 destroy"
read -r -p '> ' answer || die "無法取得確認輸入"
[[ "$answer" == "DESTROY" ]] || die "確認字串不符，取消 destroy"

# ------------------------------------------------------------
# 10. Recheck every object identity after confirmation
# ------------------------------------------------------------

section "RECHECK DESTROY MANIFEST"
if ! verify_manifest_identity "$DESTROY_MANIFEST_FILE"; then
    die "destroy manifest 中至少一個物件的 GUID/type 已改變，拒絕 destroy"
fi
echo "PASS: all $DESTROY_COUNT planned object identities unchanged"

# ------------------------------------------------------------
# 11. Final dry-run; compare both object list and GUID manifest
# ------------------------------------------------------------

section "FINAL DRY-RUN"
echo "再次執行原生 dry-run："
print_command zfs destroy "${PREVIEW_ARGS[@]}"

if zfs destroy "${PREVIEW_ARGS[@]}" >"$LOG_DIR/final-dry-run.txt" 2>&1; then
    FINAL_RC=0
else
    FINAL_RC=$?
fi

echo "Final preview exit status: $FINAL_RC"
echo "Output saved: final-dry-run.txt"
((FINAL_RC == 0)) || {
    tail -n 12 "$LOG_DIR/final-dry-run.txt"
    die "最後一次 dry-run 失敗，取消 destroy"
}

FINAL_NAMES_FILE="$LOG_DIR/final-destroy-manifest.names"
FINAL_MANIFEST_FILE="$LOG_DIR/final-destroy-manifest.tsv"

if ! extract_destroy_names "$LOG_DIR/final-dry-run.txt" "$FINAL_NAMES_FILE" ||
   ! grep -Fxq -- "$TARGET" "$FINAL_NAMES_FILE" ||
   ! build_destroy_manifest "$FINAL_NAMES_FILE" "$FINAL_MANIFEST_FILE"; then
    die "最後一次 dry-run 的 destroy 清單無法完整解析，拒絕 destroy"
fi

if ! cmp -s "$DESTROY_NAMES_FILE" "$FINAL_NAMES_FILE"; then
    echo "ERROR: 前後兩次 dry-run 的 destroy object 清單不同。"
    diff -u "$DESTROY_NAMES_FILE" "$FINAL_NAMES_FILE" | head -n 60 || true
    die "destroy 範圍已改變，拒絕 destroy"
fi

if ! cmp -s "$DESTROY_MANIFEST_FILE" "$FINAL_MANIFEST_FILE"; then
    echo "ERROR: 前後兩次 dry-run 的 GUID/type manifest 不同。"
    diff -u "$DESTROY_MANIFEST_FILE" "$FINAL_MANIFEST_FILE" | head -n 60 || true
    die "destroy object identity 已改變，拒絕 destroy"
fi

if ! cmp -s "$LOG_DIR/dry-run.txt" "$LOG_DIR/final-dry-run.txt"; then
    echo "ERROR: 前後兩次 dry-run 原始輸出不同。"
    diff -u "$LOG_DIR/dry-run.txt" "$LOG_DIR/final-dry-run.txt" | head -n 60 || true
    die "預覽內容已改變，拒絕 destroy"
fi

echo "PASS: destroy object list unchanged"
echo "PASS: all planned GUID/type values unchanged"
echo "PASS: complete dry-run output identical"

# Check that shares did not become enabled while awaiting confirmation.
section "FINAL SHARE SAFETY CHECK"
if ! check_shares_disabled "$LOG_DIR/dataset-share-properties-final.txt"; then
    die "確認後 share properties 已改變或無法讀取；拒絕繼續"
fi
echo "PASS: no NFS/SMB share is enabled in the destroy set"

# Refresh namespace mount records after confirmation. If the cleanup scope
# changed while the user was reviewing the prompt, require a fresh run.
section "REFRESH NAMESPACE UNMOUNT PLAN"
FINAL_PLAN_BEFORE_UNMOUNT="$LOG_DIR/namespace-unmount-plan-final.tsv"
if scan_mount_namespaces "$LOG_DIR/mount-namespaces-final-before-unmount.txt" "$FINAL_PLAN_BEFORE_UNMOUNT"; then
    FINAL_MOUNT_SCAN_RC=0
else
    FINAL_MOUNT_SCAN_RC=$?
fi
((FINAL_MOUNT_SCAN_RC != 2)) || die "確認後 mount namespace 掃描不完整；拒絕繼續"

normalize_unmount_plan "$INITIAL_UNMOUNT_PLAN" "$LOG_DIR/namespace-plan-initial.signature"
normalize_unmount_plan "$FINAL_PLAN_BEFORE_UNMOUNT" "$LOG_DIR/namespace-plan-final.signature"
if ! cmp -s "$LOG_DIR/namespace-plan-initial.signature" "$LOG_DIR/namespace-plan-final.signature"; then
    echo "ERROR: 確認前後的 namespace mount scope 已改變。"
    diff -u "$LOG_DIR/namespace-plan-initial.signature" \
        "$LOG_DIR/namespace-plan-final.signature" | head -n 40 || true
    die "namespace cleanup scope changed; review a new preview before proceeding"
fi
echo "PASS: namespace mount scope unchanged after confirmation"

TEST_MODE="${SAVE_ZFS_DESTROY_TEST_MODE:-0}"
TEST_UNMOUNT="${SAVE_ZFS_DESTROY_TEST_UNMOUNT:-0}"
[[ "$TEST_MODE" == "0" || "$TEST_MODE" == "1" ]] || die "SAVE_ZFS_DESTROY_TEST_MODE 只接受 0 或 1"
[[ "$TEST_UNMOUNT" == "0" || "$TEST_UNMOUNT" == "1" ]] || die "SAVE_ZFS_DESTROY_TEST_UNMOUNT 只接受 0 或 1"
if [[ "$TEST_UNMOUNT" == "1" && "$TEST_MODE" != "1" ]]; then
    die "SAVE_ZFS_DESTROY_TEST_UNMOUNT=1 只能搭配 SAVE_ZFS_DESTROY_TEST_MODE=1"
fi

# TEST MODE remains non-destructive by default. Explicit TEST_UNMOUNT=1 opts
# into the namespace umount side effects while still skipping zfs destroy.
if [[ "$TEST_MODE" == "1" && "$TEST_UNMOUNT" != "1" ]]; then
    section "TEST MODE"
    echo "PASS: destroy manifest and GUID/type checks completed"
    echo "PASS: namespace cleanup plan refreshed and unchanged"
    echo "TEST MODE: 未執行 nsenter/umount，也不執行 zfs destroy。"
    echo "如要只測試 namespace unmount、保留 dataset，使用："
    echo "SAVE_ZFS_DESTROY_TEST_MODE=1 SAVE_ZFS_DESTROY_TEST_UNMOUNT=1"
    exit 0
fi

# Perform ordinary unmounts inside each affected mount namespace. No lazy or
# force fallback is allowed. A failure leaves the dataset intact and logs kept.
section "NAMESPACE UMOUNT"
if [[ -s "$FINAL_PLAN_BEFORE_UNMOUNT" ]]; then
    print_namespace_unmount_plan "$FINAL_PLAN_BEFORE_UNMOUNT"
    if ! unmount_namespace_plan "$FINAL_PLAN_BEFORE_UNMOUNT" "$LOG_DIR/namespace-unmount.log"; then
        die "至少一個 namespace 的一般 umount 失敗；已停止，未執行 zfs destroy。請檢查 namespace-unmount.log"
    fi
else
    echo "No namespace mounts require unmount."
    : >"$LOG_DIR/namespace-unmount.log"
fi

# Rescan every visible namespace. Do not proceed while a matching mount remains
# or if the scan is incomplete.
section "VERIFY NAMESPACE UMOUNT"
POST_UMOUNT_PLAN="$LOG_DIR/namespace-unmount-plan-after.tsv"
if scan_mount_namespaces "$LOG_DIR/mount-namespaces-after-umount.txt" "$POST_UMOUNT_PLAN"; then
    echo "PASS: no matching ZFS mounts remain in scanned process namespaces"
else
    POST_SCAN_RC=$?
    if ((POST_SCAN_RC == 1)); then
        print_namespace_unmount_plan "$POST_UMOUNT_PLAN"
        die "umount 後仍有 ZFS namespace mount；未執行 zfs destroy"
    else
        die "umount 後 namespace 掃描不完整；未執行 zfs destroy"
    fi
fi

section "VERIFY ZFS MOUNT/SHARE STATE"
if ! check_post_unmount_state "$LOG_DIR/dataset-state-after-umount.txt"; then
    die "namespace umount 後仍有 mounted/share 狀態或屬性讀取失敗；未執行 zfs destroy"
fi
echo "PASS: all planned filesystems mounted=no and shares=off"

# One final native dry-run after the namespace cleanup; the planned destroy
# set must remain exactly the same before running the original command.
section "POST-UMOUNT FINAL DRY-RUN"
if zfs destroy "${PREVIEW_ARGS[@]}" >"$LOG_DIR/post-umount-dry-run.txt" 2>&1; then
    POST_UMOUNT_PREVIEW_RC=0
else
    POST_UMOUNT_PREVIEW_RC=$?
fi
echo "Post-umount preview exit status: $POST_UMOUNT_PREVIEW_RC"
((POST_UMOUNT_PREVIEW_RC == 0)) || {
    tail -n 12 "$LOG_DIR/post-umount-dry-run.txt"
    die "namespace umount 後 dry-run 失敗；未執行 zfs destroy"
}
POST_UMOUNT_NAMES="$LOG_DIR/post-umount-destroy.names"
POST_UMOUNT_MANIFEST="$LOG_DIR/post-umount-destroy.tsv"
if ! extract_destroy_names "$LOG_DIR/post-umount-dry-run.txt" "$POST_UMOUNT_NAMES" ||
   ! grep -Fxq -- "$TARGET" "$POST_UMOUNT_NAMES" ||
   ! build_destroy_manifest "$POST_UMOUNT_NAMES" "$POST_UMOUNT_MANIFEST"; then
    die "namespace umount 後無法解析完整 destroy manifest；未執行 destroy"
fi
if ! cmp -s "$DESTROY_NAMES_FILE" "$POST_UMOUNT_NAMES" ||
   ! cmp -s "$DESTROY_MANIFEST_FILE" "$POST_UMOUNT_MANIFEST" ||
   ! cmp -s "$LOG_DIR/dry-run.txt" "$LOG_DIR/post-umount-dry-run.txt"; then
    echo "ERROR: namespace umount 前後的 destroy scope 或 preview output 不同。"
    diff -u "$DESTROY_MANIFEST_FILE" "$POST_UMOUNT_MANIFEST" | head -n 40 || true
    die "namespace umount changed the destroy plan; refusing native destroy"
fi
echo "PASS: destroy manifest and full dry-run output unchanged after namespace umount"

# Last race check immediately before the test-mode exit or native destroy.
section "LAST MOUNT NAMESPACE CHECK"
LAST_NAMESPACE_PLAN="$LOG_DIR/namespace-unmount-plan-last-check.tsv"
if scan_mount_namespaces "$LOG_DIR/mount-namespaces-last-check.txt" "$LAST_NAMESPACE_PLAN"; then
    echo "PASS: no matching namespace mounts remain"
else
    LAST_SCAN_RC=$?
    if ((LAST_SCAN_RC == 1)); then
        print_namespace_unmount_plan "$LAST_NAMESPACE_PLAN"
        die "new namespace mount appeared after cleanup; refusing zfs destroy"
    else
        die "last namespace scan incomplete; refusing zfs destroy"
    fi
fi

# Test mode with TEST_UNMOUNT=1 deliberately performs namespace unmounts but
# still stops before the destructive ZFS command.
if [[ "$TEST_MODE" == "1" ]]; then
    section "TEST MODE"
    echo "PASS: namespace mounts unmounted and verified"
    echo "PASS: all planned filesystems mounted=no and shares=off"
    echo "PASS: destroy manifest unchanged after unmount"
    echo "TEST MODE: 不執行實際 zfs destroy；dataset 仍保留。"
    exit 0
fi

# ------------------------------------------------------------
# 12. Execute the original native destroy command
run_destroy_and_verify

# ------------------------------------------------------------

# ------------------------------------------------------------
# 14. Final report
# ------------------------------------------------------------

section "FINISHED"
echo "Finished: $(date --iso-8601=seconds)"
echo "Destroy exit status: $DESTROY_RC"
if ((DESTROY_RC == 0 && POST_DESTROY_OK == 1)); then
    echo "PASS: destroy manifest 中全部 $DESTROY_COUNT 個物件均已確認不存在"
    exit 0
else
    echo "WARNING: destroy 失敗或未能確認全部計畫物件已刪除。"
    ((DESTROY_RC != 0)) && exit "$DESTROY_RC"
    exit 1
fi
