-- Unit tests for json.lua, config.lua, settings_xml.lua and the pure helpers in
-- sync.lua. Run with Lua 5.4 and 5.5:
--   lua5.4 tests/run_unit.lua
--   lua5.5 tests/run_unit.lua

local script = arg[0] or "tests/run_unit.lua"
local root = script:match("^(.*)/[^/]+$") or "."
if root:match("^(.*)/tests$") then
    root = root:match("^(.*)/tests$")
end
package.path = root .. "/?.lua;" .. package.path

local json = require("json")
local config = require("config")
local settings_xml = require("settings_xml")
local sync = require("sync")

local passed, failed = 0, 0

local function deep_equal(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    for k, v in pairs(a) do
        if not deep_equal(v, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

local function show(value)
    if type(value) == "string" then
        return string.format("%q", value)
    elseif type(value) == "table" then
        local parts = {}
        for k, v in pairs(value) do
            parts[#parts + 1] = "[" .. show(k) .. "]=" .. show(v)
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    return tostring(value)
end

local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        io.write("ok   - " .. name .. "\n")
    else
        failed = failed + 1
        io.write("FAIL - " .. name .. "\n       " .. tostring(err) .. "\n")
    end
end

local function eq(actual, expected, message)
    if not deep_equal(actual, expected) then
        error((message or "values differ") .. "\n       expected: " .. show(expected)
            .. "\n       actual:   " .. show(actual), 2)
    end
end

local function truthy(value, message)
    if not value then
        error(message or "expected a truthy value", 2)
    end
end

local function contains(text, fragment)
    return type(text) == "string" and text:find(fragment, 1, true) ~= nil
end

-- ---------------------------------------------------------------------------
-- JSON decoder
-- ---------------------------------------------------------------------------

test("json: decodes objects, arrays and primitive values", function()
    local value, err = json.decode([[ {
        "string": "hello\nworld\t\"\\\/",
        "number": -12.5e2,
        "integer": 0,
        "true": true,
        "false": false,
        "null": null,
        "array": [1, "two", false, null, {"nested": [3]}],
        "unicode": "\u00e9 \u20ac \ud83d\ude00"
    } ]])
    truthy(value, err)
    eq(value.string, 'hello\nworld\t"\\/')
    eq(value.number, -1250)
    eq(value.integer, 0)
    eq(value["true"], true)
    eq(value["false"], false)
    eq(value["null"], json.null)
    eq(value.array, { 1, "two", false, json.null, { nested = { 3 } } })
    eq(value.unicode, "\195\169 \226\130\172 \240\159\152\128")
end)

test("json: accepts top-level scalars, BOM and surrounding whitespace", function()
    eq(json.decode(" true \n"), true)
    eq(json.decode("null"), json.null)
    eq(json.decode("-0.5"), -0.5)
    eq(json.decode('"x"'), "x")
    eq(json.decode("\239\187\191[1,2]"), { 1, 2 })
end)

test("json: last duplicate key wins", function()
    eq(json.decode('{"a":1,"a":2}'), { a = 2 })
end)

test("json: rejects malformed documents with line/column information", function()
    local bad = {
        "",
        "   ",
        "{",
        "[1,]",
        '{"a":1,}',
        '{"a" 1}',
        '{"a":}',
        "{1:2}",
        '"unterminated',
        '"bad\\xescape"',
        '"bad\\u12"',
        '"bad\\ud800"',
        "01",
        "1.",
        "1e",
        "--1",
        "tru",
        "nul",
        "[1] trailing",
        '"raw\nnewline"',
        '"\1"',
    }
    for _, text in ipairs(bad) do
        local value, err = json.decode(text)
        eq(value, nil, "should reject " .. show(text))
        truthy(err and err:find("JSON error", 1, true), "missing error for " .. show(text))
    end
end)

test("json: rejects non-string input", function()
    local value, err = json.decode(nil)
    eq(value, nil)
    truthy(err)
end)

-- ---------------------------------------------------------------------------
-- Config parser
-- ---------------------------------------------------------------------------

test("config: canonical object with all fields", function()
    local updates, err = config.parse([[{
        "enabled": true, "sidebar": false,
        "dark": "#FF202020", "light": [245, 245, 245]
    }]])
    truthy(updates, err)
    eq(updates, { enabled = true, sidebar = false, dark = 0xFF202020, light = 0xFFF5F5F5 })
end)

test("config: every color format", function()
    local cases = {
        ['"#abc"'] = 0xFFAABBCC,
        ['"#112233"'] = 0xFF112233,
        ['"#80112233"'] = 0x80112233,
        ['"0x80112233"'] = 0x80112233,
        ['"0X112233"'] = 0x00112233,
        ['"4293845205"'] = 4293845205,
        ['4293845205'] = 4293845205,
        ['"  #112233  "'] = 0xFF112233,
        ["[17, 34, 51]"] = 0xFF112233,
        ["[17, 34, 51, 128]"] = 0x80112233,
    }
    for literal, expected in pairs(cases) do
        local updates, err = config.parse('{"dark": ' .. literal .. '}')
        truthy(updates, "color " .. literal .. ": " .. tostring(err))
        eq(updates.dark, expected, "color " .. literal)
    end
end)

test("config: partial config returns only provided fields", function()
    local updates, err = config.parse('{"sidebar": true}')
    truthy(updates, err)
    eq(updates, { sidebar = true })
end)

test("config: null and absent fields are ignored", function()
    local updates, err = config.parse('{"enabled": null, "dark": null, "light": "#fff"}')
    truthy(updates, err)
    eq(updates, { light = 0xFFFFFFFF })
end)

test("config: nested recolor, dotted and underscore aliases; top level wins", function()
    local updates, err = config.parse([[{
        "recolor": {"enabled": true, "dark": "#111111", "light": "#222222", "sidebar": true},
        "recolor.dark": "#333333",
        "light": "#444444",
        "recolor_sidebar": false
    }]])
    truthy(updates, err)
    eq(updates, { enabled = true, sidebar = false, dark = 0xFF333333, light = 0xFF444444 })

    local nested, nested_err = config.parse('{"recolor.enabled": true, "recolor_dark": [1,2,3]}')
    truthy(nested, nested_err)
    eq(nested, { enabled = true, dark = 0xFF010203 })
end)

test("config: unknown fields are ignored", function()
    local updates, err = config.parse('{"_comment": "hi", "whatever": {"x": 1}, "enabled": false}')
    truthy(updates, err)
    eq(updates, { enabled = false })
end)

test("config: rejects invalid documents and field values", function()
    local bad = {
        '{"enabled": "yes"}',
        '{"sidebar": 1}',
        '{"dark": "#12"}',
        '{"dark": "#1234"}',
        '{"dark": "#GGGGGG"}',
        '{"dark": "not-a-color"}',
        '{"dark": -1}',
        '{"dark": 4294967296}',
        '{"dark": 1.5}',
        '{"dark": [1, 2]}',
        '{"dark": [1, 2, 3, 4, 5]}',
        '{"dark": [1, 2, 300]}',
        '{"dark": [1, 2, 3.5]}',
        '{"dark": true}',
        '{"enabled": null}',
        '{}',
        '{"_comment": "only metadata"}',
        '[]',
        '"hello"',
        'null',
        '{"recolor": []}',
        '{"recolor": "x"}',
        '{invalid',
    }
    for _, text in ipairs(bad) do
        local updates, err = config.parse(text)
        eq(updates, nil, "should reject " .. text)
        truthy(err, "missing error for " .. text)
    end
end)

-- ---------------------------------------------------------------------------
-- settings.xml patcher
-- ---------------------------------------------------------------------------

local SAMPLE_SETTINGS = [[<?xml version="1.0" encoding="UTF-8"?>
<!-- comment with <property name="recolor.enabled" value="false"/> inside -->
<settings>
  <property name="theme" value="dark"/>
  <property name="recolor.enabled" value="false"/>
  <property name="recolor.sidebar" value="false"/>
  <property name="recolor.dark" value="0"/>
  <property name="recolor.light" value="0"/>
  <property name="view.mode" value="1"/>
</settings>
]]

test("settings_xml: updates existing recolor properties and preserves everything else", function()
    local xml, changed, err = settings_xml.patch(SAMPLE_SETTINGS, {
        enabled = true,
        sidebar = true,
        dark = 0xFF202020,
        light = 0xFFF5F5F5,
    })
    truthy(xml, err)
    eq(changed, true)
    truthy(contains(xml, '<property name="recolor.enabled" value="true"/>'))
    truthy(contains(xml, '<property name="recolor.sidebar" value="true"/>'))
    truthy(contains(xml, '<property name="recolor.dark" value="4280295456"/>'))
    truthy(contains(xml, '<property name="recolor.light" value="4294309365"/>'))
    truthy(contains(xml, '<!-- comment with <property name="recolor.enabled" value="false"/> inside -->'))
    truthy(contains(xml, '<property name="theme" value="dark"/>'))
    truthy(contains(xml, '<property name="view.mode" value="1"/>'))

    local again, changed_again, err_again = settings_xml.patch(xml, {
        enabled = true,
        sidebar = true,
        dark = 0xFF202020,
        light = 0xFFF5F5F5,
    })
    truthy(again, err_again)
    eq(changed_again, false)
    eq(again, xml)
end)

test("settings_xml: partial updates only touch requested keys", function()
    local xml, changed, err = settings_xml.patch(SAMPLE_SETTINGS, { dark = 0x80112233 })
    truthy(xml, err)
    eq(changed, true)
    truthy(contains(xml, '<property name="recolor.enabled" value="false"/>'))
    truthy(contains(xml, '<property name="recolor.sidebar" value="false"/>'))
    truthy(contains(xml, '<property name="recolor.dark" value="2148606515"/>'))
    truthy(contains(xml, '<property name="recolor.light" value="0"/>'))
end)

test("settings_xml: no-op when values already match", function()
    local xml, changed, err = settings_xml.patch(SAMPLE_SETTINGS, {
        enabled = false, sidebar = false, dark = 0, light = 0,
    })
    eq(err, nil)
    eq(changed, false)
    eq(xml, SAMPLE_SETTINGS)
end)

test("settings_xml: inserts missing properties before </settings>", function()
    local input = '<?xml version="1.0"?>\n<settings>\n  <property name="theme" value="light"/>\n</settings>\n'
    local xml, changed, err = settings_xml.patch(input, { enabled = true, light = 0xFF010203 })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, '<?xml version="1.0"?>\n<settings>\n  <property name="theme" value="light"/>\n'
        .. '  <property name="recolor.enabled" value="true"/>\n'
        .. '  <property name="recolor.light" value="4278256131"/>\n'
        .. '</settings>\n')
end)

test("settings_xml: inserts missing properties into inline <settings>", function()
    local xml, changed, err = settings_xml.patch("<settings><property name='a' value='b'/></settings>", { dark = 1 })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, "<settings><property name='a' value='b'/>\n  <property name=\"recolor.dark\" value=\"1\"/>\n</settings>")
end)

test("settings_xml: expands self-closing <settings/>", function()
    local xml, changed, err = settings_xml.patch('<?xml version="1.0"?>\n<settings/>\n', { enabled = true, dark = 5 })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, '<?xml version="1.0"?>\n<settings>\n  <property name="recolor.enabled" value="true"/>\n'
        .. '  <property name="recolor.dark" value="5"/>\n</settings>\n')
end)

