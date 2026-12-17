local M = {}

local function notify_safe(msg, level)
    vim.schedule(function()
        vim.notify(msg, level or vim.log.levels.INFO)
    end)
end

local function has_java_runtime()
    return vim.fn.executable("java") == 1
end

local function get_manual_jdtls_cmd()
    local bin = vim.fn.expand("~/.local/share/jdtls/bin/jdtls")
    if vim.fn.executable(bin) == 1 then
        local cache_base = vim.fn.stdpath("cache") .. "/jdtls"
        local proj_name = vim.fn.fnamemodify(vim.fn.getcwd(), ":t")
        if proj_name == "" then
            proj_name = "default"
        end
        local ws_dir = cache_base .. "/workspace/" .. proj_name
        vim.fn.mkdir(ws_dir, "p")
        return {
            bin,
            "-data",
            ws_dir,
        }
    end
    return nil
end

local function ensure_mason_loaded()
    pcall(vim.cmd.packadd, "mason.nvim")
    local ok_mason, mason = pcall(require, "mason")
    if ok_mason then
        mason.setup()
    end
    return ok_mason
end

local function ensure_mason_packages(pkgs)
    if not ensure_mason_loaded() then
        return
    end

    local ok_reg, registry = pcall(require, "mason-registry")
    if not ok_reg then
        return
    end

    registry.refresh(function()
        for _, pkg_name in ipairs(pkgs) do
            if not registry.is_installed(pkg_name) then
                local pkg = registry.get_package(pkg_name)
                if not pkg:is_installing() then
                    notify_safe(
                        "[Java] 偵測到未安裝的工具: " .. pkg_name .. "，正在背景下載...",
                        vim.log.levels.WARN
                    )
                    pkg:install():once("closed", function()
                        notify_safe(
                            "[Java] " .. pkg_name .. " 安裝完成",
                            vim.log.levels.INFO
                        )
                    end)
                end
            end
        end
    end)
end

local function get_capabilities()
    pcall(vim.cmd.packadd, "blink.cmp")
    local ok_blink, blink = pcall(require, "blink.cmp")
    if ok_blink and type(blink.get_lsp_capabilities) == "function" then
        return blink.get_lsp_capabilities()
    end
    return nil
end

function M.setup(opts)
    opts = opts or {}
    local group = vim.api.nvim_create_augroup("LccJavaOnDemand", { clear = true })

    vim.api.nvim_create_autocmd("FileType", {
        group = group,
        pattern = "java",
        once = true,
        callback = function()
            ensure_mason_loaded()

            local require_java = (opts.require_java ~= false)
            if require_java and not has_java_runtime() then
                notify_safe(
                    "[Java] 已開啟 java 檔案，但系統找不到 `java` 指令；先跳過 jdtls 自動下載。",
                    vim.log.levels.WARN
                )
                return
            end

            pcall(vim.cmd.packadd, "nvim-lspconfig")

            local manual_cmd = get_manual_jdtls_cmd()
            local pkgs = {}
            if not manual_cmd then
                table.insert(pkgs, "jdtls")
            end
            if opts.formatter ~= false then
                table.insert(pkgs, "google-java-format")
            end
            if #pkgs > 0 then
                ensure_mason_packages(pkgs)
            end

            local caps = get_capabilities()
            local lsp_cfg = { capabilities = caps }
            if manual_cmd then
                lsp_cfg.cmd = manual_cmd
            end

            if vim.lsp and vim.lsp.config then
                vim.lsp.config("jdtls", lsp_cfg)
            end
            if vim.lsp and vim.lsp.enable then
                vim.lsp.enable({ "jdtls" })
            end
        end,
    })
end

return M
