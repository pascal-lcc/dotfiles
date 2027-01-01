# POSIX sh 片段：由 .tmux.conf 載入進 @_y_select，以 set -- pane skip up 傳參
pane=$1
skip=${2-}
up=${3-}

set -- $(tmux display-message -p -t "$pane" "#{history_size} #{pane_height}")
hist=${1:-0}
h=${2:-0}
case "$hist" in ""|*[!0-9]*) hist=0 ;; esac
case "$h" in ""|*[!0-9]*) h=0 ;; esac
max=$((hist + h - 1))
[ "$max" -lt 0 ] && max=0

need_auto=0
case "$skip" in ""|auto) need_auto=1 ;; esac

if [ "$need_auto" -eq 1 ] || [ -z "$up" ]; then
    set -- $(tmux capture-pane -p -S - -t "$pane" | awk '
        { a[NR] = $0 }
        END {
            s = 0
            # Tier 1: 原有兩層 prompt (╰─ / )
            for (i = 1; i <= NR && i <= 15; i++) {
                p = index(a[i], "╰─")
                if (p > 0) {
                    rest = substr(a[i], p + length("╰─"))
                    if (i + 1 <= NR && a[i + 1] ~ /^[[:space:]]*[[:space:]]+/) {
                        s = i
                        break
                    } else if (rest ~ /[^[:space:]]/) {
                        s = i - 1
                        break
                    }
                } else if (a[i] ~ /^[[:space:]]*[[:space:]]+/) {
                    s = i - 1
                    break
                }
            }
            # Tier 2: light 版單行 prompt（command 與 prompt 同一行）
            if (s == 0) {
                for (i = 1; i <= NR && i <= 15; i++) {
                    if (a[i] ~ /(❮zsh❯|❮bash❯)/ && a[i] ~ /([#$❯])[[:space:]]+[^[:space:]]/) {
                        s = i - 1
                        break
                    }
                }
            }

            u = -1
            # Tier 1: 原有 ╭─
            for (i = NR; i >= 1; i--) {
                if (index(a[i], "╭─") > 0) {
                    u = NR - i + 1
                    break
                }
            }
            # Tier 2: light 版最後一個 prompt 行
            if (u < 0) {
                for (i = NR; i >= 1; i--) {
                    if (a[i] ~ /(❮zsh❯|❮bash❯)/) {
                        u = NR - i + 1
                        break
                    }
                }
            }
            # Tier 3: 尾端空行 fallback
            if (u < 0) {
                b = 0
                for (i = NR; i >= 1; i--) {
                    if (a[i] ~ /^[[:space:]]*$/) b++
                    else break
                }
                u = b + 2
            }
            print s, u
        }
    ')
    [ "$need_auto" -eq 1 ] && skip=${1:-0}
    [ -z "$up" ] && up=${2:-0}
fi

case "$skip" in ""|*[!0-9]*) skip=0 ;; esac
case "$up" in ""|*[!0-9]*) up=0 ;; esac
skip=$((skip))
up=$((up))
[ "$skip" -gt "$max" ] && skip=$max
[ "$up" -gt "$max" ] && up=$max

if [ "$skip" -gt 0 ] && [ "$up" -gt 0 ]; then
    tmux copy-mode -t "$pane" \; send-keys -t "$pane" -X history-top \; send-keys -t "$pane" -X -N "$skip" cursor-down \; send-keys -t "$pane" -X select-line \; send-keys -t "$pane" -X history-bottom \; send-keys -t "$pane" -X -N "$up" cursor-up
elif [ "$skip" -gt 0 ]; then
    tmux copy-mode -t "$pane" \; send-keys -t "$pane" -X history-top \; send-keys -t "$pane" -X -N "$skip" cursor-down \; send-keys -t "$pane" -X select-line \; send-keys -t "$pane" -X history-bottom
elif [ "$up" -gt 0 ]; then
    tmux copy-mode -t "$pane" \; send-keys -t "$pane" -X history-top \; send-keys -t "$pane" -X select-line \; send-keys -t "$pane" -X history-bottom \; send-keys -t "$pane" -X -N "$up" cursor-up
else
    tmux copy-mode -t "$pane" \; send-keys -t "$pane" -X history-top \; send-keys -t "$pane" -X select-line \; send-keys -t "$pane" -X history-bottom
fi