test("settings_xml: self-closing settings with attributes and whitespace", function()
    local xml, changed, err = settings_xml.patch("  <settings version='2' />  ", { sidebar = true })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, "  <settings>\n  <property name=\"recolor.sidebar\" value=\"true\"/>\n</settings>  ")
end)

test("settings_xml: handles single quotes, attribute order, spaces and duplicates", function()
    local input = [[<settings>
  <property value='false' name='recolor.enabled'></property>
  <property name = "recolor.enabled" value = "false" />
  <property name="recolor.dark" />
  <property value="7" name="recolor.light"/>
</settings>]]
    local xml, changed, err = settings_xml.patch(input, {
        enabled = true, dark = 42, light = 8,
    })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, [[<settings>
  <property value='true' name='recolor.enabled'></property>
  <property name = "recolor.enabled" value = "true" />
  <property name="recolor.dark" value="42"/>
  <property value="8" name="recolor.light"/>
</settings>]])
end)

test("settings_xml: finds name attribute after other attributes and via entities", function()
    local input = '<settings>\n  <property value="old" name="recolor&#46;dark"/>\n</settings>'
    local xml, changed, err = settings_xml.patch(input, { dark = 9 })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, '<settings>\n  <property value="9" name="recolor&#46;dark"/>\n</settings>')
