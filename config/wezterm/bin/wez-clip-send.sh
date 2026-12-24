#!/usr/bin/env bash
set -euo pipefail

TARGET_TTY="${CLIP_TTY:-}"
MAX_TEXT_BYTES="${CLIP_MAX_TEXT_BYTES:-2097152}"
SELF_CLEANUP=0
FORCE_FILE=0
CUSTOM_NAME=""

TUI_ACTIVE=0
SAVED_STTY=""
TMP_DIR=""
DID_SEND=0

cleanup_all() {
    if [ "$TUI_ACTIVE" -eq 1 ]; then
        printf '\033[?25h\033[?1049l' >&2 2>/dev/null || true
        if [ -n "$SAVED_STTY" ]; then
            stty "$SAVED_STTY" 2>/dev/null || true
        else
            stty echo icanon 2>/dev/null || true
        fi
        TUI_ACTIVE=0
    fi
    if [ -n "$TMP_DIR" ]; then
        rm -rf -- "$TMP_DIR"
    fi
    if [ "$SELF_CLEANUP" -eq 1 ] && [ "$DID_SEND" -eq 1 ]; then
        rm -f -- "$0" || true
    fi
}
trap cleanup_all EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

show_usage() {
    local prog
    prog="$(basename -- "$0")"
    cat <<USAGE
wez-clip-send.sh - 透過 WezTerm OSC 1337 傳送文字/buffer、檔案、目錄或多選項目到剪貼簿與 clip-rx 歷史

用法:
  $prog [options] [path ...]
  <cmd> | $prog [-f] [-n <name>]
  $prog

選項:
  -f, --file         強制將單一檔案或 stdin 存成檔案 [F]（而非 text [T]）
  -n, --name <name>  自訂顯示/輸出名稱（stdin、單檔、目錄或 multi 都適用）
      --cleanup      傳送成功後自動刪除此腳本（取消離開不刪）
  -h, --help         顯示此說明與範例
  --                 結束選項解析，後續參數一律視為路徑

行為規則:
  * 不帶參數且無 stdin：開啟 vi 風格單層目錄瀏覽選單（免 fzf）
  * stdin 管線：預設走 [T] stdin-HHMMSS.txt，加 -f 走 [F] stdin-HHMMSS.bin
  * 單檔未加 -f：走 [T] text buffer（檢查上限與 binary / NUL byte）
  * 單檔加 -f：走 [F] 檔案物件（不解壓）
  * 單目錄：走 [D] tar.gz 打包，接收端自動解壓
  * 2 個以上路徑：預設走 [M] multi（同 basename 會中止）

互動選單按鍵 (vi hjkl):
  j / k (Up/Down)    游標下移 / 上移
  h / Left           回上一層目錄
  l / Right / Enter  目錄進入；檔案詢問 [t/f] 傳送
  Space              勾選/取消加入跨目錄暫存籃（自動下移）
  t / f / s          t 直接傳文字 / f 直接傳檔案 / s 傳送暫存籃或游標項
  g / G              跳到第一筆 / 最後一筆
  J / K (^d / ^u)    向下 / 向上跳半頁
  /                  關鍵字過濾（空 Enter 清除）
  b / . / r / ? / q  暫存籃 / 隱藏檔 / 重整 / 說明 / 離開

環境變數（選配）:
  CLIP_LARGE_THRESHOLD  自動節流門檻 bytes (1048576)
  CLIP_CHUNK_SIZE       內層 base64 切塊大小 bytes (<1MB: 65536, >=1MB: 32768)
  CLIP_THROTTLE_EVERY   每 N 個 chunk 休息一次（0 關閉） (<1MB: 0, >=1MB: 5)
  CLIP_THROTTLE_SLEEP   每次休息秒數 (<1MB: 0.01, >=1MB: 0.05)
  CLIP_MAX_TEXT_BYTES   text buffer 大小上限 bytes (2097152)
  CLIP_TTY              指定 OSC 輸出目標 TTY（例如 /dev/tty）

範例:
  $prog                            # 開啟 vi hjkl 互動選單
  $prog ~/.bashrc                  # 傳文字內容進剪貼簿 [T]
  $prog -f ~/.bashrc               # 傳單檔物件 [F]
  $prog ./my_dir                   # 傳整個目錄 [D]
  $prog a.lua b.lua ./events       # 多選檔案+目錄 [M]
  journalctl -n 50 | $prog         # 管線輸出進 [T] stdin-HHMMSS.txt
  cat log.txt | $prog -f -n s.log  # 管線存成指定檔名 [F] s.log
  $prog --cleanup ./tmp.log        # 傳完自動刪除腳本
USAGE
}

