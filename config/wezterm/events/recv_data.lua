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

local LOG_ENABLED = false
local function log(msg)
   if not LOG_ENABLED then
        return
    end
    local f = io.open("D:\\tmp\\wezterm-clip-test.log", "a")
    if f then
        f:write(tostring(os.date("%Y-%m-%d %H:%M:%S")), "  ", msg, "\n")
        f:close()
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

        rx.last_activity = now_seconds()

        local pane_id = rx.pane_id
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

        local ok, err = pcall(function()
            rx.window:copy_to_clipboard(data)
        end)

        if not ok then
            discard(id, "clipboard write failed: " .. tostring(err), rx)
            return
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
return M
