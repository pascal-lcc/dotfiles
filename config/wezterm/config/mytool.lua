local wezterm = require 'wezterm'

local tools = {}

tools.merge_lists = function (t1, t2)
   t1 = t1 or {}
   if not t2 then return end

   if type(t2) == "table" and #t2 > 0 then
      for _, v in ipairs(t2) do
         table.insert(t1, v)
      end
   else
      for k, v in pairs(t2) do
         t1[k] = v
      end
   end
end

tools.merge_tables = function (target, source)
    if not source then return end
    for k, v in pairs(source) do
        target[k] = v
    end
end

local log = function(...)
   local args = table.pack(...)
   local msgs = {}
   for i = 1, args.n do
      table.insert(msgs, wezterm.to_string(args[i]))
   end
   wezterm.log_info(table.concat(msgs, " | ")) -- 用分隔線區隔多個參數
end

local logf = function(path, ...)
    local args = table.pack(...)
    local msgs = {}
    for i = 1, args.n do
        table.insert(msgs, wezterm.to_string(args[i]))
    end

    local log_path
    if path and path ~= "" then
        log_path = path
    else
        log_path = wezterm.config_dir .. '/wezterm_debug.log'
    end

    -- 3. 寫入檔案 ("a" 代表 append 追加模式)
    local f = io.open(log_path, "a+b")
    if f then
        local time = os.date("%Y-%m-%d %H:%M:%S")
        local content = table.concat(msgs, " | ")
        local formatted_msg = string.format("[%s] %s", time, content)
        f:write(formatted_msg .. "\n")
        f:flush()
        f:close()
    else
        -- 如果檔案打不開，就在 WezTerm 的 Debug Overlay 噴報錯
        wezterm.log_error("無法寫入 Log 檔案到: " .. log_path)
    end
end

local function is_editor_active(pane)
    local pane_id = tostring(pane:pane_id())
    local val = _G.EDITOR_STATUS and _G.EDITOR_STATUS[pane_id]
    
    -- 判斷邏輯：
    -- 1. val 為 nil (還沒觸發過事件)
    -- 2. val == "" (Tmux 噴了空的變數回來)
    -- 3. val ~= "ON" (變數是別的東西)
    if val == nil or val == "" then
        return false, "EMPTY_OR_NIL"
    elseif val == "ON" then
        return true, "NVIM"
    else
        return false, "OTHER: " .. tostring(val)
    end
end

