local wezterm = require("wezterm")
local mytool = require("config.mytool")
local base64_decode = mytool.base64_decode
local md5 = mytool.md5

local M = {}

local _CLIP_RX = {}
local CLIP_RX_TTL = 2

local status_serial = 0

local function set_clip_status(pane_id, value)
    status_serial = status_serial + 1
    value.id = status_serial
    _G.PANE_STATUS:set(pane_id, value)
    return status_serial
end

local function clear_clip_status(pane_id, status_id)
    local current = _G.PANE_STATUS:get(pane_id)

    if current and current.source == "CLIP" and current.id == status_id then
        _G.PANE_STATUS:clear(pane_id)
    end
end

local function is_nonnegative_integer(value)
    return type(value) == "number" and value >= 0 and value < math.huge and value == math.floor(value)
end

local function now_seconds()
    return tonumber(wezterm.time.now():format("%s%.3f"))
end

local KEEP_LAST_N = tonumber(os.getenv("WEZTERM_CLIP_KEEP")) or 10
local LOG_ENABLED = (os.getenv("WEZTERM_CLIP_DEBUG") == "1") or false

local is_windows = wezterm.target_triple:find("windows") ~= nil
local sep = is_windows and "\\" or "/"

local function join_path(a, b)
    a = a:gsub("[/\\]+$", "")
    b = b:gsub("^[/\\]+", "")
    return a .. sep .. b
end

local function ensure_dir(dir)
    if is_windows then
        os.execute(string.format('if not exist "%s" mkdir "%s" 2>nul', dir, dir))
    else
        os.execute(string.format('mkdir -p "%s" 2>/dev/null', dir))
    end
end

local function resolve_rx_dir()
    local override = os.getenv("WEZTERM_CLIP_DIR")
    if override and override ~= "" then
        return override
    end

    if is_windows then
        local local_app = os.getenv("LOCALAPPDATA")
        if local_app and local_app ~= "" then
            return join_path(local_app, "wezterm\\clip-rx")
        end
        local temp = os.getenv("TEMP") or os.getenv("TMP") or "C:\\Windows\\Temp"
        return join_path(temp, "wezterm-clip-rx")
    else
        local xdg_state = os.getenv("XDG_STATE_HOME")
        if xdg_state and xdg_state ~= "" then
            return join_path(xdg_state, "wezterm/clip-rx")
        end
        local home = os.getenv("HOME")
        if home and home ~= "" then
            return join_path(home, ".local/state/wezterm/clip-rx")
        end
        local tmp = os.getenv("TMPDIR") or "/tmp"
        return join_path(tmp, "wezterm-clip-rx")
    end
end

local RX_OUT_DIR = resolve_rx_dir()
local LOG_FILE = join_path(RX_OUT_DIR, "clip-debug.log")

local function log(msg)
    if not LOG_ENABLED then
        return
    end
    ensure_dir(RX_OUT_DIR)
    local f = io.open(LOG_FILE, "a")
    if f then
        f:write(tostring(os.date("%Y-%m-%d %H:%M:%S")), "  ", msg, "\n")
        f:close()
    end
end

local function sanitize_name(name)
    local s = tostring(name or "payload.bin")
    s = s:gsub("[/\\]", "_"):gsub("%.%.", "_")
    if s == "" then
        s = "payload.bin"
    end
    return s
end


local is_macos = (wezterm.target_triple or ""):find("apple") ~= nil
local WIN_CSC = "C:\\Windows\\Microsoft.NET\\Framework64\\v4.0.30319\\csc.exe"
local WIN_CLIPFILE_CS = join_path(join_path(wezterm.config_dir, "bin"), "clipfile.cs")
local WIN_CLIPFILE_BIN_DIR = is_windows and join_path(join_path(os.getenv("LOCALAPPDATA") or "", "wezterm"), "bin") or ""
local WIN_CLIPFILE_EXE = is_windows and join_path(WIN_CLIPFILE_BIN_DIR, "clipfile.exe") or ""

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

