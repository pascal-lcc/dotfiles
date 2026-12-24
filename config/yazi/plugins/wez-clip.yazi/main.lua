--- @since 25.2.7

local get_selection = ya.sync(function()
    local selected = {}
    for _, u in pairs(cx.active.selected) do
        table.insert(selected, tostring(u))
    end
    if #selected > 0 then
        return selected, false
    end
    local h = cx.active.current.hovered
    if h then
        return { tostring(h.url) }, (h.cha and h.cha.is_dir) or false
    end
    return {}, false
end)

local function file_exists(path)
    if not path or path == "" then
        return false
    end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

local function find_sender_unix()
    local home = os.getenv("HOME") or ""
    local candidates = {
        home ~= "" and (home .. "/.local/bin/wez-clip-send") or "",
        home ~= "" and (home .. "/.config/wezterm/bin/wez-clip-send.sh") or "",
        "/tmp/wez-clip-send.sh",
    }
    for _, p in ipairs(candidates) do
        if file_exists(p) then
            return p
        end
    end
    return "wez-clip-send"
end

local function find_sender_win()
    local local_app = os.getenv("LOCALAPPDATA") or ""
    if local_app ~= "" then
        local cmd = local_app .. "\\wezterm\\bin\\wez-clip-send.cmd"
        if file_exists(cmd) then
            return cmd
        end
    end
    return "wez-clip-send"
end

local function notify(title, content, level, timeout)
    ya.notify({
        title = title,
        content = content,
        level = level or "info",
        timeout = timeout or 2.5,
    })
end

return {
    entry = function(_, job)
        local mode = (job and job.args and job.args[1]) or "file"
        local paths, is_single_dir = get_selection()
        if #paths == 0 then
            notify("wez-clip", "沒有選取或游標項目", "warn", 2)
            return
        end

        if mode == "text" then
            if #paths ~= 1 or is_single_dir then
                notify("wez-clip", "text 模式僅支援單一檔案", "warn", 2.5)
                return
            end
        end

        local is_win = ya.target_family() == "windows"
        local cmd
        if is_win then
            local exe = find_sender_win()
            cmd = Command(exe)
            if mode == "file" and #paths == 1 and not is_single_dir then
                cmd = cmd:arg("-f")
            end
            cmd = cmd:arg("--")
            for _, p in ipairs(paths) do
                cmd = cmd:arg(p)
            end
            local status, err = cmd:stdout(Command.PIPED):stderr(Command.PIPED):output()
            if not status or not status.status.success then
                local detail = (status and status.stderr ~= "" and status.stderr) or tostring(err or "failed")
                notify("wez-clip", "傳送失敗: " .. detail, "error", 4)
                return
            end
        else
            local bin = find_sender_unix()
            cmd = Command("env")
                :arg("CLIP_TTY=/dev/tty")
                :arg(bin)
            if mode == "file" and #paths == 1 and not is_single_dir then
                cmd = cmd:arg("-f")
            end
            cmd = cmd:arg("--")
            for _, p in ipairs(paths) do
                cmd = cmd:arg(p)
            end
            local output, err = cmd:stdout(Command.NULL):stderr(Command.PIPED):output()
            if not output or not output.status.success then
                local detail = (output and output.stderr ~= "" and output.stderr) or tostring(err or "找不到 wez-clip-send（遠端請先按 Ctrl+q -> y -> i 注入）")
                notify("wez-clip", "傳送失敗: " .. detail, "error", 4)
                return
            end
        end

        local tag = (mode == "text") and "[T]" or ((#paths >= 2) and "[M]" or (is_single_dir and "[D]" or "[F]"))
        notify("wez-clip " .. tag, string.format("已送出 %d 個項目", #paths), "info", 2)
    end,
}