end)

test("settings_xml: skips comments, CDATA, processing instructions and doctypes", function()
    local input = [==[<?xml version="1.0"?>
<!DOCTYPE settings [
  <!ELEMENT settings ANY>
  <!-- <property name="recolor.dark" value="1"/> -->
]>
<settings>
  <property name="x" value="a > b"/>
  <![CDATA[<property name="recolor.dark" value="99"/>]]>
  <?pi <property name="recolor.dark" value="98"/>?>
  <property name="recolor.dark" value="0"/>
</settings>]==]
    local xml, changed, err = settings_xml.patch(input, { dark = 77 })
    truthy(xml, err)
    eq(changed, true)
    truthy(contains(xml, '<!-- <property name="recolor.dark" value="1"/> -->'))
    truthy(contains(xml, '<![CDATA[<property name="recolor.dark" value="99"/>]]>'))
    truthy(contains(xml, '<?pi <property name="recolor.dark" value="98"/>?>'))
    truthy(contains(xml, '<property name="recolor.dark" value="77"/>'))
end)

test("settings_xml: handles CRLF line endings when appending", function()
    local input = "<settings>\r\n  <property name=\"a\" value=\"b\"/>\r\n</settings>\r\n"
    local xml, changed, err = settings_xml.patch(input, { enabled = true })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, "<settings>\r\n  <property name=\"a\" value=\"b\"/>\r\n"
        .. "  <property name=\"recolor.enabled\" value=\"true\"/>\r\n</settings>\r\n")