-- 啟動時非同步檢查：Windows 若還沒有 clipfile.exe 且有 clipfile.cs，背景用 csc.exe 自動編譯一次
local function ensure_win_clipfile_async()
    if not is_windows or WIN_CLIPFILE_EXE == "" then
        return
    end
    if file_exists(WIN_CLIPFILE_EXE) or not file_exists(WIN_CLIPFILE_CS) or not file_exists(WIN_CSC) then
        return
    end
    ensure_dir(WIN_CLIPFILE_BIN_DIR)
    wezterm.background_child_process({
        WIN_CSC,
        "/nologo",
        "/target:winexe",
        "/out:" .. WIN_CLIPFILE_EXE,
        WIN_CLIPFILE_CS,
    })
end

ensure_win_clipfile_async()

local function copy_file_to_clipboard_async(path)
    if not path or path == "" then
        return
    end
    if is_windows then
        if file_exists(WIN_CLIPFILE_EXE) then
            wezterm.background_child_process({ WIN_CLIPFILE_EXE, path })
        else
            -- 尚未編好或被刪掉時：即時在背景觸發編譯，本次先用 powershell.exe 保底
            ensure_win_clipfile_async()
            local escaped = path:gsub("'", "''")
            wezterm.background_child_process({
                "powershell.exe",
                "-NoProfile",
                "-Sta",
                "-Command",
                string.format("Set-Clipboard -LiteralPath '%s'", escaped),
            })
        end
    elseif is_macos then
        local escaped = path:gsub('"', '\"')
        wezterm.background_child_process({
            "osascript",
            "-e",
            string.format('set the clipboard to (POSIX file "%s")', escaped),
        })
    else
        -- Linux: 優先 Wayland (wl-copy)，退回 X11 (xclip)
        local uri = "file://" .. path .. "\r\n"
        wezterm.background_child_process({
            "sh",
            "-c",
            'command -v wl-copy >/dev/null 2>&1 && printf "%s" "$1" | wl-copy -t text/uri-list || (command -v xclip >/dev/null 2>&1 && printf "%s" "$1" | xclip -selection clipboard -t text/uri-list)',
            "_",
            uri,
        })
    end
end

local function prune_old_files(dir, keep_n)
    local ok, entries = pcall(wezterm.read_dir, dir)
    if not ok or type(entries) ~= "table" then
        return
    end

    -- 依 CLIP-<timestamp>-<pid> 分組（同一次傳輸的 __D__.tar.gz 與 __DIR__ 算同一筆）
    local groups = {}
    local ids = {}
    for _, full_path in ipairs(entries) do
        local name = full_path:match("([^/\\]+)$") or full_path
        local clip_id = name:match("^(CLIP%-%d+%-%d+)")
        if clip_id then
            if not groups[clip_id] then
                groups[clip_id] = {}
                table.insert(ids, clip_id)
            end
            table.insert(groups[clip_id], full_path)
        end
    end

    table.sort(ids, function(a, b)
        return a > b
    end)

    if #ids <= keep_n then
        return
    end

    local to_remove = {}
    for i = keep_n + 1, #ids do
        for _, path in ipairs(groups[ids[i]]) do
            table.insert(to_remove, path)
        end
    end

    if #to_remove == 0 then
        return
    end

    if is_windows then
        -- Windows: 用暫存 .cmd 非同步清理舊檔案與舊資料夾（避開 cmd.exe 引號問題，也不卡 UI）
        local bat_path = join_path(dir, "_prune_" .. tostring(os.time()) .. ".cmd")
        local bf = io.open(bat_path, "wb")
        if bf then
            bf:write("@echo off\r\n")
            for _, target in ipairs(to_remove) do
                bf:write(string.format('if exist "%s\\*" (rmdir /s /q "%s" 2>nul) else (del /f /q "%s" 2>nul)\r\n', target, target, target))
            end
            bf:write(string.format('del /f /q "%s" 2>nul\r\n', bat_path))
            bf:close()
            wezterm.background_child_process({ "cmd.exe", "/d", "/c", bat_path })
        end
    else
        local args = { "rm", "-rf" }
        for _, target in ipairs(to_remove) do
            table.insert(args, target)
        end
        wezterm.background_child_process(args)
    end
end

