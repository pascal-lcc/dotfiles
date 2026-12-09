
local wezterm = require("wezterm")
local Cells = require("utils.cells")
local tab_mru = require("events.tab_mru")

local nf = wezterm.nerdfonts

local GLYPH_LEFT = nf.ple_left_half_circle_thick
local GLYPH_RIGHT = nf.ple_right_half_circle_thick

local M = {}

-- Tab 顏色
local colors = {
    default = {
        bg = "#45475A",
        fg = "#1C1B19",
    },
    hover = {
        bg = "#587D8C",
        fg = "#1C1B19",
    },
    active = {
        bg = "#7FB4CA",
        fg = "#11111B",
    },
}

-- 圓弧顏色
local function get_edge_colors(state)
    return {
        bg = "rgba(0, 0, 0, 0.4)",
        fg = colors[state].bg,
    }
end

-- 建立單一 Tab 的顯示內容
local function render_tab(tab, hover)
    local cells = Cells:new()

    local state = "default"

    if tab.is_active then
        state = "active"
    elseif hover then
        state = "hover"
    end

    local title = tab.tab_title

    if not title or #title == 0 then
        title = tab.active_pane.title:gsub("%.exe$", "")
    end

    local index = tab.tab_index + 1
    local text = string.format("%d:%s", index, title)

    -- 左圓弧
    cells:add_segment(
        "left",
        GLYPH_LEFT,
        get_edge_colors(state)
    )

    -- Tab 文字
    cells:add_segment(
        "title",
        text,
        colors[state],
        Cells.attr(Cells.attr.intensity("Bold"))
    )

    -- 右圓弧
    cells:add_segment(
        "right",
        GLYPH_RIGHT,
        get_edge_colors(state)
    )

    return cells:render({ "left", "title", "right" })
end

function M.setup()
    wezterm.on("format-tab-title", function(tab, tabs, _panes, _config, hover)
        tab_mru.observe(tab, tabs)

        return render_tab(tab, hover)
    end)
end

return M

