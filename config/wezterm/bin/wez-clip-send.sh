#!/usr/bin/env bash
set -euo pipefail

CHUNK_SIZE="${CLIP_CHUNK_SIZE:-65536}"
THROTTLE_EVERY="${CLIP_THROTTLE_EVERY:-5}"
THROTTLE_SLEEP="${CLIP_THROTTLE_SLEEP:-0.01}"
MAX_DEPTH="${CLIP_MAX_DEPTH:-2}"
TARGET_TTY="${CLIP_TTY:-}"
MAX_TEXT_BYTES="${CLIP_MAX_TEXT_BYTES:-2097152}"
SELF_CLEANUP=0
FORCE_FILE=0
CUSTOM_NAME=""

args=()
while [ $# -gt 0 ]; do
    case "$1" in
        -f|--file) FORCE_FILE=1; shift ;;
        -n|--name) CUSTOM_NAME="${2:-}"; shift 2 ;;
        --cleanup) SELF_CLEANUP=1; shift ;;
        --) shift; while [ $# -gt 0 ]; do args+=("$1"); shift; done ;;
        -*) echo "未知選項: $1" >&2; exit 1 ;;
        *) args+=("$1"); shift ;;
    esac
done

pick_entry() {
    local -a items=()
    while IFS= read -r -d '' p; do
        [ "$p" = "." ] && continue
        if [ -d "$p" ]; then
            items+=("DIR|${p#./}")
        elif [ -f "$p" ]; then
            items+=("FILE|${p#./}")
        fi
    done < <(find . -maxdepth "$MAX_DEPTH" \
        \( -path '*/.git' -o -path '*/node_modules' -o -path '*/.venv' -o -path '*/__pycache__' \) -prune -o \
        -print0 | sort -z)

    [ "${#items[@]}" -gt 0 ] || { echo "找不到檔案或目錄" >&2; exit 1; }

    printf "輸入關鍵字過濾（直接 Enter 顯示全部）: " >&2
    local filter=""
    read -r filter || true

    local -a shown=()
    local idx=0 line kind path
    for line in "${items[@]}"; do
        kind="${line%%|*}"
        path="${line#*|}"
        if [ -z "$filter" ] || [[ "$path" == *"$filter"* ]]; then
            shown+=("$line")
            idx=$((idx + 1))
            if [ "$kind" = "DIR" ]; then
                printf "  %2d) [DIR]  %s/\n" "$idx" "$path" >&2
            else
                printf "  %2d) [FILE] %s (%sB)\n" "$idx" "$path" "$(wc -c < "$path")" >&2
            fi
        fi
    done

    [ "${#shown[@]}" -gt 0 ] || { echo "無符合項目" >&2; exit 1; }
    printf "選擇編號 [1-%d]: " "${#shown[@]}" >&2
    local choice=""
    read -r choice
    [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#shown[@]}" ] || exit 1
    printf '%s' "${shown[$((choice - 1))]}"
}

tmp_dir="$(mktemp -d /tmp/clip-send.XXXXXX)"
trap 'rm -rf "$tmp_dir"; [ "$SELF_CLEANUP" -eq 1 ] && rm -f -- "$0" || true' EXIT

payload="$tmp_dir/payload.bin"
send_type="text"
out_name="stdin.txt"

target="${args[0]:-}"
if [ -z "$target" ] && [ ! -t 0 ]; then
    # stdin 管道模式
    cat > "$payload"
    if [ "$FORCE_FILE" -eq 1 ]; then
        send_type="file"
        out_name="${CUSTOM_NAME:-stdin.bin}"
    else
        send_type="text"
        out_name="${CUSTOM_NAME:-stdin.txt}"
    fi
else
    entry_kind=""
    if [ -z "$target" ]; then
        picked="$(pick_entry)"
        entry_kind="${picked%%|*}"
        target="${picked#*|}"
    elif [ -d "$target" ]; then
        entry_kind="DIR"
    elif [ -f "$target" ]; then
        entry_kind="FILE"
    else
        echo "找不到目標: $target" >&2
        exit 1
    fi

    out_name="${CUSTOM_NAME:-$(basename -- "$target")}"
    if [ "$entry_kind" = "DIR" ]; then
        send_type="dir"
        out_name="${out_name}.tar.gz"
        tar -czf "$payload" -C "$(dirname -- "$target")" "$(basename -- "$target")"
    elif [ "$FORCE_FILE" -eq 1 ]; then
        send_type="file"
        cp -p -- "$target" "$payload"
    else
        send_type="text"
        cp -p -- "$target" "$payload"
    fi
fi

size="$(wc -c < "$payload")"
LARGE_THRESHOLD="${CLIP_LARGE_THRESHOLD:-1048576}"
if [ "$size" -ge "$LARGE_THRESHOLD" ]; then
    CHUNK_SIZE="${CLIP_CHUNK_SIZE:-32768}"
    THROTTLE_EVERY="${CLIP_THROTTLE_EVERY:-5}"
    THROTTLE_SLEEP="${CLIP_THROTTLE_SLEEP:-0.05}"
else
    CHUNK_SIZE="${CLIP_CHUNK_SIZE:-65536}"
    THROTTLE_EVERY="${CLIP_THROTTLE_EVERY:-0}"
    THROTTLE_SLEEP="${CLIP_THROTTLE_SLEEP:-0.01}"
fi
if [ "$send_type" = "text" ]; then
    if [ "$size" -gt "$MAX_TEXT_BYTES" ]; then
        echo "錯誤: buffer 大小 (${size}B) 超過上限 (${MAX_TEXT_BYTES}B)，請改用 -f 存成檔案。" >&2
        exit 1
    fi
    if [ "$size" -gt 0 ] && [ "$(LC_ALL=C tr -cd '\0' < "$payload" | wc -c)" -gt 0 ]; then
        echo "錯誤: 偵測到 binary / NUL byte 內容，不適合放進剪貼簿，請改用 -f 存成檔案。" >&2
        exit 1
    fi
fi
md5_val="$(md5sum "$payload" | awk '{print $1}')"
b64_file="$tmp_dir/payload.b64"
base64 -w0 "$payload" > "$b64_file"
split -b "$CHUNK_SIZE" -d -a 6 "$b64_file" "$tmp_dir/chunk."

total="$(find "$tmp_dir" -maxdepth 1 -type f -name 'chunk.*' | wc -l)"
id="CLIP-$(date +%s)-$$"

emit_raw() {
    if [ -n "$TARGET_TTY" ]; then
        printf '%s' "$1" > "$TARGET_TTY"
    else
        printf '%s' "$1"
    fi
}

send_record() {
    local outer_b64 osc_seq
    outer_b64="$(printf '%s' "$1" | base64 -w0)"
    osc_seq="1337;SetUserVar=CLIP=${outer_b64}"
    if [ -n "${TMUX-}" ]; then
        emit_raw "$(printf '\033Ptmux;\033\033]%s\007\033\\' "$osc_seq")"
    else
        emit_raw "$(printf '\033]%s\007' "$osc_seq")"
    fi
}

meta_json="$(printf '{"id":"%s","total":%s,"size":%s,"md5":"%s","type":"%s","meta":{"name":"%s"}}' \
    "$id" "$total" "$size" "$md5_val" "$send_type" "$out_name")"
meta_b64="$(printf '%s' "$meta_json" | base64 -w0)"

send_record "BEGIN:${meta_b64}"
seq=0
for c in "$tmp_dir"/chunk.*; do
    [ -f "$c" ] || continue
    seq=$((seq + 1))
    send_record "DATA:${id}:${seq}:$(cat "$c")"
    if [ "$THROTTLE_EVERY" -gt 0 ] && [ $((seq % THROTTLE_EVERY)) -eq 0 ]; then
        sleep "$THROTTLE_SLEEP"
    fi
done
send_record "END:${id}"

printf 'Sent %s: id=%s name=%s size=%s chunks=%s\n' "$send_type" "$id" "$out_name" "$size" "$total" >&2
