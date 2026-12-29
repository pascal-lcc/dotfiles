#!/usr/bin/env bash
set -euo pipefail

PROXY_FILE="/etc/apt/apt.conf.d/02proxy"
DEFAULT_PROXY="${APT_PROXY:-http://10.20.24.171:3142}"

normalize_proxy_url() {
  local raw="$1"
  local scheme="" rest="" host="" port=""

  raw="${raw%/}"
  case "$raw" in
    http://*|https://*)
      scheme="${raw%%://*}://"
      rest="${raw#*://}"
      ;;
    *)
      scheme="http://"
      rest="$raw"
      ;;
  esac

  case "$rest" in
    \[*\]:*)
      host="${rest%%]:*}]"
      port="${rest##*:}"
      ;;
    \[*\])
      host="$rest"
      port="3142"
      ;;
    *:*)
      host="${rest%%:*}"
      port="${rest##*:}"
      ;;
    *)
      host="$rest"
      port="3142"
      ;;
  esac

  [ -z "$port" ] && port="3142"
  printf '%s%s:%s\n' "$scheme" "$host" "$port"
}

collect_sources() {
  local f
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] && printf '%s\n' "$f"
  done
}

need_sudo() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

cmd_status() {
  echo "[*] APT Proxy: $PROXY_FILE"
  if [ -f "$PROXY_FILE" ]; then
    sed -n '1,20p' "$PROXY_FILE"
  else
    echo "  (disabled / not present)"
  fi
  echo "[*] Debian sources:"
  while IFS= read -r f; do
    grep -nE 'https?://(deb|security)\.debian\.org' "$f" | sed "s|^|$f:|" || true
  done < <(collect_sources)
}

cmd_on() {
  local raw="${1:-$DEFAULT_PROXY}"
  local url
  url="$(normalize_proxy_url "$raw")"

  need_sudo tee "$PROXY_FILE" >/dev/null <<PROXYEOF
Acquire::http::Proxy "${url}";
Acquire::https::Proxy "DIRECT";
PROXYEOF

  while IFS= read -r f; do
    need_sudo sed -i \
      -e 's|https://deb\.debian\.org|http://deb.debian.org|g' \
      -e 's|https://security\.debian\.org|http://security.debian.org|g' \
      "$f"
  done < <(collect_sources)

  echo "[+] Enabled APT proxy: $url"
}

cmd_off() {
  need_sudo rm -f "$PROXY_FILE"
  echo "[+] Disabled APT proxy ($PROXY_FILE removed; sources.list/.sources untouched)"
}

case "${1:-status}" in
  on)     shift; cmd_on "${1:-}" ;;
  off)    cmd_off ;;
  status) cmd_status ;;
  *)
    echo "Usage: $0 {on [ip|host[:port]|url]|off|status}" >&2
    exit 2
    ;;
esac
