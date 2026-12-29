#!/usr/bin/env bash
set -euo pipefail

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "錯誤：此腳本需要 root 權限才能執行。" >&2
  echo "請使用 sudo 執行此腳本，例如：sudo bash $0" >&2
  exit 1
fi

for cmd in zpool zfs pvesm awk; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "錯誤：找不到必要指令 '$cmd'。" >&2
    exit 1
  fi
done

POOL_ARR=()
while IFS= read -r pool_name; do
  [ -n "$pool_name" ] && POOL_ARR+=("$pool_name")
done < <(zpool list -H -o name 2>/dev/null || true)

if [ "${#POOL_ARR[@]}" -eq 0 ]; then
  echo "錯誤：系統中找不到任何 ZFS Pool！" >&2
  echo "請先建立 ZFS Pool 後再執行此腳本。" >&2
  exit 1
fi

echo "=================================================="
echo " 偵測到以下可用的 ZFS Pool："
echo "=================================================="

CHOSEN_POOL="${ZPOOL_NAME:-}"
if [ -n "$CHOSEN_POOL" ]; then
  valid=0
  for p in "${POOL_ARR[@]}"; do
    if [ "$p" = "$CHOSEN_POOL" ]; then
      valid=1
      break
    fi
  done
  if [ "$valid" -ne 1 ]; then
    echo "錯誤：指定的 ZPOOL_NAME='$CHOSEN_POOL' 不存在。" >&2
    exit 1
  fi
  echo "[+] 使用環境變數指定 ZFS Pool: ${CHOSEN_POOL}"
else
  PS3="請輸入對應的數字來選擇要使用的 ZFS Pool: "
  select p in "${POOL_ARR[@]}"; do
    if [ -n "${p:-}" ]; then
      CHOSEN_POOL="$p"
      echo "[+] 已選擇 ZFS Pool: ${CHOSEN_POOL}"
      break
    fi
    echo "[!] 無效的選擇，請重新輸入。"
  done
fi

TARGET_DS="${CHOSEN_POOL}/lxc"
STORAGE_ID="zfs-${CHOSEN_POOL}-lxc"

echo "[+] 目標 ZFS Dataset: ${TARGET_DS}"
echo "[+] PVE 儲存庫 ID: ${STORAGE_ID}"
echo "=================================================="

DS_EXISTS=0
if zfs list -H -o name "$TARGET_DS" >/dev/null 2>&1; then
  DS_EXISTS=1
fi

SM_EXISTS=0
if pvesm status 2>/dev/null | awk -v id="$STORAGE_ID" '$1 == id { found=1 } END { exit (found ? 0 : 1) }'; then
  SM_EXISTS=1
fi

if [ "$DS_EXISTS" -eq 1 ] || [ "$SM_EXISTS" -eq 1 ]; then
  echo "錯誤：偵測到既有資源（dataset=$DS_EXISTS, storage=$SM_EXISTS）。" >&2
  echo "基於安全考量，腳本不會自動銷毀現有資料。" >&2
  echo "若需重建，請手動清理後再執行：" >&2
  [ "$SM_EXISTS" -eq 1 ] && echo "  1. sudo pvesm remove $STORAGE_ID" >&2
  [ "$DS_EXISTS" -eq 1 ] && echo "  2. sudo zfs destroy -r $TARGET_DS" >&2
  exit 1
fi

echo "正在建立 ZFS dataset: $TARGET_DS ..."
zfs create "$TARGET_DS"
zfs set compression=zstd "$TARGET_DS"
zfs set atime=off "$TARGET_DS"
zfs set acltype=posixacl "$TARGET_DS"
zfs set xattr=sa "$TARGET_DS"
echo "ZFS 參數設定完成。"

echo "正在將 $TARGET_DS 註冊到 PVE 儲存庫 (ID: $STORAGE_ID) ..."
pvesm add zfspool "$STORAGE_ID" \
  --pool "$TARGET_DS" \
  --content rootdir,images

echo "全部完成！現在可以在 PVE 建立 LXC 時選擇 '$STORAGE_ID' 了。"
