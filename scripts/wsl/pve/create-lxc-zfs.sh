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
  --bridge <br>           Bridge 名稱（預設：自動偵測 vmbr*）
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



detect_default_bridge() {
  local br
  if command -v bridge >/dev/null 2>&1; then
    br="$(bridge -o link show 2>/dev/null | awk '{print $2}' | grep -E '^vmbr[0-9]+' | sort -V | head -n 1)"
  fi
  if [ -z "$br" ]; then
    br="$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | awk '{print $1}' | grep -E '^vmbr[0-9]+' | sort -V | head -n 1)"
  fi
  if [ -z "$br" ]; then
    br="$(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | awk '{print $1}' | head -n 1)"
  fi
  printf '%s\n' "${br:-vmbr0}"
}

collect_bridges() {
  BRIDGES=()
  local br
  while IFS= read -r br; do
    [ -n "$br" ] && BRIDGES+=("$br")
  done < <(ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | awk '{print $1}' | sort -V -u)
}

prompt_bridge() {
  local def="$1" ans idx custom_idx chosen br
  collect_bridges
  if [ "${#BRIDGES[@]}" -gt 0 ]; then
    local found=0 br_item
    for br_item in "${BRIDGES[@]}"; do
      if [ "$br_item" = "$def" ]; then
        found=1
        break
      fi
    done
    if [ "$found" -eq 0 ] && [ "${BRIDGE_EXPLICIT:-0}" -eq 0 ]; then
      def="${BRIDGES[0]}"
    fi
    echo "可用 Bridge 清單：" >&2
    idx=1
    for br in "${BRIDGES[@]}"; do
      if [ "$br" = "$def" ]; then
        printf "  %d) %s (預設)\n" "$idx" "$br" >&2
      else
        printf "  %d) %s\n" "$idx" "$br" >&2
      fi
      idx=$((idx + 1))
    done
    custom_idx="$idx"
    printf "  %d) 自訂 Bridge 名稱 / 手動輸入\n" "$custom_idx" >&2
    while true; do
      read -r -p "選擇 Bridge 編號或名稱 [${def}]: " ans
      if [ -z "$ans" ]; then
        chosen="$def"
        break
      elif [[ "$ans" =~ ^[0-9]+$ ]]; then
        if [ "$ans" -ge 1 ] && [ "$ans" -le "${#BRIDGES[@]}" ]; then
          chosen="${BRIDGES[$((ans - 1))]}"
          break
        elif [ "$ans" -eq "$refresh_idx" ]; then
        rm -f "$TMPL_CACHE_FILE"
        collect_templates 1
        continue
      elif [ "$ans" -eq "$custom_idx" ]; then
          read -r -p "輸入自訂 Bridge 名稱 [${def}]: " chosen
          chosen="${chosen:-$def}"
          break
        else
          echo "[!] 無效編號 ${ans}，請輸入 1-${custom_idx}、Bridge 名稱，或直接按 Enter 使用預設 (${def})。" >&2
        fi
      else
        chosen="$ans"
        break
      fi
    done
    printf "[+] 已選擇 Bridge: %s\n" "$chosen" >&2
    printf '%s\n' "$chosen"
  else
    prompt_default "Network Bridge" "$def"
  fi
}

TMPL_CACHE_FILE="${TMPL_CACHE_FILE:-/etc/pve-lxc-helper/templates_cache.csv}"
TMPL_CACHE_TTL="${TMPL_CACHE_TTL:-86400}"

