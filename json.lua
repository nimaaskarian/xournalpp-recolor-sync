-- Minimal, dependency-free JSON decoder (RFC 8259) for the recolor sync plugin.
-- Compatible with Lua 5.1+ (tested with Lua 5.4 and 5.5).

local M = {}

M.null = setmetatable({}, { __tostring = function() return "null" end })

local function utf8_encode(codepoint)
    if codepoint < 0x80 then
        return string.char(codepoint)
    elseif codepoint < 0x800 then
        return string.char(
            0xC0 + math.floor(codepoint / 0x40),
            0x80 + (codepoint % 0x40)
        )
    elseif codepoint < 0x10000 then
        return string.char(
            0xE0 + math.floor(codepoint / 0x1000),
            0x80 + (math.floor(codepoint / 0x40) % 0x40),
            0x80 + (codepoint % 0x40)
        )
    elseif codepoint <= 0x10FFFF then
        return string.char(
            0xF0 + math.floor(codepoint / 0x40000),
            0x80 + (math.floor(codepoint / 0x1000) % 0x40),
            0x80 + (math.floor(codepoint / 0x40) % 0x40),
            0x80 + (codepoint % 0x40)
        )
    end
    return nil
end

local function is_digit(byte)
    return byte ~= nil and byte >= 48 and byte <= 57
end

-- Returns line and column (both 1-based) for an error position.
local function line_col(text, pos)
    local before = text:sub(1, math.max(0, pos - 1))
    local _, newlines = before:gsub("\n", "")
    local last_newline = before:match(".*()\n") or 0
    return newlines + 1, pos - last_newline
end

local function fail(text, pos, message)
    local line, col = line_col(text, pos)
    error(string.format("JSON error at line %d, column %d: %s", line, col, message), 0)
end

local function skip_whitespace(text, pos)
    local _, stop = text:find("^[ \t\r\n]*", pos)
    return stop + 1
end

local parse_value

