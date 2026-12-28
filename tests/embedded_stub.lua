-- Embedded-mode callback test driven by tests/run_embedded_stub.sh.
-- Usage: lua tests/embedded_stub.lua <plugin-root> <tmp-dir> <fake-xournalpp-pid>

local root, tmp, fake_pid = arg[1], arg[2], arg[3]
local failed = 0
local function check(condition, description)
    if condition then
        io.write("ok   - " .. description .. "\n")
    else
        failed = failed + 1
        io.write("FAIL - " .. description .. "\n")
    end
end

local config_dir = tmp .. "/config/xournalpp/plugin-settings/xournalpp-recolor-sync"
local state_dir = tmp .. "/state/xournalpp/plugin-state/xournalpp-recolor-sync"
local settings = tmp .. "/config/xournalpp/settings.xml"
local config = config_dir .. "/recolor.json"

local function read_file(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
end

local function contains(text, needle)
    return type(text) == "string" and text:find(needle, 1, true) ~= nil
end

local function write_file(path, text)
    local file = assert(io.open(path, "wb"))
    file:write(text)
    file:close()
end

local function sleep(seconds)
    os.execute("sleep " .. seconds)
end

local function wait_for(predicate, seconds)
    for _ = 1, (seconds or 6) * 20 do
        if predicate() then return true end
        sleep("0.05")
    end
    return false
end

local function process_gone(pid)
    local file = io.open("/proc/" .. pid .. "/comm", "rb")
    if not file then return true end
    file:close()
    return false
end

local registrations, dialogs = {}, {}
_G.app = {
    registerUi = function(options) registrations[#registrations + 1] = options end,
    getFolder = function(kind)
        if kind == "config" then return config_dir end
        if kind == "state" then return state_dir end
        return tmp .. "/" .. kind
    end,
    openDialog = function(message, options, callback, is_error)
        dialogs[#dialogs + 1] = { message = message, options = options, callback = callback, is_error = is_error }
    end,
}

local M = dofile(root .. "/main.lua")
local sync = require("sync")

check(type(M) == "table" and M.plugin_dir ~= nil, "dofile(main.lua) returns the embedded module")
check(type(_G.initUi) == "function", "initUi is a global function")
check(type(_G.recolorSyncApplyNow) == "function", "recolorSyncApplyNow is a global callback")
check(type(_G.recolorSyncRestartWatcher) == "function", "recolorSyncRestartWatcher is a global callback")

_G.initUi()
check(#registrations == 2, "initUi registers two menu items")
check(registrations[1] and registrations[1].menu == "Recolor Sync: Apply Now"
    and registrations[1].callback == "recolorSyncApplyNow", "first menu item is Apply Now")
check(registrations[2] and registrations[2].menu == "Recolor Sync: Restart Watcher"
    and registrations[2].callback == "recolorSyncRestartWatcher", "second menu item is Restart Watcher")
check(#dialogs == 0, "initUi succeeds without an error dialog")

check(wait_for(function() return contains(read_file(settings), 'value="4279246896"') end, 6),
    "initUi launched a watcher that applies the initial config")
check(wait_for(function()
    return contains(read_file(state_dir .. "/watcher.log"),
        "live reload skipped: the Xournal++ UI bridge is not active")
end, 4), "watcher logs that live reload is unavailable without the UI bridge")
check(not sync.file_exists(state_dir .. "/ui-bridge.ready"),
    "disabled UI bridge did not leave a ready marker")

-- Kill the watcher behind the plugin's back, leaving a stale lock, then use the
-- "Apply Now" menu callback: it must work synchronously even with no watcher.
local lock_pid = read_file(state_dir .. "/watcher.lock/pid"):match("(%d+)")
check(lock_pid ~= nil and lock_pid ~= fake_pid, "watcher lock contains the watcher pid")
if lock_pid then
    os.execute("kill -s TERM -- " .. lock_pid .. " 2>/dev/null")
    check(wait_for(function() return process_gone(lock_pid) end, 5), "test stopped the old watcher")
end
check(read_file(state_dir .. "/watcher.log") ~= nil, "watcher log exists")
check(contains(read_file(state_dir .. "/watcher.log"), "watcher started"), "watcher log contains startup line")

write_file(config, '{"enabled": false, "sidebar": false, "dark": "#80112233", "light": "0xFFAABBCC"}\n')
_G.recolorSyncApplyNow()
check(#dialogs == 1, "Apply Now opens a dialog")
check(dialogs[1] and dialogs[1].is_error ~= true, "Apply Now success dialog is not an error")
check(dialogs[1] and contains(dialogs[1].message, "Recolor settings saved to:"), "Apply Now reports the saved settings path")
check(dialogs[1] and contains(dialogs[1].message, "dark=#80112233, light=#FFAABBCC"), "Apply Now reports applied updates")
check(dialogs[1] and contains(dialogs[1].message, "Live reload was skipped"), "Apply Now reports skipped live reload")
check(dialogs[1] and contains(dialogs[1].message, "Restart Xournal++"), "Apply Now explains how to apply the saved settings")
check(contains(read_file(settings), '<property name="recolor.dark" value="2148606515"/>'), "Apply Now saved dark")
check(contains(read_file(settings), '<property name="recolor.light" value="4289379276"/>'), "Apply Now saved light")

-- Apply Now again with no changes: informational dialog.
_G.recolorSyncApplyNow()
check(#dialogs == 2 and dialogs[2].is_error ~= true, "second Apply Now shows an info dialog")
check(dialogs[2] and contains(dialogs[2].message, "already up to date"), "second Apply Now reports up to date")

-- Invalid JSON through Apply Now: error dialog, settings untouched.
local settings_before = read_file(settings)
write_file(config, '{ broken')
_G.recolorSyncApplyNow()
check(#dialogs == 3 and dialogs[3].is_error == true, "Apply Now shows an error dialog for invalid JSON")
check(dialogs[3] and contains(dialogs[3].message, "Could not apply recolor settings"), "error dialog explains the failure")
check(read_file(settings) == settings_before, "invalid JSON through Apply Now leaves settings untouched")

-- Restart Watcher must clean the stale lock and start a new watcher, which then
-- picks up a later config edit.
_G.recolorSyncRestartWatcher()
check(#dialogs == 4 and dialogs[4].is_error ~= true, "Restart Watcher shows a success dialog")
check(dialogs[4] and contains(dialogs[4].message, "Watcher restarted."), "Restart Watcher dialog text")
check(wait_for(function() return contains(read_file(state_dir .. "/watcher.log"), "watcher started") end, 5),
    "Restart Watcher launched a new watcher")
local function new_watcher_owns_lock()
    local pid = read_file(state_dir .. "/watcher.lock/pid")
    if not pid then return false end
    pid = pid:match("^(%d+)%s*$")
    return pid ~= nil and pid ~= lock_pid and not process_gone(pid)
end
check(wait_for(new_watcher_owns_lock, 5), "new watcher owns the lock")

write_file(config, '{"enabled": true, "sidebar": true, "dark": "#FF010203", "light": "0xFF040506"}\n')
check(wait_for(function() return contains(read_file(settings), 'value="4278256131"') end, 5),
    "restarted watcher applies a later config edit")
check(wait_for(function() return contains(read_file(settings), 'value="4278453510"') end, 4),
    "restarted watcher also applied the later light color")

-- With the fake Xournal++ gone, the restarted watcher exits and cleans its lock.
os.execute("kill -s TERM -- " .. fake_pid .. " 2>/dev/null")
check(wait_for(function()
    return not sync.file_exists(state_dir .. "/watcher.lock/pid")
end, 7), "restarted watcher exits and releases its lock when Xournal++ dies")
sleep("0.1")
check(not sync.file_exists(state_dir .. "/watcher.lock/pid"), "restarted watcher lock stays released")

if failed > 0 then
    io.write(("\n%d checks failed\n"):format(failed))
    os.exit(1)
end
io.write("\nall embedded stub checks passed\n")