args=()
while [ $# -gt 0 ]; do
    case "$1" in
        -f|--file) FORCE_FILE=1; shift ;;
        -n|--name)
            if [ $# -lt 2 ] || [ -z "${2-}" ]; then
                echo "缺少參數值: $1" >&2
                exit 1
            fi
            CUSTOM_NAME="$2"
            shift 2
            ;;
        --cleanup) SELF_CLEANUP=1; shift ;;
        -h|--help) show_usage; exit 0 ;;
        --) shift; while [ $# -gt 0 ]; do args+=("$1"); shift; done ;;
        -*)
            echo "未知選項: $1" >&2
            echo "請執行 '$(basename -- "$0") --help' 查看用法與範例。" >&2
            exit 1
            ;;
        *) args+=("$1"); shift ;;
    esac
done

json_escape() {
    local s="$1" out="" i ch
    local len="${#s}"
    for ((i = 0; i < len; i++)); do
        ch="${s:i:1}"
        case "$ch" in
            \\) out="${out}\\\\" ;;
            \") out="${out}\\\"" ;;
            $'\b') out="${out}\\b" ;;
            $'\f') out="${out}\\f" ;;
            $'\n') out="${out}\\n" ;;
            $'\r') out="${out}\\r" ;;
            $'\t') out="${out}\\t" ;;
            *) out="${out}${ch}" ;;
        esac
    done
    printf '%s' "$out"
}

strip_slash() {
    local p="$1"
    while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do
        p="${p%/}"
    done
    printf '%s' "$p"
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

get_host() {
    local h=""
    h="$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf '%s' "${HOSTNAME:-}")"
    h="${h%%.*}"
    printf '%s' "$h"
}

fmt_dir() {
    local d="${1:-.}" abs=""
    abs="$(cd -- "$d" 2>/dev/null && pwd -L || printf '%s' "$d")"
    if [ -n "${HOME:-}" ] && [ "$HOME" != "/" ]; then
        if [ "$abs" = "$HOME" ]; then
            abs="~"
        elif [[ "$abs" == "$HOME/"* ]]; then
            abs="~${abs#"$HOME"}"
        fi
    fi
    printf '%s' "$abs"
}

fmt_size() {
    local n="${1:-0}"
    if [ "$n" -lt 1024 ]; then
        printf '%dB' "$n"
    elif [ "$n" -lt 10240 ]; then
        printf '%d.%dKB' "$((n / 1024))" "$(((n % 1024) * 10 / 1024))"
    elif [ "$n" -lt 1048576 ]; then
        printf '%dKB' "$((n / 1024))"
    else
        printf '%d.%dMB' "$((n / 1048576))" "$(((n % 1048576) * 10 / 1048576))"
    fi
}

tui_enter() {
    SAVED_STTY="$(stty -g 2>/dev/null || true)"
    TUI_ACTIVE=1
    printf '\033[?1049h\033[?25l\033[2J\033[H' >&2
    stty -echo -icanon min 1 time 0 2>/dev/null || true
}

tui_leave() {
    if [ "$TUI_ACTIVE" -eq 1 ]; then
        printf '\033[?25h\033[?1049l' >&2
        if [ -n "$SAVED_STTY" ]; then
            stty "$SAVED_STTY" 2>/dev/null || true
        else
            stty echo icanon 2>/dev/null || true
        fi
        TUI_ACTIVE=0
    fi
}

get_term_size() {
    local sz=""
    sz="$(stty size 2>/dev/null || true)"
    if [[ "$sz" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
        ROWS="${BASH_REMATCH[1]}"
        COLS="${BASH_REMATCH[2]}"
    else
        ROWS="${LINES:-24}"
        COLS="${COLUMNS:-80}"
    fi
    [ "$ROWS" -lt 10 ] && ROWS=10
    [ "$COLS" -lt 40 ] && COLS=40
}

read_key() {
    local k="" seq="" extra=""
    local esc_t="0.05"
    [ "${BASH_VERSINFO[0]:-3}" -lt 4 ] && esc_t="1"
    KEY=""
    if ! IFS= read -rsn1 k; then
        KEY="EOF"
        return 0
    fi
    if [ "$k" = $'\033' ]; then
        if IFS= read -rsn1 -t "$esc_t" seq 2>/dev/null; then
            if [ "$seq" = "[" ] || [ "$seq" = "O" ]; then
                if IFS= read -rsn1 -t "$esc_t" extra 2>/dev/null; then
                    case "${seq}${extra}" in
                        "[A"|"OA") KEY="UP" ;;
                        "[B"|"OB") KEY="DOWN" ;;
                        "[C"|"OC") KEY="RIGHT" ;;
                        "[D"|"OD") KEY="LEFT" ;;
                        "[H"|"OH") KEY="HOME" ;;
                        "[F"|"OF") KEY="END" ;;
                        "[5") IFS= read -rsn1 -t "$esc_t" _ 2>/dev/null || true; KEY="PGUP" ;;
                        "[6") IFS= read -rsn1 -t "$esc_t" _ 2>/dev/null || true; KEY="PGDN" ;;
                        *) KEY="OTHER" ;;
                    esac
                else
                    KEY="ESC"
                fi
            else
                KEY="ESC"
            fi
        else
            KEY="ESC"
        fi
        return 0
    fi
    case "$k" in
        ""|$'\n'|$'\r') KEY="ENTER" ;;
        " ") KEY="SPACE" ;;
        $'\t') KEY="TAB" ;;
        $'\x04') KEY="CTRL_D" ;;
        $'\x15') KEY="CTRL_U" ;;
        $'\x0c') KEY="CTRL_L" ;;
        $'\x7f'|$'\b') KEY="BS" ;;
        *) KEY="$k" ;;
    esac
}