local function get_current_status(pane)
    -- 1. 先查 _G 全域表
    local id = tostring(pane:pane_id())
    local status = _G.EDITOR_STATUS and _G.EDITOR_STATUS[id]
    
    -- 2. 如果全域表是 nil，直接去問 Pane 本身 (WezTerm 會快取 UserVars)
    if status == nil then
        return pane:get_user_vars().IS_NVIM == "ON"
    end
    
    return status == "ON"
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_decode(s)
    s = s:gsub("%s+", "")

    if #s % 4 ~= 0 then
        return nil
    end

    local out = {}

    for i = 1, #s, 4 do
        local c1 = s:sub(i, i)
        local c2 = s:sub(i + 1, i + 1)
        local c3 = s:sub(i + 2, i + 2)
        local c4 = s:sub(i + 3, i + 3)

        local v1 = B64:find(c1, 1, true)
        local v2 = B64:find(c2, 1, true)

        if not v1 or not v2 then
            return nil
        end

        v1 = v1 - 1
        v2 = v2 - 1

        local v3
        local v4

        if c3 == "=" then
            -- One-byte final group: must end with "==".
            if c4 ~= "=" or i + 3 ~= #s or v2 % 16 ~= 0 then
                return nil
            end
            v3 = 0
            v4 = 0
        else
            v3 = B64:find(c3, 1, true)

            if not v3 then
                return nil
            end

            v3 = v3 - 1

            if c4 == "=" then
                -- Two-byte final group.
                if i + 3 ~= #s or v3 % 4 ~= 0 then
                    return nil
                end
                v4 = 0
            else
                v4 = B64:find(c4, 1, true)

                if not v4 then
                    return nil
                end

                v4 = v4 - 1
            end
        end

        local n = v1 * 262144 + v2 * 4096 + v3 * 64 + v4

        local b1 = math.floor(n / 65536) % 256
        local b2 = math.floor(n / 256) % 256
        local b3 = n % 256

        out[#out + 1] = string.char(b1)

        if c3 ~= "=" then
            out[#out + 1] = string.char(b2)
        end

        if c4 ~= "=" then
            out[#out + 1] = string.char(b3)
        end
    end

    return table.concat(out)
end

local function md5(s)
    s = s:gsub("%s+", "")

    if #s % 4 ~= 0 then
        return nil
    end

    local out = {}

    for i = 1, #s, 4 do
        local c1 = s:sub(i, i)
        local c2 = s:sub(i + 1, i + 1)
        local c3 = s:sub(i + 2, i + 2)
        local c4 = s:sub(i + 3, i + 3)

        local v1 = B64:find(c1, 1, true)
        local v2 = B64:find(c2, 1, true)

        if not v1 or not v2 then
            return nil
        end

        v1 = v1 - 1
        v2 = v2 - 1

        local v3
        local v4

        if c3 == "=" then
            v3 = 0
        else
            v3 = B64:find(c3, 1, true)
            if not v3 then
                return nil
            end
            v3 = v3 - 1
        end

        if c4 == "=" then
            v4 = 0
        else
            v4 = B64:find(c4, 1, true)
            if not v4 then
                return nil
            end
            v4 = v4 - 1
        end

        local n = v1 * 262144 + v2 * 4096 + v3 * 64 + v4

        local b1 = math.floor(n / 65536) % 256
        local b2 = math.floor(n / 256) % 256
        local b3 = n % 256

        out[#out + 1] = string.char(b1)

        if c3 ~= "=" then
            out[#out + 1] = string.char(b2)
        end

        if c4 ~= "=" then
            out[#out + 1] = string.char(b3)
        end
    end

    return table.concat(out)
end

local function md5(s)
    local function rol(x, n)
        return ((x << n) | (x >> (32 - n))) & 0xffffffff
    end

    local function add(a, b, c, d)
        return (a + b + (c or 0) + (d or 0)) & 0xffffffff
    end

    local function le32(str, i)
        return str:byte(i) | (str:byte(i + 1) << 8) | (str:byte(i + 2) << 16) | (str:byte(i + 3) << 24)
    end

    local function le_bytes(x)
        return string.char(x & 0xff, (x >> 8) & 0xff, (x >> 16) & 0xff, (x >> 24) & 0xff)
    end

    local K = {
        0xd76aa478,
        0xe8c7b756,
        0x242070db,
        0xc1bdceee,
        0xf57c0faf,
        0x4787c62a,
        0xa8304613,
        0xfd469501,
        0x698098d8,
        0x8b44f7af,
        0xffff5bb1,
        0x895cd7be,
        0x6b901122,
        0xfd987193,
        0xa679438e,
        0x49b40821,
        0xf61e2562,
        0xc040b340,
        0x265e5a51,
        0xe9b6c7aa,
        0xd62f105d,
        0x02441453,
        0xd8a1e681,
        0xe7d3fbc8,
        0x21e1cde6,
        0xc33707d6,
        0xf4d50d87,
        0x455a14ed,
        0xa9e3e905,
        0xfcefa3f8,
        0x676f02d9,
        0x8d2a4c8a,
        0xfffa3942,
        0x8771f681,
        0x6d9d6122,
        0xfde5380c,
        0xa4beea44,
        0x4bdecfa9,
        0xf6bb4b60,
        0xbebfbc70,
        0x289b7ec6,
        0xeaa127fa,
        0xd4ef3085,
        0x04881d05,
        0xd9d4d039,
        0xe6db99e5,
        0x1fa27cf8,
        0xc4ac5665,
        0xf4292244,
        0x432aff97,
        0xab9423a7,
        0xfc93a039,
        0x655b59c3,
        0x8f0ccc92,
        0xffeff47d,
        0x85845dd1,
        0x6fa87e4f,
        0xfe2ce6e0,
        0xa3014314,
        0x4e0811a1,
        0xf7537e82,
        0xbd3af235,
        0x2ad7d2bb,
        0xeb86d391,
    }

    local S = {
        7,
        12,
        17,
        22,
        7,
        12,
        17,
        22,
        7,
        12,
        17,
        22,
        7,
        12,
        17,
        22,
        5,
        9,
        14,
        20,
        5,
        9,
        14,
        20,
        5,
        9,
        14,
        20,
        5,
        9,
        14,
        20,
        4,
        11,
        16,
        23,
        4,
        11,
        16,
        23,
        4,
        11,
        16,
        23,
        4,
        11,
        16,
        23,
        6,
        10,
        15,
        21,
        6,
        10,
        15,
        21,
        6,
        10,
        15,
        21,
        6,
        10,
        15,
        21,
    }

    local msg_len = #s
    local bit_len = msg_len * 8
    local pad_len = (56 - ((msg_len + 1) % 64)) % 64

    s = s .. "\128" .. string.rep("\0", pad_len)

    local low = bit_len & 0xffffffff
    local high = math.floor(bit_len / 4294967296) & 0xffffffff
    s = s .. le_bytes(low) .. le_bytes(high)

    local a0 = 0x67452301
    local b0 = 0xefcdab89
    local c0 = 0x98badcfe
    local d0 = 0x10325476

    for offset = 1, #s, 64 do
        local M = {}

        for i = 0, 15 do
            M[i] = le32(s, offset + i * 4)
        end

        local A = a0
        local B = b0
        local C = c0
        local D = d0

        for i = 0, 63 do
            local F
            local g

            if i < 16 then
                F = (B & C) | (~B & D)
                g = i
            elseif i < 32 then
                F = (D & B) | (~D & C)
                g = (5 * i + 1) % 16
            elseif i < 48 then
                F = B ~ C ~ D
                g = (3 * i + 5) % 16
            else
                F = C ~ (B | ~D)
                g = (7 * i) % 16
            end

            F = add(F, A, K[i + 1], M[g])

            A, D, C, B = D, C, B, add(B, rol(F, S[i + 1]))
        end

        a0 = add(a0, A)
        b0 = add(b0, B)
        c0 = add(c0, C)
        d0 = add(d0, D)
    end

    local function hex_le(x)
        return string.format("%02x%02x%02x%02x", x & 0xff, (x >> 8) & 0xff, (x >> 16) & 0xff, (x >> 24) & 0xff)
    end

    return hex_le(a0) .. hex_le(b0) .. hex_le(c0) .. hex_le(d0)
end

tools.log = log
tools.logf = logf
tools.is_editor_active = is_editor_active
tools.get_current_status = get_current_status
tools.base64_decode = base64_decode
tools.md5 = md5

return tools;
