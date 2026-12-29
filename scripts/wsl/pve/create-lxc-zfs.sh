#!/usr/bin/env bash
set -euo pipefail

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "錯誤：此腳本需要 root 權限，請用 sudo 執行。" >&2
  exit 1
fi

TMPL_STORAGE="local"
DEFAULT_TEMPLATE="ubuntu-26.04-standard_26.04-1_amd64.tar.zst"
DEFAULT_BRIDGE="vmbr0"
DEFAULT_VLAN="10"
DEFAULT_CORES="2"
DEFAULT_MEMORY="2048"
DEFAULT_SWAP="512"
DEFAULT_DISK="16"
DEFAULT_IP="dhcp"
DEFAULT_GW=""
DEFAULT_UNPRIV="1"
DEFAULT_START="1"
DEFAULT_STORAGE=""

CTID=""
HOSTNAME=""
TEMPLATE="$DEFAULT_TEMPLATE"
STORAGE="$DEFAULT_STORAGE"
CORES="$DEFAULT_CORES"
MEMORY="$DEFAULT_MEMORY"
SWAP="$DEFAULT_SWAP"
DISK="$DEFAULT_DISK"
BRIDGE="$DEFAULT_BRIDGE"
VLAN="$DEFAULT_VLAN"
IP_CFG="$DEFAULT_IP"
GW="$DEFAULT_GW"
UNPRIV="$DEFAULT_UNPRIV"
START_AFTER="$DEFAULT_START"
NON_INTERACTIVE="0"

usage() {
  local prog="${0}"
  cat <<USAGE
Usage: sudo ${prog} [options]

Options:
  --id <ctid>             CT ID（預設：自動抓下一個可用 ID）
  --hostname <name>       主機名稱
  --template <file>       範本檔名（預設：ubuntu-26.04-standard_26.04-1_amd64.tar.zst）
  --storage <id>          PVE zfspool ID（預設：自動偵測 zfs-*-lxc）
  --cores <n>             CPU 核心數（預設：2）
  --memory <mb>           記憶體 MB（預設：2048）
  --swap <mb>             Swap MB（預設：512）
  --disk <gb>             Rootfs 容量 GB（預設：16）
  --bridge <br>           Bridge 名稱（預設：vmbr0）
  --vlan <10|20|none>     VLAN tag（預設：10）
  --ip <dhcp|x.x.x.x/24>  IP 設定（預設：dhcp）
  --gw <x.x.x.x>          靜態 IP 閘道（未指定時依 VLAN/網段自動推斷）
  --privileged            建立 privileged LXC（預設為 unprivileged）
  --no-start              建立後不自動啟動
  -y, --yes               非互動模式（搭配參數使用）
  -h, --help              顯示說明

Examples:
  sudo ${prog} --id 105 --hostname apt-proxy --storage zfs-tank-lxc --vlan 10 --ip 10.10.10.50/24 --gw 10.10.10.1 --cores 2 --memory 2048 --disk 32 -y
  sudo ${prog} --id 106 --hostname test-ct --storage zfs-tank-lxc --vlan 20 --ip dhcp -y
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --id)           CTID="$2"; shift 2 ;;
    --hostname)     HOSTNAME="$2"; shift 2 ;;
    --template)     TEMPLATE="$2"; shift 2 ;;
    --storage)      STORAGE="$2"; shift 2 ;;
    --cores)        CORES="$2"; shift 2 ;;
    --memory)       MEMORY="$2"; shift 2 ;;
    --swap)         SWAP="$2"; shift 2 ;;
    --disk)         DISK="$2"; shift 2 ;;
    --bridge)       BRIDGE="$2"; shift 2 ;;
    --vlan)         VLAN="$2"; shift 2 ;;
    --ip)           IP_CFG="$2"; shift 2 ;;
    --gw)           GW="$2"; shift 2 ;;
    --privileged)   UNPRIV="0"; shift 1 ;;
    --no-start)     START_AFTER="0"; shift 1 ;;
    -y|--yes)       NON_INTERACTIVE="1"; shift 1 ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "未知參數: $1" >&2; usage; exit 2 ;;
  esac
done