local function discard(id, reason, rx)
    _CLIP_RX[id] = nil

    log(string.format("CLIP DISCARD id=%s reason=%s", id, reason))
    local pane_id = rx.pane_id
    local window = rx.window
    log(string.format("CLIP ERROR STATUS pane_id=%s", pane_id))

    local status_id = set_clip_status(pane_id, {
        source = "CLIP",
        state = "error",
        text = "CLIP ERROR",
        color = "#ffffff",
        background = "#c62828",
    })

    wezterm.time.call_after(3, function()
        clear_clip_status(pane_id, status_id)
    end)

    if window then
        local ok, err = pcall(function()
            window:toast_notification("Clipboard Transfer", "CLIP discarded: " .. reason, nil, 3000)
        end)

        if not ok then
            log("CLIP TOAST ERROR: " .. tostring(err))
        end
    end
end

local function show_duplicate(pane_id)
    local current = _G.PANE_STATUS:get(pane_id)

    -- Do not overwrite an existing status.
    if current then
        return
    end

    local status_id = set_clip_status(pane_id, {
        source = "CLIP",
        state = "duplicate",
        text = "CLIP DUPLICATE",
        color = "#ffffff",
        background = "#c62828",
    })

    wezterm.time.call_after(2, function()
        clear_clip_status(pane_id, status_id)
    end)
end

local timeout_running = false

local function start_watchdog()
    if timeout_running then
        return
    end

    timeout_running = true
    log("CLIP WATCHDOG START")

    local function tick()
        local expired = {}
        local now = now_seconds()

        for id, rx in pairs(_CLIP_RX) do
            if now - rx.last_activity >= CLIP_RX_TTL then
                table.insert(expired, id)
            end
        end

        for _, id in ipairs(expired) do
            local rx = _CLIP_RX[id]
            if rx then
                discard(id, "timeout", rx)
            end
        end

        if next(_CLIP_RX) == nil then
            timeout_running = false
            log("CLIP CLEANUP VERIFIED entries=0")
            log("CLIP WATCHDOG STOP")
            return
        end

        wezterm.time.call_after(1, tick)
    end

    wezterm.time.call_after(1, tick)
end

