-- Applies a recolor JSON configuration to Xournal++'s settings.xml and, when
-- available, asks the embedded UI bridge to reload the running Xournal++ live.

local config = require("config")
local settings_xml = require("settings_xml")

local M = {}

M.PLUGIN_NAME = "xournalpp-recolor-sync"

local function is_windows()
    return package.config:sub(1, 1) == "\\"
end

--- Quote a string for /bin/sh.
function M.shell_quote(text)
    return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

--- Expand a leading ~ or ~/ to the user's home directory.
function M.expand_user(path)
    if path == "~" then
        return os.getenv("HOME") or path
    elseif path:sub(1, 2) == "~/" then
        local home = os.getenv("HOME")
        if home then
            return home .. path:sub(2)
        end
    end
    return path
end

local function absolute_env_path(env_name, fallback)
    local value = os.getenv(env_name)
    if value and value:sub(1, 1) == "/" then
        return value
    end
    return fallback
end

function M.default_paths()
    local home = os.getenv("HOME") or "."
    local config_home = absolute_env_path("XDG_CONFIG_HOME", home .. "/.config")
    local state_home = absolute_env_path("XDG_STATE_HOME", home .. "/.local/state")
    local data_home = absolute_env_path("XDG_DATA_HOME", home .. "/.local/share")

    return {
        settings = config_home .. "/xournalpp/settings.xml",
        config = config_home .. "/xournalpp/plugin-settings/" .. M.PLUGIN_NAME .. "/recolor.json",
        state_dir = state_home .. "/xournalpp/plugin-state/" .. M.PLUGIN_NAME,
        data_dir = data_home .. "/xournalpp/plugin-data/" .. M.PLUGIN_NAME,
    }
end

function M.read_file(path)
    local file, err = io.open(path, "rb")
    if not file then
        return nil, err
    end
    local content = file:read("*a")
    file:close()
    if content == nil then
        return nil, "failed to read " .. path
    end
    return content
end

local function file_exists(path)
    local file = io.open(path, "rb")
    if file then
        file:close()
        return true
    end
    return false
end
M.file_exists = file_exists

--- Resolve symlinks so atomic renames replace the real file, not the symlink.
function M.resolve_path(path)
    if is_windows() then
        return path
    end
    local command = "readlink -f -- " .. M.shell_quote(path) .. " 2>/dev/null"
    local pipe = io.popen(command, "r")
    if not pipe then
        return path
    end
    local resolved = pipe:read("*l")
    pipe:close()
    if resolved and resolved ~= "" and resolved:sub(1, 1) == "/" then
        return resolved
    end
    return path
end

local function dirname(path)
    return path:match("^(.*)/[^/]+$") or "."
end

local function basename(path)
    return path:match("([^/]+)$") or path
end
M.dirname = dirname
M.basename = basename

--- Write a file atomically (temp file in the same directory + rename).
--- @return boolean ok, string|nil error
function M.atomic_write(path, content)
    local dir = dirname(path)
    local tmp = dir .. "/." .. basename(path) .. ".recolor-sync." .. tostring(M.getpid()) .. ".tmp"

    local original_mode
    if not is_windows() then
        local pipe = io.popen("stat -c %a -- " .. M.shell_quote(path) .. " 2>/dev/null", "r")
        if pipe then
            original_mode = pipe:read("*l")
            pipe:close()
            if original_mode and not original_mode:match("^[0-7]+$") then
                original_mode = nil
            end
        end
    end

    local file, err = io.open(tmp, "wb")
    if not file then
        return false, "cannot create temporary file " .. tmp .. ": " .. tostring(err)
    end

    local ok, write_err = file:write(content)
    local close_ok, close_err = file:close()
    if not ok or not close_ok then
        os.remove(tmp)
        return false, "cannot write " .. tmp .. ": " .. tostring(write_err or close_err)
    end

    if original_mode then
        os.execute("chmod " .. original_mode .. " -- " .. M.shell_quote(tmp) .. " 2>/dev/null")
    end

    local renamed, rename_err = os.rename(tmp, path)
    if not renamed then
        os.remove(tmp)
        return false, "cannot replace " .. path .. ": " .. tostring(rename_err)
    end

    return true
end

