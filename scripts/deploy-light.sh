#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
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
        local tmpdir stage_dir
        tmpdir="$(mktemp -d)"
        stage_dir="$tmpdir/nvim-stage"
        trap 'rm -rf "$tmpdir"' RETURN
        mkdir -p "$stage_dir"
        echo "[*] 下載 Neovim tar.gz 至暫存區..."
        curl -fsSL "https://github.com/neovim/neovim/releases/latest/download/${asset}" -o "$tmpdir/$asset"
        tar -xzf "$tmpdir/$asset" -C "$stage_dir" --strip-components=1
        run_root rm -rf /opt/nvim-light.next
        run_root mkdir -p /opt/nvim-light.next
        run_root cp -a "$stage_dir/." /opt/nvim-light.next/
        run_root rm -rf /opt/nvim-light
        run_root mv /opt/nvim-light.next /opt/nvim-light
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
        cat <<EOF > "$NVIM_LIGHT_DIR/init.lua"
-- Light Neovim config: no Mason, no packadd, fast startup
local dot_root = vim.env.DOT_ROOT or "$DOT_ROOT"
local candidates = {
    dot_root .. "/config/nvim/lua",
    vim.fn.expand(dot_root .. "/config/nvim/lua"),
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
safe_req("lcc.tokyonight_light", true)

-- Optional modules (keep disabled at first, enable later when needed)
safe_req("lcc.wezterm", true)
safe_req("lcc.sublime", true)
-- 若 lcc.sublime/init.lua 沒自動 require 子模組，可視需要補上：
-- safe_req("lcc.sublime.keys")
safe_req("lcc.sublime.paste")
EOF
    fi
    safe_link "$NVIM_LIGHT_DIR" "$CONFIG_HOME/nvim"
}

ensure_local_shell_prompts() {

    if [ ! -f "$HOME/.zshrc_local" ]; then
        cat <<'EOF' > "$HOME/.zshrc_local"
# --- Light Zsh fallback (no starship / no external plugins) ---
autoload -Uz compinit && compinit -C
zstyle ':completion:*' menu select
zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}'

if ! command -v starship >/dev/null 2>&1; then
    setopt prompt_subst
    PROMPT='%F{#e0d9b8}%n%f %F{#e0d9b8} %~%f %F{#e0af68}❮%f%F{#7dcfff}zsh%f%F{#e0af68}❯%f %# '
fi

# --- eza-like ls fallback (no external deps) ---
if command -v eza >/dev/null 2>&1; then
    alias ls='eza --group-directories-first --icons=auto'
    alias ll='eza -la --group-directories-first --icons=auto --git'
    alias la='eza -a --group-directories-first --icons=auto'
else
    if command -v dircolors >/dev/null 2>&1; then
        eval "$(dircolors -b)"
    fi
    export LS_COLORS="${LS_COLORS:+$LS_COLORS:}di=1;38;2;125;207;255:ex=1;38;2;158;206;106:ln=1;38;2;42;195;222:*.tar=38;2;247;118;142:*.tgz=38;2;247;118;142:*.zip=38;2;247;118;142:*.sh=38;2;224;175;104:*.lua=38;2;187;154;247:*.json=38;2;224;175;104:*.yaml=38;2;224;175;104:*.yml=38;2;224;175;104"
    alias ls='ls --color=auto --group-directories-first'
    alias ll='ls -la --color=auto --group-directories-first'
    alias la='ls -A --color=auto --group-directories-first'
fi
fi
EOF
        echo "[+] Created $HOME/.zshrc_local"
    else
        echo "[=] Exists: $HOME/.zshrc_local"
    fi

    if [ ! -f "$HOME/.bashrc_local" ]; then
        cat <<'EOF' > "$HOME/.bashrc_local"
