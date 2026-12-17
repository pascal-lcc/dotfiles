#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
RAW_URL="https://raw.githubusercontent.com/alexhaydock/zfs-on-wsl/main/zfs-on-wsl.sh"
LOCAL_BAK="${SCRIPT_DIR}/zfs-on-wsl.sh-local"
BUILD_OUT_BASE="${WSL_KERNEL_BUILD_BASE:-$HOME/build-kernel}"
OUT_SCRIPT="${OUT_SCRIPT:-${BUILD_OUT_BASE}/build-kernel.sh}"

if [[ "${1-}" == "--print-vars" ]]; then
    printf 'BUILD_OUT_BASE=%q\nOUT_SCRIPT=%q\n' "$BUILD_OUT_BASE" "$OUT_SCRIPT"
    exit 0
fi

TMP_SRC="$(mktemp /tmp/zfs-on-wsl.XXXXXX.sh)"
TMP_CFG="$(mktemp /tmp/pve-kconfig.XXXXXX.txt)"
trap 'rm -f "$TMP_SRC" "$TMP_CFG"' EXIT

echo "[*] 嘗試從 GitHub 抓取最新 zfs-on-wsl.sh..."
if curl -fsSL --connect-timeout 10 --max-time 30 "$RAW_URL" -o "$TMP_SRC" \
    && head -n 1 "$TMP_SRC" | grep -q '^#!'; then
    echo "[+] 已取得線上最新版 zfs-on-wsl.sh"
    if [[ ! -f "$LOCAL_BAK" ]]; then
        cp -f "$TMP_SRC" "$LOCAL_BAK"
        echo "[+] 已建立本地備份：$LOCAL_BAK"
    fi
else
    echo "[!] 無法連線或下載內容異常，改用本地備份：$LOCAL_BAK"
    if [[ ! -f "$LOCAL_BAK" ]]; then
        echo "[ERROR] 找不到本地備份 $LOCAL_BAK，無法繼續。" >&2
        exit 1
    fi
    cp -f "$LOCAL_BAK" "$TMP_SRC"
fi

mkdir -p -- "$(dirname -- "$OUT_SCRIPT")"

