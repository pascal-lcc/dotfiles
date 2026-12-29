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

local _keep_env = tonumber(os.getenv("WEZTERM_CLIP_KEEP"))
local KEEP_LAST_N = (_keep_env and _keep_env >= 1) and math.floor(_keep_env) or 20
local LOG_ENABLED = (os.getenv("WEZTERM_CLIP_DEBUG") == "1") or false

local is_windows = (wezterm.target_triple or ""):find("windows") ~= nil
local is_macos = (wezterm.target_triple or ""):find("apple") ~= nil
local sep = is_windows and "\\" or "/"

local function join_path(a, b)
    a = tostring(a or ""):gsub("[/\\]+$", "")
    b = tostring(b or ""):gsub("^[/\\]+", "")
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
local TMP_DIR = join_path(RX_OUT_DIR, "_tmp")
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
    s = s:gsub("[/\\]", "_")
    if is_windows then
        s = s:gsub('[:*?"<>|]', "_")
    end
    if s == "" or s == "." or s == ".." then
        s = "payload.bin"
    end
    return s
end

local function sanitize_item_name(name)
    if type(name) ~= "string" then
        return nil
    end
    if name == "" or name == "." or name == ".." then
        return nil
    end
    if name:find("[/\\]") then
        return nil
    end
    return name
end

local function sanitize_items(raw_items)
    local out = {}
    if type(raw_items) ~= "table" then
        return out
    end
    for _, v in ipairs(raw_items) do
        local clean = sanitize_item_name(v)
        if clean then
            table.insert(out, clean)
        end
    end
    return out
end

local function ps_esc(s)
    return (tostring(s or ""):gsub("'", "''"))
end

local function cmd_esc(s)
    return (tostring(s or ""):gsub("%%", "%%%%"))
end

local function trim_utf8_tail(s)
    local n = #s
    local i = n
    while i > 0 do
        local b = s:byte(i)
        if b >= 0x80 and b <= 0xBF then
            i = i - 1
        else
            break
        end
    end
    if i > 0 then
        local b = s:byte(i)
        local expected = 1
        if b >= 0xF0 then
            expected = 4
        elseif b >= 0xE0 then
            expected = 3
        elseif b >= 0xC0 then
            expected = 2
        end
        if expected > 1 and (n - i + 1) < expected then
            return s:sub(1, i - 1)
        end
    end
    return s
end

local function utf8_truncate(s, max_chars)
    s = tostring(s or "")
    if max_chars <= 0 or s == "" then
        return ""
    end
    local ok, pos = pcall(utf8.offset, s, max_chars + 1)
    if ok and pos then
        return s:sub(1, pos - 1) .. "..."
    elseif not ok then
        if #s > max_chars then
            return trim_utf8_tail(s:sub(1, max_chars)) .. "..."
        end
    end
    return s
end