-- Lua has no os.getpid(); on Linux /proc/self/stat belongs to this very process,
-- so its first field is our pid. (Reading the /proc/self symlink via an external
-- command such as readlink would report that command's pid instead.)
local cached_pid
function M.getpid()
    if cached_pid then
        return cached_pid
    end
    local pid = os.getenv("XOURNALPP_RECOLOR_SYNC_PID")
    if pid and pid:match("^%d+$") then
        cached_pid = pid
        return pid
    end
    local stat = M.read_file("/proc/self/stat")
    pid = stat and stat:match("^(%d+) ")
    if pid then
        cached_pid = pid
        return pid
    end
    cached_pid = tostring(math.floor(os.time()))
    return cached_pid
end

local function read_comm(pid)
    local content = M.read_file("/proc/" .. pid .. "/comm")
    if not content then
        return nil
    end
    return content:gsub("%s+$", "")
end

--- Check that pid refers to a live Xournal++ process.
--- @return boolean ok, string message
function M.validate_xournalpp_pid(pid)
    local pid_text = tostring(pid)
    if not pid_text:match("^%d+$") or tonumber(pid_text) <= 1 then
        return false, "invalid pid '" .. pid_text .. "'"
    end
    if is_windows() then
        return true, "cannot validate process name on this platform"
    end
    local comm = read_comm(pid_text)
    if not comm then
        return false, "process " .. pid_text .. " is not running"
    end
    if not comm:lower():find("xournal", 1, true) then
        return false, ("process %s is '%s', not xournalpp"):format(pid_text, comm)
    end
    return true, comm
end

function M.pid_is_xournalpp(pid)
    local ok = M.validate_xournalpp_pid(pid)
    return ok
end

--- Apply the JSON config file once.
---
--- Reading/parsing/writing errors are returned as the second value. If a live
--- reload was requested but the Xournal++ UI bridge was unavailable, the
--- settings file is still saved and the reason is reported in
--- result.reload_skipped (or result.ui_error when the bridge failed).
---
--- @param config_path string path to recolor JSON
--- @param settings_path string path to Xournal++ settings.xml
--- @param options table|nil { pid=number|string|nil, state_dir=string|nil,
---                            ui_direct=boolean|nil }
--- @return table|nil result, string|nil error
--- result = { changed=boolean, updates=table, resolved_settings=string,
---            reloaded_via=string|nil, reload_skipped=string|nil,
---            ui_error=string|nil }
--- reloaded_via is "ui" when xppui.so applied the update live through
--- Xournal++'s Preferences dialog. If state_dir is supplied and its ready
--- marker belongs to the target pid, that dialog bridge is used; otherwise
--- settings.xml is saved for the next restart.
function M.apply(config_path, settings_path, options)
    options = options or {}

    local config_text, config_err = M.read_file(config_path)
    if not config_text then
        return nil, "cannot read config '" .. config_path .. "': " .. tostring(config_err)
    end

    local updates, parse_err = config.parse(config_text)
    if not updates then
        return nil, "invalid config '" .. config_path .. "': " .. tostring(parse_err)
    end

    local resolved_settings = M.resolve_path(settings_path)
    local xml, settings_err = M.read_file(resolved_settings)
    if not xml then
        return nil, "cannot read settings '" .. resolved_settings .. "': " .. tostring(settings_err)
    end

    local patched, changed, patch_err = settings_xml.patch(xml, updates)
    if not patched then
        return nil, "cannot patch settings '" .. resolved_settings .. "': " .. tostring(patch_err)
    end

    local result = {
        changed = changed,
        updates = updates,
        resolved_settings = resolved_settings,
        reloaded_via = nil,
        reload_skipped = nil,
        ui_error = nil,
    }

    if changed and options.pid ~= nil then
        local pid_ok, pid_message = M.validate_xournalpp_pid(options.pid)
        if not pid_ok then
            result.reload_skipped = pid_message
        elseif not options.state_dir then
            result.reload_skipped =
                "live reload requires the embedded plugin UI bridge (no state directory supplied)"
        else
            -- Try the optional in-process Preferences dialog bridge before
            -- falling back to a plain file save.
            local ui_bridge = require("ui_bridge")
            if ui_bridge.is_ready(options.state_dir, options.pid) then
                local ui_result, ui_err
                if options.ui_direct then
                    ui_result, ui_err = ui_bridge.direct_apply(options.state_dir, updates)
                else
                    ui_result, ui_err = ui_bridge.request_and_wait(
                        options.state_dir, updates, { pid = options.pid })
                end

                if ui_result then
                    -- Confirm that Xournal++'s own save wrote the values.
                    local after_xml = M.read_file(resolved_settings)
                    local verified = false
                    if after_xml then
                        local _, still_changed = settings_xml.patch(after_xml, updates)
                        verified = (still_changed == false)
                    end
                    if verified then
                        result.reloaded_via = "ui"
                        return result
                    end
                    result.ui_error = "Xournal++ reported success, but settings.xml does not contain "
                        .. "the requested values; saved the file directly instead"
                else
                    result.ui_error = ui_err
                end
            else
                result.reload_skipped =
                    "the Xournal++ UI bridge is not active (xppui.so missing or not loaded); "
                    .. "the saved settings will apply after restarting Xournal++"
            end
        end
    end

    if changed then
        local write_ok, write_err = M.atomic_write(resolved_settings, patched)
        if not write_ok then
            return nil, "cannot save settings '" .. resolved_settings .. "': " .. tostring(write_err)
        end
    end

    return result
end

--- Format a short human-readable summary of applied updates.
function M.describe_updates(updates)
    local parts = {}
    for _, key in ipairs({ "enabled", "sidebar", "dark", "light" }) do
        local value = updates[key]
        if value ~= nil then
            if type(value) == "boolean" then
                parts[#parts + 1] = key .. "=" .. tostring(value)
            else
                parts[#parts + 1] = ("%s=#%08X"):format(key, value)
            end
        end
    end
    return table.concat(parts, ", ")
end

return M