detect_vlan_entries() {
  local br_filter="${1:-}"
  local line ifname vid src
  VLAN_IDS=()
  VLAN_SOURCES=()
  declare -A seen_vid=()
  [ -n "$br_filter" ] || return 0
  while IFS= read -r line; do
    ifname="${line%% *}"
    src="${line#* }"
    vid="${ifname##*.}"
    case "$vid" in ''|*[!0-9]*) continue ;; esac
    if [ -z "${seen_vid[$vid]:-}" ]; then
      seen_vid["$vid"]=1
      VLAN_IDS+=("$vid")
      VLAN_SOURCES+=("$src")
    fi
  done < <(
    ip -o link show 2>/dev/null | awk -v br="$br_filter" -F': ' '{
      name=$2; sub(/@.*/, "", name);
      if (name ~ ("^" br "\.[0-9]+$")) {
        split(name, a, ".");
        print name " " a[1];
      }
    }' | sort -t. -k2,2n -u
  )
}

prompt_vlan() {
  local current="${1:-10}" bridge="${2:-vmbr1}"
  local -a vlans=()
  local iface tag choice idx custom_idx def_vlan

  while IFS= read -r iface; do
    case "$iface" in
      "${bridge}."*)
        tag="${iface#${bridge}.}"
        case "$tag" in
          *[!0-9]*|"") continue ;;
        esac
        case " ${vlans[*]} " in
          *" $tag "*) ;;
          *) vlans+=("$tag") ;;
        esac
        ;;
    esac
  done < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1)

  if [ "${#vlans[@]}" -eq 0 ]; then
    vlans=(10 20)
  fi

  def_vlan="$current"
  case "$def_vlan" in
    ""|none)
      def_vlan="${vlans[0]}"
      ;;
  esac

  echo "可用 VLAN 清單（依 bridge 子介面偵測）：" >&2
  idx=1
  for tag in "${vlans[@]}"; do
    if [ "$tag" = "$def_vlan" ]; then
      printf "  %d) %s (來自 %s) (預設)
" "$idx" "$tag" "$bridge" >&2
    else
      printf "  %d) %s (來自 %s)
" "$idx" "$tag" "$bridge" >&2
    fi
    idx=$((idx + 1))
  done
  local none_idx="$idx"
  printf "  %d) none (不加 VLAN tag)
" "$none_idx" >&2
  custom_idx=$((none_idx + 1))
  printf "  %d) 自訂 VLAN ID / 手動輸入
" "$custom_idx" >&2

  choice="$(prompt_default "選擇 VLAN tag 編號或值" "$def_vlan")"
  case "$choice" in
    none|NONE)
      printf 'none
'
      return 0
      ;;
    "$custom_idx")
      prompt_default "輸入 VLAN ID (或 none)" "$def_vlan"
      return 0
      ;;
    "$none_idx")
      printf 'none
'
      return 0
      ;;
  esac

  if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#vlans[@]}" ]; then
    printf '%s
' "${vlans[$((choice - 1))]}"
    return 0
  fi

  for tag in "${vlans[@]}"; do
    if [ "$choice" = "$tag" ]; then
      printf '%s
' "$tag"
      return 0
    fi
  done

  printf '%s
' "$choice"
}









load_avail_templates_cached() {
  local force="${1:-0}" now mtime age cache_dir lock_file tmp_file out line fname
  cache_dir="$(dirname "$TMPL_CACHE_FILE")"
  lock_file="${cache_dir}/templates.lock"
  tmp_file="${TMPL_CACHE_FILE}.tmp.$$"
  now="$(date +%s)"

  if [ "$force" -eq 0 ] && [ -s "$TMPL_CACHE_FILE" ]; then
    mtime="$(stat -c %Y "$TMPL_CACHE_FILE" 2>/dev/null || echo 0)"
    age=$((now - mtime))
    if [ "$age" -lt "${TMPL_CACHE_TTL:-86400}" ]; then
      echo "[*] 使用快取範本清單: $TMPL_CACHE_FILE" >&2
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
          線上,*|已下載,*) fname="${line#*,}" ;;
          線上\|*|已下載\|*) fname="${line#*|}" ;;
          *) fname="$line" ;;
        esac
        printf '線上|%s