local function utf8_truncate_left(s, max_chars)
    s = tostring(s or "")
    if max_chars <= 0 or s == "" then
        return ""
    end
    local ok, len = pcall(utf8.len, s)
    if not ok or not len then
        if #s > max_chars then
            return "..." .. s:sub(#s - max_chars + 1)
        end
        return s
    end
    if len <= max_chars then
        return s
    end
    local ok_o, start_pos = pcall(utf8.offset, s, len - max_chars + 1)
    if ok_o and start_pos then
        return "..." .. s:sub(start_pos)
    end
    return s
end

local function display_width(s)
    local ok, n = pcall(utf8.len, s)
    if not ok or not n then
        return #s
    end
    local w = 0
    for _, code in utf8.codes(s) do
        if code >= 0x1100 then
            w = w + 2
        else
            w = w + 1
        end
    end
    return w
end

local function pad_display(s, target_w)
    s = tostring(s or "")
    local w = display_width(s)
    if w < target_w then
        return s .. string.rep(" ", target_w - w)
    end
    return s
end

local function make_preview(data, max_chars)
    if type(data) ~= "string" or data == "" then
        return ""
    end
    local head = trim_utf8_tail(data:sub(1, 512))
    head = head:gsub("[\r\n\t]+", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return utf8_truncate(head, max_chars or 48)
end

local function count_lines(data)
    if type(data) ~= "string" or data == "" then
        return 0
    end
    local _, n = data:gsub("\n", "\n")
    if data:byte(-1) ~= 10 then
        n = n + 1
    end
    return n
end

local function format_bytes(n)
    n = tonumber(n) or 0
    if n < 1024 then
        return string.format("%dB", n)
    elseif n < 10240 then
        return string.format("%.1fKB", n / 1024)
    elseif n < 1048576 then
        return string.format("%.0fKB", n / 1024)
    else
        return string.format("%.1fMB", n / 1048576)
    end
end

local function json_escape_str(s)
    s = tostring(s or "")
    local map = {
        ["\\"] = "\\\\",
        ['"'] = '\\"',
        ["\b"] = "\\b",
        ["\f"] = "\\f",
        ["\n"] = "\\n",
        ["\r"] = "\\r",
        ["\t"] = "\\t",
    }
    return (s:gsub('[%z\1-\31\\"]', function(c)
        return map[c] or string.format("\\u%04x", string.byte(c))
    end))
end

local function json_encode(v)
    local t = type(v)
    if v == nil then
        return "null"
    elseif t == "boolean" then
        return v and "true" or "false"
    elseif t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then
            return "0"
        end
        if v == math.floor(v) then
            return string.format("%d", v)
        end
        return tostring(v)
    elseif t == "string" then
        return '"' .. json_escape_str(v) .. '"'
    elseif t == "table" then
        local is_arr = true
        local max_i = 0
        local count = 0
        for k, _ in pairs(v) do
            count = count + 1
            if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
                is_arr = false
                break
            end
            if k > max_i then
                max_i = k
            end
        end
        if is_arr and max_i == count then
            local out = {}
            for i = 1, max_i do
                out[i] = json_encode(v[i])
            end
            return "[" .. table.concat(out, ",") .. "]"
        else
            local out = {}
            for k, val in pairs(v) do
                table.insert(out, '"' .. json_escape_str(k) .. '":' .. json_encode(val))
            end
            return "{" .. table.concat(out, ",") .. "}"
        end
    end
    return "null"
end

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

local function dir_or_file_exists(path)
    if file_exists(path) then
        return true
    end
    local ok = pcall(wezterm.read_dir, path)
    return ok
end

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

local function write_tmp_file(name, content)
    local path = join_path(TMP_DIR, name)
    local f, err = io.open(path, "wb")
    if not f then
        ensure_dir(TMP_DIR)
        f, err = io.open(path, "wb")
    end
    if not f then
        return nil, err
    end
    local ok_w, werr = f:write(content)
    f:close()
    if not ok_w then
        pcall(os.remove, path)
        return nil, werr
    end
    return path, nil
end

local function path_to_file_uri(path)
    local p = tostring(path or "")
    local enc = p:gsub("([^A-Za-z0-9%-%._~/])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    if enc:sub(1, 1) ~= "/" then
        enc = "/" .. enc
    end
    return "file://" .. enc
end

local MACOS_CLIP_JXA = 'ObjC.import("AppKit"); function run(argv) { var pb = $.NSPasteboard.generalPasteboard; pb.clearContents; var arr = $.NSMutableArray.alloc.init; for (var i = 0; i < argv.length; i++) { arr.addObject($.NSURL.fileURLWithPath($(argv[i]))); } pb.writeObjects(arr); }'

local function build_linux_uri_list(paths)
    local uris = {}
    for _, p in ipairs(paths) do
        table.insert(uris, path_to_file_uri(p))
    end
    return table.concat(uris, "\r\n") .. "\r\n"
end

local function copy_files_to_clipboard_async(paths)
    if type(paths) ~= "table" or #paths == 0 then
        return
    end
    if is_windows then
        if file_exists(WIN_CLIPFILE_EXE) then
            local cmd = { WIN_CLIPFILE_EXE }
            for _, p in ipairs(paths) do
                table.insert(cmd, p)
            end
            wezterm.background_child_process(cmd)
        else
            ensure_win_clipfile_async()
            local ps_arr = {}
            for _, p in ipairs(paths) do
                table.insert(ps_arr, "'" .. ps_esc(p) .. "'")
            end
            wezterm.background_child_process({
                "powershell.exe",
                "-NoProfile",
                "-Sta",
                "-Command",
                string.format("Set-Clipboard -LiteralPath @(%s)", table.concat(ps_arr, ",")),
            })
        end
    elseif is_macos then
        local cmd = { "osascript", "-l", "JavaScript", "-e", MACOS_CLIP_JXA }
        for _, p in ipairs(paths) do
            table.insert(cmd, p)
        end
        wezterm.background_child_process(cmd)
    else
        local uri_list = build_linux_uri_list(paths)
        wezterm.background_child_process({
            "sh",
            "-c",
            'command -v wl-copy >/dev/null 2>&1 && printf "%s" "$1" | wl-copy -t text/uri-list || (command -v xclip >/dev/null 2>&1 && printf "%s" "$1" | xclip -selection clipboard -t text/uri-list) || true',
            "_",
            uri_list,
        })
    end
end

local function type_tag(t)
    if t == "text" then
        return "T"
    elseif t == "dir" then
        return "D"
    elseif t == "multi" then
        return "M"
    else
        return "F"
    end
end

local function flash_clip_status(window, pane_id, tag, ok_flag, fallback_msg)
    if _G.PANE_STATUS and pane_id then
        local status_id = set_clip_status(pane_id, {
            source = "CLIP",
            state = ok_flag and "complete" or "error",
            text = ok_flag and string.format("CLIP OK [%s]", tag) or "CLIP ERROR",
            color = "#ffffff",
            background = ok_flag and "#1e8e5a" or "#c62828",
        })
        wezterm.time.call_after(ok_flag and 1.5 or 3, function()
            clear_clip_status(pane_id, status_id)
        end)
    elseif window and fallback_msg then
        pcall(function()
            window:toast_notification("WezTerm Clip", fallback_msg, nil, 2000)
        end)
    end
end

local function list_slot_entries()
    local ok, entries = pcall(wezterm.read_dir, RX_OUT_DIR)
    if not ok or type(entries) ~= "table" then
        return {}
    end
    local items = {}
    for _, full_path in ipairs(entries) do
        local name = full_path:match("([^/\\]+)$") or ""
        if name:match("^%d+$") then
            local meta_path = join_path(full_path, "meta.json")
            local f = io.open(meta_path, "rb")
            if f then
                local raw = f:read("*a") or ""
                f:close()
                local ok_j, meta = pcall(wezterm.json_parse, raw)
                if ok_j and type(meta) == "table" and type(meta.seq) == "number" then
                    table.insert(items, {
                        slot = tonumber(name),
                        slot_dir = full_path,
                        meta = meta,
                    })
                end
            end
        end
    end
    return items
end

local function pick_next_slot()
    local entries = list_slot_entries()
    local max_seq = 0
    for _, e in ipairs(entries) do
        local s = tonumber(e.meta.seq) or 0
        if s > max_seq then
            max_seq = s
        end
    end
    local next_seq = max_seq + 1
    local slot = next_seq % KEEP_LAST_N
    return next_seq, slot, join_path(RX_OUT_DIR, tostring(slot))
end

local function build_slot_meta(seq, slot, id, rx_type, display_name, size, lines, items, preview, src_host, src_path)
    return {
        v = 2,
        seq = seq,
        slot = slot,
        ts = os.time(),
        id = id,
        type = rx_type,
        source = "osc",
        mode = "copy",
        data_dir = "data",
        name = display_name,
        size = size,
        lines = lines or 0,
        items = items or {},
        preview = preview or "",
        host = src_host or "",
        src = src_path or "",
    }
end

local function discard(id, reason, rx)
    _CLIP_RX[id] = nil
    if rx and rx.b64_f then
        pcall(function() rx.b64_f:close() end)
        rx.b64_f = nil
    end
    if rx and rx.b64_path then
        pcall(os.remove, rx.b64_path)
    end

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
        if type(id) ~= "string" or id == "" or not id:match("^[A-Za-z0-9%-%._]+$") then
            log("CLIP BEGIN invalid id")
            return
        end

        if _CLIP_RX[id] then
            log(string.format("CLIP BEGIN duplicate id=%s", id))
            show_duplicate(tostring(pane:pane_id()))
            return
        end

        local rx_type = (type(meta.type) == "string" and meta.type ~= "") and meta.type or "text"
        if rx_type ~= "text" and rx_type ~= "file" and rx_type ~= "dir" and rx_type ~= "multi" then
            log(string.format("CLIP BEGIN unsupported type=%s id=%s", tostring(rx_type), id))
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

        if (meta.total == 0) ~= (meta.size == 0) then
            log(string.format("CLIP BEGIN inconsistent size/total id=%s", id))
            return
        end

        local inner_meta = meta.meta or {}
        if rx_type == "multi" then
            local clean_items = sanitize_items(inner_meta.items)
            if #clean_items == 0 then
                log(string.format("CLIP BEGIN multi missing items id=%s", id))
                return
            end
        end

        local pane_id = tostring(pane:pane_id())

        _CLIP_RX[id] = {
            type = rx_type,
            meta = inner_meta,
            total = meta.total,
            size = meta.size,
            md5 = tostring(meta.md5):lower(),
            chunks = {},
            cur_seq = 0,
            received_b64_bytes = 0,
            base64_size = math.floor((meta.size + 2) / 3) * 4,
            last_activity = now_seconds(),
            last_status_ts = nil,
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

        log(string.format("CLIP BEGIN id=%s total=%s size=%s type=%s", id, tostring(meta.total), tostring(meta.size), rx_type))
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

        if seq == 1 or seq == rx.total or not rx.last_status_ts or (now_ts - rx.last_status_ts) >= 0.25 then
            rx.last_status_ts = now_ts
            local percent = math.floor((seq / rx.total) * 100)
            set_clip_status(rx.pane_id, {
                source = "CLIP",
                state = "transferring",
                text = string.format("CLIP %d/%d %d%%", seq, rx.total, percent),
                color = "#ffffff",
                background = "#1e8e5a",
            })
        end

        log(string.format("CLIP DATA id=%s seq=%d b64_bytes=%d received=%d/%d", id, seq, #chunk_b64, rx.received_b64_bytes, rx.base64_size))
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
            discard(id, string.format("base64 size mismatch received=%d expected=%d", rx.received_b64_bytes, rx.base64_size), rx)
            return
        end

        local rx_type = rx.type
        local tag = type_tag(rx_type)
        local raw_name = rx.meta and rx.meta.name
        local raw_items = sanitize_items(rx.meta and rx.meta.items)

        -- Resolve slot metadata fields
        local fname, display_name, items
        if rx_type == "text" then
            fname = sanitize_name(raw_name or "buffer.txt")
            display_name = fname
            items = { fname }
        elseif rx_type == "file" then
            fname = sanitize_name(raw_name or "payload.bin")
            display_name = fname
            items = { fname }
        elseif rx_type == "dir" then
            fname = sanitize_name(raw_name or "dir.tar.gz")
            if not fname:match("%.tar%.gz$") then
                fname = fname .. ".tar.gz"
            end
            local base = raw_items[1] or sanitize_item_name(fname:gsub("%.tar%.gz$", "")) or "dir"
            display_name = base
            items = { base }
        else
            -- multi
            fname = sanitize_name(raw_name or (tostring(#raw_items) .. " items.tar.gz"))
            if not fname:match("%.tar%.gz$") then
                fname = fname .. ".tar.gz"
            end
            display_name = tostring(raw_name or (tostring(#raw_items) .. " items")):gsub("%.tar%.gz$", "")
            items = raw_items
        end

        local src_host = (rx.meta and type(rx.meta.host) == "string") and rx.meta.host:gsub("[\r\n\t]+", " ") or ""
        local src_path = (rx.meta and type(rx.meta.src) == "string") and rx.meta.src:gsub("[\r\n\t]+", " ") or ""

        -- Branch 1: Windows large file/dir/multi (>= 1 MB) -> stream .b64.part + background PowerShell
        if is_windows and (rx_type == "file" or rx_type == "dir" or rx_type == "multi") and (rx.size or 0) >= 1048576 then
            local t0 = os.clock()
            local b64_path = join_path(TMP_DIR, id .. ".b64.part")
            local bf, berr = io.open(b64_path, "wb")
            if not bf then
                ensure_dir(TMP_DIR)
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

            local seq, slot, slot_dir = pick_next_slot()
            local data_dir = join_path(slot_dir, "data")
            local meta_path = join_path(slot_dir, "meta.json")
            local out_path = join_path(TMP_DIR, id .. ".payload")
            local meta_obj = build_slot_meta(seq, slot, id, rx_type, display_name, rx.size, 0, items, "", src_host, src_path)
            local meta_tmp, merr = write_tmp_file(id .. ".meta.tmp", json_encode(meta_obj))
            if not meta_tmp then
                pcall(os.remove, b64_path)
                discard(id, "meta temp write failed: " .. tostring(merr), rx)
                return
            end

            local use_clipfile = file_exists(WIN_CLIPFILE_EXE)
            if not use_clipfile then
                ensure_win_clipfile_async()
            end

            local ps1_path = join_path(TMP_DIR, id .. "__bg.ps1")
            local done_path = join_path(TMP_DIR, id .. "__bg.done")
            local done_tmp = done_path .. ".tmp"
            local pf, perr = io.open(ps1_path, "wb")
            if not pf then
                pcall(os.remove, b64_path)
                pcall(os.remove, meta_tmp)
                discard(id, "ps1 open failed: " .. tostring(perr), rx)
                return
            end

            local ps_lines = {
                "$ErrorActionPreference = 'Stop'",
                "$b64Path = '" .. ps_esc(b64_path) .. "'",
                "$outPath = '" .. ps_esc(out_path) .. "'",
                "$slotDir = '" .. ps_esc(slot_dir) .. "'",
                "$dataDir = '" .. ps_esc(data_dir) .. "'",
                "$metaTmp = '" .. ps_esc(meta_tmp) .. "'",
                "$metaPath = '" .. ps_esc(meta_path) .. "'",
                "$ps1Path = '" .. ps_esc(ps1_path) .. "'",
                "$donePath = '" .. ps_esc(done_path) .. "'",
                "$doneTmp = '" .. ps_esc(done_tmp) .. "'",
                "$expectedSize = " .. tostring(rx.size),
                "$expectedMd5 = '" .. ps_esc(rx.md5) .. "'",
                "try {",
                "    $inFs = [IO.File]::OpenRead($b64Path)",
                "    $outFs = [IO.File]::Create($outPath)",
                "    $tf = New-Object System.Security.Cryptography.FromBase64Transform([System.Security.Cryptography.FromBase64TransformMode]::IgnoreWhiteSpaces)",
                "    $cs = New-Object System.Security.Cryptography.CryptoStream($inFs, $tf, [System.Security.Cryptography.CryptoStreamMode]::Read)",
                "    try { $cs.CopyTo($outFs) } finally { $cs.Dispose(); $tf.Dispose(); $inFs.Dispose(); $outFs.Dispose() }",
                "    if ((Get-Item -LiteralPath $outPath).Length -ne $expectedSize) { throw 'size mismatch' }",
                "    $h = (Get-FileHash -Algorithm MD5 -LiteralPath $outPath).Hash.ToLowerInvariant()",
                "    if ($h -ne $expectedMd5) { Remove-Item -LiteralPath $outPath -Force -ErrorAction SilentlyContinue; throw 'md5 mismatch' }",
                "    New-Item -ItemType Directory -Force -Path $slotDir | Out-Null",
                "    if (Test-Path -LiteralPath $dataDir) { Remove-Item -LiteralPath $dataDir -Recurse -Force -ErrorAction SilentlyContinue }",
                "    New-Item -ItemType Directory -Force -Path $dataDir | Out-Null",
            }

            if rx_type == "dir" or rx_type == "multi" then
                table.insert(ps_lines, "    $tarOut = (& tar.exe -xzf $outPath -C $dataDir 2>&1 | Out-String).Trim()")
                table.insert(ps_lines, "    if ($LASTEXITCODE -ne 0) { throw ('tar extract failed (rc=' + $LASTEXITCODE + '): ' + $tarOut) }")
                local tgt_literals = {}
                for _, it in ipairs(items) do
                    table.insert(tgt_literals, "'" .. ps_esc(join_path(data_dir, it)) .. "'")
                end
                table.insert(ps_lines, "    $clipTargets = @(" .. table.concat(tgt_literals, ", ") .. ")")
            else
                local final_path = join_path(data_dir, fname)
                table.insert(ps_lines, "    $finalPath = '" .. ps_esc(final_path) .. "'")
                table.insert(ps_lines, "    Move-Item -LiteralPath $outPath -Destination $finalPath -Force")
                table.insert(ps_lines, "    $clipTargets = @($finalPath)")
            end

            table.insert(ps_lines, "    Move-Item -LiteralPath $metaTmp -Destination $metaPath -Force")
            if use_clipfile then
                table.insert(ps_lines, "    & '" .. ps_esc(WIN_CLIPFILE_EXE) .. "' @clipTargets")
            else
                table.insert(ps_lines, "    Set-Clipboard -LiteralPath $clipTargets")
            end

            table.insert(ps_lines, "    [IO.File]::WriteAllText($doneTmp, 'OK')")
            table.insert(ps_lines, "    Move-Item -LiteralPath $doneTmp -Destination $donePath -Force")
            table.insert(ps_lines, "} catch {")
            table.insert(ps_lines, "    $errLog = Join-Path (Split-Path $outPath -Parent) 'last-bg-err.txt'")
            table.insert(ps_lines, "    try { [IO.File]::WriteAllText($errLog, ($_.Exception.Message + [Environment]::NewLine + 'OUTPATH=' + $outPath)) } catch {}")
            table.insert(ps_lines, "    try { [IO.File]::WriteAllText($doneTmp, 'ERR:' + $_.Exception.Message); Move-Item -LiteralPath $doneTmp -Destination $donePath -Force } catch {}")
            table.insert(ps_lines, "} finally {")
            table.insert(ps_lines, "    Remove-Item -LiteralPath $b64Path -Force -ErrorAction SilentlyContinue")
            table.insert(ps_lines, "    Remove-Item -LiteralPath $outPath -Force -ErrorAction SilentlyContinue")
            table.insert(ps_lines, "    Remove-Item -LiteralPath $metaTmp -Force -ErrorAction SilentlyContinue")
            table.insert(ps_lines, "    Remove-Item -LiteralPath $ps1Path -Force -ErrorAction SilentlyContinue")
            table.insert(ps_lines, "}")

            -- UTF-8 BOM ensures Windows PowerShell 5.1 reads UTF-8 paths cleanly
            pf:write("\239\187\191" .. table.concat(ps_lines, "\r\n") .. "\r\n")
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
            log(string.format("CLIP END TIMING id=%s slot=%d write_b64=%.0fms ps1_spawn=%.0fms", id, slot, (t1 - t0) * 1000, (t2 - t1) * 1000))

            local pane_id = rx.pane_id
            local rx_size = rx.size
            local rx_md5 = rx.md5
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
                        flash_clip_status(nil, pane_id, tag, true, nil)
                        log(string.format("CLIP COMPLETE (bg) id=%s slot=%d type=%s size=%d md5=%s", id, slot, rx_type, rx_size, rx_md5))
                    else
                        local short_err = res:gsub("^ERR:", ""):gsub("[\r\n]+", " "):sub(1, 160)
                        flash_clip_status(nil, pane_id, tag, false, short_err)
                        log(string.format("CLIP BG ERROR id=%s detail=%s", id, res))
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

        -- Branch 2: text (all OS), small file/dir/multi (<1 MB Windows), all sizes on Linux/macOS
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

        -- Copy text immediately so paste works with zero spawn latency
        local lines = 0
        local preview = ""
        if rx_type == "text" then
            local ok_cp, cp_err = pcall(function()
                rx.window:copy_to_clipboard(data)
            end)
            if not ok_cp then
                discard(id, "clipboard write failed: " .. tostring(cp_err), rx)
                return
            end
            lines = count_lines(data)
            preview = make_preview(data, 48)
        end

        local seq, slot, slot_dir = pick_next_slot()
        local data_dir = join_path(slot_dir, "data")
        local meta_path = join_path(slot_dir, "meta.json")
        local payload_path, perr = write_tmp_file(id .. ".payload", data)
        if not payload_path then
            if rx_type == "text" then
                log(string.format("CLIP TEXT SAVE FAILED id=%s err=%s", id, tostring(perr)))
            else
                discard(id, "payload write failed: " .. tostring(perr), rx)
                return
            end
        end

        if payload_path then
            local meta_obj = build_slot_meta(seq, slot, id, rx_type, display_name, #data, lines, items, preview, src_host, src_path)
            local meta_tmp, merr = write_tmp_file(id .. ".meta.tmp", json_encode(meta_obj))
            if not meta_tmp then
                pcall(os.remove, payload_path)
                if rx_type == "text" then
                    log(string.format("CLIP TEXT META FAILED id=%s err=%s", id, tostring(merr)))
                else
                    discard(id, "meta write failed: " .. tostring(merr), rx)
                    return
                end
            else
                local target_paths = {}
                for _, it in ipairs(items) do
                    table.insert(target_paths, join_path(data_dir, it))
                end

                local ok_sp, sp_err = pcall(function()
                    if is_windows then
                        local clip_cmd = ""
                        if rx_type ~= "text" then
                            if file_exists(WIN_CLIPFILE_EXE) then
                                local q = { '"' .. cmd_esc(WIN_CLIPFILE_EXE) .. '"' }
                                for _, p in ipairs(target_paths) do
                                    table.insert(q, '"' .. cmd_esc(p) .. '"')
                                end
                                clip_cmd = table.concat(q, " ")
                            else
                                ensure_win_clipfile_async()
                                local ps_arr = {}
                                for _, p in ipairs(target_paths) do
                                    table.insert(ps_arr, "'" .. ps_esc(p) .. "'")
                                end
                                clip_cmd = string.format(
                                    'powershell.exe -NoProfile -Sta -Command "Set-Clipboard -LiteralPath @(%s)"',
                                    cmd_esc(table.concat(ps_arr, ","))
                                )
                            end
                        end

                        local bat_path = join_path(TMP_DIR, id .. ".cmd")
                        local bf = io.open(bat_path, "wb")
                        if bf then
                            local bat_lines = {
                                "@echo off",
                                "chcp 65001 >nul",
                                string.format('if not exist "%s" mkdir "%s" 2>nul', cmd_esc(slot_dir), cmd_esc(slot_dir)),
                                string.format('if exist "%s" rmdir /s /q "%s" 2>nul', cmd_esc(data_dir), cmd_esc(data_dir)),
                                string.format('mkdir "%s" 2>nul', cmd_esc(data_dir)),
                            }
                            if rx_type == "dir" or rx_type == "multi" then
                                table.insert(bat_lines, string.format('tar.exe -xzf "%s" -C "%s"', cmd_esc(payload_path), cmd_esc(data_dir)))
                                table.insert(bat_lines, "if errorlevel 1 goto fail")
                            else
                                local final_path = join_path(data_dir, fname)
                                table.insert(bat_lines, string.format('move /y "%s" "%s" >nul', cmd_esc(payload_path), cmd_esc(final_path)))
                                table.insert(bat_lines, "if errorlevel 1 goto fail")
                            end
                            table.insert(bat_lines, string.format('move /y "%s" "%s" >nul', cmd_esc(meta_tmp), cmd_esc(meta_path)))
                            if clip_cmd ~= "" then
                                table.insert(bat_lines, clip_cmd)
                            end
                            table.insert(bat_lines, ":fail")
                            table.insert(bat_lines, string.format('del /q "%s" 2>nul', cmd_esc(payload_path)))
                            table.insert(bat_lines, string.format('del /q "%s" 2>nul', cmd_esc(meta_tmp)))
                            table.insert(bat_lines, string.format('del /q "%s" 2>nul', cmd_esc(bat_path)))
                            bf:write(table.concat(bat_lines, "\r\n") .. "\r\n")
                            bf:close()
                            wezterm.background_child_process({ "cmd.exe", "/d", "/c", bat_path })
                        end
                    elseif rx_type == "dir" or rx_type == "multi" then
                        if is_macos then
                            local cmd = {
                                "sh",
                                "-c",
                                'p="$3"; m="$4"; trap \'rm -f "$p" "$m"\' EXIT; mkdir -p "$1" && rm -rf "$2" && mkdir -p "$2" && tar -xzf "$3" -C "$2" && mv -f "$4" "$5" && shift 5 && osascript -l JavaScript -e \'' .. MACOS_CLIP_JXA .. '\' "$@"',
                                "_",
                                slot_dir,
                                data_dir,
                                payload_path,
                                meta_tmp,
                                meta_path,
                            }
                            for _, p in ipairs(target_paths) do
                                table.insert(cmd, p)
                            end
                            wezterm.background_child_process(cmd)
                        else
                            local uri_list = build_linux_uri_list(target_paths)
                            wezterm.background_child_process({
                                "sh",
                                "-c",
                                'p="$3"; m="$4"; trap \'rm -f "$p" "$m"\' EXIT; mkdir -p "$1" && rm -rf "$2" && mkdir -p "$2" && tar -xzf "$3" -C "$2" && mv -f "$4" "$5" && (command -v wl-copy >/dev/null 2>&1 && printf "%s" "$6" | wl-copy -t text/uri-list || (command -v xclip >/dev/null 2>&1 && printf "%s" "$6" | xclip -selection clipboard -t text/uri-list) || true)',
                                "_",
                                slot_dir,
                                data_dir,
                                payload_path,
                                meta_tmp,
                                meta_path,
                                uri_list,
                            })
                        end
                    else
                        -- file or text on macOS / Linux
                        local final_path = join_path(data_dir, fname)
                        if rx_type == "text" then
                            wezterm.background_child_process({
                                "sh",
                                "-c",
                                'p="$3"; m="$5"; trap \'rm -f "$p" "$m"\' EXIT; mkdir -p "$1" && rm -rf "$2" && mkdir -p "$2" && mv -f "$3" "$4" && mv -f "$5" "$6"',
                                "_",
                                slot_dir,
                                data_dir,
                                payload_path,
                                final_path,
                                meta_tmp,
                                meta_path,
                            })
                        elseif is_macos then
                            wezterm.background_child_process({
                                "sh",
                                "-c",
                                'p="$3"; m="$5"; trap \'rm -f "$p" "$m"\' EXIT; mkdir -p "$1" && rm -rf "$2" && mkdir -p "$2" && mv -f "$3" "$4" && mv -f "$5" "$6" && osascript -l JavaScript -e \'' .. MACOS_CLIP_JXA .. '\' "$4"',
                                "_",
                                slot_dir,
                                data_dir,
                                payload_path,
                                final_path,
                                meta_tmp,
                                meta_path,
                            })
                        else
                            local uri_list = build_linux_uri_list({ final_path })
                            wezterm.background_child_process({
                                "sh",
                                "-c",
                                'p="$3"; m="$5"; trap \'rm -f "$p" "$m"\' EXIT; mkdir -p "$1" && rm -rf "$2" && mkdir -p "$2" && mv -f "$3" "$4" && mv -f "$5" "$6" && (command -v wl-copy >/dev/null 2>&1 && printf "%s" "$7" | wl-copy -t text/uri-list || (command -v xclip >/dev/null 2>&1 && printf "%s" "$7" | xclip -selection clipboard -t text/uri-list) || true)',
                                "_",
                                slot_dir,
                                data_dir,
                                payload_path,
                                final_path,
                                meta_tmp,
                                meta_path,
                                uri_list,
                            })
                        end
                    end
                end)
                if not ok_sp then
                    if rx_type == "text" then
                        log(string.format("CLIP TEXT SPAWN FAILED id=%s err=%s", id, tostring(sp_err)))
                    else
                        discard(id, "commit spawn failed: " .. tostring(sp_err), rx)
                        return
                    end
                end
            end
        end

        local pane_id = rx.pane_id
        flash_clip_status(rx.window, pane_id, tag, true, nil)
        log(string.format("CLIP COMPLETE id=%s slot=%d type=%s size=%d md5=%s", id, slot, rx_type, #data, actual_md5))
        _CLIP_RX[id] = nil
        return
    end

    log("CLIP unknown record")
end

M._test_md5 = md5

-- Open clip-rx slot history picker (0..N via meta.json)
wezterm.on("clip-rx-pick", function(window, pane)
    local entries = list_slot_entries()
    if #entries == 0 then
        local pid = pane and tostring(pane:pane_id()) or nil
        flash_clip_status(window, pid, "-", false, "目前沒有可還原的 clip 歷史")
        return
    end

    table.sort(entries, function(a, b)
        local ats = tonumber(a.meta.ts) or 0
        local bts = tonumber(b.meta.ts) or 0
        if ats ~= bts then
            return ats > bts
        end
        return (tonumber(a.meta.seq) or 0) > (tonumber(b.meta.seq) or 0)
    end)

    local by_slot = {}
    local choices = {}
    for _, e in ipairs(entries) do
        local m = e.meta
        local key = tostring(e.slot)
        by_slot[key] = e

        local rx_type = tostring(m.type or "file")
        local tag = type_tag(rx_type)
        local ts_str = os.date("%m/%d %H:%M", tonumber(m.ts) or 0)
        local dname = tostring(m.name or "?")
        if rx_type == "dir" and dname:sub(-1) ~= "/" then
            dname = dname .. "/"
        end

        local size_str = format_bytes(m.size)
        local info_str
        if rx_type == "text" then
            info_str = string.format("(%s, %dL)", size_str, tonumber(m.lines) or 0)
        else
            info_str = string.format("(%s)", size_str)
        end

        local host = tostring(m.host or "")
        local src = tostring(m.src or "")
        local loc = ""
        if host ~= "" and src ~= "" then
            loc = host .. ":" .. utf8_truncate_left(src, 28)
        elseif host ~= "" then
            loc = host
        elseif src ~= "" then
            loc = utf8_truncate_left(src, 28)
        end

        local detail = ""
        if rx_type == "text" then
            detail = tostring(m.preview or "")
            if host ~= "" then
                if detail ~= "" then
                    detail = detail .. "  · " .. host
                else
                    detail = host
                end
            end
        elseif rx_type == "multi" then
            local items_str = (type(m.items) == "table") and utf8_truncate(table.concat(m.items, ", "), 36) or ""
            if items_str ~= "" and loc ~= "" then
                detail = items_str .. " @ " .. loc
            elseif items_str ~= "" then
                detail = items_str
            else
                detail = loc
            end
        else
            detail = loc
        end

        local src_badge = ""
        if m.source == "win" then
            src_badge = " [win]"
        elseif m.source == "win-clip" then
            src_badge = " [clip]"
        end

        local label = string.format(
            "#%-2d %s  [%s] %s  %-14s%s",
            e.slot,
            ts_str,
            tag,
            pad_display(dname, 22),
            info_str,
            src_badge
        )
        if detail ~= "" then
            label = label .. " | " .. detail
        end
        table.insert(choices, { id = key, label = label })
    end

    local orig_pid = pane and tostring(pane:pane_id()) or nil
    local pick_status_id = nil
    local function refresh_status(w, target_pane)
        if w and target_pane then
            pcall(function()
                wezterm.emit("update-right-status", w, target_pane)
            end)
        end
    end


    local fuzzy_desc = wezterm.format({
        { Foreground = { Color = "#111111" } },
        { Background = { Color = "#f9e2af" } },
        { Text = " clip-rx 搜尋 " },
        "ResetAttributes",
        { Foreground = { Color = "#f9e2af" } },
        { Text = " (Enter 複製 / Esc 取消) > " },
        "ResetAttributes",
    })

    local selector_cb = wezterm.action_callback(function(win, p, id, _)
        if pick_status_id and orig_pid then
            clear_clip_status(orig_pid, pick_status_id)
        end
        if not id then
            refresh_status(win or window, p or pane)
            return
        end
        local pid = (p and tostring(p:pane_id())) or orig_pid
        local entry = by_slot[id]
        if not entry then
            flash_clip_status(win, pid, "?", false, "找不到該 clip 槽位")
            refresh_status(win or window, p or pane)
            return
        end

        local m = entry.meta
        local rx_type = tostring(m.type or "file")
        local tag = type_tag(rx_type)
        local sub_dir = (type(m.data_dir) == "string" and m.data_dir ~= "") and m.data_dir or "data"
        local data_dir = join_path(entry.slot_dir, sub_dir)
        local items = type(m.items) == "table" and m.items or {}

        local function resolve_target(it)
            if m.mode == "ref" then
                return tostring(it)
            end
            return join_path(data_dir, tostring(it))
        end

        if rx_type == "text" then
            if not items[1] then
                flash_clip_status(win, pid, tag, false, "無法讀取 text buffer 檔案")
                refresh_status(win or window, p or pane)
                return
            end
            local fpath = resolve_target(items[1])
            local f = io.open(fpath, "rb")
            if not f then
                flash_clip_status(win, pid, tag, false, "無法讀取 text buffer 檔案")
                refresh_status(win or window, p or pane)
                return
            end
            local content = f:read("*a") or ""
            f:close()
            win:copy_to_clipboard(content)
            flash_clip_status(win, pid, tag, true, "已重新複製到剪貼簿")
            refresh_status(win or window, p or pane)
            return
        end

        local paths = {}
        for _, it in ipairs(items) do
            local fp = resolve_target(it)
            if dir_or_file_exists(fp) then
                table.insert(paths, fp)
            end
        end
        if #paths == 0 then
            flash_clip_status(win, pid, tag, false, "槽位內檔案不存在")
            refresh_status(win or window, p or pane)
            return
        end

        copy_files_to_clipboard_async(paths)
        flash_clip_status(win, pid, tag, true, "已重新複製到剪貼簿")
        refresh_status(win or window, p or pane)
    end)

    local selector_opts = {
        title = "clip-rx 歷史（支援模糊搜尋；Enter 複製回剪貼簿）",
        choices = choices,
        fuzzy = true,
        fuzzy_description = fuzzy_desc,
        action = selector_cb,
    }
    local ok_sel, sel_act = pcall(function()
        return wezterm.action.InputSelector(selector_opts)
    end)
    if not ok_sel then
        selector_opts.fuzzy_description = nil
        sel_act = wezterm.action.InputSelector(selector_opts)
        log("CLIP PICK fuzzy_description unsupported: " .. tostring(sel_act))
    end

    local ok_p, p_err = pcall(function()
        window:perform_action(sel_act, pane)
    end)
    if not ok_p and pick_status_id and orig_pid then
        clear_clip_status(orig_pid, pick_status_id)
        refresh_status(window, pane)
        log("CLIP PICK perform_action error: " .. tostring(p_err))
    end
end)

-- Remote injection of bin/wez-clip-send.sh (short pure-ASCII gzip+base64 heredoc)
local CLIP_SEND_SH = join_path(join_path(wezterm.config_dir, "bin"), "wez-clip-send.sh")
local _WCS_CACHE = { sig = nil, lines = nil }

local function build_wcs_payload()
    local f, err = io.open(CLIP_SEND_SH, "rb")
    if not f then
        return nil, nil, "open failed: " .. tostring(err)
    end
    local raw = f:read("*a") or ""
    f:close()
    if raw == "" then
        return nil, nil, "empty script"
    end
    raw = raw:gsub("\r\n", "\n")
    local sig = md5(raw):sub(1, 12)
    if _WCS_CACHE.sig == sig and _WCS_CACHE.lines then
        return sig, _WCS_CACHE.lines, nil
    end

    local ok, stdout, stderr
    if is_windows then
        local ps_script = table.concat({
            "$ErrorActionPreference='Stop'",
            "$p='" .. ps_esc(CLIP_SEND_SH) .. "'",
            "$t=[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8).Replace(([string][char]13+[char]10),([string][char]10))",
            "$b=[Text.Encoding]::UTF8.GetBytes($t)",
            "$ms=New-Object IO.MemoryStream",
            "$gz=New-Object IO.Compression.GZipStream($ms,[IO.Compression.CompressionMode]::Compress,$true)",
            "$gz.Write($b,0,$b.Length)",
            "$gz.Close()",
            "[Convert]::ToBase64String($ms.ToArray())",
            "$ms.Close()",
        }, "; ")
        ok, stdout, stderr = wezterm.run_child_process({
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-WindowStyle",
            "Hidden",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            ps_script,
        })
    else
        ok, stdout, stderr = wezterm.run_child_process({
            "sh",
            "-c",
            'tr -d "\r" < "$1" | gzip -9c | (base64 -w0 2>/dev/null || (base64 | tr -d "\r\n"))',
            "_",
            CLIP_SEND_SH,
        })
    end

    if not ok then
        return nil, nil, "compress failed: " .. tostring(stderr or "")
    end

    local b64 = tostring(stdout or ""):gsub("%s+", "")
    if b64 == "" or not b64:match("^[A-Za-z0-9+/=]+$") then
        return nil, nil, "invalid base64 output"
    end

    local lines = {}
    for i = 1, #b64, 76 do
        table.insert(lines, b64:sub(i, i + 75))
    end
    _WCS_CACHE.sig = sig
    _WCS_CACHE.lines = lines
    return sig, lines, nil
end

local function detect_pane_env(pane)
    if not pane then
        return false, "unknown"
    end
    local pid = tostring(pane:pane_id())
    local tracked = tostring((_G.PANE_PROG and _G.PANE_PROG[pid]) or "")
    local tracked_l = tracked:lower()
    local ok_t, title = pcall(function()
        return pane:get_title() or ""
    end)
    local title_l = (ok_t and tostring(title) or ""):lower()
    local ok_fg, fg = pcall(function()
        return pane:get_foreground_process_name() or ""
    end)
    local fg_base = (ok_fg and tostring(fg) or ""):match("([^/\\]+)$") or ""
    fg_base = fg_base:gsub("%.exe$", "")
    local fg_l = fg_base:lower()

    local label = (tracked ~= "" and tracked) or (fg_base ~= "" and fg_base) or "unknown"
    if not is_windows then
        return false, label
    end
    if tracked_l == "ssh" or tracked_l == "bash" or tracked_l == "zsh" or tracked_l == "wsl" or tracked_l == "wslhost" then
        return false, label
    end
    if title_l:find("ssh", 1, true) then
        return false, (label == "unknown") and "ssh" or (label .. "/ssh")
    end
    if fg_l == "pwsh" or fg_l == "powershell" or fg_l == "cmd" then
        return true, fg_base
    end
    if tracked_l == "pwsh" or tracked_l == "powershell" or tracked_l == "cmd" then
        return true, tracked
    end
    return false, label
end

local function notify_pane_status(window, pane, text, bg, fg, ttl)
    local pid = pane and tostring(pane:pane_id()) or nil
    if _G.PANE_STATUS and pid then
        local sid = set_clip_status(pid, {
            source = "CLIP",
            state = "inject",
            text = text,
            color = fg or "#ffffff",
            background = bg or "#1e8e5a",
        })
        if window and pane then
            pcall(function()
                wezterm.emit("update-right-status", window, pane)
            end)
        end
        if ttl and ttl > 0 then
            wezterm.time.call_after(ttl, function()
                clear_clip_status(pid, sid)
            end)
        end
        return sid
    elseif window then
        pcall(function()
            window:toast_notification("WezTerm Clip", text, nil, (ttl or 2) * 1000)
        end)
    end
    return nil
end

local function inject_wcs_into_pane(window, pane, mode)
    if not pane then
        return
    end
    local sig, lines, err = build_wcs_payload()
    if not lines then
        log("CLIP INJECT build error: " .. tostring(err))
        notify_pane_status(window, pane, "CLIP INJ ERR", "#c62828", "#ffffff", 3)
        return
    end

    local tail_cmd
    if mode == "run" then
        tail_cmd = "wcp() { /tmp/wez-clip-send.sh \"$@\"; if [ -f \"/tmp/.in_tmux_$$\" ]; then . \"/tmp/.in_tmux_$$\" && rm -f \"/tmp/.in_tmux_$$\"; fi; } && /tmp/wez-clip-send.sh"
    elseif mode == "cleanup" then
        tail_cmd = "rm -f /tmp/.wcs.sig && /tmp/wez-clip-send.sh --cleanup"
    else
        tail_cmd = "wcp() { /tmp/wez-clip-send.sh \"$@\"; if [ -f \"/tmp/.in_tmux_$$\" ]; then . \"/tmp/.in_tmux_$$\" && rm -f \"/tmp/.in_tmux_$$\"; fi; } && echo '[wcp] ready: /tmp/wez-clip-send.sh (alias: wcp)'"
    end

    -- Quiet receiver: suppress echo inside a subshell while sed collects base64 lines,
    -- restoring echo via trap on normal exit, error, or Ctrl+C.
    local header_cmd = string.format(
        "{ (stty -echo 2>/dev/null; trap 'stty echo 2>/dev/null' EXIT INT TERM; printf '[wcs] receiving...\\n'; sed -n '/^__WCS_EOF__$/q;p' > /tmp/.wcs.b64) && (base64 -d < /tmp/.wcs.b64 2>/dev/null || base64 -D < /tmp/.wcs.b64) | gzip -dc > /tmp/wez-clip-send.sh.tmp && mv -f /tmp/wez-clip-send.sh.tmp /tmp/wez-clip-send.sh && chmod +x /tmp/wez-clip-send.sh && printf '%%s\\n' '%s' > /tmp/.wcs.sig && rm -f /tmp/.wcs.b64 && %s && { [ -f /tmp/.in_tmux_$$ ] && . /tmp/.in_tmux_$$ && rm -f /tmp/.in_tmux_$$ || true; }; } || { stty echo 2>/dev/null; rm -f /tmp/.wcs.b64 /tmp/wez-clip-send.sh.tmp; echo '[wcs] inject failed'; }\n",
        sig,
        tail_cmd
    )

    local payload_lines = {}
    for _, line in ipairs(lines) do
        table.insert(payload_lines, line .. "\n")
    end
    table.insert(payload_lines, "__WCS_EOF__\n")

    notify_pane_status(window, pane, "CLIP INJ...", "#d97706", "#ffffff", nil)

    local ok_h, h_err = pcall(function()
        pane:send_text(header_cmd)
    end)
    if not ok_h then
        log("CLIP INJECT header error: " .. tostring(h_err))
        notify_pane_status(window, pane, "CLIP INJ ERR", "#c62828", "#ffffff", 3)
        return
    end

    local idx = 1
    local batch = 12
    local function send_next()
        local parts = {}
        local last = math.min(idx + batch - 1, #payload_lines)
        for i = idx, last do
            table.insert(parts, payload_lines[i])
        end
        idx = last + 1
        local ok_s, s_err = pcall(function()
            pane:send_text(table.concat(parts))
        end)
        if not ok_s then
            log("CLIP INJECT send_text error: " .. tostring(s_err))
            notify_pane_status(window, pane, "CLIP INJ ERR", "#c62828", "#ffffff", 3)
            return
        end
        if idx <= #payload_lines then
            wezterm.time.call_after(0.03, send_next)
        else
            notify_pane_status(window, pane, "CLIP INJ OK", "#1e8e5a", "#ffffff", 1.5)
            log(string.format("CLIP INJECT OK (quiet) sig=%s lines=%d mode=%s", sig, #lines, mode))
        end
    end

    wezterm.time.call_after(0.25, send_next)
end

local function open_clip_inject_prompt(window, pane)
    local is_win_shell, env_label = detect_pane_env(pane)
    local choices = {
        { id = "cancel", label = "[取消] 不執行任何輸入（Esc 也可離開；若已注入過可直接打 wcp）" },
    }
    if is_win_shell then
        table.insert(choices, { id = "pwsh_menu", label = "[Win] 執行 wez-clip-send 互動選單" })
        table.insert(choices, { id = "pwsh_clip", label = "[Win] 快照目前 Windows 剪貼簿 (wez-clip-send -c)" })
        table.insert(choices, { id = "inject_only", label = "[SSH 強制] 靜默注入 /tmp/wez-clip-send.sh（確認已 SSH 進 Linux/WSL 再選）" })
        table.insert(choices, { id = "inject_run", label = "[SSH 強制] 靜默注入並直接開啟互動選單" })
        table.insert(choices, { id = "inject_cleanup", label = "[SSH 強制] 靜默注入並執行 --cleanup（用完自刪）" })
    else
        table.insert(choices, { id = "inject_only", label = "[SSH] 靜默注入 /tmp/wez-clip-send.sh 並設 alias wcp" })
        table.insert(choices, { id = "inject_run", label = "[SSH] 靜默注入並直接開啟互動選單" })
        table.insert(choices, { id = "inject_cleanup", label = "[SSH] 靜默注入並執行 --cleanup（用完自刪）" })
        if is_windows then
            table.insert(choices, { id = "pwsh_menu", label = "[Win] 執行 wez-clip-send 互動選單" })
            table.insert(choices, { id = "pwsh_clip", label = "[Win] 快照目前 Windows 剪貼簿 (wez-clip-send -c)" })
        end
    end

    local fuzzy_desc = wezterm.format({
        { Foreground = { Color = "#111111" } },
        { Background = { Color = "#f9e2af" } },
        { Text = " wez-clip 注入確認 " },
        "ResetAttributes",
        { Foreground = { Color = "#f9e2af" } },
        { Text = string.format(" 目前:%s | 僅適用 bash/zsh 提示字元 (需 base64/gzip/tar/md5sum/sed；勿在 vim/less/pwsh/密碼提示執行) > ", env_label) },
        "ResetAttributes",
    })

    local cb = wezterm.action_callback(function(win, p, id, _)
        if not id or id == "cancel" then
            return
        end
        local tgt = p or pane
        if id == "inject_only" then
            inject_wcs_into_pane(win, tgt, "only")
        elseif id == "inject_run" then
            inject_wcs_into_pane(win, tgt, "run")
        elseif id == "inject_cleanup" then
            inject_wcs_into_pane(win, tgt, "cleanup")
        elseif id == "pwsh_menu" and tgt then
            tgt:send_text("wez-clip-send\n")
        elseif id == "pwsh_clip" and tgt then
            tgt:send_text("wez-clip-send -c\n")
        end
    end)

    local title = string.format("wez-clip 注入確認 — 目前偵測: %s（僅限 Linux/WSL/macOS shell 提示字元）", env_label)
    local opts = {
        title = title,
        choices = choices,
        fuzzy = true,
        fuzzy_description = fuzzy_desc,
        action = cb,
    }
    local ok_sel, sel_act = pcall(function()
        return wezterm.action.InputSelector(opts)
    end)
    if not ok_sel then
        opts.fuzzy_description = nil
        sel_act = wezterm.action.InputSelector(opts)
    end
    window:perform_action(sel_act, pane)
end

wezterm.on("clip-inject", open_clip_inject_prompt)
wezterm.on("clip-inject-menu", open_clip_inject_prompt)

return M