detect_storage() {
  local found
  found="$(pvesm status 2>/dev/null | awk '$2 == "zfspool" && $1 ~ /^zfs-.*-lxc$/ {print $1; exit}')"
  if [ -n "$found" ]; then
    printf '%s\n' "$found"
  else
    found="$(pvesm status 2>/dev/null | awk '$2 == "zfspool" && $1 ~ /lxc/ {print $1; exit}')"
    printf '%s\n' "${found:-local-zfs}"
  fi
}

suggest_ctid() {
  if command -v pvesh >/dev/null 2>&1; then
    pvesh get /cluster/nextid 2>/dev/null || echo "100"
  else
    echo "100"
  fi
}

prompt_default() {
  local label="$1" def="$2" ans
  read -r -p "${label} [${def}]: " ans
  if [ -z "$ans" ]; then
    printf '%s\n' "$def"
  else
    printf '%s\n' "$ans"
  fi
}

collect_templates() {
  local -a local_list=()
  local -a avail_list=()
  local line fname

  if pveam list "$TMPL_STORAGE" >/dev/null 2>&1; then
    while IFS= read -r line; do
      fname="${line##*/}"
      fname="${fname%% *}"
      [ -n "$fname" ] && local_list+=("$fname")
    done < <(pveam list "$TMPL_STORAGE" 2>/dev/null | awk 'NR>1 {print $1}')
  fi

  if [ -d /var/lib/vz/template/cache ]; then
    while IFS= read -r fname; do
      [ -n "$fname" ] && local_list+=("$fname")
    done < <(find /var/lib/vz/template/cache -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tar.xz' -o -name '*.tar.zst' \) -printf '%f\n' 2>/dev/null | sort -u)
  fi

  if pveam available --section system >/dev/null 2>&1; then
    while IFS= read -r fname; do
      [ -n "$fname" ] && avail_list+=("$fname")
    done < <(pveam available --section system 2>/dev/null | awk '$2 ~ /^(ubuntu|debian)-/ {print $2}' | sort -u)
  fi

  declare -A seen=()
  ALL_TEMPLATES=()
  TEMPLATE_TAGS=()

  for fname in "${local_list[@]}"; do
    if [ -z "${seen[$fname]:-}" ]; then
      seen["$fname"]=1
      ALL_TEMPLATES+=("$fname")
      TEMPLATE_TAGS+=("已下載")
    fi
  done

  for fname in "${avail_list[@]}"; do
    if [ -z "${seen[$fname]:-}" ]; then
      seen["$fname"]=1
      ALL_TEMPLATES+=("$fname")
      TEMPLATE_TAGS+=("線上")
    fi
  done
}

detect_gateway_for_ip() {
  local ip_cidr="$1" vlan="$2" bridge="$3"
  local ip_only prefix candidate

  ip_only="${ip_cidr%%/*}"
  prefix="${ip_only%.*}"

  if command -v ip >/dev/null 2>&1; then
    if [ -n "$vlan" ] && [ "$vlan" != "none" ]; then
      candidate="$(ip -4 -o addr show dev "${bridge}.${vlan}" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
      if [ -n "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    fi
    candidate="$(ip -4 -o addr show 2>/dev/null | awk -v p="$prefix." '$4 ~ ("^" p) {print $4}' | cut -d/ -f1 | head -n1)"
    if [ -n "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  fi

  case "$vlan" in
    10) printf '10.10.10.1\n'; return 0 ;;
    20) printf '10.10.20.1\n'; return 0 ;;
  esac

  if [ -n "$prefix" ] && [ "$prefix" != "$ip_only" ]; then
    printf '%s.1\n' "$prefix"
  fi
}

[ -z "$STORAGE" ] && STORAGE="$(detect_storage)"
SUGGEST_ID="$(suggest_ctid)"

if [ "$NON_INTERACTIVE" -eq 0 ]; then
  echo "=== PVE ZFS LXC 建立精靈 ==="
  CTID="$(prompt_default "CT ID" "${CTID:-$SUGGEST_ID}")"
  HOSTNAME="$(prompt_default "Hostname" "${HOSTNAME:-ct-${CTID}}")"

  echo "[*] 正在讀取本機已下載與線上 Ubuntu/Debian 範本清單..."
  pveam update >/dev/null 2>&1 || true
  collect_templates

  if [ "${#ALL_TEMPLATES[@]}" -gt 0 ]; then
    echo "可用範本清單："
    idx=1
    for i in "${!ALL_TEMPLATES[@]}"; do
      printf "  %d) [%s] %s\n" "$idx" "${TEMPLATE_TAGS[$i]}" "${ALL_TEMPLATES[$i]}"
      idx=$((idx + 1))
    done
    custom_idx="$idx"
    printf "  %d) 自訂檔名 / 手動輸入\n" "$custom_idx"
    tmpl_choice="$(prompt_default "選擇範本編號" "1")"
    if [[ "$tmpl_choice" =~ ^[0-9]+$ ]] && [ "$tmpl_choice" -ge 1 ] && [ "$tmpl_choice" -le "${#ALL_TEMPLATES[@]}" ]; then
      TEMPLATE="${ALL_TEMPLATES[$((tmpl_choice - 1))]}"
    elif [ "$tmpl_choice" = "$custom_idx" ]; then
      TEMPLATE="$(prompt_default "輸入範本檔名" "$TEMPLATE")"
    else
      TEMPLATE="$tmpl_choice"
    fi
  else
    TEMPLATE="$(prompt_default "範本檔名" "$TEMPLATE")"
  fi

  STORAGE="$(prompt_default "PVE Storage (zfspool)" "$STORAGE")"
  CORES="$(prompt_default "CPU cores" "$CORES")"
  MEMORY="$(prompt_default "Memory (MB)" "$MEMORY")"
  SWAP="$(prompt_default "Swap (MB)" "$SWAP")"
  DISK="$(prompt_default "Disk size (GB)" "$DISK")"
  BRIDGE="$(prompt_default "Network Bridge" "$BRIDGE")"

  echo "VLAN 選項：10 / 20 / none（或其他 VLAN ID）"
  VLAN="$(prompt_default "VLAN tag" "$VLAN")"

  IP_CFG="$(prompt_default "IP (dhcp 或 10.10.10.50/24)" "$IP_CFG")"
  if [ "$IP_CFG" != "dhcp" ]; then
    suggested_gw="$(detect_gateway_for_ip "$IP_CFG" "$VLAN" "$BRIDGE")"
    GW="$(prompt_default "Gateway IP" "${GW:-$suggested_gw}")"
  fi

  UNPRIV="$(prompt_default "Unprivileged (1=是, 0=否)" "$UNPRIV")"
  START_AFTER="$(prompt_default "建立後啟動 (1=是, 0=否)" "$START_AFTER")"
fi

[ -z "$CTID" ] && CTID="$SUGGEST_ID"
[ -z "$HOSTNAME" ] && HOSTNAME="ct-${CTID}"

if pct status "$CTID" >/dev/null 2>&1; then
  echo "錯誤：CT ID $CTID 已存在。" >&2
  exit 1
fi

if pveam list "$TMPL_STORAGE" 2>/dev/null | grep -qF "$TEMPLATE" || [ -f "/var/lib/vz/template/cache/${TEMPLATE}" ]; then
  echo "[=] 範本已存在，略過下載: ${TMPL_STORAGE}:vztmpl/${TEMPLATE}"
else
  echo "[*] 正在更新範本清單並下載: ${TEMPLATE} ..."
  pveam update
  pveam download "$TMPL_STORAGE" "$TEMPLATE"
fi

NET0="name=eth0,bridge=${BRIDGE}"
if [ "$VLAN" != "none" ] && [ -n "$VLAN" ]; then
  NET0="${NET0},tag=${VLAN}"
fi
if [ "$IP_CFG" = "dhcp" ]; then
  NET0="${NET0},ip=dhcp"
else
  [ -z "$GW" ] && GW="$(detect_gateway_for_ip "$IP_CFG" "$VLAN" "$BRIDGE")"
  NET0="${NET0},ip=${IP_CFG}"
  [ -n "$GW" ] && NET0="${NET0},gw=${GW}"
fi

echo "[*] 建立 CT ${CTID} (${HOSTNAME}) 於 ${STORAGE} ..."
pct create "$CTID" "${TMPL_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$HOSTNAME" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "${STORAGE}:${DISK}" \
  --net0 "$NET0" \
  --unprivileged "$UNPRIV" \
  --features "nesting=1,fuse=1"

echo "[+] CT ${CTID} 建立完成。"

if [ "$START_AFTER" = "1" ]; then
  echo "[*] 啟動 CT ${CTID} ..."
  pct start "$CTID"
fi