cat > "$TMP_CFG" << 'PASEOF'
CONFIG_VLAN_8021Q=y
CONFIG_LLC=y
CONFIG_STP=y
CONFIG_NAMESPACES=y
CONFIG_UTS_NS=y
CONFIG_IPC_NS=y
CONFIG_USER_NS=y
CONFIG_PID_NS=y
CONFIG_NET_NS=y
CONFIG_CGROUPS=y
CONFIG_CGROUP_FREEZER=y
CONFIG_CGROUP_PIDS=y
CONFIG_CGROUP_DEVICE=y
CONFIG_CGROUP_CPUACCT=y
CONFIG_CGROUP_HUGETLB=y
CONFIG_CGROUP_PERF=y
CONFIG_CGROUP_SCHED=y
CONFIG_CGROUP_MEMCG=y
CONFIG_CGROUP_MEMCG_SWAP=y
CONFIG_EFI_PARTITION=y
CONFIG_ZLIB_DEFLATE=y
CONFIG_ZLIB_INFLATE=y
CONFIG_VIRTUALIZATION=y
CONFIG_KVM=y
CONFIG_KVM_INTEL=y
CONFIG_KVM_AMD=y
CONFIG_CGROUP_NS=y
CONFIG_CGROUP_BPF=y
CONFIG_MEMCG=y
CONFIG_MEMCG_SWAP=y
CONFIG_FUSE_FS=y
CONFIG_TMPFS=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_VFS_CAP_DATA=y
CONFIG_VHOST_NET=y
CONFIG_BRIDGE=y
CONFIG_BLK_CGROUP=y
CONFIG_OVERLAY_FS=y
CONFIG_SUNRPC=y
CONFIG_NFS_FS=y
CONFIG_NFS_V3=y
CONFIG_NFS_V4=y
CONFIG_ZLIB_DEFLATE=y
CONFIG_ZLIB_INFLATE=y
CONFIG_LIBCRC32C=y
CONFIG_SOFT_WATCHDOG=y
CONFIG_BRIDGE_NETFILTER=y
CONFIG_NETFILTER_FAMILY_BRIDGE=y
CONFIG_SKB_EXTENSIONS=y
CONFIG_NET_CLS_ACT=y
CONFIG_NET_SCH_HTB=y
CONFIG_NET_SCH_INGRESS=y
CONFIG_VETH=y
CONFIG_MACVLAN=y
CONFIG_TUN=y
CONFIG_CGROUP_WRITEBACK=y
CONFIG_CPUSETS=y
CONFIG_CRYPTO_SHA256=y
CONFIG_CRYPTO_SHA512=y
CONFIG_BLK_DEV_LOOP=y
CONFIG_WATCHDOG_NOWAYOUT=y
CONFIG_VIRTIO_NET=y
CONFIG_VIRTIO_BLK=y
CONFIG_NETFILTER_XT_TARGET_MASQUERADE=y
CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y
CONFIG_NETFILTER_XT_MATCH_IPVS=y
CONFIG_NETFILTER_XT_MATCH_COMMENT=y
CONFIG_IP_VS=y
CONFIG_BLK_DEV_THROTTLING=y
CONFIG_IKCONFIG=y
CONFIG_IKCONFIG_PROC=y
# 防火牆核心支持
CONFIG_NETFILTER=y
CONFIG_NETFILTER_ADVANCED=y
CONFIG_NF_CONNTRACK=y
CONFIG_NF_CONNTRACK_PROCFS=y
CONFIG_NF_CONNTRACK_EVENTS=y
CONFIG_NF_CT_PROTO_TCP=y
CONFIG_NF_CT_PROTO_UDP=y
CONFIG_NF_CT_PROTO_ICMP=y
CONFIG_NF_TABLES=y
CONFIG_NF_TABLES_INET=y
# 這是你剛才抓到的「導航儀」，負責確認回包路徑
CONFIG_NFT_FIB_IPV4=y
# 這是讓 nftables 能處理「介面 Meta 資訊」的基礎 (例如判斷 iifname)
CONFIG_NFT_META=y
# 這是核心在做 NAT 之前，處理封包分片重組的必要零件
CONFIG_NF_DEFRAG_IPV4=y
CONFIG_NFT_CT=y
CONFIG_NFT_NAT=y
CONFIG_NFT_MASQ=y
CONFIG_NF_NAT=y
# --- 讓 iptables 指令不報錯的相容層 (這能解決 TRACE 報錯) ---
CONFIG_NETFILTER_XTABLES=y
CONFIG_NETFILTER_XT_TARGET_TRACE=y
CONFIG_NFT_COMPAT=y
# PVE 防火牆必備：完整的 Netfilter 支援
CONFIG_NETFILTER_XT_TARGET_REJECT=y
CONFIG_NETFILTER_XT_MATCH_BPF=y
CONFIG_NETFILTER_XT_MATCH_CONNLIMIT=y
CONFIG_NETFILTER_XT_MATCH_CONNTRACK=y
CONFIG_NETFILTER_XT_MATCH_STATE=y
# 具體的 iptables 支援 (PVE 強烈依賴)
CONFIG_IP_NF_IPTABLES=y
CONFIG_IP_NF_FILTER=y
CONFIG_IP_NF_TARGET_REJECT=y
CONFIG_IP_NF_MANGLE=y
CONFIG_IP_NF_RAW=y
# NFT 規則功能擴展
CONFIG_NFT_LIMIT=y
CONFIG_NFT_LOG=y
CONFIG_NFT_REJECT=y

# --- 讓核心「看懂」IPv4 流量的關鍵 (你目前缺這個) ---
CONFIG_NF_TABLES_IPV4=y
CONFIG_NFT_CHAIN_NAT_IPV4=y
CONFIG_NF_NAT_IPV4=y
CONFIG_NFT_BRIDGE_META=y
CONFIG_NFT_BRIDGE_REJECT=y

# 確保 NAT 變裝的核心邏輯
CONFIG_NF_NAT_MASQUERADE=y

