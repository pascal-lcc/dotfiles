#!/usr/bin/env bash

set -u

TERM_TTY="${1:?Usage: term-detect.sh <client_tty>}"

# Skip detection when identity is already known.
brand=$(tmux show-option -gqv "@term_brand_${TERM_TTY}")
[ -n "$brand" ] && exit 0

tmux display-popup \
    -t "$TERM_TTY" \
    -E -w 70% -h 50% \
    -e "TERM_TTY=$TERM_TTY" \
    -d "#{pane_current_path}" \
    "bash -c '
        LOCKED=0
        STTY_CHANGED=0
        old_stty=""
        DISPLAY_TIME_MS=2000
        START_NS=\$(date +%s%N)

        printf \"\\\\n  +--------------------------------------+\\\\n\"
        printf \"  |                                      |\\\\n\"
        printf \"  |        \\033[36mTERMINAL ENVIRONMENT\\033[0m          |\\\\n\"
        printf \"  |                                      |\\\\n\"
        printf \"  |        Terminal Identity Sync        |\\\\n\"
        printf \"  |                                      |\\\\n\"
        printf \"  +--------------------------------------+\\\\n\"
        printf \"\\\\n  \\033[36mInitializing terminal identity...\\033[0m\\\\n\"

        cleanup() {
            if [ \"\$STTY_CHANGED\" = 1 ] && [ -n \"\$old_stty\" ]; then
                stty \"\$old_stty\"
                STTY_CHANGED=0
            fi

            if [ \"\$LOCKED\" = 1 ]; then
                tmux wait-for -U term-detect
                LOCKED=0
            fi
        }

        trap cleanup EXIT

        tmux wait-for -L term-detect
        LOCKED=1

        old_stty=\$(stty -g) || exit 1
        stty raw -echo min 0 time 20 || exit 1
        STTY_CHANGED=1

        tmux set-option -gu \"@term_brand_\$TERM_TTY\"

        nonce=\$(od -An -N2 -tx1 /dev/urandom | tr -d \" \\\\n\")
        query=\"go-\$nonce\"
        b64=\$(printf \"%s\" \"\$query\" | base64 | tr -d \"\\\\n\")

        printf \"\\\\033Ptmux;\\\\033\\\\033]1337;SetUserVar=SYNC_TERM=%s\\\\007\\\\033\\\\\\\\\" \"\$b64\"

        response=\"\"
        IFS= read -r -t 0.5 response

        end_ns=\$(date +%s%N)
        elapsed_ms=\$(( (end_ns - START_NS) / 1000000 ))
        printf \"  Detection time: %d ms\\\\n\" \"\$elapsed_ms\"

        stty \"\$old_stty\"
        STTY_CHANGED=0

        RESULT=0
        prefix=\"SYNC_TERM_REPLY:\$nonce:\"

        if [[ \"\$response\" == \"\$prefix\"* ]]; then
            brand=\"\${response#\"\$prefix\"}\"
            brand=\$(printf \"%s\" \"\$brand\" | tr -d \"\\\\000-\\\\037\\\\177\")

            if [ -n \"\$brand\" ]; then
                tmux set-option -g \"@term_brand_\$TERM_TTY\" \"\$brand\"

                printf \"\\\\n  \\033[32mTerminal Identified\\033[0m\\\\n\"
                printf \"  Brand: \\033[36m%s\\033[0m\\\\n\" \"\$brand\"
                printf \"\\\\n  \\033[32mEnvironment synchronized.\\033[0m\\\\n\"
            else
                printf \"\\\\n  \\033[33mTerminal Unidentified\\033[0m\\\\n\"
                printf \"  \\033[31mEmpty brand response.\\033[0m\\\\n\"
                printf \"\\\\n  \\033[90mNo identity stored.\\033[0m\\\\n\"
                tmux set-option -g \"@term_brand_\$TERM_TTY\" \"Unidentified\"
                RESULT=1
            fi
        else
            printf \"\\\\n  \\033[33mTerminal Unidentified\\033[0m\\\\n\"

            if [ -z \"\$response\" ]; then
                printf \"  \\033[31mNo terminal response received.\\033[0m\\\\n\"
            else
                printf \"  \\033[31mInvalid terminal response.\\033[0m\\\\n\"
            fi

            printf \"\\\\n  \\033[90mNo identity stored.\\033[0m\\\\n\"
            tmux set-option -g \"@term_brand_\$TERM_TTY\" \"Unidentified\"
            RESULT=1
        fi

        tmux wait-for -U term-detect
        LOCKED=0

        now_ns=\$(date +%s%N)
        total_ms=\$(( (now_ns - START_NS) / 1000000 ))
        remaining_ms=\$(( DISPLAY_TIME_MS - total_ms ))

        if [ \"\$remaining_ms\" -gt 0 ]; then
            sleep_sec=\$(printf \"%d.%03d\" \
                \$((remaining_ms / 1000)) \
                \$((remaining_ms % 1000)))
            sleep \"\$sleep_sec\"
        fi
        exit "\$RESULT"
    '"