# --- Light Bash fallback ---
if ! command -v starship >/dev/null 2>&1; then
    PS1='\[\e[38;2;224;217;184m\]\u\[\e[0m\] \[\e[38;2;224;217;184m\] \w\[\e[0m\] \[\e[38;2;224;175;104m\]❮\[\e[0m\]\[\e[38;2;125;207;255m\]bash\[\e[0m\]\[\e[38;2;224;175;104m\]❯\[\e[0m\] \$ '
fi

# --- eza-like ls fallback (no external deps) ---
if command -v eza >/dev/null 2>&1; then
    alias ls='eza --group-directories-first --icons=auto'
    alias ll='eza -la --group-directories-first --icons=auto --git'
    alias la='eza -a --group-directories-first --icons=auto'
else
    if command -v dircolors >/dev/null 2>&1; then
        eval "$(dircolors -b)"
    fi
    export LS_COLORS="${LS_COLORS:+$LS_COLORS:}di=1;38;2;125;207;255:ex=1;38;2;158;206;106:ln=1;38;2;42;195;222:*.tar=38;2;247;118;142:*.tgz=38;2;247;118;142:*.zip=38;2;247;118;142:*.sh=38;2;224;175;104:*.lua=38;2;187;154;247:*.json=38;2;224;175;104:*.yaml=38;2;224;175;104:*.yml=38;2;224;175;104"
    alias ls='ls --color=auto --group-directories-first'
    alias ll='ls -la --color=auto --group-directories-first'
    alias la='ls -A --color=auto --group-directories-first'
fi
fi
EOF
        echo "[+] Created $HOME/.bashrc_local"
    else
        echo "[=] Exists: $HOME/.bashrc_local"
    fi
}

