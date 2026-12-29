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

progress_line() {
    local tty_out="${TARGET_TTY:-/dev/tty}"
    [ -w "$tty_out" ] || tty_out="/dev/tty"
    if [ -w "$tty_out" ]; then
        printf '\r\033[K%s' "$1" > "$tty_out" 2>/dev/null || true
    elif [ -t 2 ]; then
        printf '\r\033[K%s' "$1" >&2
    fi
}

progress_clear() {
    local tty_out="${TARGET_TTY:-/dev/tty}"
    [ -w "$tty_out" ] || tty_out="/dev/tty"
    if [ -w "$tty_out" ]; then
        printf '\r\033[K' > "$tty_out" 2>/dev/null || true
    elif [ -t 2 ]; then
        printf '\r\033[K' >&2
    fi
}

# 僅在真實 tmux socket 或可查詢的 client_tty 存在時回傳 0，避免假 TMUX 誤包 DCS
detect_tmux() {
    # 1) 已經有環境變數快取（common_all.sh 判斷過）就直接用
    if [ "${IN_TMUX:-}" = "1" ]; then
        return 0
    elif [ "${IN_TMUX:-}" = "0" ]; then
        return 1
    fi

    # 2) 遠端沒 common_all.sh 時，改讀該 SSH shell (PPID) 的快取檔
    local cache_file="/tmp/.in_tmux_${PPID:-$$}"
    if [ -r "$cache_file" ]; then
        local cached=""
        IFS= read -r cached < "$cache_file" || true
        if [ "$cached" = "1" ] || [ "$cached" = "export IN_TMUX=1" ]; then
            export IN_TMUX=1
            return 0
        elif [ "$cached" = "0" ] || [ "$cached" = "export IN_TMUX=0" ]; then
            export IN_TMUX=0
            return 1
        fi
    fi

    # 3) 真實 TMUX socket 或舊版 detected-by-id-84 相容
    if [ -n "${TMUX-}" ]; then
        local sock="${TMUX%%,*}"
        if [ "$TMUX" = "detected-by-id-84" ] || { [ -n "$sock" ] && [ -S "$sock" ]; }; then
            export IN_TMUX=1
            return 0
        fi
    fi

    # 4) 透過 /dev/tty 發 Device Attributes 查詢，並寫入快取檔
    local result=0
    if [ -r /dev/tty ] && [ -w /dev/tty ]; then
        local term_id=""
        printf '\e[>c' > /dev/tty 2>/dev/null || true
        if [ -n "${ZSH_VERSION-}" ] || [ -n "${BASH_VERSION-}" ]; then
            read -s -t 0.1 -d 'c' term_id < /dev/tty 2>/dev/null || true
        else
            read term_id < /dev/tty 2>/dev/null || true
        fi
        case "$term_id" in
            *">84;"*) result=1 ;;
        esac
    fi

    export IN_TMUX="$result"
    printf 'export IN_TMUX=%s\n' "$result" > "$cache_file" 2>/dev/null || true
    [ "$result" -eq 1 ]
}

