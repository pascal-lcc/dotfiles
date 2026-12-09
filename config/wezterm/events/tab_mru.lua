local wezterm = require("wezterm")
local mux = wezterm.mux

local M = {}

local ACTIVE_DELAY = 1

-- 使用 WezTerm GLOBAL 保存各個 mux window 的狀態。
-- 不同 OS window 各自使用 window_id 作為 key。
-- 每個 Lua runtime 各自維護 MRU 狀態。
local states = {}

local function get_state(window_id)
    local key = tostring(window_id)

    if not states[key] then
        states[key] = {
            history = {},
            current_id = nil,
            pending_id = nil,
            generation = 0,
        }
    end

    return states[key]
end

-- 將指定 ID 移到歷史紀錄最後面（最近使用）。
local function touch(history, tab_id)
    for i = #history, 1, -1 do
        if history[i] == tab_id then
            table.remove(history, i)
        end
    end

    table.insert(history, tab_id)
end

-- 依照目前存在的 Tab 清理歷史。
local function cleanup(state, valid_ids)
    local history = {}
    local seen = {}

    for _, tab_id in ipairs(state.history) do
        if valid_ids[tab_id] and not seen[tab_id] then
            table.insert(history, tab_id)
            seen[tab_id] = true
        end
    end

    state.history = history
end

-- 從 format-tab-title 傳入目前 Tab 資訊。
function M.observe(tab, tabs)
    if not tab.window_id or not tab.tab_id then
        return
    end

    local window_id = tab.window_id
    local tab_id = tab.tab_id
    local state = get_state(window_id)

    -- 從 format-tab-title 傳入的 tabs 清單取得有效 ID。
    local valid_ids = {}

    for _, item in ipairs(tabs) do
        valid_ids[item.tab_id] = true
    end

    cleanup(state, valid_ids)

    -- 只追蹤 active Tab。
    if not tab.is_active then
        return
    end
    -- 同一個 active Tab 不重複啟動計時。
    if state.current_id == tab_id then
        return
    end

    state.current_id = tab_id
    state.pending_id = tab_id
    state.generation = state.generation + 1

    local generation = state.generation

    -- 持續 active 一秒後，再確認一次。
    wezterm.time.call_after(ACTIVE_DELAY, function()
        local current_state = states[tostring(window_id)]

        if not current_state or current_state.generation ~= generation or current_state.pending_id ~= tab_id then
            return
        end

        local mux_window = mux.get_window(window_id)

        if not mux_window then
            return
        end

        local active_tab = mux_window:active_tab()

        -- 一秒後必須仍然是同一個 active Tab。
        if not active_tab or active_tab:tab_id() ~= tab_id then
            current_state.pending_id = nil
            return
        end

        touch(current_state.history, tab_id)
        current_state.pending_id = nil
    end)
end

-- 切換到最近一次有效使用的其他 Tab。
function M.switch(window)
    local mux_window = window:mux_window()
    local current_tab = mux_window:active_tab()

    if not current_tab then
        return
    end

    local current_id = current_tab:tab_id()
    local window_id = mux_window:window_id()
    local state = get_state(window_id)

    -- 取得目前視窗所有有效 Tab。
    local tabs_by_id = {}

    for _, tab in ipairs(mux_window:tabs()) do
        tabs_by_id[tab:tab_id()] = tab
    end

    local valid_ids = {}

    for tab_id in pairs(tabs_by_id) do
        valid_ids[tab_id] = true
    end

    cleanup(state, valid_ids)
    -- 將尚未有紀錄的 Tab 補進歷史。
    local recorded = {}

    for _, tab_id in ipairs(state.history) do
        recorded[tab_id] = true
    end

    for _, tab in ipairs(mux_window:tabs()) do
        local tab_id = tab:tab_id()

        if not recorded[tab_id] then
            table.insert(state.history, tab_id)
            recorded[tab_id] = true
        end
    end

    -- 確保目前 Tab 排在最近使用的位置。
    touch(state.history, current_id)

    -- 從最近使用的紀錄往回找，排除目前 Tab。
    local target_id = nil

    for i = #state.history, 1, -1 do
        local tab_id = state.history[i]

        if tab_id ~= current_id and tabs_by_id[tab_id] then
            target_id = tab_id
            break
        end
    end

    if not target_id then
        window:toast_notification("WezTerm", "找不到有效的前一個分頁", 1000)
        return
    end

    -- 這是使用者明確要求的切換，因此立即更新 MRU。
    -- 先放目前 Tab，再放目標 Tab，確保下一次可以切回。
    touch(state.history, current_id)
    touch(state.history, target_id)

    -- 取消舊的延遲計時，避免舊 callback 覆蓋新狀態。
    state.generation = state.generation + 1
    state.pending_id = nil
    state.current_id = target_id

    tabs_by_id[target_id]:activate()
end

return M