ensure_bashrc_local_sourced() {
    local bashrc_target="$HOME/.bashrc"
    if [ -L "$bashrc_target" ]; then
        local resolved repo_resolved
        resolved="$(readlink -f "$bashrc_target" 2>/dev/null || true)"
        repo_resolved="$(readlink -f "$DOT_ROOT" 2>/dev/null || true)"
        if [ -n "$resolved" ] && [ -n "$repo_resolved" ] && [[ "$resolved" == "$repo_resolved"/* ]]; then
            echo "[=] $bashrc_target 為 dotfiles 連結，略過附加修改"
            return 0
        fi
    fi
    if [ -e "$bashrc_target" ] && ! grep -q 'bashrc_local' "$bashrc_target" 2>/dev/null; then
        if [ -L "$bashrc_target" ] && [ ! -w "$(readlink -f "$bashrc_target" 2>/dev/null || echo /dev/null)" ]; then
            echo "[!] $bashrc_target 為唯讀連結且未包含 bashrc_local，略過寫入"
            return 0
        fi
        cat <<'EOF' >> "$bashrc_target"

[ -f "$HOME/.bashrc_local" ] && source "$HOME/.bashrc_local"
EOF
        echo "[+] Appended .bashrc_local hook to $bashrc_target"
    fi
}

ensure_zshrc_entry() {
    local zshrc_dst="$HOME/.zshrc"
    local zshrc_src="${DOT_ROOT:-$HOME/.dotfiles}/core/.zshrc"

    if [ -L "$zshrc_dst" ] && [ ! -e "$zshrc_dst" ]; then
        rm -f "$zshrc_dst"
    fi
    if [ -L "$zshrc_dst" ]; then
        local resolved repo_resolved
        resolved="$(readlink -f "$zshrc_dst" 2>/dev/null || true)"
        repo_resolved="$(readlink -f "$DOT_ROOT" 2>/dev/null || true)"
        if [ -n "$resolved" ] && [ -n "$repo_resolved" ] && [[ "$resolved" == "$repo_resolved"/* ]]; then
            echo "[=] $zshrc_dst 為 dotfiles 連結，略過附加修改"
            return 0
        fi
    fi

    if [ ! -e "$zshrc_dst" ]; then
        cat <<'EOF' > "$zshrc_dst"
# Light Zsh entry generated by deploy-light.sh
if [ -f "${DOTFILES:-$HOME/.dotfiles}/core/.zshrc" ]; then
    source "${DOTFILES:-$HOME/.dotfiles}/core/.zshrc"
fi
[ -f "$HOME/.zshrc_local" ] && source "$HOME/.zshrc_local"
EOF
        echo "[+] Created light entry $zshrc_dst"
    elif [ -f "$zshrc_src" ] && ! grep -q 'zshrc_local' "$zshrc_dst" 2>/dev/null; then
        if [ ! -L "$zshrc_dst" ] || [ -w "$(readlink -f "$zshrc_dst" 2>/dev/null || echo /dev/null)" ]; then
            cat <<'EOF' >> "$zshrc_dst"

[ -f "$HOME/.zshrc_local" ] && source "$HOME/.zshrc_local"
EOF
            echo "[+] Appended .zshrc_local hook to $zshrc_dst"
        fi
    fi
}


is_repo_symlink() {
    local target="$1"
    [ -L "$target" ] || return 1
    local resolved repo_resolved
    resolved="$(readlink -f "$target" 2>/dev/null || true)"
    repo_resolved="$(readlink -f "$DOT_ROOT" 2>/dev/null || true)"
    [ -n "$resolved" ] && [ -n "$repo_resolved" ] && [[ "$resolved" == "$repo_resolved"/* ]]
}

ensure_local_git_config() {
    local git_local="$HOME/.gitconfig.local"
    local git_shared="$HOME/.gitconfig.shared"
    local git_dst="$HOME/.gitconfig"

    if [ -e "$DOT_ROOT/git/.gitconfig.shared" ]; then
        if [ -f "$git_shared" ] && [ ! -L "$git_shared" ]; then
            mv "$git_shared" "${git_shared}.generated.$(date +%Y%m%d%H%M%S)"
        fi
        safe_link "$DOT_ROOT/git/.gitconfig.shared" "$git_shared"
    elif [ ! -e "$git_shared" ]; then
        echo "[-] 找不到 $DOT_ROOT/git/.gitconfig.shared，略過建立 $git_shared"
    fi

    if [ ! -f "$git_local" ]; then
        cat <<'EOF' > "$git_local"
# Local Git overrides (machine-specific; safe when empty)
# Enable delta only on machines that have it installed:
# [core]
#     pager = delta
# [interactive]
#     diffFilter = delta --color-only
EOF
        echo "[+] Created $git_local"
    else
        echo "[=] Exists: $git_local"
    fi

    if is_repo_symlink "$git_dst"; then
        echo "[=] $git_dst 為 dotfiles 連結，略過附加 [include]（請確認 repo 內已包含 .gitconfig.local）"
    elif [ -e "$git_dst" ] && ! grep -q 'gitconfig\.local' "$git_dst" 2>/dev/null; then
        cat <<'EOF' >> "$git_dst"

[include]
    path = ~/.gitconfig.shared
    path = ~/.gitconfig.local
EOF
        echo "[+] Appended [include] to $git_dst"
    fi

    if need_cmd git; then
        local configured_pager local_pager
        configured_pager="$(git config --file "$git_dst" --get core.pager 2>/dev/null || true)"
        local_pager="$(git config --file "$git_local" --get core.pager 2>/dev/null || true)"
        if [ "$configured_pager" = "delta" ] && ! need_cmd delta; then
            if [ -z "$local_pager" ]; then
                git config --file "$git_local" core.pager cat
                git config --file "$git_local" interactive.diffFilter cat
                echo "[+] 未安裝 delta，已在 $git_local 設定 core.pager=cat 與 diffFilter=cat"
            else
                echo "[!] 偵測到 core.pager=delta 且未安裝 delta（$git_local 已有 core.pager=$local_pager）"
            fi
        fi
    fi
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
    export DOT_ROOT
    install_light_pkgs
    install_nvim_light
    link_core
    ensure_local_shell_prompts
    ensure_bashrc_local_sourced
    ensure_zshrc_entry
    ensure_local_git_config
    echo "[+] deploy-light.sh 完成"
}

main "$@"