end)

test("settings_xml: handles > inside quoted attribute values", function()
    local input = '<settings>\n  <property name="note" value="a > b < c"/>\n  <property name="recolor.light" value="0"/>\n</settings>'
    local xml, changed, err = settings_xml.patch(input, { light = 1 })
    truthy(xml, err)
    eq(changed, true)
    eq(xml, '<settings>\n  <property name="note" value="a > b < c"/>\n  <property name="recolor.light" value="1"/>\n</settings>')
end)

test("settings_xml: rejects malformed XML and invalid input", function()
    local bad = {
        "",
        "<other/>",
        "<settings>",
        "<settings><!-- unterminated",
        "<settings><![CDATA[unterminated</settings>",
        "<?xml unterminated",
        "<settings><property name='x' value='1'></settings>",
        "<!DOCTYPE settings [ unterminated",
        "<settings><property name='recolor.enabled' value='true' /></set",
    }
    for _, input in ipairs(bad) do
        local xml, _, err = settings_xml.patch(input, { enabled = true })
        eq(xml, nil, "should reject " .. show(input))
        truthy(err, "missing error for " .. show(input))
    end
    local xml, _, err = settings_xml.patch(nil, {})
    eq(xml, nil)
    truthy(err)
    xml, _, err = settings_xml.patch("<settings/>", "nope")
    eq(xml, nil)
    truthy(err)
end)

