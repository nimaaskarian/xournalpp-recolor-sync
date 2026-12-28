-- Parses and validates the recolor-sync JSON configuration.

local json = require("json")

local M = {}

-- Canonical field names. The XML names / nested "recolor" object are accepted as aliases.
local FIELDS = { "enabled", "sidebar", "dark", "light" }

local function is_array(value)
    local count = 0
    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
            return false
        end
        count = count + 1
    end
    return count == #value and count > 0
end

local function parse_hex(text)
    -- 0x... is read as a plain 0xAARRGGBB integer literal (no implicit alpha).
    local literal = text:match("^0[xX](%x+)$")
    if literal then
        if #literal > 8 then
            return nil
        end
        return tonumber(literal, 16)
    end

    local hex = text:match("^#(%x+)$")
    if not hex then
        return nil
    end

    if #hex == 3 then
        -- #RGB -> 0xFFRRGGBB
        local r = tonumber(hex:sub(1, 1), 16) * 17
        local g = tonumber(hex:sub(2, 2), 16) * 17
        local b = tonumber(hex:sub(3, 3), 16) * 17
        return 0xFF000000 + r * 0x10000 + g * 0x100 + b
    elseif #hex == 6 then
        -- #RRGGBB -> 0xFFRRGGBB
        return 0xFF000000 + tonumber(hex, 16)
    elseif #hex == 8 then
        -- #AARRGGBB, matching Xournal++'s own color serialization.
        return tonumber(hex, 16)
    end
    return nil
end

local function check_byte(value, what)
    if type(value) ~= "number" or value < 0 or value > 255 or value % 1 ~= 0 then
        return nil, what .. " must be an integer between 0 and 255"
    end
    return value
end

--- Convert a JSON color value to Xournal++'s 0xAARRGGBB integer.
--- Accepted forms:
---   "#RGB", "#RRGGBB", "#AARRGGBB", "0xAARRGGBB", decimal string/integer,
---   [r, g, b] or [r, g, b, a] (channels 0..255).
--- @return integer|nil color, string|nil error
function M.parse_color(value)
    local kind = type(value)

    if kind == "number" then
        if value < 0 or value > 4294967295 or value % 1 ~= 0 then
            return nil, "color number must be an integer in 0..4294967295 (0xAARRGGBB)"
        end
        return value
    elseif kind == "string" then
        local text = value:match("^%s*(.-)%s*$")
        local from_hex = parse_hex(text)
        if from_hex then
            return from_hex
        end
        if text:match("^%d+$") then
            local number = tonumber(text)
            if number and number >= 0 and number <= 4294967295 then
                return number
            end
        end
        return nil, "invalid color '" .. value .. "' (use #RRGGBB, #AARRGGBB, 0xAARRGGBB, or an integer)"
    elseif kind == "table" then
        if not is_array(value) or (#value ~= 3 and #value ~= 4) then
            return nil, "color array must be [r, g, b] or [r, g, b, a]"
        end
        local channels = {}
        local names = { "red", "green", "blue", "alpha" }
        for i = 1, #value do
            local channel, err = check_byte(value[i], names[i])
            if not channel then
                return nil, err
            end
            channels[i] = channel
        end
        local alpha = channels[4] or 255
        return channels[1] * 0x10000 + channels[2] * 0x100 + channels[3] + alpha * 0x1000000
    end

    return nil, "color must be a hex string, an integer, or an [r, g, b] array"
end

local function pick(sources, names)
    -- Earlier sources have higher priority; within a source, earlier names win.
    for _, source in ipairs(sources) do
        for _, name in ipairs(names) do
            local value = source[name]
            if value ~= nil and value ~= json.null then
                return value, name
            end
        end
    end
    return nil
end

--- Parse the JSON text into a table of recolor updates.
--- Only fields present in the JSON are returned; absent/null fields are left untouched.
--- @param text string
--- @return table|nil updates, string|nil error
--- updates = { enabled?: boolean, sidebar?: boolean, dark?: integer, light?: integer }
function M.parse(text)
    local decoded, err = json.decode(text)
    if decoded == nil then
        return nil, err
    end
    if type(decoded) ~= "table" or is_array(decoded) then
        return nil, "top-level JSON value must be an object"
    end

    local sources = {}
    local nested = decoded.recolor
    if nested ~= nil and nested ~= json.null then
        if type(nested) ~= "table" or is_array(nested) then
            return nil, "'recolor' must be an object"
        end
        sources[#sources + 1] = nested
    end
    -- Top-level fields win over the nested "recolor" object.
    table.insert(sources, 1, decoded)

    local updates = {}

    local enabled = pick(sources, { "enabled", "recolor.enabled", "recolor_enabled" })
    if enabled ~= nil then
        if type(enabled) ~= "boolean" then
            return nil, "field 'enabled' must be true or false"
        end
        updates.enabled = enabled
    end

    local sidebar = pick(sources, { "sidebar", "recolor.sidebar", "recolor_sidebar" })
    if sidebar ~= nil then
        if type(sidebar) ~= "boolean" then
            return nil, "field 'sidebar' must be true or false"
        end
        updates.sidebar = sidebar
    end

    for _, field in ipairs({ "dark", "light" }) do
        local value, used_name = pick(sources, { field, "recolor." .. field, "recolor_" .. field })
        if value ~= nil then
            local color, color_err = M.parse_color(value)
            if not color then
                return nil, ("field '%s' (%s): %s"):format(field, tostring(used_name), color_err)
            end
            updates[field] = color
        end
    end

    local any = false
    for _, field in ipairs(FIELDS) do
        if updates[field] ~= nil then
            any = true
            break
        end
    end
    if not any then
        return nil, "no recolor fields found (expected enabled, sidebar, dark, and/or light)"
    end

    return updates
end

return M
