#!/bin/sh
set -eu

socket_path=${1:?missing tmux socket path}
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

alias=$("$script_dir/clip-id-alias.sh")
tmux -S "$socket_path" set-option -s command-alias[118] "$alias"
