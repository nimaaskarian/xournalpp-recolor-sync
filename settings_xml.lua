-- Pure Lua patcher for Xournal++'s settings.xml.
--
-- It deliberately only touches the <property name="recolor.*" .../> elements (or
-- appends missing ones before </settings>), leaving every other byte of the file
-- intact. This avoids a dependency on an XML library, which the embedded Lua
-- runtime does not provide.

local M = {}

local KEY_ORDER = { "enabled", "sidebar", "dark", "light" }

local function xml_escape(text)
    return (tostring(text):gsub("&", "&amp;"):gsub('"', "&quot;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end

local function xml_unescape(text)
    text = text:gsub("&#x(%x+);", function(hex)
        local code = tonumber(hex, 16)
        return code and code <= 127 and string.char(code) or ""
    end)
    text = text:gsub("&#(%d+);", function(dec)
        local code = tonumber(dec, 10)
        return code and code <= 127 and string.char(code) or ""
    end)
    text = text:gsub("&quot;", '"')
    text = text:gsub("&apos;", "'")
    text = text:gsub("&lt;", "<")
    text = text:gsub("&gt;", ">")
    text = text:gsub("&amp;", "&")
    return text
end

local function serialize_value(key, value)
    if key == "enabled" or key == "sidebar" then
        return value and "true" or "false"
    end
    return string.format("%d", value)
end

-- Find the '>' that closes a tag starting at `start`, respecting quoted attribute values.
local function find_tag_end(xml, start)
    local i = start + 1
    local quote = nil
    local len = #xml

    while i <= len do
        local c = xml:sub(i, i)
        if quote then
            if c == quote then
                quote = nil
            end
        elseif c == '"' or c == "'" then
            quote = c
        elseif c == ">" then
            return i
        end
        i = i + 1
    end
    return nil
end

-- Find the end of a <!DOCTYPE ...> style declaration, including an optional
-- bracketed internal subset.
local function find_declaration_end(xml, start)
    local i = start + 2
    local quote = nil
    local bracket_depth = 0
    local len = #xml

    while i <= len do
        local c = xml:sub(i, i)
        if quote then
            if c == quote then
                quote = nil
            end
        elseif c == '"' or c == "'" then
            quote = c
        elseif c == "[" then
            bracket_depth = bracket_depth + 1
        elseif c == "]" then
            if bracket_depth > 0 then
                bracket_depth = bracket_depth - 1
            end
        elseif c == ">" and bracket_depth == 0 then
            return i
        end
        i = i + 1
    end
    return nil
end

-- Parse the attributes of a start tag spanning [start, finish] (1-based, inclusive).
-- Returns name, attrs, self_closing.
local function parse_start_tag(xml, start, finish)
    local i = start + 1
    local len = finish - 1 -- last character before '>'

    while i <= len and not xml:sub(i, i):match("[%s/>]") do
        i = i + 1
    end
    local name = xml:sub(start + 1, i - 1)

    local attrs = {}
    local self_closing = false

    while i <= finish do
        while i <= finish and xml:sub(i, i):match("%s") do
            i = i + 1
        end
        if i > finish then
            break
        end
        local c = xml:sub(i, i)
        if c == ">" then
            break
        elseif c == "/" then
            self_closing = true
            i = i + 1
        else
            local name_start = i
            while i <= finish and not xml:sub(i, i):match("[%s=/>]") do
                i = i + 1
            end
            local attr_name = xml:sub(name_start, i - 1)
            if attr_name == "" then
                -- Malformed attribute syntax; skip the character so we cannot loop forever.
                i = i + 1
            end
            while i <= finish and xml:sub(i, i):match("%s") do
                i = i + 1
            end
            if xml:sub(i, i) == "=" then
                i = i + 1
                while i <= finish and xml:sub(i, i):match("%s") do
                    i = i + 1
                end
                local quote = xml:sub(i, i)
                if quote == '"' or quote == "'" then
                    local value_start = i + 1
                    local value_end = xml:find(quote, value_start, true)
                    if value_end and value_end <= finish then
                        attrs[#attrs + 1] = {
                            name = attr_name,
                            value = xml_unescape(xml:sub(value_start, value_end - 1)),
                            value_start = value_start,
                            value_end = value_end - 1, -- inclusive, inside the quotes
                            quote = quote,
                        }
                        i = value_end + 1
                    else
                        break
                    end
                end
            end
        end
    end

    return name, attrs, self_closing
end

local function find_attr(attrs, wanted)
    for _, attr in ipairs(attrs) do
        if attr.name == wanted then
            return attr
        end
    end
    return nil
end

--- Patch recolor settings in a settings.xml string.
---
--- @param xml string contents of settings.xml
--- @param updates table subset of { enabled=boolean, sidebar=boolean, dark=integer, light=integer }
--- @return string|nil new_xml, boolean changed, string|nil error
function M.patch(xml, updates)
    if type(xml) ~= "string" then
        return nil, false, "settings.xml contents must be a string"
    end
    if type(updates) ~= "table" then
        return nil, false, "updates must be a table"
    end

    local replacements = {} -- { start, finish (exclusive), text }
    local found = {}
    local settings_close_start = nil
    local settings_open = nil -- { start, finish, self_closing }
    local tag_stack = {} -- open element names, for basic well-formedness checks
    local pos = 1
    local len = #xml

    while pos <= len do
        local lt = xml:find("<", pos, true)
        if not lt then
            break
        end
        local i = lt

        if xml:sub(i, i + 3) == "<!--" then
            local close = xml:find("-->", i + 4, true)
            if not close then
                return nil, false, "settings.xml has an unterminated comment"
            end
            pos = close + 3
        elseif xml:sub(i, i + 8) == "<![CDATA[" then
            local close = xml:find("]]>", i + 9, true)
            if not close then
                return nil, false, "settings.xml has an unterminated CDATA section"
            end
            pos = close + 3
        elseif xml:sub(i, i + 1) == "<?" then
            local close = xml:find("?>", i + 2, true)
            if not close then
                return nil, false, "settings.xml has an unterminated processing instruction"
            end
            pos = close + 2
        elseif xml:sub(i, i + 1) == "<!" then
            local close = find_declaration_end(xml, i)
            if not close then
                return nil, false, "settings.xml has an unterminated declaration"
            end
            pos = close + 1
        else
            local finish = find_tag_end(xml, i)
            if not finish then
                return nil, false, "settings.xml has an unterminated tag"
            end

            if xml:sub(i, i + 1) == "</" then
                local inner = xml:sub(i + 2, finish - 1)
                local name = inner:match("^%s*([^%s>]+)%s*$")
                if not name then
                    return nil, false, "settings.xml has an invalid closing tag"
                end
                if #tag_stack == 0 or tag_stack[#tag_stack] ~= name then
                    local expected = #tag_stack > 0 and ("</" .. tag_stack[#tag_stack] .. ">") or "no open element"
                    return nil, false, ("settings.xml has a mismatched closing tag </%s> (expected %s)"):format(
                        name, expected)
                end
                tag_stack[#tag_stack] = nil
                if name == "settings" then
                    settings_close_start = i
                end
            else
                local name, attrs, self_closing = parse_start_tag(xml, i, finish)
                if name == "" then
                    return nil, false, "settings.xml has an empty element name"
                end
                if not self_closing then
                    tag_stack[#tag_stack + 1] = name
                end
                if name == "settings" then
                    settings_open = { start = i, finish = finish, self_closing = self_closing }
                elseif name == "property" then
                    local name_attr = find_attr(attrs, "name")
                    local key = name_attr and name_attr.value:match("^recolor%.([%w_]+)$")
                    if key and updates[key] ~= nil and (key == "enabled" or key == "sidebar"
                        or key == "dark" or key == "light") then
                        found[key] = true
                        local new_value = serialize_value(key, updates[key])
                        local value_attr = find_attr(attrs, "value")
                        if value_attr then
                            if value_attr.value ~= new_value then
                                replacements[#replacements + 1] = {
                                    start = value_attr.value_start,
                                    finish = value_attr.value_end + 1,
                                    text = xml_escape(new_value),
                                }
                            end
                        else
                            local insert_at = self_closing and (finish - 1) or finish
                            local text = 'value="' .. xml_escape(new_value) .. '"'
                            -- Keep exactly one space before the new attribute.
                            local before = xml:sub(insert_at - 1, insert_at - 1)
                            if before ~= "" and not before:match("%s") then
                                text = " " .. text
                            end
                            replacements[#replacements + 1] = {
                                start = insert_at,
                                finish = insert_at,
                                text = text,
                            }
                        end
                    end
                end
            end
            pos = finish + 1
        end
    end

    if #tag_stack > 0 then
        return nil, false, ("settings.xml has an unclosed <%s> element"):format(tag_stack[#tag_stack])
    end

    local missing = {}
    for _, key in ipairs(KEY_ORDER) do
        if updates[key] ~= nil and not found[key] then
            missing[#missing + 1] = key
        end
    end

    if not settings_close_start then
        if settings_open and settings_open.self_closing then
            local newline = xml:find("\r\n", 1, true) and "\r\n" or "\n"
            local lines = { "<settings>" }
            for _, key in ipairs(missing) do
                lines[#lines + 1] = ('  <property name="recolor.%s" value="%s"/>'):format(
                    key, serialize_value(key, updates[key]))
            end
            lines[#lines + 1] = "</settings>"
            replacements[#replacements + 1] = {
                start = settings_open.start,
                finish = settings_open.finish + 1,
                text = table.concat(lines, newline),
            }
            missing = {}
        else
            return nil, false, "settings.xml has no <settings> root element"
        end
    end

    if #missing > 0 then
        local newline = xml:find("\r\n", 1, true) and "\r\n" or "\n"
        local snippet = {}
        for _, key in ipairs(missing) do
            snippet[#snippet + 1] = ('  <property name="recolor.%s" value="%s"/>'):format(
                key, serialize_value(key, updates[key])) .. newline
        end
        local before = xml:sub(settings_close_start - 1, settings_close_start - 1)
        local text = table.concat(snippet)
        if before ~= "" and before ~= "\n" then
            text = newline .. text
        end
        replacements[#replacements + 1] = {
            start = settings_close_start,
            finish = settings_close_start,
            text = text,
        }
    end

    if #replacements == 0 then
        return xml, false
    end

    table.sort(replacements, function(a, b)
        if a.start == b.start then
            return a.finish < b.finish
        end
        return a.start < b.start
    end)

    local out = {}
    local cursor = 1
    for _, replacement in ipairs(replacements) do
        if replacement.start < cursor then
            return nil, false, "settings.xml has overlapping XML constructs"
        end
        out[#out + 1] = xml:sub(cursor, replacement.start - 1)
        out[#out + 1] = replacement.text
        cursor = replacement.finish
    end
    out[#out + 1] = xml:sub(cursor)

    local result = table.concat(out)
    return result, result ~= xml
end

return M