notify_wezterm_err() {
    local emsg="$1"
    local tty_out="${TARGET_TTY:-/dev/tty}"
    [ -w "$tty_out" ] || tty_out="/dev/tty"
    if [ -w "$tty_out" ]; then
        if detect_tmux; then
            printf '\033Ptmux;\033\033]777;notify;wez-clip-send;%s\007\033\\' "$emsg" > "$tty_out" 2>/dev/null || true
        else
            printf '\033]777;notify;wez-clip-send;%s\007' "$emsg" > "$tty_out" 2>/dev/null || true
        fi
    fi
}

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
    local tty_fd
    if ! exec 3<>/dev/tty 2>/dev/null; then
        echo "錯誤: 無法開啟 /dev/tty，請直接帶路徑參數或 stdin 執行。" >&2
        return 1
    fi

    local was_errexit=0
    [[ $- == *e* ]] && was_errexit=1
    set +e

    local old_stty=""
    old_stty="$(stty -g <&3 2>/dev/null)"
    stty -echo -icanon min 1 time 0 <&3 2>/dev/null
    printf '\033[?1049h\033[?25l' >&3

    _tui_restore() {
        printf '\033[?25h\033[?1049l' >&3
        if [ -n "$old_stty" ]; then
            stty "$old_stty" <&3 2>/dev/null
        else
            stty echo icanon <&3 2>/dev/null
        fi
        exec 3>&- 3<&-
        [ "$was_errexit" -eq 1 ] && set -e
    }

    local cur_dir="$PWD"
    local cursor=0
    local scroll=0
    local msg=""
    local show_hidden=1
    local filter=""
    local -a names=() paths=() kinds=() basket=()

    _check_readable() {
        local target="$1"
        if [ -d "$target" ]; then
            if [ ! -r "$target" ] || [ ! -x "$target" ]; then
                msg="權限不足，無法讀取目錄: $target"
                return 1
            fi
        else
            if [ ! -r "$target" ]; then
                msg="權限不足，無法讀取檔案: $target"
                return 1
            fi
        fi
        return 0
    }

    _is_selected() {
        local t="$1" b
        for b in "${basket[@]}"; do
            [ "$b" = "$t" ] && return 0
        done
        return 1
    }

    _toggle_select() {
        local t="$1"
        local -a nb=()
        local found=0 b
        for b in "${basket[@]}"; do
            if [ "$b" = "$t" ]; then
                found=1
            else
                nb+=("$b")
            fi
        done
        if [ "$found" -eq 0 ]; then
            nb+=("$t")
        fi
        basket=("${nb[@]}")
    }

    _load_dir() {
        local focus_name="${1-}"
        names=()
        paths=()
        kinds=()
        local -a dirs=() files=()
        local entry base
        shopt -s nullglob dotglob
        for entry in "$cur_dir"/*; do
            base="${entry##*/}"
            [ "$base" = "." ] || [ "$base" = ".." ] && continue
            if [ "$show_hidden" -eq 0 ] && [[ "$base" == .* ]]; then
                continue
            fi
            if [ -n "$filter" ]; then
                shopt -s nocasematch
                [[ "$base" == *"$filter"* ]] || { shopt -u nocasematch; continue; }
                shopt -u nocasematch
            fi
            if [ -d "$entry" ]; then
                dirs+=("$base")
            else
                files+=("$base")
            fi
        done
        shopt -u nullglob dotglob

        local item
        for item in "${dirs[@]}"; do
            kinds+=("D")
            names+=("$item")
            paths+=("${cur_dir%/}/$item")
        done
        for item in "${files[@]}"; do
            kinds+=("F")
            names+=("$item")
            paths+=("${cur_dir%/}/$item")
        done

        local total="${#names[@]}"
        if [ -n "$focus_name" ] && [ "$total" -gt 0 ]; then
            local fi
            for ((fi = 0; fi < total; fi++)); do
                if [ "${names[$fi]}" = "$focus_name" ]; then
                    cursor="$fi"
                    break
                fi
            done
        elif [ "$total" -eq 0 ]; then
            cursor=0
            scroll=0
        elif [ "$cursor" -ge "$total" ]; then
            cursor=$((total - 1))
        fi
    }

    _read_key() {
        local k="" s1="" s2=""
        KEY=""
        IFS= read -rsn1 k <&3 || { KEY="EOF"; return; }
        if [ "$k" = $'\033' ]; then
            if IFS= read -rsn1 -t 0.05 s1 <&3; then
                if [ "$s1" = "[" ] || [ "$s1" = "O" ]; then
                    if IFS= read -rsn1 -t 0.05 s2 <&3; then
                        case "${s1}${s2}" in
                            "[A"|"OA") KEY="UP" ;;
                            "[B"|"OB") KEY="DOWN" ;;
                            "[C"|"OC") KEY="RIGHT" ;;
                            "[D"|"OD") KEY="LEFT" ;;
                            *) KEY="ESC" ;;
                        esac
                        return
                    fi
                fi
            fi
            KEY="ESC"
            return
        fi
        case "$k" in
            ""|$'\n'|$'\r') KEY="ENTER" ;;
            " ") KEY="SPACE" ;;
            $'\t') KEY="TAB" ;;
            *) KEY="$k" ;;
        esac
    }

    _load_dir

    while true; do
        local sz rows=24 cols=80
        sz="$(stty size <&3 2>/dev/null)"
        if [[ "$sz" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
            rows="${BASH_REMATCH[1]}"
            cols="${BASH_REMATCH[2]}"
        fi
        local view_rows=$((rows - 4))
        [ "$view_rows" -lt 3 ] && view_rows=3

        local total="${#names[@]}"
        if [ "$cursor" -lt "$scroll" ]; then
            scroll="$cursor"
        elif [ "$cursor" -ge $((scroll + view_rows)) ]; then
            scroll=$((cursor - view_rows + 1))
        fi

        local out=$'\033[H\033[2J'
        out+=$'\033[1;34mwez-clip-send\033[0m  '"${cur_dir}"
        [ "${#basket[@]}" -gt 0 ] && out+=$'  \033[33m[已選 '"${#basket[@]}"$']\033[0m'
        out+=$'\033[K\n\n'

        if [ "$total" -eq 0 ]; then
            out+=$'  \033[2m(空目錄)\033[0m\033[K\n'
        else
            local end=$((scroll + view_rows))
            [ "$end" -gt "$total" ] && end="$total"
            local i ptr mark tag line
            for ((i = scroll; i < end; i++)); do
                ptr=" "
                [ "$i" -eq "$cursor" ] && ptr=">"
                mark=" "
                _is_selected "${paths[$i]}" && mark="*"
                if [ "${kinds[$i]}" = "D" ]; then
                    tag="[D]"
                    line="$ptr $mark $tag ${names[$i]}/"
                else
                    tag="[F]"
                    line="$ptr $mark $tag ${names[$i]}"
                fi
                if [ "$i" -eq "$cursor" ]; then
                    out+=$'\033[7m'"${line}"$'\033[0m\033[K\n'
                elif [ "$mark" = "*" ]; then
                    out+=$'\033[33m'"${line}"$'\033[0m\033[K\n'
                elif [ "${kinds[$i]}" = "D" ]; then
                    out+=$'\033[1;36m'"${line}"$'\033[0m\033[K\n'
                else
                    out+="${line}"$'\033[K\n'
                fi
            done
        fi

        out+=$'\n'
        if [ -n "$msg" ]; then
            out+=$'\033[33m'"$msg"$'\033[0m\033[K\n'
            msg=""
        fi
        out+=$'\033[2mj/k/↑/↓ 移動 | l/→ 進 | h/← 回 | Space/Tab 多選 | Enter/y 送出 | . 隱藏 | r 重整 | / 過濾 | q/Esc 離開\033[0m\033[K'
        printf '%s' "$out" >&3

        _read_key
        case "$KEY" in
            .)
                local keep_name=""
                [ "$total" -gt 0 ] && keep_name="${names[$cursor]}"
                if [ "$show_hidden" -eq 1 ]; then
                    show_hidden=0
                    msg="已隱藏 dotfiles"
                else
                    show_hidden=1
                    msg="已顯示 dotfiles"
                fi
                _load_dir "$keep_name"
                ;;
            r|R)
                local keep_name=""
                [ "$total" -gt 0 ] && keep_name="${names[$cursor]}"
                _load_dir "$keep_name"
                msg="已重整目錄"
                ;;
            /)
                printf '
