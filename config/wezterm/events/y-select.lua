local wezterm = require("wezterm")
local act = wezterm.action

local M = {}

local DEBUG_LOG = false

local function strip_ansi(s)
    -- 清掉 OSC（BEL 或 ST 結尾）、CSI 與其他雙位元逃逸序列，不碰 UTF-8 圖示
    s = s:gsub("\27%][^\7\27]*\7", "")
    s = s:gsub("\27%].-\27\\", "")
    s = s:gsub("\27%[[0-9;:?<>=]*[ -/]*[@-~]", "")
    s = s:gsub("\27[()*+%-%./][0-9A-Za-z]", "")
    s = s:gsub("\27[@-Z\\-_]", "")
    return s
end

local function split_lines(text)
    local lines = {}
    local s = 1
    while true do
        local nl = text:find("\n", s, true)
        if not nl then
            local tail = text:sub(s)
            if tail ~= "" then
                lines[#lines + 1] = tail:gsub("\r$", "")
            end
            break
        end
        lines[#lines + 1] = text:sub(s, nl - 1):gsub("\r$", "")
        s = nl + 1
    end
    return lines
end

-- 依序比對 prompt 規則（之後補 pwsh 規則直接擴充這個函式）
local function is_light_shell_prompt(line)
    return line:find("❮zsh❯", 1, true) ~= nil
        or line:find("❮bash❯", 1, true) ~= nil
end

local function compute_offsets(lines)
    local n = #lines
    if n == 0 then
        return 0, 0, "empty", "empty"
    end

    local skip = 0
    local skip_reason = "default"
    local limit = math.min(n, 15)

    -- Tier 1: 原有兩層框線 / transient prompt（bash & zsh）
    for i = 1, limit do
        local line = lines[i]
        local _, pos_e = line:find("╰─", 1, true)
        if pos_e then
            if i + 1 <= n and lines[i + 1]:match("^%s*%s+") then
                skip = i           -- 0-based：zsh 多出的指令回顯行
                skip_reason = "prompt+echo@" .. i
                break
            elseif line:sub(pos_e + 1):match("%S") then
                skip = i - 1       -- 0-based：bash 提示字元指令行（後面有指令）
                skip_reason = "prompt+cmd@" .. i
                break
            end
        elseif line:match("^%s*%s+") then
            skip = i - 1           -- 0-based：zsh transient prompt 收折後只剩  cmd
            skip_reason = "transient@" .. i
            break
        end
    end

    -- Tier 2: light 版單行 prompt（bash / zsh 同行指令）
    if skip_reason == "default" then
        for i = 1, limit do
            local line = lines[i]
            if is_light_shell_prompt(line) and line:match("[%$#%%❯]%s+%S") then
                skip = math.max(0, i - 1)
                skip_reason = "light_prompt@" .. i
                break
            end
        end
    end

    local up = -1
    local up_reason = "default"

    -- Tier 1: 原有 ╭─
    for i = n, 1, -1 do
        if lines[i]:find("╭─", 1, true) then
            up = n - i + 1
            up_reason = "prompt@" .. i
            break
        end
    end

    -- Tier 2: light 版最後一個 bash/zsh prompt 行
    if up < 0 then
        for i = n, 1, -1 do
            if is_light_shell_prompt(lines[i]) then
                up = n - i + 1
                up_reason = "light_prompt@" .. i
                break
            end
        end
    end

    -- Tier 3: 尾端空行 fallback
    if up < 0 then
        local blank = 0
        for i = n, 1, -1 do
            if lines[i]:match("^%s*$") then
                blank = blank + 1
            else
                break
            end
        end
        up = blank + 2
        up_reason = "blank=" .. blank
    end

    local max_move = math.max(0, n - 1)
    skip = math.min(math.max(0, skip), max_move)
    up = math.min(math.max(0, up), max_move)
    return skip, up, skip_reason, up_reason
end

local function run_act(window, pane, label, a)
    local ok, err = pcall(function()
        window:perform_action(a, pane)
    end)
    if not ok and DEBUG_LOG then
        wezterm.log_error("[y-select] ACT_ERR " .. label .. ": " .. tostring(err))
    end
end

M.setup = function()
    wezterm.on("y-select-all", function(window, pane)
        run_act(window, pane, "ActivateCopyMode", act.ActivateCopyMode)
        run_act(window, pane, "ClearSelection", act.ClearSelection)
        run_act(window, pane, "ClearSelectionMode", act.CopyMode("ClearSelectionMode"))
        run_act(window, pane, "MoveToScrollbackTop", act.CopyMode("MoveToScrollbackTop"))
        run_act(window, pane, "SetSelectionMode", act.CopyMode({ SetSelectionMode = "Line" }))
        run_act(window, pane, "MoveToScrollbackBottom", act.CopyMode("MoveToScrollbackBottom"))
    end)

    wezterm.on("y-select-cmd", function(window, pane)
        local dims = pane:get_dimensions()
        local sb = dims.scrollback_rows or 0
        local vp = dims.viewport_rows or 0
        local total_rows = math.max(sb, vp)

        local raw_txt = total_rows > 0 and (pane:get_lines_as_text(total_rows) or "") or ""
        local txt_lines = split_lines(raw_txt)

        local raw_esc = ""
        local esc_ok, esc_res = pcall(function()
            return pane:get_lines_as_escapes(total_rows)
        end)
        if esc_ok and type(esc_res) == "string" then
            raw_esc = esc_res
        end
        local esc_lines = split_lines(strip_ansi(raw_esc))

        local lines, src
        if #esc_lines >= vp and #esc_lines >= #txt_lines then
            lines = esc_lines
            src = "esc"
        else
            lines = txt_lines
            src = "txt"
        end

        local skip, up, skip_reason, up_reason = compute_offsets(lines)
        local cur_x, cur_y = -1, -1
        local cur_ok, cur = pcall(function()
            return pane:get_cursor_position()
        end)
        if cur_ok and cur then
            cur_x, cur_y = cur.x or -1, cur.y or -1
        end

        if DEBUG_LOG then
            wezterm.log_info(string.format(
                "[y-select] src=%s sb=%d vp=%d top=%s cur=(%d,%d) txt_n=%d esc_n=%d esc_nl=%s skip=%d(%s) up=%d(%s) first=%q last=%q",
                src,
                sb,
                vp,
                tostring(dims.physical_top),
                cur_x,
                cur_y,
                #txt_lines,
                #esc_lines,
                tostring(raw_esc:sub(-1) == "\n"),
                skip,
                skip_reason,
                up,
                up_reason,
                lines[1] or "",
                lines[#lines] or ""
            ))
        end

        run_act(window, pane, "ActivateCopyMode", act.ActivateCopyMode)
        run_act(window, pane, "ClearSelection", act.ClearSelection)
        run_act(window, pane, "ClearSelectionMode", act.CopyMode("ClearSelectionMode"))
        run_act(window, pane, "MoveToScrollbackTop", act.CopyMode("MoveToScrollbackTop"))
        for _ = 1, skip do
            run_act(window, pane, "MoveDown", act.CopyMode("MoveDown"))
        end
        run_act(window, pane, "SetSelectionMode", act.CopyMode({ SetSelectionMode = "Line" }))
        run_act(window, pane, "MoveToScrollbackBottom", act.CopyMode("MoveToScrollbackBottom"))
        for _ = 1, up do
            run_act(window, pane, "MoveUp", act.CopyMode("MoveUp"))
        end
    end)
end

return M