' "$fname"
      done < "$TMPL_CACHE_FILE"
      return 0
    fi
  fi

  mkdir -p "$cache_dir" 2>/dev/null || true

  (
    flock -w 20 9 || exit 0
    now="$(date +%s)"
    if [ "$force" -eq 0 ] && [ -s "$TMPL_CACHE_FILE" ]; then
      mtime="$(stat -c %Y "$TMPL_CACHE_FILE" 2>/dev/null || echo 0)"
      age=$((now - mtime))
      if [ "$age" -lt "${TMPL_CACHE_TTL:-86400}" ]; then
        exit 0
      fi
    fi

    if [ "$force" -eq 1 ]; then
      echo "[*] 正在更新 pveam 索引..." >&2
      if command -v timeout >/dev/null 2>&1; then
        timeout 35 pveam update >/dev/null 2>&1 || true
      else
        pveam update >/dev/null 2>&1 || true
      fi
    fi

    echo "[*] 正在抓取線上 Ubuntu/Debian 範本清單..." >&2
    if command -v timeout >/dev/null 2>&1; then
      out="$(timeout 30 pveam available --section system 2>/dev/null || true)"
    else
      out="$(pveam available --section system 2>/dev/null || true)"
    fi

    if [ -n "$out" ]; then
      printf '%s
' "$out" | awk '$2 ~ /^(ubuntu|debian)-/ {print "線上|" $2}' | sort -u > "$tmp_file"
      if [ -s "$tmp_file" ]; then
        mv -f "$tmp_file" "$TMPL_CACHE_FILE"
      else
        rm -f "$tmp_file"
      fi
    fi
  ) 9>"$lock_file"

  if [ -s "$TMPL_CACHE_FILE" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$line" in
        線上,*|已下載,*) fname="${line#*,}" ;;
        線上\|*|已下載\|*) fname="${line#*|}" ;;
        *) fname="$line" ;;
      esac
      printf '線上|%s
' "$fname"
    done < "$TMPL_CACHE_FILE"
  fi
}

collect_templates() {
  local force="${1:-0}" line tag fname now mtime age cache_ok=0
  local -A seen=()
  ALL_TEMPLATES=()
  TEMPLATE_TAGS=()

  # 1. 本機已下載清單（僅讀快取目錄，避免額外呼叫 pveam list）
  if [ -d /var/lib/vz/template/cache ]; then
    while IFS= read -r fname; do
      if [ -n "$fname" ] && [ -z "${seen[$fname]:-}" ]; then
        seen["$fname"]=1
        ALL_TEMPLATES+=("$fname")
        TEMPLATE_TAGS+=("已下載")
      fi
    done < <(find /var/lib/vz/template/cache -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tar.xz' -o -name '*.tar.zst' \) -printf '%f
' 2>/dev/null | sort -u)
  fi

  # 2. 線上清單：快取存在且未逾 TTL、且非強制重查時，直接讀快取不再查 pveam
  if [ "$force" -eq 0 ] && [ -s "$TMPL_CACHE_FILE" ]; then
    now="$(date +%s)"
    mtime="$(stat -c %Y "$TMPL_CACHE_FILE" 2>/dev/null || echo 0)"
    age=$((now - mtime))
    if [ "$age" -lt "${TMPL_CACHE_TTL:-86400}" ]; then
      cache_ok=1
      echo "[*] 使用快取範本清單: $TMPL_CACHE_FILE" >&2
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in
          線上,*|已下載,*)
            tag="${line%%,*}"
            fname="${line#*,}"
            ;;
          線上\|*|已下載\|*)
            tag="${line%%|*}"
            fname="${line#*|}"
            ;;
          *)
            tag="線上"
            fname="$line"
            ;;
        esac
        [ -n "$fname" ] || continue
        if [ -z "${seen[$fname]:-}" ]; then
          seen["$fname"]=1
          ALL_TEMPLATES+=("$fname")
          TEMPLATE_TAGS+=("$tag")
        fi
      done < "$TMPL_CACHE_FILE"
      return 0
    fi
  fi

  # 3. 僅在無快取、逾 TTL 或使用者選「8) 重新取得列表（強制重查）」時才呼叫 load_avail_templates_cached
  if [ "$cache_ok" -eq 0 ]; then
    while IFS='|' read -r tag fname; do
      [ -n "$fname" ] || continue
      if [ -z "${seen[$fname]:-}" ]; then
        seen["$fname"]=1
        ALL_TEMPLATES+=("$fname")
        TEMPLATE_TAGS+=("${tag:-線上}")
      fi
    done < <(load_avail_templates_cached "$force")
  fi
}