function M.receive(value, window, pane)
    -- SetUserVar value: outer Base64
    local record = value

    if not record then
        log("CLIP invalid outer base64")
        return
    end
    -- BEGIN
    if record:sub(1, 6) == "BEGIN:" then
        local meta_json = base64_decode(record:sub(7))

        if not meta_json then
            log("CLIP BEGIN invalid base64")
            return
        end

        local ok, meta = pcall(wezterm.json_parse, meta_json)

        if not ok or type(meta) ~= "table" then
            log("CLIP BEGIN invalid json")
            return
        end

        local id = meta.id

        if type(id) ~= "string" or id == "" then
            log("CLIP BEGIN missing id")
            return
        end

        if _CLIP_RX[id] then
            log(string.format("CLIP BEGIN duplicate id=%s", id))
            show_duplicate(tostring(pane:pane_id()))
            return
        end

        if
            not is_nonnegative_integer(meta.total)
            or not is_nonnegative_integer(meta.size)
            or type(meta.md5) ~= "string"
            or #meta.md5 ~= 32
            or not meta.md5:match("^%x+$")
            or (meta.meta ~= nil and type(meta.meta) ~= "table")
        then
            log(string.format("CLIP BEGIN invalid metadata id=%s", id))
            return
        end

        -- Empty transfers have no chunks; non-empty transfers must have chunks.
        if (meta.total == 0) ~= (meta.size == 0) then
            log(string.format("CLIP BEGIN inconsistent size/total id=%s", id))
            return
        end

        local pane_id = tostring(pane:pane_id())

        _CLIP_RX[id] = {
            type = meta.type,
            meta = meta.meta or {},

            total = meta.total,
            size = meta.size,
            md5 = meta.md5,

            chunks = {},
            cur_seq = 0,
            received_b64_bytes = 0,
            base64_size = math.floor((meta.size + 2) / 3) * 4,
            last_activity = now_seconds(),

            window = window,
            pane_id = pane_id,
        }

        start_watchdog()

        set_clip_status(pane_id, {
            source = "CLIP",
            state = "transferring",
            text = "CLIP 0%",
            color = "#ffffff",
            background = "#1e8e5a",
        })

        log(
            string.format(
                "CLIP BEGIN id=%s total=%s size=%s type=%s",
                id,
                tostring(meta.total),
                tostring(meta.size),
                tostring(meta.type)
            )
        )

        return
    end

    -- DATA
    if record:sub(1, 5) == "DATA:" then
        local id, seq, chunk_b64 = record:match("^DATA:([^:]+):(%d+):(.+)$")

        if not id then
            log("CLIP DATA malformed")
            return
        end

        local rx = _CLIP_RX[id]

        if not rx then
            log(string.format("CLIP DATA unknown id=%s seq=%s", id, seq))
            return
        end

        seq = tonumber(seq)

        if seq ~= rx.cur_seq + 1 then
            discard(id, string.format("unexpected seq=%d expected=%d", seq, rx.cur_seq + 1), rx)
            return
        end

        if seq < 1 or seq > rx.total then
            discard(id, string.format("seq out of range=%d total=%d", seq, rx.total), rx)
            return
        end

        rx.chunks[seq] = chunk_b64
        rx.cur_seq = seq

        rx.received_b64_bytes = rx.received_b64_bytes + #chunk_b64

        if rx.received_b64_bytes > rx.base64_size then
            discard(id, "base64 size exceeded", rx)
            return
        end

        local now_ts = now_seconds()
        rx.last_activity = now_ts

        local pane_id = rx.pane_id
        if _G.PANE_STATUS and pane_id and (not rx.last_status_ts or (now_ts - rx.last_status_ts) >= 1 or seq == rx.total) then
            rx.last_status_ts = now_ts
            local pct = math.floor((seq / rx.total) * 100)
            pcall(function()
                _G.PANE_STATUS:set(tostring(pane_id), {
                    source = "AUTO",
                    state = "transferring",
                    text = string.format("CLIP %d/%d (%d%%)", seq, rx.total, pct),
                    color = "#ffffff",
                    background = "#1e8e5a",
                })
            end)
        end
        local percent = math.floor((seq / rx.total) * 100)

        set_clip_status(pane_id, {
            source = "CLIP",
            state = "transferring",
            text = string.format("CLIP %d/%d %d%%", seq, rx.total, percent),
            color = "#ffffff",
            background = "#1e8e5a",
        })

        log(
            string.format(
                "CLIP DATA id=%s seq=%d b64_bytes=%d received=%d/%d",
                id,
                seq,
                #chunk_b64,
                rx.received_b64_bytes,
                rx.base64_size
            )
        )
        return
    end

    -- END
    if record:sub(1, 4) == "END:" then
        local id = record:sub(5)
        local rx = _CLIP_RX[id]

        if not rx then
            log(string.format("CLIP END unknown id=%s", id))
            return
        end

        if rx.cur_seq ~= rx.total then
            discard(id, string.format("incomplete seq=%d total=%d", rx.cur_seq, rx.total), rx)
            return
        end

        if rx.received_b64_bytes ~= rx.base64_size then
            discard(
                id,
                string.format("base64 size mismatch received=%d expected=%d", rx.received_b64_bytes, rx.base64_size),
                rx
            )
            return
        end

        if is_windows and (rx.type == "file" or rx.type == "dir") and (rx.size or 0) >= 1048576 then
            local t0 = os.clock()
            local b64_path = join_path(RX_OUT_DIR, id .. ".b64.part")
            local bf, berr = io.open(b64_path, "wb")
            if not bf then
                ensure_dir(RX_OUT_DIR)
                bf, berr = io.open(b64_path, "wb")
            end
            if not bf then
                discard(id, "b64 temp open failed: " .. tostring(berr), rx)
                return
            end
            pcall(function() bf:setvbuf("full", 1048576) end)
            for i = 1, rx.total do
                local chunk = rx.chunks[i]
                if chunk and chunk ~= "" then
                    local ok_w, werr = bf:write(chunk)
                    if not ok_w then
                        pcall(function() bf:close() end)
                        pcall(os.remove, b64_path)
                        discard(id, "b64 temp write failed: " .. tostring(werr), rx)
                        return
                    end
                end
            end
            bf:close()
            local t1 = os.clock()
            rx.chunks = nil

            local fname = sanitize_name(rx.meta and rx.meta.name)
            if rx.type == "dir" and not fname:match("%.tar%.gz$") then
                fname = fname .. ".tar.gz"
            end

            local out_path, extract_dir, paste_target, file_dir, final_path
            if rx.type == "dir" then
                out_path = join_path(RX_OUT_DIR, id .. "__D__" .. fname)
                extract_dir = join_path(RX_OUT_DIR, id .. "__DIR__")
                local base_name = fname:gsub("%.tar%.gz$", "")
                paste_target = join_path(extract_dir, base_name)
            else
                out_path = join_path(RX_OUT_DIR, id .. "__F__" .. fname)
                file_dir = join_path(RX_OUT_DIR, id .. "__F__")
                final_path = join_path(file_dir, fname)
            end

            local use_clipfile = file_exists(WIN_CLIPFILE_EXE)
            if not use_clipfile then
                ensure_win_clipfile_async()
            end

            local function ps_esc(s)
                return tostring(s or ""):gsub("'", "''")
            end

            local ps1_path = join_path(RX_OUT_DIR, id .. "__bg.ps1")
            local done_path = join_path(RX_OUT_DIR, id .. "__bg.done")
            local done_tmp = done_path .. ".tmp"
            local pf, perr = io.open(ps1_path, "wb")
            if not pf then
                pcall(os.remove, b64_path)
                discard(id, "ps1 open failed: " .. tostring(perr), rx)
                return
            end

            local ps_lines = {
                "$ErrorActionPreference = 'Stop'",
                "$b64Path = '" .. ps_esc(b64_path) .. "'",
                "$outPath = '" .. ps_esc(out_path) .. "'",
                "$ps1Path = '" .. ps_esc(ps1_path) .. "'",
                "$donePath = '" .. ps_esc(done_path) .. "'",
                "$doneTmp = '" .. ps_esc(done_tmp) .. "'",
                "$expectedSize = " .. tostring(rx.size),
                "$expectedMd5 = '" .. ps_esc(tostring(rx.md5):lower()) .. "'",
                "try {",
                "    $inFs = [IO.File]::OpenRead($b64Path)",
                "    $outFs = [IO.File]::Create($outPath)",
                "    $tf = New-Object System.Security.Cryptography.FromBase64Transform([System.Security.Cryptography.FromBase64TransformMode]::IgnoreWhiteSpaces)",
                "    $cs = New-Object System.Security.Cryptography.CryptoStream($inFs, $tf, [System.Security.Cryptography.CryptoStreamMode]::Read)",
                "    try { $cs.CopyTo($outFs) } finally { $cs.Dispose(); $tf.Dispose(); $inFs.Dispose(); $outFs.Dispose() }",
                "    if ((Get-Item -LiteralPath $outPath).Length -ne $expectedSize) { throw 'size mismatch' }",
                "    $h = (Get-FileHash -Algorithm MD5 -LiteralPath $outPath).Hash.ToLowerInvariant()",
                "    if ($h -ne $expectedMd5) { Remove-Item -LiteralPath $outPath -Force -ErrorAction SilentlyContinue; throw 'md5 mismatch' }",
            }

            if rx.type == "dir" then
                table.insert(ps_lines, "    $extractDir = '" .. ps_esc(extract_dir) .. "'")
                table.insert(ps_lines, "    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null")
                table.insert(ps_lines, "    & tar.exe -xzf $outPath -C $extractDir")
                table.insert(ps_lines, "    if ($LASTEXITCODE -ne 0) { throw 'tar extract failed' }")
                table.insert(ps_lines, "    $clipTarget = '" .. ps_esc(paste_target) .. "'")
            else
                table.insert(ps_lines, "    $fileDir = '" .. ps_esc(file_dir) .. "'")
                table.insert(ps_lines, "    $finalPath = '" .. ps_esc(final_path) .. "'")
                table.insert(ps_lines, "    New-Item -ItemType Directory -Force -Path $fileDir | Out-Null")
                table.insert(ps_lines, "    Move-Item -LiteralPath $outPath -Destination $finalPath -Force")
                table.insert(ps_lines, "    $clipTarget = $finalPath")
            end

            if use_clipfile then
                table.insert(ps_lines, "    & '" .. ps_esc(WIN_CLIPFILE_EXE) .. "' $clipTarget")
            else
                table.insert(ps_lines, "    Set-Clipboard -LiteralPath $clipTarget")
            end

            table.insert(ps_lines, "    [IO.File]::WriteAllText($doneTmp, 'OK')")
            table.insert(ps_lines, "    Move-Item -LiteralPath $doneTmp -Destination $donePath -Force")
            table.insert(ps_lines, "} catch {")
            table.insert(ps_lines, "    try { [IO.File]::WriteAllText($doneTmp, 'ERR:' + $_.Exception.Message); Move-Item -LiteralPath $doneTmp -Destination $donePath -Force } catch {}")
            table.insert(ps_lines, "} finally {")
            table.insert(ps_lines, "    Remove-Item -LiteralPath $b64Path -Force -ErrorAction SilentlyContinue")
            table.insert(ps_lines, "    Remove-Item -LiteralPath $ps1Path -Force -ErrorAction SilentlyContinue")
            table.insert(ps_lines, "}")

            pf:write(table.concat(ps_lines, "\r\n") .. "\r\n")
            pf:close()

            wezterm.background_child_process({
                "powershell.exe",
                "-NoProfile",
                "-WindowStyle",
                "Hidden",
                "-ExecutionPolicy",
                "Bypass",
                "-Sta",
                "-File",
                ps1_path,
            })

            local t2 = os.clock()
            prune_old_files(RX_OUT_DIR, KEEP_LAST_N)
            local t3 = os.clock()
            wezterm.log_info(string.format("CLIP END TIMING id=%s write_b64=%.0fms ps1_spawn=%.0fms prune=%.0fms total=%.0fms", id, (t1-t0)*1000, (t2-t1)*1000, (t3-t2)*1000, (t3-t0)*1000))

            local pane_id = rx.pane_id
            local rx_size = rx.size
            local rx_md5 = tostring(rx.md5)
            local ext_status_id = set_clip_status(pane_id, {
                source = "CLIP",
                state = "extracting",
                text = "CLIP EXT...",
                color = "#ffffff",
                background = "#d97706",
            })

            _CLIP_RX[id] = nil

            local attempts = 0
            local function poll_bg_done()
                attempts = attempts + 1
                local df = io.open(done_path, "rb")
                if df then
                    local res = df:read("*a") or ""
                    df:close()
                    pcall(os.remove, done_path)
                    if res:sub(1, 2) == "OK" then
                        local ok_id = set_clip_status(pane_id, {
                            source = "CLIP",
                            state = "complete",
                            text = "CLIP OK",
                            color = "#ffffff",
                            background = "#1e8e5a",
                        })
                        log(string.format("CLIP COMPLETE (bg) id=%s size=%d md5=%s", id, rx_size, rx_md5))
                        wezterm.time.call_after(1.5, function()
                            clear_clip_status(pane_id, ok_id)
                        end)
                    else
                        local err_id = set_clip_status(pane_id, {
                            source = "CLIP",
                            state = "error",
                            text = "CLIP ERROR",
                            color = "#ffffff",
                            background = "#d93025",
                        })
                        log(string.format("CLIP BG ERROR id=%s detail=%s", id, res))
                        wezterm.time.call_after(3, function()
                            clear_clip_status(pane_id, err_id)
                        end)
                    end
                    return
                end
                if attempts < 240 then
                    wezterm.time.call_after(0.25, poll_bg_done)
                else
                    log(string.format("CLIP BG TIMEOUT id=%s", id))
                    clear_clip_status(pane_id, ext_status_id)
                end
            end

            wezterm.time.call_after(0.25, poll_bg_done)
            return
        end

        local encoded = table.concat(rx.chunks)
        local data = ""

        if encoded ~= "" then
            data = base64_decode(encoded)

            if not data then
                discard(id, "invalid base64 payload", rx)
                return
            end
        end

        if #data ~= rx.size then
            discard(id, string.format("size mismatch received=%d expected=%d", #data, rx.size), rx)
            return
        end

        local actual_md5 = md5(data)

        if actual_md5 ~= rx.md5 then
            discard(id, string.format("md5 mismatch actual=%s expected=%s", actual_md5, rx.md5), rx)
            return
        end

        if rx.type == "file" or rx.type == "dir" then
            local fname = sanitize_name(rx.meta and rx.meta.name)
            if rx.type == "dir" and not fname:match("%.tar%.gz$") then
                fname = fname .. ".tar.gz"
            end
            local out_path
            if rx.type == "dir" then
                out_path = join_path(RX_OUT_DIR, id .. "__D__" .. fname)
            else
                out_path = join_path(RX_OUT_DIR, id .. "__F__" .. fname)
            end
            local out_f, open_err = io.open(out_path, "wb")
            if not out_f then
                ensure_dir((rx.type == "dir") and RX_OUT_DIR or join_path(RX_OUT_DIR, id .. "__F__"))
                out_f, open_err = io.open(out_path, "wb")
            end
            if not out_f then
                discard(id, "file write failed: " .. tostring(open_err), rx)
                return
            end
            out_f:write(data)
            out_f:close()
            prune_old_files(RX_OUT_DIR, KEEP_LAST_N)

            local ok, err = pcall(function()
                if rx.type == "dir" then
                local extract_dir = join_path(RX_OUT_DIR, id .. "__DIR__")
                local base_name = fname:gsub("%.tar%.gz$", "")
                local paste_target = join_path(extract_dir, base_name)
                if is_windows then
                    local clip_cmd
                    if file_exists(WIN_CLIPFILE_EXE) then
                        clip_cmd = string.format('"%s" "%s"', WIN_CLIPFILE_EXE, paste_target)
                    else
                        local esc = paste_target:gsub("'", "''")
                        clip_cmd = string.format('powershell.exe -NoProfile -Sta -Command "Set-Clipboard -LiteralPath '%s'"', esc)
                    end
                    local bat_path = join_path(RX_OUT_DIR, id .. "__D__.cmd")
                    local bf = io.open(bat_path, "wb")
                    if bf then
                        bf:write(string.format(
                            '@echo off\r\nmkdir "%s" 2>nul\r\ntar -xzf "%s" -C "%s"\r\nif errorlevel 1 exit /b 1\r\n%s\r\ndel /q "%s" 2>nul\r\n',
                            extract_dir, out_path, extract_dir, clip_cmd, bat_path
                        ))
                        bf:close()
                        wezterm.background_child_process({ "cmd.exe", "/d", "/c", bat_path })
                    end
                elseif is_macos then
                    wezterm.background_child_process({
                        "sh",
                        "-c",
                        'mkdir -p "$1" && tar -xzf "$2" -C "$1" && osascript -e "set the clipboard to (POSIX file \"$3\")"',
                        "_",
                        extract_dir,
                        out_path,
                        paste_target,
                    })
                else
                    local uri = "file://" .. paste_target .. "\r\n"
                    wezterm.background_child_process({
                        "sh",
                        "-c",
                        'mkdir -p "$1" && tar -xzf "$2" -C "$1" && (command -v wl-copy >/dev/null 2>&1 && printf "%s" "$3" | wl-copy -t text/uri-list || (command -v xclip >/dev/null 2>&1 && printf "%s" "$3" | xclip -selection clipboard -t text/uri-list))',
                        "_",
                        extract_dir,
                        out_path,
                        uri,
                    })
                end
            else
                local file_dir = join_path(RX_OUT_DIR, id .. "__F__")
                local final_path = join_path(file_dir, fname)
                if is_windows then
                    local clip_cmd
                    if file_exists(WIN_CLIPFILE_EXE) then
                        clip_cmd = string.format('"%s" "%s"', WIN_CLIPFILE_EXE, final_path)
                    else
                        ensure_win_clipfile_async()
                        local esc = final_path:gsub("'", "''")
                        clip_cmd = string.format('powershell.exe -NoProfile -Sta -Command "Set-Clipboard -LiteralPath '%s'"', esc)
                    end
                    local bat_path = join_path(RX_OUT_DIR, id .. "__F__.cmd")
                    local bf = io.open(bat_path, "wb")
                    if bf then
                        bf:write(string.format(
                            '@echo off\r\nmkdir "%s" 2>nul\r\nmove /y "%s" "%s" >nul\r\nif errorlevel 1 exit /b 1\r\n%s\r\ndel /q "%s" 2>nul\r\n',
                            file_dir, out_path, final_path, clip_cmd, bat_path
                        ))
                        bf:close()
                        wezterm.background_child_process({ "cmd.exe", "/d", "/c", bat_path })
                    end
                elseif is_macos then
                    wezterm.background_child_process({
                        "sh",
                        "-c",
                        'mkdir -p "$1" && mv -f "$2" "$3" && osascript -e "set the clipboard to (POSIX file \"$3\")"',
                        "_",
                        file_dir,
                        out_path,
                        final_path,
                    })
                else
                    local uri = "file://" .. final_path .. "\r\n"
                    wezterm.background_child_process({
                        "sh",
                        "-c",
                        'mkdir -p "$1" && mv -f "$2" "$3" && (command -v wl-copy >/dev/null 2>&1 && printf "%s" "$4" | wl-copy -t text/uri-list || (command -v xclip >/dev/null 2>&1 && printf "%s" "$4" | xclip -selection clipboard -t text/uri-list))',
                        "_",
                        file_dir,
                        out_path,
                        final_path,
                        uri,
                    })
                end
            end
            end)
            if not ok then
                discard(id, "clipboard write failed: " .. tostring(err), rx)
                return
            end
            log(string.format("CLIP SAVED id=%s path=%s", id, out_path))
        else
            local ok, err = pcall(function()
                rx.window:copy_to_clipboard(data)
            end)
            if not ok then
                discard(id, "clipboard write failed: " .. tostring(err), rx)
                return
            end
        end

        local pane_id = rx.pane_id

        local status_id = set_clip_status(pane_id, {
            source = "CLIP",
            state = "complete",
            text = "CLIP OK",
            color = "#ffffff",
            background = "#1e8e5a",
        })

        log(string.format("CLIP COMPLETE id=%s size=%d md5=%s", id, #data, actual_md5))
        _CLIP_RX[id] = nil

        wezterm.time.call_after(1, function()
            clear_clip_status(pane_id, status_id)
        end)

        return
    end

    log("CLIP unknown record")
end

M._test_md5 = md5
-- 彈出 clip-rx 歷史選單，選中後重新複製到系統檔案剪貼簿
wezterm.on("clip-rx-pick", function(window, pane)
    local ok, entries = pcall(wezterm.read_dir, RX_OUT_DIR)
    if not ok or type(entries) ~= "table" then
        window:toast_notification("WezTerm Clip", "找不到 clip-rx 目錄", nil, 2000)
        return
    end

    local items = {}
    for _, full_path in ipairs(entries) do
        local name = full_path:match("([^/\\]+)$") or full_path
        local clip_id, kind = name:match("^(CLIP%-%d+%-%d+)__(DIR)__$")
        if not clip_id then
            clip_id, kind = name:match("^(CLIP%-%d+%-%d+)__(F)__$")
        end
        if clip_id then
            local sub_ok, sub_entries = pcall(wezterm.read_dir, full_path)
            if sub_ok and type(sub_entries) == "table" and sub_entries[1] then
                local target_path = sub_entries[1]
                local target_name = target_path:match("([^/\\]+)$") or target_path
                local tag = (kind == "DIR") and "[D]" or "[F]"
                table.insert(items, {
                    sort_key = clip_id,
                    id = target_path,
                    label = string.format("%s %s  (%s)", tag, target_name, clip_id),
                })
            end
        end
    end

    table.sort(items, function(a, b)
        return a.sort_key > b.sort_key
    end)

    if #items == 0 then
        window:toast_notification("WezTerm Clip", "目前沒有可還原的 clip 歷史", nil, 2000)
        return
    end

    local choices = {}
    for _, it in ipairs(items) do
        table.insert(choices, { id = it.id, label = it.label })
    end

    window:perform_action(
        wezterm.action.InputSelector({
            title = "選擇要重新複製的 clip-rx 歷史（支援模糊搜尋）",
            choices = choices,
            fuzzy = true,
            action = wezterm.action_callback(function(win, _, id, label)
                if not id then
                    return
                end
                copy_file_to_clipboard_async(id)
                win:toast_notification("WezTerm Clip", "已重新複製: " .. label, nil, 2000)
            end),
        }),
        pane
    )
end)

return M