pick_entries() {
    if [ ! -t 2 ]; then
        echo "錯誤: 非互動終端機，請直接帶路徑參數或 stdin 執行。" >&2
        exit 1
    fi

    local cur_dir filter="" show_hidden=1
    cur_dir="$(pwd -L)"
    local host_label
    host_label="$(get_host)"
    local has_sort_z=0
    if printf 'a\0b\0' | sort -z >/dev/null 2>&1; then
        has_sort_z=1
    fi

    local -a dir_names=() file_names=()
    local -a shown_kinds=() shown_names=() shown_paths=() shown_sizes=()
    local -a basket=() basket_names=()
    local cursor=0 scroll=0 msg=""
    local ROWS=24 COLS=80 view_rows=20 KEY=""

    local prev_nocase=0
    shopt -q nocasematch && prev_nocase=1

    load_dir() {
        dir_names=()
        file_names=()
        local -a raw_dirs=() raw_files=()
        local prev_null=0 prev_dot=0
        shopt -q nullglob && prev_null=1
        shopt -q dotglob && prev_dot=1
        shopt -s nullglob dotglob
        local entry base
        for entry in "$cur_dir"/*; do
            base="${entry##*/}"
            [ "$base" = "." ] || [ "$base" = ".." ] && continue
            if [ "$show_hidden" -eq 0 ] && [[ "$base" == .* ]]; then
                continue
            fi
            if [ "$cur_dir" = "/" ]; then
                entry="/$base"
            fi
            if [ -d "$entry" ]; then
                raw_dirs+=("$base")
            elif [ -f "$entry" ]; then
                raw_files+=("$base")
            fi
        done
        [ "$prev_null" -eq 0 ] && shopt -u nullglob
        [ "$prev_dot" -eq 0 ] && shopt -u dotglob

        local item
        if [ "${#raw_dirs[@]}" -gt 0 ]; then
            if [ "$has_sort_z" -eq 1 ]; then
                while IFS= read -r -d '' item; do dir_names+=("$item"); done < <(printf '%s\0' "${raw_dirs[@]}" | LC_ALL=C sort -z -f)
            else
                while IFS= read -r item; do dir_names+=("$item"); done < <(printf '%s\n' "${raw_dirs[@]}" | LC_ALL=C sort -f)
            fi
        fi
        if [ "${#raw_files[@]}" -gt 0 ]; then
            if [ "$has_sort_z" -eq 1 ]; then
                while IFS= read -r -d '' item; do file_names+=("$item"); done < <(printf '%s\0' "${raw_files[@]}" | LC_ALL=C sort -z -f)
            else
                while IFS= read -r item; do file_names+=("$item"); done < <(printf '%s\n' "${raw_files[@]}" | LC_ALL=C sort -f)
            fi
        fi
    }

    build_shown() {
        local focus_name="${1-}"
        shown_kinds=()
        shown_names=()
        shown_paths=()
        shown_sizes=()
        local base p
        shopt -s nocasematch
        for base in "${dir_names[@]+"${dir_names[@]}"}"; do
            if [ -z "$filter" ] || [[ "$base" == *"$filter"* ]]; then
                [ "$cur_dir" = "/" ] && p="/$base" || p="$cur_dir/$base"
                shown_kinds+=("D")
                shown_names+=("$base")
                shown_paths+=("$p")
                shown_sizes+=("-")
            fi
        done
        for base in "${file_names[@]+"${file_names[@]}"}"; do
            if [ -z "$filter" ] || [[ "$base" == *"$filter"* ]]; then
                [ "$cur_dir" = "/" ] && p="/$base" || p="$cur_dir/$base"
                shown_kinds+=("F")
                shown_names+=("$base")
                shown_paths+=("$p")
                shown_sizes+=("")
            fi
        done
        [ "$prev_nocase" -eq 0 ] && shopt -u nocasematch

        local total="${#shown_names[@]}"
        if [ -n "$focus_name" ] && [ "$total" -gt 0 ]; then
            local i
            for ((i = 0; i < total; i++)); do
                if [ "${shown_names[$i]}" = "$focus_name" ]; then
                    cursor="$i"
                    break
                fi
            done
        fi
        if [ "$total" -eq 0 ]; then
            cursor=0
            scroll=0
        elif [ "$cursor" -ge "$total" ]; then
            cursor=$((total - 1))
        elif [ "$cursor" -lt 0 ]; then
            cursor=0
        fi
    }

    is_in_basket() {
        local target="$1" ep
        for ep in "${basket[@]+"${basket[@]}"}"; do
            [ "$ep" = "$target" ] && return 0
        done
        return 1
    }

    toggle_basket_at() {
        local idx="$1"
        local ap="${shown_paths[$idx]}"
        local an="${shown_names[$idx]}"
        local found=-1 bi
        for ((bi = 0; bi < ${#basket[@]}; bi++)); do
            if [ "${basket[$bi]}" = "$ap" ]; then
                found="$bi"
                break
            fi
        done
        if [ "$found" -ge 0 ]; then
            local -a nb=() nn=()
            for ((bi = 0; bi < ${#basket[@]}; bi++)); do
                [ "$bi" -eq "$found" ] && continue
                nb+=("${basket[$bi]}")
                nn+=("${basket_names[$bi]}")
            done
            basket=("${nb[@]+"${nb[@]}"}")
            basket_names=("${nn[@]+"${nn[@]}"}")
            msg="已取消: $an"
            return 0
        fi
        local en
        for en in "${basket_names[@]+"${basket_names[@]}"}"; do
            if [ "$en" = "$an" ]; then
                msg="重複的檔名/目錄名，已中止: $an"
                return 1
            fi
        done
        basket+=("$ap")
        basket_names+=("$an")
        msg="已勾選: $an (共 ${#basket[@]})"
        return 0
    }

    prompt_file_mode() {
        local fname="$1"
        printf '\033[%d;1H\033[K\033[1;30;43m 傳送模式: [t] 文字  [f] 檔案  [Esc/c] 取消 (Enter=t) (%s) \033[0m ' "$ROWS" "$fname" >&2
        read_key
        case "$KEY" in
            t|T|ENTER) FORCE_FILE=0; return 0 ;;
            f|F) FORCE_FILE=1; return 0 ;;
            *) msg="已取消"; return 1 ;;
        esac
    }

    show_help_overlay() {
        printf '\033[2J\033[H' >&2
        cat <<'IHELP' >&2
=== wez-clip-send 互動按鍵說明 ===

  j / k / Down / Up         游標下移 / 上移
  h / Left                  回上一層目錄
  l / Right / Enter         目錄進入；檔案詢問 [t/f] 傳送
  Space                     勾選/取消加入跨目錄暫存籃（自動下移）
  t                         游標單檔直接以文字 [T] 傳送
  f                         暫存籃或游標項直接以檔案/目錄 [F/D/M] 傳送
  s                         傳送暫存籃（空時傳送游標項）
  g / G                     跳到第一筆 / 最後一筆
  J / K / Ctrl+d / Ctrl+u   向下 / 向上跳半頁
  /                         關鍵字過濾（空 Enter 清除）
  b                         檢視/移除/清空暫存籃
  .                         切換顯示隱藏檔
  r                         重新整理
  ?                         顯示此說明
  q / Esc                   離開（有過濾時 Esc 先清過濾）

按任意鍵返回...
IHELP
        read_key
    }

    basket_overlay() {
        local bcur=0 bmsg=""
        while true; do
            get_term_size
            local btot="${#basket[@]}"
            local bhdr="=== 暫存籃 ($btot) ==="
            local buf="\033[H\033[1;32m${bhdr}\033[0m\033[K\n"
            buf+="\033[2m------------------------------------------------------------\033[0m\033[K\n"
            local vr=$((ROWS - 4))
            [ "$bcur" -ge "$btot" ] && bcur=$((btot > 0 ? btot - 1 : 0))
            [ "$bcur" -lt 0 ] && bcur=0
            local row=0
            if [ "$btot" -eq 0 ]; then
                buf+="  (暫存籃是空的)\033[K\n"
                row=1
            else
                local i line_txt
                for ((i = 0; i < btot && row < vr; i++)); do
                    line_txt="$(printf ' %2d) %s' "$((i + 1))" "${basket[$i]}")"
                    if [ "$i" -eq "$bcur" ]; then
                        buf+="\033[7m>${line_txt}\033[0m\033[K\n"
                    else
                        buf+=" ${line_txt}\033[K\n"
                    fi
                    row=$((row + 1))
                done
            fi
            while [ "$row" -lt "$vr" ]; do
                buf+="\033[K\n"
                row=$((row + 1))
            done
            if [ -n "$bmsg" ]; then
                buf+="\033[33m[!] ${bmsg}\033[0m\033[K\n"
                bmsg=""
            else
                buf+="\033[K\n"
            fi
            buf+="\033[2mj/k 移動 | d 移除 | x 清空 | s 傳送 | q/b/Esc 返回\033[0m\033[K"
            printf '%b' "$buf" >&2

            read_key
            case "$KEY" in
                EOF|q|Q|b|B|ESC|h|LEFT) return 1 ;;
                j|DOWN) [ "$bcur" -lt $((btot - 1)) ] && bcur=$((bcur + 1)) ;;
                k|UP) [ "$bcur" -gt 0 ] && bcur=$((bcur - 1)) ;;
                d|D)
                    if [ "$btot" -gt 0 ]; then
                        local -a nb=() nn=()
                        local bi
                        for ((bi = 0; bi < btot; bi++)); do
                            [ "$bi" -eq "$bcur" ] && continue
                            nb+=("${basket[$bi]}")
                            nn+=("${basket_names[$bi]}")
                        done
                        basket=("${nb[@]+"${nb[@]}"}")
                        basket_names=("${nn[@]+"${nn[@]}"}")
                        bmsg="已移除"
                    fi
                    ;;
                x|X)
                    basket=()
                    basket_names=()
                    msg="已清空暫存籃"
                    return 1
                    ;;
                s|S)
                    if [ "$btot" -eq 0 ]; then
                        bmsg="(暫存籃是空的)"
                    else
                        return 0
                    fi
                    ;;
            esac
        done
    }

    draw_ui() {
        get_term_size
        view_rows=$((ROWS - 4))
        local total="${#shown_names[@]}"
        if [ "$total" -gt 0 ]; then
            if [ "$cursor" -lt "$scroll" ]; then
                scroll="$cursor"
            elif [ "$cursor" -ge $((scroll + view_rows)) ]; then
                scroll=$((cursor - view_rows + 1))
            fi
            [ "$scroll" -lt 0 ] && scroll=0
        else
            scroll=0
        fi

        local disp_dir
        disp_dir="$(fmt_dir "$cur_dir")"
        local h_flag="off"
        [ "$show_hidden" -eq 1 ] && h_flag="on"
        local pos_str="0/0"
        [ "$total" -gt 0 ] && pos_str="$((cursor + 1))/$total"

        local hdr="wez-clip-send | ${host_label}:${disp_dir} | ${pos_str} | hidden:${h_flag}"
        [ -n "$filter" ] && hdr+=" | /${filter}"
        [ "${#basket[@]}" -gt 0 ] && hdr+=" | basket:${#basket[@]}"

        local sep_line=""
        local sc=0 max_sep="$COLS"
        [ "$max_sep" -gt 80 ] && max_sep=80
        printf -v sep_line '%*s' "$max_sep" ''
        sep_line="${sep_line// /-}"

        local out=""
        out+=$'\033[H\033[1;32m'"${hdr}"$'\033[0m\033[K\n'
        out+=$'\033[2m'"${sep_line}"$'\033[0m\033[K\n'

        local row=0
        if [ "$total" -eq 0 ]; then
            out+=$'  \033[2m(無符合項目，h 回上層、/ 清過濾、. 切隱藏檔)\033[0m\033[K\n'
            row=1
        else
            local end_idx=$((scroll + view_rows))
            [ "$end_idx" -gt "$total" ] && end_idx="$total"
            local i kind name fpath fsz sz_str mark ptr body
            for ((i = scroll; i < end_idx; i++)); do
                kind="${shown_kinds[$i]}"
                name="${shown_names[$i]}"
                fpath="${shown_paths[$i]}"
                if [ "$kind" = "D" ]; then
                    sz_str="-"
                else
                    if [ -z "${shown_sizes[$i]-}" ]; then
                        fsz="$(wc -c < "$fpath" 2>/dev/null || printf '0')"
                        fsz="$(trim_ws "$fsz")"
                        shown_sizes[$i]="$(fmt_size "$fsz")"
                    fi
                    sz_str="${shown_sizes[$i]}"
                fi

                if is_in_basket "$fpath"; then
                    mark="*"
                else
                    mark=" "
                fi
                if [ "$i" -eq "$cursor" ]; then
                    ptr=">"
                else
                    ptr=" "
                fi

                if [ "$kind" = "D" ]; then
                    printf -v body '%s %s [D] %6s  %s/' "$ptr" "$mark" "$sz_str" "$name"
                    if [ "$i" -eq "$cursor" ]; then
                        out+=$'\033[7m'"${body}"$'\033[0m\033[K\n'
                    elif [ "$mark" = "*" ]; then
                        out+=$'\033[33m'"${ptr} ${mark}"$'\033[0m '$'\033[1;36m'"[D] $(printf '%6s' "$sz_str")  ${name}/"$'\033[0m\033[K\n'
                    else
                        out+=$'\033[1;36m'"${body}"$'\033[0m\033[K\n'
                    fi
                else
                    printf -v body '%s %s [F] %6s  %s' "$ptr" "$mark" "$sz_str" "$name"
                    if [ "$i" -eq "$cursor" ]; then
                        out+=$'\033[7m'"${body}"$'\033[0m\033[K\n'
                    elif [ "$mark" = "*" ]; then
                        out+=$'\033[33m'"${ptr} ${mark}"$'\033[0m '"[F] $(printf '%6s' "$sz_str")  ${name}"$'\033[K\n'
                    else
                        out+="${body}"$'\033[K\n'
                    fi
                fi
                row=$((row + 1))
            done
        fi

        while [ "$row" -lt "$view_rows" ]; do
            out+=$'\033[K\n'
            row=$((row + 1))
        done

        if [ -n "$msg" ]; then
            out+=$'\033[33m[!] '"${msg}"$'\033[0m\033[K\n'
            msg=""
        elif [ "$FORCE_FILE" -eq 1 ]; then
            out+=$'\033[36m[-f mode]\033[0m\033[K\n'
        else
            out+=$'\033[K\n'
        fi

        out+=$'\033[2mhjkl 移動/進出 | Space 勾選 | t/f/s 傳送 | / 過濾 | b 籃 | . 隱藏 | ? 說明 | q 離開\033[0m\033[K'
        printf '%s' "$out" >&2
    }

    send_basket_or_cursor() {
        local force_flag="$1"
        if [ "${#basket[@]}" -gt 0 ]; then
            if [ "${#basket[@]}" -eq 1 ] && [ -f "${basket[0]}" ] && [ "$force_flag" -eq 0 ] && [ "$FORCE_FILE" -eq 0 ]; then
                if ! prompt_file_mode "$(basename -- "${basket[0]}")"; then
                    return 1
                fi
            elif [ "$force_flag" -eq 1 ]; then
                FORCE_FILE=1
            fi
            args=("${basket[@]}")
            return 0
        fi
        local total="${#shown_names[@]}"
        if [ "$total" -eq 0 ]; then
            msg="(無符合項目，h 回上層、/ 清過濾、. 切隱藏檔)"
            return 1
        fi
        if [ "${shown_kinds[$cursor]}" = "F" ] && [ "$force_flag" -eq 0 ] && [ "$FORCE_FILE" -eq 0 ]; then
            if ! prompt_file_mode "${shown_names[$cursor]}"; then
                return 1
            fi
        elif [ "$force_flag" -eq 1 ]; then
            FORCE_FILE=1
        fi
        args=("${shown_paths[$cursor]}")
        return 0
    }

    tui_enter
    load_dir
    build_shown

    while true; do
        draw_ui
        read_key
        local total="${#shown_names[@]}"
        local half=$((view_rows / 2))
        [ "$half" -lt 1 ] && half=1

        case "$KEY" in
            EOF|q|Q)
                args=()
                tui_leave
                return 0
                ;;
            ESC)
                if [ -n "$filter" ]; then
                    local keep_name=""
                    [ "$total" -gt 0 ] && keep_name="${shown_names[$cursor]}"
                    filter=""
                    build_shown "$keep_name"
                    msg="已清除過濾"
                else
                    args=()
                    tui_leave
                    return 0
                fi
                ;;
            j|DOWN)
                if [ "$total" -gt 0 ] && [ "$cursor" -lt $((total - 1)) ]; then
                    cursor=$((cursor + 1))
                fi
                ;;
            k|UP)
                if [ "$total" -gt 0 ] && [ "$cursor" -gt 0 ]; then
                    cursor=$((cursor - 1))
                fi
                ;;
            g|HOME)
                cursor=0
                ;;
            G|END)
                if [ "$total" -gt 0 ]; then
                    cursor=$((total - 1))
                fi
                ;;
            J|CTRL_D|PGDN)
                if [ "$total" -gt 0 ]; then
                    cursor=$((cursor + half))
                    [ "$cursor" -ge "$total" ] && cursor=$((total - 1))
                fi
                ;;
            K|CTRL_U|PGUP)
                if [ "$total" -gt 0 ]; then
                    cursor=$((cursor - half))
                    [ "$cursor" -lt 0 ] && cursor=0
                fi
                ;;
            h|LEFT)
                local parent_dir prev_name
                parent_dir="$(dirname -- "$cur_dir")"
                if [ "$parent_dir" != "$cur_dir" ]; then
                    prev_name="${cur_dir##*/}"
                    cur_dir="$parent_dir"
                    filter=""
                    cursor=0
                    scroll=0
                    load_dir
                    build_shown "$prev_name"
                fi
                ;;
            l|RIGHT|ENTER)
                if [ "$total" -eq 0 ]; then
                    continue
                fi
                if [ "${shown_kinds[$cursor]}" = "D" ]; then
                    cur_dir="${shown_paths[$cursor]}"
                    filter=""
                    cursor=0
                    scroll=0
                    load_dir
                    build_shown
                else
                    if [ "$FORCE_FILE" -eq 1 ] || prompt_file_mode "${shown_names[$cursor]}"; then
                        args=("${shown_paths[$cursor]}")
                        tui_leave
                        return 0
                    fi
                fi
                ;;
            SPACE)
                if [ "$total" -gt 0 ]; then
                    toggle_basket_at "$cursor" || true
                    if [ "$cursor" -lt $((total - 1)) ]; then
                        cursor=$((cursor + 1))
                    fi
                fi
                ;;
            t|T)
                if [ "$total" -eq 0 ] || [ "${shown_kinds[$cursor]}" != "F" ]; then
                    msg="t 僅支援單一檔案"
                else
                    FORCE_FILE=0
                    args=("${shown_paths[$cursor]}")
                    tui_leave
                    return 0
                fi
                ;;
            f|F)
                if send_basket_or_cursor 1; then
                    tui_leave
                    return 0
                fi
                ;;
            s|S)
                if send_basket_or_cursor 0; then
                    tui_leave
                    return 0
                fi
                ;;
            b|B)
                if basket_overlay; then
                    if send_basket_or_cursor 0; then
                        tui_leave
                        return 0
                    fi
                fi
                ;;
            /)
                printf '\033[%d;1H\033[K\033[?25h/' "$ROWS" >&2
                stty echo icanon 2>/dev/null || true
                local new_flt=""
                IFS= read -r new_flt || true
                stty -echo -icanon min 1 time 0 2>/dev/null || true
                printf '\033[?25l' >&2
                filter="$(trim_ws "$new_flt")"
                cursor=0
                scroll=0
                build_shown
                ;;
            .|H)
                if [ "$show_hidden" -eq 1 ]; then show_hidden=0; else show_hidden=1; fi
                cursor=0
                scroll=0
                load_dir
                build_shown
                ;;
            r|R|CTRL_L)
                local keep_name=""
                [ "$total" -gt 0 ] && keep_name="${shown_names[$cursor]}"
                printf '\033[2J\033[H' >&2
                load_dir
                build_shown "$keep_name"
                ;;
            "?")
                show_help_overlay
                printf '\033[2J\033[H' >&2
                ;;
        esac
    done
}