prompt_template() {
  local def="${1:-}" ans idx i custom_idx refresh_idx chosen
  while true; do
    echo "可用範本清單：" >&2
    idx=1
    for i in "${!ALL_TEMPLATES[@]}"; do
      printf "  %d) [%s] %s\n" "$idx" "${TEMPLATE_TAGS[$i]:-線上}" "${ALL_TEMPLATES[$i]}" >&2
      idx=$((idx + 1))
    done
    custom_idx="$idx"
    refresh_idx=$((idx + 1))
    printf "  %d) 自訂檔名 / 手動輸入\n" "$custom_idx" >&2
    printf "  %d) 重新取得列表（強制重查）\n" "$refresh_idx" >&2

    read -r -p "選擇範本編號 [1]: " ans
    ans="${ans:-1}"

    if [[ "$ans" =~ ^[0-9]+$ ]]; then
      if [ "$ans" -ge 1 ] && [ "$ans" -le "${#ALL_TEMPLATES[@]}" ]; then
        chosen="${ALL_TEMPLATES[$((ans - 1))]}"
        printf '%s\n' "$chosen"
        return 0
      elif [ "$ans" -eq "$custom_idx" ]; then
        read -r -p "輸入範本檔名 [${def}]: " chosen
        chosen="${chosen:-$def}"
        printf '%s\n' "$chosen"
        return 0
      elif [ "$ans" -eq "$refresh_idx" ]; then
        rm -f "$TMPL_CACHE_FILE"
        echo "[*] 正在重新取得本機與線上範本清單..." >&2
        collect_templates 1
        continue
      fi
    else
      printf '%s\n' "$ans"
      return 0
    fi
    echo "[!] 無效編號 ${ans}，請重新輸入。" >&2
  done
}

collect_zfspools() {
  local line sid stype status
  local -a zfs_ids=() zfs_meta=() other_ids=() other_meta=()
  ZFS_STORAGES=()
  ZFS_STORAGE_META=()

  while IFS= read -r line; do
    sid="$(printf '%s
' "$line" | awk '{print $1}')"
    stype="$(printf '%s
' "$line" | awk '{print $2}')"
    status="$(printf '%s
' "$line" | awk '{print $3}')"
    [ -n "$sid" ] || continue
    if [ "$stype" = "zfspool" ]; then
      zfs_ids+=("$sid")
      zfs_meta+=("${stype}, ${status:-unknown}")
    else
      other_ids+=("$sid")
      other_meta+=("${stype:-other}, ${status:-unknown}")
    fi
  done < <(pvesm status 2>/dev/null | awk 'NR>1 {print $1, $2, $3}')

  ZFS_STORAGES=("${zfs_ids[@]}" "${other_ids[@]}")
  ZFS_STORAGE_META=("${zfs_meta[@]}" "${other_meta[@]}")
}

