-- xournalpp-recolor-sync
--
-- Xournal++ plugin entry point and standalone CLI.
--
-- Embedded mode (loaded by Xournal++):
--   * initUi() registers two menu entries and launches the standalone watcher
--     process, because the plugin API offers no timers and GTK callbacks must
--     not block.
--
-- Standalone mode:
--   * `lua main.lua --watch ...`  long-running sync process
--   * `lua main.lua --apply ...`  apply the JSON file once
--
-- The optional xppui.so bridge is loaded in-process and applies changes live
-- through Xournal++'s normal Preferences dialog. No signals are sent.

local function dirname_of(path)
    return path:match("^(.*)/[^/]+$") or "."
end

local function absolute_path(path)
    if path:sub(1, 1) ~= "/" then
        path = (os.getenv("PWD") or ".") .. "/" .. path
    end
    return path
end

local source = debug.getinfo(1, "S").source
local script_file = source:sub(1, 1) == "@" and source:sub(2) or source
local plugin_dir = absolute_path(dirname_of(script_file))

-- Make sibling modules loadable even when Xournal++'s working directory is not
-- the plugin directory.
do
    local normalized = plugin_dir:gsub("/+$", "")
    if package.path:find(normalized .. "/?.lua", 1, true) == nil then
        package.path = normalized .. "/?.lua;" .. package.path
    end
end

local sync = require("sync")
local watcher = require("watcher")
local ui_bridge = require("ui_bridge")

local M = {}
M.plugin_dir = plugin_dir

local function run_success(command)
    local a, _, c = os.execute(command)
    if type(a) == "number" then
        return a == 0
    end
    return a == true and (c == nil or c == 0)
end

local function process_alive(pid)
    if not pid or not tostring(pid):match("^%d+$") then
        return false
    end
    return sync.file_exists("/proc/" .. tostring(pid) .. "/comm")
end

local function is_watcher_process(pid)
    local cmdline = sync.read_file("/proc/" .. tostring(pid) .. "/cmdline")
    if not cmdline then
        return false
    end
    return cmdline:find("main.lua", 1, true) ~= nil and cmdline:find("--watch", 1, true) ~= nil
end

local function lock_pid(state_dir)
    local content = sync.read_file(state_dir .. "/watcher.lock/pid")
    if not content then
        return nil
    end
    return content:match("^%s*(%d+)%s*$")
end

--- Stop a watcher previously started for this state directory.
local function terminate_existing_watcher(state_dir)
    local pid = lock_pid(state_dir)
    if not pid or pid == sync.getpid() then
        return
    end
    if not process_alive(pid) or not is_watcher_process(pid) then
        return
    end

    os.execute("kill -s TERM -- " .. pid .. " 2>/dev/null")
    for _ = 1, 30 do
        if not process_alive(pid) then
            break
        end
        os.execute("sleep 0.05")
    end
    if process_alive(pid) then
        os.execute("kill -s KILL -- " .. pid .. " 2>/dev/null")
        os.execute("sleep 0.05")
    end

    if not process_alive(pid) then
        -- Clean up the stale lock immediately; the new watcher will also do this.
        os.remove(state_dir .. "/watcher.lock/pid")
        run_success("rmdir -- " .. sync.shell_quote(state_dir .. "/watcher.lock") .. " 2>/dev/null")
    end
end