CONFIG_NF_CONNTRACK_FTP=y
CONFIG_NF_CONNTRACK_TFTP=y
CONFIG_NF_NAT_FTP=y
CONFIG_NF_CONNTRACK_BRIDGE=y
CONFIG_NF_TABLES_BRIDGE=y
CONFIG_NFT_CHAIN_FORWARD_IPV4=y
CONFIG_NF_TABLES_ARP=y
# --- Linux 6.18 Legacy iptables / ip6tables 相容核心開關 ---
CONFIG_NETFILTER_XTABLES_LEGACY=y
CONFIG_IP_NF_IPTABLES_LEGACY=y
CONFIG_IP6_NF_IPTABLES=y
CONFIG_IP6_NF_IPTABLES_LEGACY=y
CONFIG_IP6_NF_TARGET_REJECT=y
CONFIG_IP6_NF_MATCH_IPV6HEADER=y
CONFIG_IP6_NF_MATCH_RT=y

# --- Bridge ebtables Legacy (解決 pve-firewall ebtables filter 報錯) ---
CONFIG_BRIDGE_NF_EBTABLES_LEGACY=y
CONFIG_BRIDGE_NF_EBTABLES=y
CONFIG_BRIDGE_EBT_BROUTE=y
CONFIG_BRIDGE_EBT_T_FILTER=y
CONFIG_BRIDGE_EBT_T_NAT=y
CONFIG_BRIDGE_EBT_ARP=y
CONFIG_BRIDGE_EBT_IP=y
CONFIG_BRIDGE_EBT_IP6=y
CONFIG_BRIDGE_EBT_LIMIT=y
CONFIG_BRIDGE_EBT_MARK=y
CONFIG_BRIDGE_EBT_MARK_T=y
CONFIG_BRIDGE_EBT_PKTTYPE=y
CONFIG_BRIDGE_EBT_STP=y
CONFIG_BRIDGE_EBT_VLAN=y
CONFIG_BRIDGE_EBT_LOG=y

# --- ipset 內建支援 (免依賴 /lib/modules) ---
CONFIG_IP_SET=y
CONFIG_IP_SET_HASH_IP=y
CONFIG_IP_SET_HASH_IPPORT=y
CONFIG_IP_SET_HASH_IPPORTNET=y
CONFIG_IP_SET_HASH_NET=y
CONFIG_IP_SET_HASH_NETPORT=y
CONFIG_IP_SET_HASH_NETIFACE=y
CONFIG_IP_SET_LIST_SET=y
CONFIG_NETFILTER_XT_SET=y

# --- pve-firewall 規則常用 Target / Match 內建支援 ---
CONFIG_NETFILTER_XT_TARGET_CT=y
CONFIG_NETFILTER_XT_TARGET_MARK=y
CONFIG_NETFILTER_XT_TARGET_CONNMARK=y
CONFIG_NETFILTER_XT_TARGET_NFLOG=y
CONFIG_NETFILTER_XT_TARGET_LOG=y
CONFIG_NETFILTER_XT_TARGET_CHECKSUM=y
CONFIG_NETFILTER_XT_MATCH_PHYSDEV=y
CONFIG_NETFILTER_XT_MATCH_MULTIPORT=y
CONFIG_NETFILTER_XT_MATCH_MAC=y
CONFIG_NETFILTER_XT_MATCH_MARK=y
CONFIG_NETFILTER_XT_MATCH_CONNMARK=y
CONFIG_NETFILTER_XT_MATCH_LIMIT=y
CONFIG_NETFILTER_XT_MATCH_IPRANGE=y
CONFIG_NETFILTER_XT_MATCH_TCPMSS=y
PASEOF

# 1. 在第一個頂格 EOF 之前插入自訂核心參數（保留原本的 EOF 行）
# 2. 將 modules_install 替換為 modules_install INSTALL_MOD_STRIP=1
# 3. 移除原本複製到 /mnt/c/ZFSonWSL 的結尾區塊
awk -v cfg="$TMP_CFG" '
  !inserted && /^EOF$/ {
    while ((getline line < cfg) > 0) print line
    close(cfg)
    print
    inserted = 1
    next
  }
  /^# Copy our kernel to C:\\ZFSonWSL/ { skip_tail = 1 }
  skip_tail { next }
  /\/mnt\/c\/ZFSonWSL/ { next }
  {
    gsub(/modules_install/, "modules_install INSTALL_MOD_STRIP=1")
    print
  }