prompt_storage() {
  local def="$1" ans custom_ans idx custom_idx chosen i sid meta
  collect_zfspools
  if [ "${#ZFS_STORAGES[@]}" -gt 0 ]; then
    echo "可用 Storage 清單：" >&2
    idx=1
    for i in "${!ZFS_STORAGES[@]}"; do
      sid="${ZFS_STORAGES[$i]}"
      meta="${ZFS_STORAGE_META[$i]}"
      if [ "$sid" = "$def" ]; then
        printf "  %d) %s [%s] (預設)
" "$idx" "$sid" "$meta" >&2
      else
        printf "  %d) %s [%s]
" "$idx" "$sid" "$meta" >&2
      fi
      idx=$((idx + 1))
    done
    custom_idx="$idx"
    printf "  %d) 自訂 Storage ID / 手動輸入
" "$custom_idx" >&2
    while true; do
      read -r -p "選擇 Storage 編號或名稱 [${def}]: " ans
      if [ -z "$ans" ]; then
        chosen="$def"
        break
      elif [[ "$ans" =~ ^[0-9]+$ ]]; then
        if [ "$ans" -ge 1 ] && [ "$ans" -le "${#ZFS_STORAGES[@]}" ]; then
          chosen="${ZFS_STORAGES[$((ans - 1))]}"
          break
        elif [ "$ans" -eq "$custom_idx" ]; then
          read -r -p "輸入自訂 Storage ID [${def}]: " custom_ans
          chosen="${custom_ans:-$def}"
          break
        else
          echo "[!] 無效編號 ${ans}，請輸入 1-${custom_idx}、Storage 名稱，或直接按 Enter 使用預設 (${def})。" >&2
        fi
      else
        chosen="$ans"
        break
      fi
    done
    printf "[+] 已選擇 Storage: %s
" "$chosen" >&2
    printf '%s
' "$chosen"
  else
    echo "(!) 未偵測到 PVE Storage 清單，改為手動輸入。" >&2
    prompt_default "PVE Storage (zfspool)" "$def"
  fi
}
[ -z "$STORAGE" ] && STORAGE="$(detect_storage)"
SUGGEST_ID="$(suggest_ctid)"

detect_gateway_for_ip() {
  local ip_cidr="${1:-}" vlan_id="${2:-}" bridge="${3:-}"
  local ip_only prefix_base iface gw dev_cidr

  case "$ip_cidr" in
    ""|dhcp|DHCP)
      return 0
      ;;
  esac

  ip_only="${ip_cidr%%/*}"
  prefix_base="${ip_only%.*}"

  iface="$bridge"
  if [ -n "$bridge" ] && [ -n "$vlan_id" ] && [ "$vlan_id" != "none" ]; then
    if ip link show "${bridge}.${vlan_id}" >/dev/null 2>&1; then
      iface="${bridge}.${vlan_id}"
    fi
  fi

  if [ -n "$iface" ]; then
    gw="$(ip -4 route show dev "$iface" 2>/dev/null | awk '/default/ {print $3; exit}')"
    if [ -n "$gw" ]; then
      printf '%s
' "$gw"
      return 0
    fi
    dev_cidr="$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4; exit}')"
    if [ -n "$dev_cidr" ] && [[ "$dev_cidr" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+/ ]]; then
      printf '%s.1
' "${BASH_REMATCH[1]}"
      return 0
    fi
  fi

  if [ -n "$prefix_base" ] && [ "$prefix_base" != "$ip_only" ]; then
    gw="$(ip -4 route show 2>/dev/null | awk -v p="$prefix_base." '$1 == "default" && $3 ~ ("^" p) {print $3; exit}')"
    if [ -n "$gw" ]; then
      printf '%s
' "$gw"
      return 0
    fi
    printf '%s.1
' "$prefix_base"
    return 0
  fi

  return 0
}