[K[36m/過濾 (空 Enter 清除): [0m' >&3
                stty echo icanon <&3 2>/dev/null
                local new_filter=""
                IFS= read -r new_filter <&3 || true
                stty -echo -icanon min 1 time 0 <&3 2>/dev/null
                filter="$new_filter"
                cursor=0
                scroll=0
                _load_dir
                if [ -n "$filter" ]; then
                    msg="已套用過濾: $filter"
                else
                    msg="已清除過濾"
                fi
                ;;
            EOF|q|Q|ESC)
                args=()
                _tui_restore
                return 0
                ;;
            j|DOWN)
                [ "$total" -gt 0 ] && [ "$cursor" -lt $((total - 1)) ] && cursor=$((cursor + 1))
                ;;
            k|UP)
                [ "$total" -gt 0 ] && [ "$cursor" -gt 0 ] && cursor=$((cursor - 1))
                ;;
            l|RIGHT)
                if [ "$total" -gt 0 ] && [ "${kinds[$cursor]}" = "D" ]; then
                    local next_dir="${paths[$cursor]}"
                    if [ ! -r "$next_dir" ] || [ ! -x "$next_dir" ]; then
                        msg="權限不足，無法進入目錄: $next_dir"
                    else
                        cur_dir="$next_dir"
                        cursor=0
                        scroll=0
                        _load_dir
                    fi
                fi
                ;;
            h|LEFT)
                local parent leave_name
                parent="$(dirname -- "$cur_dir")"
                leave_name="${cur_dir##*/}"
                if [ "$parent" != "$cur_dir" ]; then
                    cur_dir="$parent"
                    cursor=0
                    scroll=0
                    _load_dir "$leave_name"
                fi
                ;;
            SPACE)
                if [ "$total" -gt 0 ]; then
                    local sp="${paths[$cursor]}"
                    if _check_readable "$sp"; then
                        _toggle_select "$sp"
                    fi
                fi
                ;;
            TAB)
                if [ "$total" -gt 0 ]; then
                    local tp="${paths[$cursor]}"
                    if _check_readable "$tp"; then
                        _toggle_select "$tp"
                        [ "$cursor" -lt $((total - 1)) ] && cursor=$((cursor + 1))
                    fi
                fi
                ;;
            ENTER|y|Y)
                if [ "${#basket[@]}" -gt 0 ]; then
                    local bi
                    for bi in "${basket[@]}"; do
                        if ! _check_readable "$bi"; then
                            continue 2
                        fi
                    done
                    # 透過 Space/Tab 選出的項目，即使只有 1 個檔案也強制走 copy file
                    if [ "${#basket[@]}" -eq 1 ] && [ -f "${basket[0]}" ]; then
                        FORCE_FILE=1
                    fi
                    args=("${basket[@]}")
                    _tui_restore
                    return 0
                elif [ "$total" -gt 0 ]; then
                    if [ "${kinds[$cursor]}" = "D" ]; then
                        local next_dir="${paths[$cursor]}"
                        if [ ! -r "$next_dir" ] || [ ! -x "$next_dir" ]; then
                            msg="權限不足，無法進入目錄: $next_dir"
                        else
                            cur_dir="$next_dir"
                            cursor=0
                            scroll=0
                            _load_dir
                        fi
                    else
                        local target_file="${paths[$cursor]}"
                        FORCE_FILE=0
                        if [ ! -r "$target_file" ]; then
                            msg="權限不足，無法讀取檔案: $target_file"
                            continue
                        fi
                        # 直接 Enter/y 單檔時，與 CLI 模式統一：僅在含 NUL byte 時自動轉為 copy file
                        if [ -f "$target_file" ] && [ "$FORCE_FILE" -eq 0 ]; then
                            if [ "$(LC_ALL=C tr -cd '\0' < "$target_file" 2>/dev/null | wc -c)" -gt 0 ]; then
                                FORCE_FILE=1
                            fi
                        fi
                        args=("$target_file")
                        _tui_restore
                        return 0
                    fi
                fi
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
    progress_line "[1/3] 打包 ${#items[@]} 個項目中..."
    tar_err=""
    if ! tar_err="$(tar -czhf "$payload" "${tar_args[@]}" 2>&1)"; then
        progress_clear
        printf '\n\033[1;31m錯誤:\033[0m 打包失敗（可能是權限不足）: %s\n' "$tar_err" > /dev/tty 2>/dev/null || echo "錯誤: 打包失敗（可能是權限不足）: $tar_err" >&2
        notify_wezterm_err "打包失敗（權限不足或讀取錯誤）"
        exit 1
    fi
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
        progress_line "[1/3] 打包目錄中: $base..."
        tar_err=""
        if ! tar_err="$(tar -czhf "$payload" -C "$parent" "$base" 2>&1)"; then
            progress_clear
            printf '\n\033[1;31m錯誤:\033[0m 打包目錄失敗（可能是權限不足）: %s\n' "$tar_err" > /dev/tty 2>/dev/null || echo "錯誤: 打包目錄失敗（可能是權限不足）: $tar_err" >&2
            notify_wezterm_err "打包目錄失敗: $base（權限不足）"
            exit 1
        fi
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
MAX_ARCHIVE_BYTES="${CLIP_MAX_ARCHIVE_BYTES:-62914560}" # 60 MB
if [ "$size" -gt "$MAX_ARCHIVE_BYTES" ]; then
    if declare -F progress_clear >/dev/null 2>&1; then
        progress_clear
    fi
    _err_msg="已中止: 打包後大小 (${size}B) 超過上限 (${MAX_ARCHIVE_BYTES}B / 60MB)。"
    _tty_out="${TARGET_TTY:-/dev/tty}"
    [ -w "$_tty_out" ] || _tty_out="/dev/tty"
    if [ -w "$_tty_out" ]; then
        printf '%s\n' "$_err_msg" > "$_tty_out" 2>/dev/null || true
    else
        printf '%s\n' "$_err_msg" >&2
    fi
    exit 1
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
    if detect_tmux; then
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
    if [ "$seq" -eq 1 ] || [ "$seq" -eq "$total" ] || [ $((seq % 5)) -eq 0 ]; then
        pct=$(( seq * 100 / total ))
        progress_line "[3/3] 傳送中 ${seq}/${total} (${pct}%)..."
    fi
    send_record "DATA:${id}:${seq}:$(cat "$c")"
    if [ "$THROTTLE_EVERY" -gt 0 ] && [ $((seq % THROTTLE_EVERY)) -eq 0 ]; then
        sleep "$THROTTLE_SLEEP"
    fi
done
send_record "END:${id}"
progress_clear

DID_SEND=1
_sent_suffix=""
if [ "$size" -ge 1048576 ] || [ "$send_type" = "dir" ] || [ "$send_type" = "multi" ]; then
    _sent_suffix=" (背景解壓中，請看狀態列 CLIP EXT → OK)"
fi
_sent_msg="$(printf 'Sent %s: id=%s name=%s items=%s size=%s chunks=%s%s' \
    "$send_type" "$id" "$out_name" "${#items[@]}" "$size" "$total" "$_sent_suffix")"
_tty_out="${TARGET_TTY:-/dev/tty}"
[ -w "$_tty_out" ] || _tty_out="/dev/tty"
if [ -w "$_tty_out" ]; then
    printf '%s\n' "$_sent_msg" > "$_tty_out" 2>/dev/null || true
else
    printf '%s\n' "$_sent_msg" >&2
fi
