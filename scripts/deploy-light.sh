#!/usr/bin/env bash
set -euo pipefail

DOT_ROOT="${DOTFILES:-$HOME/.dotfiles}"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
NVIM_LIGHT_DIR="${NVIM_LIGHT_DIR:-$CONFIG_HOME/nvim-light}"

need_cmd() { command -v "$1" >/dev/null 2>&1; }

run_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif need_cmd sudo; then
        sudo "$@"
    else
        echo "[!] 需要 root 權限但找不到 sudo: $*" >&2
        return 1
    fi
}

safe_link() {
    local src="$1" dst="$2"
    [ -e "$src" ] || { echo "[-] 來源不存在，略過: $src"; return 0; }
    mkdir -p "$(dirname "$dst")"
    if [ -L "$dst" ] && [ "$(readlink -f "$dst" 2>/dev/null || true)" = "$(readlink -f "$src" 2>/dev/null || true)" ]; then
        echo "[=] 已連結: $dst -> $src"
        return 0
    fi
    if [ -e "$dst" ] || [ -L "$dst" ]; then
        mv "$dst" "${dst}.bak.$(date +%Y%m%d%H%M%S)"
    fi
    ln -s "$src" "$dst"
    echo "[+] Linked $dst -> $src"
}

install_light_pkgs() {
    if ! need_cmd apt-get; then
        echo "[!] 非 apt 環境，略過系統套件安裝"
        return 0
    fi
    export DEBIAN_FRONTEND=noninteractive
    echo "[*] 更新 apt 索引並安裝精簡套件（沿用既有 apt proxy 設定）..."
    run_root apt-get update -qq
    run_root apt-get install -y --no-install-recommends locales
    if need_cmd locale-gen && ! locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then
        run_root locale-gen en_US.UTF-8
    fi
    if need_cmd update-locale; then
        run_root update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 2>/dev/null || true
    fi
    export LANG="en_US.UTF-8" LC_ALL="en_US.UTF-8"

    run_root apt-get install -y --no-install-recommends \
        ca-certificates curl git unzip jq ripgrep zsh tmux
}

install_nvim_light() {
    if need_cmd nvim; then
        echo "[+] nvim 已存在: $(nvim --version | head -n1)"
        return 0
    fi
    if need_cmd apt-get; then
        export DEBIAN_FRONTEND=noninteractive
        echo "[*] 安裝系統版 neovim（免 FUSE / 免 Mason）..."
        run_root apt-get install -y --no-install-recommends neovim || true
    fi
    if ! need_cmd nvim; then
        local arch asset="nvim-linux-x86_64.tar.gz"
        [ "$(uname -m)" = "aarch64" ] && asset="nvim-linux-arm64.tar.gz"
        local tmpdir
        tmpdir="$(mktemp -d)"
        trap 'rm -rf "$tmpdir"' RETURN
        echo "[*] 下載 Neovim tar.gz 至 /opt/nvim-light..."
        curl -fsSL "https://github.com/neovim/neovim/releases/latest/download/${asset}" -o "$tmpdir/$asset"
        run_root rm -rf /opt/nvim-light
        run_root mkdir -p /opt/nvim-light
        run_root tar -xzf "$tmpdir/$asset" -C /opt/nvim-light --strip-components=1
        run_root ln -sf /opt/nvim-light/bin/nvim /usr/local/bin/nvim
    fi
}

ensure_nvim_light_config() {
    if [ -d "$DOT_ROOT/config/nvim-light" ]; then
        safe_link "$DOT_ROOT/config/nvim-light" "$CONFIG_HOME/nvim"
        return 0
    fi

    mkdir -p "$NVIM_LIGHT_DIR"
    if [ ! -f "$NVIM_LIGHT_DIR/init.lua" ]; then
        cat <<LUA > "$NVIM_LIGHT_DIR/init.lua"
-- Light Neovim config: no Mason, no packadd, fast startup
local candidates = {
    "/mnt/dotfiles/config/nvim/lua",
    "$DOT_ROOT/config/nvim/lua",
    vim.fn.expand("~/.dotfiles/config/nvim/lua"),
}

for _, dir in ipairs(candidates) do
    if dir ~= "" and vim.fn.isdirectory(dir) == 1 then
        package.path = package.path .. ";" .. dir .. "/?.lua;" .. dir .. "/?/init.lua"
        break
    end
end

local function with_winborder_guard(fn)
    if vim.fn.has("nvim-0.11") == 1 then
        return fn()
    end
    local orig_opt, orig_o = vim.opt, vim.o
    vim.o = setmetatable({}, {
        __index = function(_, k)
            return k ~= "winborder" and orig_o[k] or nil
        end,
        __newindex = function(_, k, v)
            if k ~= "winborder" then orig_o[k] = v end
        end,
    })
    vim.opt = setmetatable({}, {
        __index = function(_, k)
            if k == "winborder" then
                return setmetatable({}, { __newindex = function() end })
            end
            return orig_opt[k]
        end,
        __newindex = function(_, k, v)
            if k ~= "winborder" then orig_opt[k] = v end
        end,
    })
    local ok, res = pcall(fn)
    vim.opt, vim.o = orig_opt, orig_o
    if not ok then error(res) end
    return res
end

local function safe_req(mod, call_setup)
    local ok, m = pcall(function()
        return with_winborder_guard(function()
            return require(mod)
        end)
    end)
    if not ok then
        vim.schedule(function()
            vim.notify("[nvim-light] skip " .. mod .. ": " .. tostring(m), vim.log.levels.WARN)
        end)
        return
    end
    if call_setup and type(m) == "table" and type(m.setup) == "function" then
        local sok, serr = pcall(m.setup)
        if not sok then
            vim.schedule(function()
                vim.notify("[nvim-light] " .. mod .. ".setup() err: " .. tostring(serr), vim.log.levels.WARN)
            end)
        end
    end
end

-- Core light modules (uncomment as needed)
safe_req("lcc.basic")
safe_req("lcc.env")
safe_req("lcc.mytab")
safe_req("lcc.string_replace")
safe_req("lcc.mouseEv")

-- Optional modules (keep disabled at first, enable later when needed)
-- safe_req("lcc.wezterm", true)
safe_req("lcc.sublime", true)
-- 若 lcc.sublime/init.lua 沒自動 require 子模組，可視需要補上：
-- safe_req("lcc.sublime.keys")
-- safe_req("lcc.sublime.paste")
LUA
    fi
    safe_link "$NVIM_LIGHT_DIR" "$CONFIG_HOME/nvim"
}

link_core() {
    safe_link "$DOT_ROOT/core/.bashrc" "$HOME/.bashrc"
    safe_link "$DOT_ROOT/core/.profile" "$HOME/.profile"
    safe_link "$DOT_ROOT/core/.zshrc" "$HOME/.zshrc"
    safe_link "$DOT_ROOT/tmux/.tmux.conf" "$HOME/.tmux.conf"
    safe_link "$DOT_ROOT/git/.gitconfig" "$HOME/.gitconfig"
    safe_link "$DOT_ROOT/git/.gitignore.global" "$HOME/.gitignore.global"
    ensure_nvim_light_config
}

main() {
    install_light_pkgs
    install_nvim_light
    link_core
    echo "[+] deploy-light.sh 完成"
}

main "$@"