if [ "$NON_INTERACTIVE" -eq 0 ]; then
  echo "=== PVE ZFS LXC 建立精靈 ==="
  CTID="$(prompt_default "CT ID" "${CTID:-$SUGGEST_ID}")"
  HOSTNAME="$(prompt_default "Hostname" "${HOSTNAME:-ct-${CTID}}")"

  echo "[*] 正在讀取本機已下載與線上 Ubuntu/Debian 範本清單..."
  collect_templates

  while true; do
    if [ "${#ALL_TEMPLATES[@]}" -gt 0 ]; then
      echo "可用範本清單："
      idx=1
      for i in "${!ALL_TEMPLATES[@]}"; do
        printf "  %d) [%s] %s\n" "$idx" "${TEMPLATE_TAGS[$i]}" "${ALL_TEMPLATES[$i]}"
        idx=$((idx + 1))
      done
      custom_idx="$idx"
      printf "  %d) 自訂檔名 / 手動輸入\n" "$custom_idx"
      refresh_idx=$((custom_idx + 1))
      printf "  %d) 重新取得列表（強制重查）\n" "$refresh_idx"
      tmpl_choice="$(prompt_default "選擇範本編號" "1")"
      if [[ "$tmpl_choice" =~ ^[0-9]+$ ]] && [ "$tmpl_choice" -ge 1 ] && [ "$tmpl_choice" -le "${#ALL_TEMPLATES[@]}" ]; then
        TEMPLATE="${ALL_TEMPLATES[$((tmpl_choice - 1))]}"
        break
      elif [ "$tmpl_choice" = "$refresh_idx" ]; then
        rm -f "$TMPL_CACHE_FILE"
        echo "[*] 正在強制更新 pveam 索引與範本快取..."
        pveam update >/dev/null 2>&1 || true
        collect_templates 1
        continue
      elif [ "$tmpl_choice" = "$custom_idx" ]; then
      TEMPLATE="$(prompt_default "輸入範本檔名" "$TEMPLATE")"
        break
      else
        TEMPLATE="$tmpl_choice"
        break
      fi
    else
      TEMPLATE="$(prompt_default "範本檔名" "$TEMPLATE")"
      break
    fi
  done

  STORAGE="$(prompt_storage "$STORAGE")"
  CORES="$(prompt_default "CPU cores" "$CORES")"
  MEMORY="$(prompt_default "Memory (MB)" "$MEMORY")"
  SWAP="$(prompt_default "Swap (MB)" "$SWAP")"
  DISK="$(prompt_default "Disk size (GB)" "$DISK")"
  if [ "${BRIDGE_EXPLICIT:-0}" -eq 0 ]; then
    BRIDGE="$(detect_default_bridge)"
  fi
  BRIDGE="$(prompt_bridge "$BRIDGE")"

  echo "VLAN 選項：10 / 20 / none（或其他 VLAN ID）"
  VLAN="$(prompt_vlan "$VLAN" "$BRIDGE")"

  if [ "$VLAN" != "none" ] && [[ "$VLAN" =~ ^[0-9]+$ ]]; then ip_hint="10.10.${VLAN}.50/24"; else ip_hint="10.10.10.50/24"; fi
    IP_CFG="$(prompt_default "IP (dhcp 或 ${ip_hint})" "$IP_CFG")"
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

detect_gateway_for_ip() {
  local ip_cidr="${1:-}" vlan_id="${2:-}" bridge="${3:-}"
  local ip_only prefix_base iface gw

  case "$ip_cidr" in
    ""|dhcp|DHCP)
      return 0
      ;;
  esac

  iface="$bridge"
  if [ -n "$bridge" ] && [ -n "$vlan_id" ] && [ "$vlan_id" != "none" ]; then
    if ip link show "${bridge}.${vlan_id}" >/dev/null 2>&1; then
      iface="${bridge}.${vlan_id}"
    fi
  fi

  if [ -n "$iface" ]; then
    gw="$(ip -4 route show dev "$iface" 2>/dev/null | awk '/default/ {print $3; exit}')"
    if [ -n "$gw" ]; then
      printf '%s
' "$gw"
      return 0
    fi
  fi

  ip_only="${ip_cidr%%/*}"
  prefix_base="${ip_only%.*}"

  if [ -n "$prefix_base" ] && [ "$prefix_base" != "$ip_only" ]; then
    printf '%s.1
' "$prefix_base"
    return 0
  fi

  case "$vlan_id" in
    10) printf '10.10.10.1
' ;;
    20) printf '10.10.20.1
' ;;
    *)  return 0 ;;
  esac
}
