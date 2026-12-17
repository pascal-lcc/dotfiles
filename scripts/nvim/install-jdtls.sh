#!/usr/bin/env bash
set -euo pipefail

DEFAULT_VER="${JDTLS_VERSION:-1.55.0}"
INSTALL_JAVA=0
TARGET_VER=""

usage() {
    cat <<USAGE
用法: $(basename "$0") [版本號] [--with-apt]

  [版本號]     指定 Eclipse milestones 版本，預設為 ${DEFAULT_VER}（相容 Java 21）
  --with-apt   若系統缺少 java，嘗試透過 apt 安裝 openjdk-21-jdk
  -h, --help   顯示此說明
USAGE
}

for arg in "$@"; do
    case "$arg" in
        --with-apt) INSTALL_JAVA=1 ;;
        -h|--help) usage; exit 0 ;;
        *)
            if [[ -z "$TARGET_VER" ]]; then
                TARGET_VER="$arg"
            else
                echo "[ERROR] 無法辨識的參數: $arg" >&2
                usage
                exit 1
            fi
            ;;
    esac
done

VER="${TARGET_VER:-$DEFAULT_VER}"

if command -v java >/dev/null 2>&1; then
    echo "[OK] 偵測到 Java: $(java -version 2>&1 | head -n 1)"
else
    echo "[WARN] 系統目前找不到 java 指令（jdtls 需要 Java 執行環境，建議 OpenJDK 21）。"
    if [[ "$INSTALL_JAVA" -eq 1 ]]; then
        if command -v apt-get >/dev/null 2>&1; then
            echo "[INFO] 正在透過 apt 安裝 openjdk-21-jdk..."
            sudo apt-get update && sudo apt-get install -y openjdk-21-jdk
        else
            echo "[ERROR] 此系統無 apt-get，請手動安裝 OpenJDK 21。" >&2
            exit 1
        fi
    else
        echo "[HINT] 可執行: sudo apt update && sudo apt install -y openjdk-21-jdk（或加上 --with-apt）"
    fi
fi

DST_DIR="${HOME}/.local/share/jdtls"
CACHE_DIR="${HOME}/.cache/nvim/jdtls"

python3 - "$VER" "$DST_DIR" <<'PY'
import io
import re
import shutil
import sys
import tarfile
import urllib.request
from pathlib import Path

ver = sys.argv[1]
dst = Path(sys.argv[2])

base_url = f"https://download.eclipse.org/jdtls/milestones/{ver}/"
print(f"[INFO] 查詢里程碑目錄: {base_url}")
with urllib.request.urlopen(base_url, timeout=20) as resp:
    html = resp.read().decode("utf-8", errors="ignore")

match = re.search(r"jdt-language-server-[0-9A-Za-z._-]+\.tar\.gz", html)
if not match:
    print(f"[ERROR] 在 {base_url} 找不到 jdt-language-server tar.gz", file=sys.stderr)
    sys.exit(1)

dl_url = base_url + match.group(0)
print(f"[INFO] 下載中: {dl_url}")
with urllib.request.urlopen(dl_url, timeout=120) as resp:
    raw = resp.read()

shutil.rmtree(dst, ignore_errors=True)
dst.mkdir(parents=True, exist_ok=True)

with tarfile.open(fileobj=io.BytesIO(raw), mode="r:gz") as tf:
    tf.extractall(dst, filter="data")

print(f"[OK] 已解壓至 {dst}")
PY

rm -rf "$CACHE_DIR"
chmod +x "${DST_DIR}/bin/jdtls"
echo "[DONE] jdtls (${VER}) 安裝完成: ${DST_DIR}/bin/jdtls"
