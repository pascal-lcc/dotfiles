-- 原生 Tabline：顯示各 Tab 目前 buffer 的編號與檔名
vim.o.showtabline = 1

vim.o.tabline = "%!v:lua.MyTabline()"

_G.MyTabline = function()
    local tabs = vim.api.nvim_list_tabpages()
    local current = vim.api.nvim_get_current_tabpage()
    local result = {}

    for _, tab in ipairs(tabs) do
        local win = vim.api.nvim_tabpage_get_win(tab)
        local buf = vim.api.nvim_win_get_buf(win)
        local name = vim.api.nvim_buf_get_name(buf)

        name = name ~= "" and vim.fn.fnamemodify(name, ":t") or "[No Name]"

        -- 跳脫 Tabline 格式字串中的特殊字元
        name = name:gsub("%%", "%%%%")

        local hl = tab == current and "%#TabLineSel#" or "%#TabLine#"

        table.insert(result, hl .. " " .. buf .. " " .. name .. " ")
    end

    return table.concat(result) .. "%#TabLineFill#"
end