test("settings_xml: malformed attribute syntax does not hang", function()
    -- Unterminated attribute value inside a property tag: must return, not spin forever.
    local xml, _, err = settings_xml.patch([[<settings><property name="recolor.enabled" value=true/></settings>]], { enabled = true })
    -- It is malformed, so either a clean error or a conservative result is fine; the point is termination.
    eq(type(err) == "nil" or type(xml) == "nil", true)
end)

-- ---------------------------------------------------------------------------
-- sync.lua helpers
-- ---------------------------------------------------------------------------

local function sh(command)
    local a, _, c = os.execute(command)
    if type(a) == "number" then
        return a == 0
    end
    return a == true and (c == nil or c == 0)
end

local function capture(command)
    local pipe = assert(io.popen(command .. " 2>&1", "r"))
    local output = pipe:read("*a")
    pipe:close()
    return output
end

test("sync: shell_quote handles single quotes and spaces", function()
    eq(sync.shell_quote("simple"), "'simple'")
    eq(sync.shell_quote("a b"), "'a b'")
    eq(sync.shell_quote("it's"), "'it'\\''s'")
end)

test("sync: expand_user expands ~", function()
    local home = os.getenv("HOME")
    eq(sync.expand_user("~"), home)
    eq(sync.expand_user("~/x"), home .. "/x")
    eq(sync.expand_user("~other/x"), "~other/x")
    eq(sync.expand_user("/abs/path"), "/abs/path")
end)

test("sync: default_paths uses XDG layout", function()
    local paths = sync.default_paths()
    truthy(paths.settings:match("/xournalpp/settings%.xml$"))
    truthy(paths.config:match("/xournalpp/plugin%-settings/xournalpp%-recolor%-sync/recolor%.json$"))
    truthy(paths.state_dir:match("/xournalpp/plugin%-state/xournalpp%-recolor%-sync$"))
    truthy(paths.data_dir:match("/xournalpp/plugin%-data/xournalpp%-recolor%-sync$"))
end)

test("sync: getpid returns a live numeric pid", function()
    local pid = sync.getpid()
    truthy(tostring(pid):match("^%d+$"), "pid is numeric")
    truthy(sync.file_exists("/proc/" .. pid .. "/comm"), "pid exists")
end)

test("sync: PID validation rejects bad pids and non-Xournal++ processes", function()
    local ok, msg = sync.validate_xournalpp_pid("abc")
    eq(ok, false)
    truthy(msg)
    ok, msg = sync.validate_xournalpp_pid(0)
    eq(ok, false)
    ok, msg = sync.validate_xournalpp_pid(sync.getpid())
    eq(ok, false, "test runner is not xournalpp")
    truthy(contains(msg, "not xournalpp"))
    ok, msg = sync.validate_xournalpp_pid(999999999)
    eq(ok, false)
    truthy(contains(msg, "not running"))
end)

test("sync: describe_updates formats booleans and hex colors", function()
    eq(sync.describe_updates({ enabled = true, sidebar = false, dark = 0xFF010203, light = 1 }),
        "enabled=true, sidebar=false, dark=#FF010203, light=#00000001")
    eq(sync.describe_updates({ light = 0x80112233 }), "light=#80112233")
    eq(sync.describe_updates({}), "")
end)

test("sync: atomic_write writes contents and preserves permissions", function()
    local dir = capture("mktemp -d"):match("^%s*(.-)%s*$")
    truthy(dir and dir ~= "")
    local path = dir .. "/file.xml"
    truthy(sh("printf 'old' > " .. sync.shell_quote(path) .. " && chmod 640 " .. sync.shell_quote(path)))
    local ok, err = sync.atomic_write(path, "new contents\n")
    truthy(ok, err)
    eq(sync.read_file(path), "new contents\n")
    local mode = capture("stat -c %a -- " .. sync.shell_quote(path)):match("^%s*(.-)%s*$")
    eq(mode, "640")
    eq(capture("ls -A " .. sync.shell_quote(dir)), "file.xml\n")
    sh("rm -rf -- " .. sync.shell_quote(dir))
end)

