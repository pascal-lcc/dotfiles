#!/bin/sh
set -eu

if ! token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') ||
   [ "${#token}" -ne 32 ]; then
    tmux display-message -d 3000 'CLIP ERROR: token generation failed'
    exit 0
fi

tmux set-option -gq @clip_server_token "$token"