local function find_lua_interpreter()
    local env_lua = os.getenv("XOURNALPP_RECOLOR_SYNC_LUA")
    local candidates = {}
    if env_lua and env_lua ~= "" then
        candidates[#candidates + 1] = env_lua
    end
    for _, name in ipairs({ "lua", "lua5.4", "lua5.3", "lua5.1", "luajit", "lua5.5" }) do
        candidates[#candidates + 1] = name
    end

    for _, candidate in ipairs(candidates) do
        if run_success("command -v " .. sync.shell_quote(candidate) .. " >/dev/null 2>&1") then
            return candidate
        end
    end
    return nil
end

--- Launch the detached watcher for the given paths.
--- @return boolean ok, string message
local function launch_watcher(config_dir, state_dir, pid, log_path)
    local config_path = config_dir .. "/recolor.json"
    local settings_path = sync.dirname(sync.dirname(config_dir)) .. "/settings.xml"

    local lua_bin = find_lua_interpreter()
    if not lua_bin then
        return false, "no Lua interpreter found (tried lua, lua5.4, lua5.3, lua5.1, luajit); "
            .. "set XOURNALPP_RECOLOR_SYNC_LUA"
    end

    terminate_existing_watcher(state_dir)

    local parts = {
        sync.shell_quote(lua_bin),
        sync.shell_quote(plugin_dir .. "/main.lua"),
        "--watch",
        "--config", sync.shell_quote(config_path),
        "--settings", sync.shell_quote(settings_path),
        "--state-dir", sync.shell_quote(state_dir),
        "--pid", sync.shell_quote(pid),
    }

    -- Clear the pid override so the watcher identifies itself via
    -- /proc/self/stat (the override, if set, belongs to the embedded process).
    local command = "XOURNALPP_RECOLOR_SYNC_PID= nohup " .. table.concat(parts, " ")
        .. " > " .. sync.shell_quote(log_path) .. " 2>&1 < /dev/null &"
    local ok = run_success(command)
    if not ok then
        return false, "failed to launch watcher process"
    end
    return true, config_path
end

-- ---------------------------------------------------------------------------
-- Embedded Xournal++ plugin mode
-- ---------------------------------------------------------------------------

local is_embedded = type(_G.app) == "table" and type(_G.app.registerUi) == "function"

if is_embedded then
    local function embedded_paths()
        local config_dir = _G.app.getFolder("config")
        local state_dir = _G.app.getFolder("state")
        -- app.getFolder("config") is <xournalpp config dir>/plugin-settings/<plugin>.
        local settings_path = sync.dirname(sync.dirname(config_dir)) .. "/settings.xml"
        return config_dir, state_dir, config_dir .. "/recolor.json", settings_path
    end

    local function show_message(message, is_error)
        print("Recolor Sync: " .. message)
        if is_error then
            _G.app.openDialog(message, { "OK" }, "", true)
        else
            _G.app.openDialog(message, { "OK" }, "")
        end
    end

    --- Start (or restart) the background watcher. Called from initUi and the menu.
    function M.start_watcher()
        local config_dir, state_dir, config_path, settings_path = embedded_paths()
        local log_path = state_dir .. "/watcher.log"
        local ok, message = launch_watcher(config_dir, state_dir, sync.getpid(), log_path)
        if not ok then
            return false, message
        end
        print(("Recolor Sync: watcher launched; config=%s settings=%s log=%s"):format(
            config_path, settings_path, log_path))
        return true, config_path, settings_path, log_path
    end

    function recolorSyncApplyNow()
        local _, state_dir, config_path, settings_path = embedded_paths()
        local result, err = sync.apply(config_path, settings_path, {
            pid = sync.getpid(),
            state_dir = state_dir,
            ui_direct = true,
        })
        if not result then
            show_message("Could not apply recolor settings:\n" .. tostring(err), true)
            return
        end

        if not result.changed then
            show_message("Recolor settings are already up to date.\n\nConfig: " .. config_path, false)
            return
        end

        local message = ("Recolor settings saved to:\n%s\n\nChanges: %s"):format(
            result.resolved_settings, sync.describe_updates(result.updates))
        if result.reloaded_via == "ui" then
            message = message .. "\n\nXournal++ live-reloaded its settings through the Preferences dialog."
            show_message(message, false)
        else
            if result.ui_error then
                message = message .. "\n\nThe live reload through the Preferences dialog failed: "
                    .. tostring(result.ui_error)
            elseif result.reload_skipped then
                message = message .. "\n\nLive reload was skipped: " .. tostring(result.reload_skipped)
            end
            message = message .. "\n\nRestart Xournal++ if the changes are not visible."
            show_message(message, result.ui_error ~= nil)
        end
    end

    function recolorSyncRestartWatcher()
        local ok, config_path, settings_path, log_path = M.start_watcher()
        if not ok then
            show_message("Could not restart the recolor sync watcher:\n" .. tostring(config_path), true)
            return
        end
        show_message(("Watcher restarted.\n\nConfig: %s\nSettings: %s\nLog: %s"):format(
            config_path, settings_path, log_path), false)
    end

    function initUi()
        print("Recolor Sync: initUi")
        _G.app.registerUi({
            menu = "Recolor Sync: Apply Now",
            callback = "recolorSyncApplyNow",
        })
        _G.app.registerUi({
            menu = "Recolor Sync: Restart Watcher",
            callback = "recolorSyncRestartWatcher",
        })

        -- Optional in-process bridge for stock Xournal++ (1.3.8): drives the
        -- normal Preferences dialog so the update is applied live without a
        -- signal. Must be started before the watcher performs its first apply.
        local _, state_dir = embedded_paths()
        local ui_ok, ui_err = ui_bridge.start(plugin_dir, state_dir)
        if ui_ok then
            print("Recolor Sync: UI bridge loaded (live reload via Preferences available)")
        else
            ui_bridge.clear_ready(state_dir)
            print("Recolor Sync: UI bridge not active: " .. tostring(ui_err))
        end

        local ok, message = M.start_watcher()
        if not ok then
            print("Recolor Sync: ERROR: " .. tostring(message))
            _G.app.openDialog("Recolor Sync could not start its watcher:\n" .. tostring(message),
                { "OK" }, "", true)
        end
    end

    return M
end

-- ---------------------------------------------------------------------------
-- Standalone CLI mode
-- ---------------------------------------------------------------------------

local USAGE = [[
xournalpp-recolor-sync

Reads a JSON file describing Xournal++ recolor settings, writes them to
settings.xml, and applies them live inside Xournal++ through its Preferences
dialog using the optional xppui.so bridge.

Usage:
  lua main.lua --apply [options]   apply the JSON config once and exit
  lua main.lua --watch [options]   watch the JSON config and apply changes

Options:
  --config PATH           JSON config file
                          (default: ~/.config/xournalpp/plugin-settings/xournalpp-recolor-sync/recolor.json)
  --settings PATH         Xournal++ settings.xml
                          (default: ~/.config/xournalpp/settings.xml)
  --pid PID               Xournal++ process to track; --watch exits when it
                          stops (the embedded plugin uses this automatically)
  --state-dir PATH        directory for watcher.lock and watcher.log
                          (default: ~/.local/state/xournalpp/plugin-state/xournalpp-recolor-sync)
  --poll-interval SEC     fallback polling interval in seconds (default: 1)
  --startup-delay SEC     delay before the first apply in --watch mode (default: 0.5)
  --inotify-timeout SEC   inotifywait idle timeout in seconds (default: 2)
  --no-inotify            force polling instead of inotifywait
  -h, --help              show this help

The JSON file may contain any subset of:
  enabled  boolean          recolor drawing area (recolor.enabled)
  sidebar  boolean          recolor sidebar previews (recolor.sidebar)
  dark     color            dark color (recolor.dark)
  light    color            light color (recolor.light)

Colors may be "#RGB", "#RRGGBB", "#AARRGGBB", "0xAARRGGBB", a decimal integer,
or [r, g, b] / [r, g, b, a]. A nested "recolor" object and dotted keys such as
"recolor.enabled" are accepted as aliases.
]]

local function parse_cli(argv)
    local opts = { mode = nil }
    local value_options = {
        ["--config"] = "config",
        ["--settings"] = "settings",
        ["--pid"] = "pid",
        ["--state-dir"] = "state_dir",
        ["--poll-interval"] = "poll_interval",
        ["--startup-delay"] = "startup_delay",
        ["--inotify-timeout"] = "inotify_timeout",
    }

    local i = 1
    while i <= #argv do
        local arg = argv[i]
        local key, inline_value = arg:match("^(%-%-[%w%-]+)=(.*)$")
        if key then
            arg = key
        end

        if arg == "--help" or arg == "-h" then
            opts.help = true
        elseif arg == "--apply" then
            if opts.mode and opts.mode ~= "apply" then
                return nil, "--apply and --watch cannot be combined"
            end
            opts.mode = "apply"
        elseif arg == "--watch" then
            if opts.mode and opts.mode ~= "watch" then
                return nil, "--apply and --watch cannot be combined"
            end
            opts.mode = "watch"
        elseif arg == "--no-inotify" then
            opts.no_inotify = true
        elseif value_options[arg] then
            local value = inline_value
            if value == nil then
                i = i + 1
                value = argv[i]
            end
            if value == nil then
                return nil, "missing value for " .. arg
            end
            opts[value_options[arg]] = value
        else
            return nil, "unknown argument: " .. arg
        end

        i = i + 1
    end

    return opts
end

local function validate_cli(opts)
    if opts.pid ~= nil then
        if not tostring(opts.pid):match("^%d+$") then
            return nil, "--pid must be a numeric process id"
        end
    end
    for _, name in ipairs({ "poll_interval", "startup_delay", "inotify_timeout" }) do
        if opts[name] ~= nil then
            local number = tonumber(opts[name])
            if not number or number < 0 then
                return nil, "--" .. name:gsub("_", "-") .. " must be a non-negative number"
            end
            if name ~= "startup_delay" and number == 0 then
                return nil, "--" .. name:gsub("_", "-") .. " must be greater than zero"
            end
            opts[name] = number
        end
    end
    return true
end

local function run_cli(argv)
    local opts, err = parse_cli(argv)
    if not opts then
        io.stderr:write("error: " .. err .. "\n\n" .. USAGE)
        return 2
    end
    if opts.help then
        io.write(USAGE)
        return 0
    end
    if not opts.mode then
        io.stderr:write("error: specify --apply or --watch\n\n" .. USAGE)
        return 2
    end
    local valid, validation_err = validate_cli(opts)
    if not valid then
        io.stderr:write("error: " .. tostring(validation_err) .. "\n")
        return 2
    end

    local defaults = sync.default_paths()
    local config_path = sync.expand_user(opts.config or defaults.config)
    local settings_path = sync.expand_user(opts.settings or defaults.settings)
    local state_dir = sync.expand_user(opts.state_dir or defaults.state_dir)

    if opts.mode == "apply" then
        local result, apply_err = sync.apply(config_path, settings_path, { pid = opts.pid })
        if not result then
            io.stderr:write("ERROR: " .. tostring(apply_err) .. "\n")
            return 1
        end

        if not result.changed then
            io.write("Recolor settings already up to date: " .. result.resolved_settings .. "\n")
            return 0
        end

        io.write(("Applied %s -> %s\n"):format(
            sync.describe_updates(result.updates), result.resolved_settings))
        if result.reloaded_via == "ui" then
            io.write("Applied live through the Xournal++ Preferences dialog\n")
        elseif result.reload_skipped then
            io.write("Settings saved; live reload skipped: " .. tostring(result.reload_skipped) .. "\n")
        elseif opts.pid == nil then
            io.write("No --pid supplied; settings saved only\n")
        end
        return 0
    end

    local code = watcher.watch({
        config_path = config_path,
        settings_path = settings_path,
        state_dir = state_dir,
        pid = opts.pid,
        poll_interval = opts.poll_interval,
        startup_delay = opts.startup_delay,
        inotify_timeout = opts.inotify_timeout,
        no_inotify = opts.no_inotify,
    })
    return code or 0
end

-- Only auto-run when this file is the script passed to the Lua interpreter,
-- not when it is loaded with require() by tests or another Lua file.
local is_cli = false
if type(arg) == "table" and type(arg[0]) == "string" then
    local arg0 = absolute_path(arg[0])
    is_cli = sync.resolve_path(arg0) == sync.resolve_path(absolute_path(script_file))
end

if is_cli then
    local code = run_cli(arg)
    os.exit(code)
end

return M