test("sync: apply patches settings through a symlink and leaves the symlink intact", function()
    local dir = capture("mktemp -d"):match("^%s*(.-)%s*$")
    truthy(dir and dir ~= "")
    local real_dir = dir .. "/real"
    local real_file = real_dir .. "/settings.xml"
    local link = dir .. "/settings.xml"
    local cfg = dir .. "/recolor.json"

    truthy(sh("mkdir -p " .. sync.shell_quote(real_dir)))
    truthy(sh("cat > " .. sync.shell_quote(real_file) .. " <<'EOF'\n"
        .. "<settings>\n  <property name=\"recolor.enabled\" value=\"false\"/>\n  <property name=\"recolor.dark\" value=\"0\"/>\n</settings>\nEOF\n"))
    truthy(sh("ln -s " .. sync.shell_quote(real_file) .. " " .. sync.shell_quote(link)))
    truthy(sh("cat > " .. sync.shell_quote(cfg) .. " <<'EOF'\n{\"enabled\": true, \"dark\": \"#80112233\"}\nEOF\n"))

    local result, err = sync.apply(cfg, link)
    truthy(result, err)
    eq(result.changed, true)
    eq(result.resolved_settings, sync.resolve_path(real_file))
    eq(result.reloaded_via, nil)
    eq(result.ui_error, nil)
    eq(result.reload_skipped, nil)
    eq(result.updates, { enabled = true, dark = 0x80112233 })

    truthy(sh("test -L " .. sync.shell_quote(link)), "settings.xml must remain a symlink")
    local written = sync.read_file(real_file)
    truthy(contains(written, '<property name="recolor.enabled" value="true"/>'))
    truthy(contains(written, '<property name="recolor.dark" value="2148606515"/>'))

    local again, again_err = sync.apply(cfg, link)
    truthy(again, again_err)
    eq(again.changed, false)

    truthy(sh("cat > " .. sync.shell_quote(cfg) .. " <<'EOF'\n{not json}\nEOF\n"))
    local bad, bad_err = sync.apply(cfg, link)
    eq(bad, nil)
    truthy(contains(bad_err, "invalid config"))
    eq(sync.read_file(real_file), written, "settings must stay unchanged after invalid config")

    sh("rm -rf -- " .. sync.shell_quote(dir))
end)

test("sync: apply reports missing config and missing settings as errors", function()
    local dir = capture("mktemp -d"):match("^%s*(.-)%s*$")
    local result, err = sync.apply(dir .. "/missing.json", dir .. "/missing.xml")
    eq(result, nil)
    truthy(contains(err, "cannot read config"))

    local cfg = dir .. "/recolor.json"
    truthy(sh("printf '{\"enabled\": true}' > " .. sync.shell_quote(cfg)))
    result, err = sync.apply(cfg, dir .. "/missing.xml")
    eq(result, nil)
    truthy(contains(err, "cannot read settings"))
    sh("rm -rf -- " .. sync.shell_quote(dir))
end)

test("sync: apply with a non-Xournal++ pid still saves but skips reload", function()
    local dir = capture("mktemp -d"):match("^%s*(.-)%s*$")
    local cfg = dir .. "/recolor.json"
    local settings = dir .. "/settings.xml"
    truthy(sh("printf '{\"enabled\": true}' > " .. sync.shell_quote(cfg)))
    truthy(sh("printf '<settings>\\n  <property name=\"recolor.enabled\" value=\"false\"/>\\n</settings>\\n' > "
        .. sync.shell_quote(settings)))
    local result, err = sync.apply(cfg, settings, { pid = sync.getpid() })
    truthy(result, err)
    eq(result.changed, true)
    eq(result.reloaded_via, nil)
    truthy(contains(result.reload_skipped, "not xournalpp"))
    truthy(contains(sync.read_file(settings), 'value="true"'))
    sh("rm -rf -- " .. sync.shell_quote(dir))
end)

io.write(("\n%d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