# Handle stdin vs interactive vi-style browser before creating temp files
USE_STDIN=0
if [ "${#args[@]}" -eq 0 ] && [ ! -t 0 ]; then
    USE_STDIN=1
elif [ "${#args[@]}" -eq 0 ]; then
    pick_entries
    [ "${#args[@]}" -gt 0 ] || exit 0
fi

TMP_DIR="$(mktemp -d /tmp/clip-send.XXXXXX)"

payload="$TMP_DIR/payload.bin"
send_type="text"
out_name="stdin.txt"
declare -a items=()
src_host="$(get_host)"
src_path=""

if [ "$USE_STDIN" -eq 1 ]; then
    cat > "$payload"
    stamp="$(date +%H%M%S)"
    if [ "$FORCE_FILE" -eq 1 ]; then
        send_type="file"
        out_name="${CUSTOM_NAME:-stdin-${stamp}.bin}"
    else
        send_type="text"
        out_name="${CUSTOM_NAME:-stdin-${stamp}.txt}"
    fi
    items=("$out_name")
    src_path="$(fmt_dir ".")"
elif [ "${#args[@]}" -ge 2 ]; then
    send_type="multi"
    declare -a tar_args=()
    common_src=""
    common_set=0
    for raw_t in "${args[@]}"; do
        t="$(strip_slash "$raw_t")"
        if [ ! -d "$t" ] && [ ! -f "$t" ]; then
            echo "找不到目標: $raw_t" >&2
            exit 1
        fi
        base="$(basename -- "$t")"
        parent="$(dirname -- "$t")"
        if [ -z "$base" ] || [ "$base" = "/" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
            echo "不支援的目標路徑: $raw_t" >&2
            exit 1
        fi
        items+=("$base")
        tar_args+=("-C" "$parent" "$base")
        pdir="$(fmt_dir "$parent")"
        if [ "$common_set" -eq 0 ]; then
            common_src="$pdir"
            common_set=1
        elif [ "$pdir" != "$common_src" ]; then
            common_src=""
        fi
    done
    for ((i = 0; i < ${#items[@]}; i++)); do
        for ((j = i + 1; j < ${#items[@]}; j++)); do
            if [ "${items[$i]}" = "${items[$j]}" ]; then
                echo "重複的檔名/目錄名，已中止: ${items[$i]}" >&2
                exit 1
            fi
        done
    done
    src_path="$common_src"
    raw_name="${CUSTOM_NAME:-${#items[@]} items}"
    out_name="${raw_name%.tar.gz}.tar.gz"
    tar -czf "$payload" "${tar_args[@]}"
else
    target="$(strip_slash "${args[0]}")"
    entry_kind=""
    if [ -d "$target" ]; then
        entry_kind="DIR"
    elif [ -f "$target" ]; then
        entry_kind="FILE"
    else
        echo "找不到目標: $target" >&2
        exit 1
    fi
    base="$(basename -- "$target")"
    parent="$(dirname -- "$target")"
    src_path="$(fmt_dir "$parent")"
    if [ "$entry_kind" = "DIR" ]; then
        if [ -z "$base" ] || [ "$base" = "/" ] || [ "$base" = "." ] || [ "$base" = ".." ]; then
            echo "不支援的目標路徑: $target" >&2
            exit 1
        fi
        send_type="dir"
        items=("$base")
        raw_name="${CUSTOM_NAME:-$base}"
        out_name="${raw_name%.tar.gz}.tar.gz"
        tar -czf "$payload" -C "$parent" "$base"
    else
        out_name="${CUSTOM_NAME:-$base}"
        items=("$out_name")
        if [ "$FORCE_FILE" -eq 1 ]; then
            send_type="file"
        else
            send_type="text"
        fi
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
        echo "錯誤: buffer 超過上限 (${size}B > ${MAX_TEXT_BYTES}B), use -f." >&2
        exit 1
    fi
    if [ "$size" -gt 0 ] && [ "$(LC_ALL=C tr -cd '\0' < "$payload" | wc -c)" -gt 0 ]; then
        echo "錯誤: 偵測到 binary / NUL byte 內容，請改用 -f 存成檔案。" >&2
        exit 1
    fi
fi

if command -v md5sum >/dev/null 2>&1; then
    md5_val="$(md5sum "$payload" | awk '{print $1}')"
else
    md5_val="$(md5 -q "$payload")"
fi
b64_file="$TMP_DIR/payload.b64"
base64 -w0 "$payload" > "$b64_file" 2>/dev/null || base64 "$payload" | tr -d '\r\n' > "$b64_file"
split -b "$CHUNK_SIZE" -d -a 6 "$b64_file" "$TMP_DIR/chunk."

total="$(find "$TMP_DIR" -maxdepth 1 -type f -name 'chunk.*' | wc -l)"
id="CLIP-$(date +%s)-$$-${RANDOM}"

emit_raw() {
    if [ -n "$TARGET_TTY" ]; then
        printf '%s' "$1" > "$TARGET_TTY"
    else
        printf '%s' "$1"
    fi
}

b64_str() {
    printf '%s' "$1" | base64 -w0 2>/dev/null || printf '%s' "$1" | base64 | tr -d '\r\n'
}

send_record() {
    local outer_b64 osc_seq
    outer_b64="$(b64_str "$1")"
    osc_seq="1337;SetUserVar=CLIP=${outer_b64}"
    if [ -n "${TMUX-}" ]; then
        emit_raw "$(printf '\033Ptmux;\033\033]%s\007\033\\' "$osc_seq")"
    else
        emit_raw "$(printf '\033]%s\007' "$osc_seq")"
    fi
}

items_json="["
for ((i = 0; i < ${#items[@]}; i++)); do
    [ "$i" -gt 0 ] && items_json="${items_json},"
    items_json="${items_json}\"$(json_escape "${items[$i]}")\""
done
items_json="${items_json}]"

meta_json="$(printf '{"id":"%s","total":%s,"size":%s,"md5":"%s","type":"%s","meta":{"name":"%s","items":%s,"host":"%s","src":"%s"}}' \
    "$(json_escape "$id")" "$total" "$size" "$md5_val" "$send_type" "$(json_escape "$out_name")" "$items_json" "$(json_escape "$src_host")" "$(json_escape "$src_path")")"
meta_b64="$(b64_str "$meta_json")"

send_record "BEGIN:${meta_b64}"
seq=0
for c in "$TMP_DIR"/chunk.*; do
    [ -f "$c" ] || continue
    seq=$((seq + 1))
    send_record "DATA:${id}:${seq}:$(cat "$c")"
    if [ "$THROTTLE_EVERY" -gt 0 ] && [ $((seq % THROTTLE_EVERY)) -eq 0 ]; then
        sleep "$THROTTLE_SLEEP"
    fi
done
send_record "END:${id}"

DID_SEND=1
printf 'Sent %s: id=%s name=%s items=%s size=%s chunks=%s\n' \
    "$send_type" "$id" "$out_name" "${#items[@]}" "$size" "$total" >&2