local function parse_string(text, pos)
    -- pos points at the opening quote.
    local out = {}
    local i = pos + 1
    local len = #text

    while i <= len do
        local byte = text:byte(i)

        if byte == 34 then -- '"'
            return table.concat(out), i + 1
        elseif byte == 92 then -- '\'
            local escape = text:sub(i + 1, i + 1)
            if escape == '"' or escape == "\\" or escape == "/" then
                out[#out + 1] = escape
                i = i + 2
            elseif escape == "b" then
                out[#out + 1] = "\b"
                i = i + 2
            elseif escape == "f" then
                out[#out + 1] = "\f"
                i = i + 2
            elseif escape == "n" then
                out[#out + 1] = "\n"
                i = i + 2
            elseif escape == "r" then
                out[#out + 1] = "\r"
                i = i + 2
            elseif escape == "t" then
                out[#out + 1] = "\t"
                i = i + 2
            elseif escape == "u" then
                local hex = text:sub(i + 2, i + 5)
                if not hex:match("^%x%x%x%x$") then
                    fail(text, i, "invalid \\u escape (expected four hex digits)")
                end
                local codepoint = tonumber(hex, 16)

                -- Combine UTF-16 surrogate pairs.
                if codepoint >= 0xD800 and codepoint <= 0xDBFF then
                    local low_hex = text:sub(i + 6, i + 11):match("^\\u(%x%x%x%x)$")
                    if low_hex then
                        local low = tonumber(low_hex, 16)
                        if low >= 0xDC00 and low <= 0xDFFF then
                            codepoint = 0x10000 + (codepoint - 0xD800) * 0x400 + (low - 0xDC00)
                            i = i + 6
                        end
                    end
                end

                if codepoint >= 0xD800 and codepoint <= 0xDFFF then
                    fail(text, i, "unpaired UTF-16 surrogate in \\u escape")
                end

                local encoded = utf8_encode(codepoint)
                if not encoded then
                    fail(text, i, "Unicode code point out of range")
                end
                out[#out + 1] = encoded
                i = i + 6
            else
                fail(text, i, "invalid escape sequence '\\" .. escape .. "'")
            end
        elseif byte < 0x20 then
            fail(text, i, "unescaped control character in string")
        else
            -- Copy a run of ordinary characters at once.
            local run_end = text:find('["\\%z\1-\31]', i)
            if not run_end then
                out[#out + 1] = text:sub(i)
                i = len + 1
            else
                out[#out + 1] = text:sub(i, run_end - 1)
                i = run_end
            end
        end
    end

    fail(text, pos, "unterminated string")
end

local function parse_number(text, pos)
    local start = pos
    local i = pos
    local len = #text

    if text:byte(i) == 45 then -- '-'
        i = i + 1
    end

    local first = text:byte(i)
    if first == 48 then -- '0'
        i = i + 1
        if is_digit(text:byte(i)) then
            fail(text, i, "leading zeros are not allowed in numbers")
        end
    elseif is_digit(first) then
        i = i + 1
        while is_digit(text:byte(i)) do
            i = i + 1
        end
    else
        fail(text, i, "expected a digit in number")
    end

    if text:byte(i) == 46 then -- '.'
        i = i + 1
        if not is_digit(text:byte(i)) then
            fail(text, i, "expected a digit after decimal point")
        end
        while is_digit(text:byte(i)) do
            i = i + 1
        end
    end

    local exponent = text:byte(i)
    if exponent == 101 or exponent == 69 then -- 'e' or 'E'
        i = i + 1
        local sign = text:byte(i)
        if sign == 43 or sign == 45 then
            i = i + 1
        end
        if not is_digit(text:byte(i)) then
            fail(text, i, "expected a digit in exponent")
        end
        while is_digit(text:byte(i)) do
            i = i + 1
        end
    end

    local number_text = text:sub(start, i - 1)
    local number = tonumber(number_text)
    if number == nil then
        fail(text, start, "invalid number '" .. number_text .. "'")
    end
    return number, i
end

local function parse_array(text, pos)
    local result = {}
    local i = skip_whitespace(text, pos + 1)
    local len = #text

    if text:byte(i) == 93 then -- ']'
        return result, i + 1
    end

    while true do
        local value
        value, i = parse_value(text, i)
        result[#result + 1] = value
        i = skip_whitespace(text, i)

        local byte = text:byte(i)
        if byte == 93 then -- ']'
            return result, i + 1
        elseif byte == 44 then -- ','
            i = skip_whitespace(text, i + 1)
            if text:byte(i) == 93 then
                fail(text, i, "trailing comma in array")
            end
        elseif byte == nil then
            fail(text, len + 1, "unterminated array")
        else
            fail(text, i, "expected ',' or ']' in array")
        end
    end
end

local function parse_object(text, pos)
    local result = {}
    local i = skip_whitespace(text, pos + 1)
    local len = #text

    if text:byte(i) == 125 then -- '}'
        return result, i + 1
    end

    while true do
        if text:byte(i) ~= 34 then -- '"'
            fail(text, i, "expected a string key in object")
        end
        local key
        key, i = parse_string(text, i)
        i = skip_whitespace(text, i)

        if text:byte(i) ~= 58 then -- ':'
            fail(text, i, "expected ':' after object key")
        end
        i = skip_whitespace(text, i + 1)

        local value
        value, i = parse_value(text, i)
        result[key] = value
        i = skip_whitespace(text, i)

        local byte = text:byte(i)
        if byte == 125 then -- '}'
            return result, i + 1
        elseif byte == 44 then -- ','
            i = skip_whitespace(text, i + 1)
            if text:byte(i) == 125 then
                fail(text, i, "trailing comma in object")
            end
        elseif byte == nil then
            fail(text, len + 1, "unterminated object")
        else
            fail(text, i, "expected ',' or '}' in object")
        end
    end
end

parse_value = function(text, pos)
    local byte = text:byte(pos)
    if byte == 123 then -- '{'
        return parse_object(text, pos)
    elseif byte == 91 then -- '['
        return parse_array(text, pos)
    elseif byte == 34 then -- '"'
        return parse_string(text, pos)
    elseif byte == 116 then -- 't'
        if text:sub(pos, pos + 3) == "true" then
            return true, pos + 4
        end
        fail(text, pos, "invalid literal (expected 'true')")
    elseif byte == 102 then -- 'f'
        if text:sub(pos, pos + 4) == "false" then
            return false, pos + 5
        end
        fail(text, pos, "invalid literal (expected 'false')")
    elseif byte == 110 then -- 'n'
        if text:sub(pos, pos + 3) == "null" then
            return M.null, pos + 4
        end
        fail(text, pos, "invalid literal (expected 'null')")
    elseif byte == 45 or is_digit(byte) then
        return parse_number(text, pos)
    elseif byte == nil then
        fail(text, pos, "unexpected end of input")
    else
        fail(text, pos, string.format("unexpected character '%s'", text:sub(pos, pos)))
    end
end

local function parse_document(text)
    if text:sub(1, 3) == "\239\187\191" then
        text = text:sub(4)
    end
    local pos = skip_whitespace(text, 1)
    if pos > #text then
        fail(text, pos, "empty document")
    end
    local value
    value, pos = parse_value(text, pos)
    pos = skip_whitespace(text, pos)
    if pos <= #text then
        fail(text, pos, "trailing characters after JSON value")
    end
    return value
end

--- Decode a JSON document.
--- @param text string
--- @return any|nil value, string|nil error
function M.decode(text)
    if type(text) ~= "string" then
        return nil, "JSON error: input is not a string"
    end
    local ok, result = pcall(parse_document, text)
    if ok then
        return result
    end
    return nil, tostring(result)
end

return M
