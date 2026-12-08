#!/usr/bin/env bash
set -euo pipefail
exec 2>>/tmp/tmux-clip-debug.log
export LC_ALL=C

OSC52_LIMIT=65536
CHUNK_SIZE=16384

pane_id=""

if [ "$#" -ge 2 ] && [ "$1" = "--pane-id" ]; then
    pane_id="$2"
    shift 2
fi

if [ "$#" -gt 1 ]; then
    echo "Usage: tmux-clip-send.sh [--pane-id ID] [file]" >&2
    exit 1
fi

TMP_DIR=$(mktemp -d /tmp/tmux-clip-send.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

INPUT="$TMP_DIR/input"
ENCODED="$TMP_DIR/input.b64"

if [ "$#" -eq 1 ]; then
    cat -- "$1" >"$INPUT"
else
    cat >"$INPUT"
fi

size=$(wc -c <"$INPUT")
echo "CLIP DEBUG: sender size=$size limit=$OSC52_LIMIT" >&2

# 取得目前 pane 對應的 client tty。
if [ -z "$pane_id" ]; then
    pane_id="${TMUX_PANE:-}"
fi

if [ -z "$pane_id" ]; then
    echo "CLIP ERROR: pane ID unavailable" >&2
    exit 1
fi

tty=$(tmux display-message -p -t "$pane_id" '#{client_tty}' 2>/dev/null || true)

if [ -z "$tty" ]; then
    tmux display-message -d 3000 -t "$pane_id" \
        'CLIP ERROR: cannot identify terminal'
    exit 1
fi

# 通用 OSC52 路徑：不超過目前設定的上限時維持原本傳送方式。
if [ "$size" -le "$OSC52_LIMIT" ]; then
    echo "CLIP DEBUG: route=OSC52" >&2
    printf '\033]52;c;%s\a' \
        "$(base64 -w0 "$INPUT")" > "$tty"
    exit 0
fi

# 超過通用上限，才檢查目前 client 的 terminal brand。
brand=$(tmux show-option -gqv "@term_brand_${tty}")

if [ "$brand" != "WezTerm-windows" ]; then
    tmux display-message -d 3000 -t "$pane_id" \
        "CLIP ERROR: oversized copy unsupported ($size bytes)"
    exit 1
fi

echo "CLIP DEBUG: route=CLIP brand=$brand" >&2

# 取得既有 clip_id；不自行產生或修改 token。
id=$(tmux clip_id)
id="TM-$id"

md5=$(md5sum "$INPUT" | cut -d ' ' -f1)

# 整份資料只做一次 Base64，再切片。
base64 -w0 "$INPUT" >"$ENCODED"

split -b "$CHUNK_SIZE" -d -a 6 \
    "$ENCODED" "$TMP_DIR/chunk."

total=$(find "$TMP_DIR" -maxdepth 1 -type f -name 'chunk.*' | wc -l)

send_record() {
    local record="$1"
    local encoded

    # SetUserVar 外層封裝仍需 Base64。
    encoded=$(printf '%s' "$record" | base64 -w0)

    printf '\033Ptmux;\033\033]1337;SetUserVar=CLIP=%s\007\033\\' \
        "$encoded" > "$tty"
}

json=$(printf \
    '{"id":"%s","total":%s,"size":%s,"md5":"%s","type":"CLIP","meta":{"compression":"none","encoding":"base64"}}' \
    "$id" "$total" "$size" "$md5")

json_b64=$(printf '%s' "$json" | base64 -w0)
send_record "BEGIN:$json_b64"

seq=0

for chunk in "$TMP_DIR"/chunk.*; do
    [ -f "$chunk" ] || continue

    seq=$((seq + 1))
    chunk_data=$(cat "$chunk")
    send_record "DATA:$id:$seq:$chunk_data"
done

send_record "END:$id"

printf 'Sent: id=%s size=%s chunks=%s md5=%s\n' \
    "$id" "$size" "$total" "$md5" >&2