' "$TMP_SRC" > "$OUT_SCRIPT"

# 4. 在腳本所在目錄建立目前核心版本資料夾，並放入 kernel 與 stripped modules 壓縮檔
cat >> "$OUT_SCRIPT" << 'PVEEOF'

# --- 在 build_kernel.sh 所在目錄建立目前版本資料夾並複製產物 ---
BUILD_OUT_BASE="${WSL_KERNEL_BUILD_BASE:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)}"
OUT_DIR="${BUILD_OUT_BASE}/${UPSTREAMKERNELVER}"
mkdir -p "${OUT_DIR}"

cp -fv "${KERNELDIR}/arch/x86/boot/bzImage" "${OUT_DIR}/bzImage-${UPSTREAMKERNELVER}"

REAL_VER="$(cat "${KERNELDIR}/include/config/kernel.release" 2>/dev/null || ls /lib/modules | grep "^${UPSTREAMKERNELVER##*-}" | head -n 1)"
if [[ -z "$REAL_VER" || ! -d "/lib/modules/${REAL_VER}" ]]; then
  echo "[ERROR] 找不到對應的 /lib/modules/${REAL_VER:-unknown} 目錄" >&2
  exit 1
fi

CMD="tar -czf ${OUT_DIR}/module-${REAL_VER}.tgz -C /lib/modules ${REAL_VER}"
echo "$CMD"
${SUDO} $CMD

echo "[+] 編譯產物已集中存放於：${OUT_DIR}"
ls -lh "${OUT_DIR}"
PVEEOF

# 修正上游腳本在 tag (detached HEAD) 狀態下執行 git pull 導致 set -e 中止的問題
python3 - "$OUT_SCRIPT" << 'PYFIX'
import sys
from pathlib import Path

out = Path(sys.argv[1])
s = out.read_text(encoding="utf-8")

old_k = '(cd $KERNELDIR && git reset --hard && git checkout "$UPSTREAMKERNELVER" && git pull)'
new_k = '(cd "$KERNELDIR" && git fetch --depth 1 origin "refs/tags/${UPSTREAMKERNELVER}:refs/tags/${UPSTREAMKERNELVER}" && git reset --hard && git checkout --force "$UPSTREAMKERNELVER")'
assert old_k in s, "找不到 KERNELDIR 的 git pull 區塊"
s = s.replace(old_k, new_k, 1)

old_z = """(
cd $ZFSDIR
git reset --hard
git checkout "$UPSTREAMZFSVER"
git pull
)"""
new_z = """(
cd "$ZFSDIR"
git fetch --depth 1 origin "refs/tags/${UPSTREAMZFSVER}:refs/tags/${UPSTREAMZFSVER}"
git reset --hard
git checkout --force "$UPSTREAMZFSVER"
)"""
assert old_z in s, "找不到 ZFSDIR 的 git pull 區塊"
s = s.replace(old_z, new_z, 1)

out.write_text(s, encoding="utf-8")
PYFIX

# 在寫入 CONFIG_ZFS=y 後補上 make olddefconfig，避免 make 編譯時卡在 ZFS_DEBUG (NEW) 互動詢問
python3 - "$OUT_SCRIPT" << 'PYKCFG'
import sys
from pathlib import Path

out = Path(sys.argv[1])
s = out.read_text(encoding="utf-8")
old = 'echo "CONFIG_ZFS=y" >> "$KERNELDIR/$KCONFIG_CONFIG"'
new = old + '\nmake olddefconfig'
assert old in s, "找不到 CONFIG_ZFS=y 寫入行"
if new not in s:
    s = s.replace(old, new, 1)
    out.write_text(s, encoding="utf-8")
PYKCFG

chmod +x "$OUT_SCRIPT"
bash -n "$OUT_SCRIPT"
echo "[+] 已產生並驗證語法通過：$OUT_SCRIPT"


