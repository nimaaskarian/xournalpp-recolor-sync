-- Long-running watcher process for recolor-sync.
--
-- This runs outside Xournal++ (the embedded Lua runtime has no timer/idle API and
-- callbacks run on the GTK main thread, so blocking there is not an option).

local sync = require("sync")

local M = {}

local function timestamp()
    return os.date("%Y-%m-%d %H:%M:%S")
end

local function log(message)
    io.stdout:write(("[%s] %s\n"):format(timestamp(), message))
    io.stdout:flush()
end
M.log = log

local function shell_success(command)
    local a, _, c = os.execute(command)
    if type(a) == "number" then
        return a == 0
    end
    return a == true and (c == nil or c == 0)
end

local function ensure_dir(path)
    return shell_success("mkdir -p -- " .. sync.shell_quote(path) .. " 2>/dev/null")
end

function M.sleep(seconds)
    if seconds and seconds > 0 then
        os.execute("sleep " .. string.format("%.3f", seconds))
    end
end

local function read_pid_file(path)
    local content = sync.read_file(path)
    if not content then
        return nil
    end
    return content:match("^%s*(%d+)%s*$")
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

--- Try to take the single-watcher lock in state_dir.
--- @return boolean acquired, string|nil other_pid_or_error
function M.acquire_lock(state_dir)
    ensure_dir(state_dir)
    local lock_dir = state_dir .. "/watcher.lock"
    local pid_file = lock_dir .. "/pid"
    local my_pid = sync.getpid()

    for _ = 1, 2 do
        if shell_success("mkdir -- " .. sync.shell_quote(lock_dir) .. " 2>/dev/null") then
            local file = io.open(pid_file, "wb")
            if file then
                file:write(my_pid .. "\n")
                file:close()
            end
            return true
        end

        local other = read_pid_file(pid_file)

        -- Give a concurrent starter a brief moment to write its pid file.
        if not other then
            M.sleep(0.15)
            other = read_pid_file(pid_file)
        end

        if other and process_alive(other) and is_watcher_process(other) then
            return false, other
        end

        -- Stale or incomplete lock: remove and retry once.
        os.remove(pid_file)
        shell_success("rmdir -- " .. sync.shell_quote(lock_dir) .. " 2>/dev/null")
    end

    return false, "could not acquire watcher lock in " .. lock_dir
end

function M.release_lock(state_dir)
    local lock_dir = state_dir .. "/watcher.lock"
    local pid_file = lock_dir .. "/pid"
    local owner = read_pid_file(pid_file)
    if owner == sync.getpid() then
        os.remove(pid_file)
        shell_success("rmdir -- " .. sync.shell_quote(lock_dir) .. " 2>/dev/null")
    end
end

local function have_inotifywait()
    return shell_success("command -v inotifywait >/dev/null 2>&1")
end

local function make_context(options)
    return {
        pid = options.pid and tostring(options.pid) or nil,
        last_content = nil,
        missing_logged = false,
        exit_logged = false,
    }
end

local function target_alive(ctx)
    if not ctx.pid then
        return true
    end
    if sync.pid_is_xournalpp(ctx.pid) then
        return true
    end
    if not ctx.exit_logged then
        ctx.exit_logged = true
        log(("xournalpp process %s is no longer running; watcher exiting"):format(ctx.pid))
    end
    return false
end

--- Re-read the config; apply it if its content differs from what was last processed.
local function maybe_apply(ctx, options)
    local text = sync.read_file(options.config_path)

    if not text then
        if not ctx.missing_logged then
            log(("waiting for config file %s"):format(options.config_path))
            ctx.missing_logged = true
        end
        ctx.last_content = nil
        return
    end
    ctx.missing_logged = false

    if text == ctx.last_content then
        return
    end

    -- Mark this exact content as processed even if it fails validation, so a
    -- broken file is reported once instead of on every wake-up. The next edit
    -- (or the Apply Now menu item) retries.
    ctx.last_content = text

    local result, err = sync.apply(options.config_path, options.settings_path, {
        pid = ctx.pid,
        state_dir = options.state_dir,
    })
    if not result then
        log("ERROR: " .. tostring(err))
        return
    end

    if not result.changed then
        log("config changed, but settings already match; nothing to write")
        return
    end

    local message = ("applied %s -> %s"):format(
        sync.describe_updates(result.updates), result.resolved_settings)
    if result.reloaded_via == "ui" then
        message = message .. "; applied live through the Xournal++ Preferences dialog"
    elseif result.ui_error then
        message = message .. "; UI bridge failed: " .. tostring(result.ui_error)
    elseif result.reload_skipped then
        message = message .. "; live reload skipped: " .. tostring(result.reload_skipped)
    else
        message = message .. "; no pid supplied, saved settings only"
    end
    if result.ui_error and result.reload_skipped then
        message = message .. "; " .. tostring(result.reload_skipped)
    end
    log(message)
end

local function poll_loop(ctx, options)
    local interval = options.poll_interval or 1.0
    if interval < 0.1 then
        interval = 0.1
    end

    while target_alive(ctx) do
        maybe_apply(ctx, options)
        if not target_alive(ctx) then
            break
        end
        M.sleep(interval)
    end
end

-- inotifywait's -t/--timeout only accepts an integer number of seconds.
local function inotify_timeout_seconds(idle_timeout)
    return math.max(1, math.floor((idle_timeout or 2) + 0.5))
end

local function inotify_command(dir, timeout_seconds)
    return table.concat({
        "inotifywait -q -m -t " .. string.format("%d", timeout_seconds),
        "-e close_write -e moved_to -e delete_self -e move_self",
        "--format '%e %f' -- " .. sync.shell_quote(dir) .. " 2>/dev/null",
    }, " ")
end

local function inotify_loop(ctx, options)
    local dir = sync.dirname(options.config_path)
    local idle_timeout = inotify_timeout_seconds(options.inotify_timeout)
    local command = inotify_command(dir, idle_timeout)

    while target_alive(ctx) do
        local pipe = io.popen(command, "r")
        if not pipe then
            return false
        end

        while true do
            local line = pipe:read("*l")
            if line == nil then
                break
            end
            if not target_alive(ctx) then
                pipe:close()
                return true
            end

            local event = line:match("^(%S+)") or ""
            if event:find("CLOSE_WRITE", 1, true) or event:find("MOVED_TO", 1, true) then
                maybe_apply(ctx, options)
            elseif event:find("DELETE_SELF", 1, true) or event:find("MOVE_SELF", 1, true) then
                -- The watched directory went away; restart after a short sleep.
                M.sleep(0.25)
                break
            end
        end

        pipe:close()

        if not target_alive(ctx) then
            return true
        end

        -- inotifywait exits after its idle timeout. Re-check content in case an
        -- event was missed (for example while the watched directory was replaced).
        maybe_apply(ctx, options)
        if not target_alive(ctx) then
            return true
        end
        -- Avoid a tight respawn loop if inotifywait exits immediately.
        M.sleep(math.min(0.05, idle_timeout))
    end

    return true
end

--- Run the watcher until Xournal++ exits (when pid is given) or forever.
--- @param options table { config_path, settings_path, pid?, state_dir, poll_interval?, startup_delay?, inotify_timeout?, no_inotify? }
function M.watch(options)
    options = options or {}
    assert(options.config_path, "config_path is required")
    assert(options.settings_path, "settings_path is required")

    local state_dir = options.state_dir
    if not state_dir or state_dir == "" then
        state_dir = sync.dirname(options.config_path)
    end
    options.state_dir = state_dir

    ensure_dir(state_dir)
    ensure_dir(sync.dirname(options.config_path))

    local acquired, other = M.acquire_lock(state_dir)
    if not acquired then
        log(("another recolor-sync watcher is already running (pid %s); exiting"):format(tostring(other)))
        return 1
    end

    local ctx = make_context(options)
    local exit_code = 0

    local ok, err = pcall(function()
        log(("watcher started (pid %s): config=%s settings=%s xournalpp_pid=%s"):format(
            sync.getpid(), options.config_path, sync.resolve_path(options.settings_path),
            tostring(options.pid)))

        -- Let Xournal++ finish starting up before the first reload request.
        local delay = options.startup_delay
        if delay == nil then
            delay = 0.5
        end
        M.sleep(delay)

        if target_alive(ctx) then
            -- Apply the current config immediately rather than waiting for the
            -- first file event or inotifywait's idle timeout.
            maybe_apply(ctx, options)

            local use_inotify = not options.no_inotify and have_inotifywait()
            if use_inotify then
                log(("watching directory %s with inotifywait (idle timeout %ds)"):format(
                    sync.dirname(options.config_path), inotify_timeout_seconds(options.inotify_timeout)))
                local clean_exit = inotify_loop(ctx, options)
                if not clean_exit then
                    log("inotifywait unavailable or failed to start; falling back to polling")
                    poll_loop(ctx, options)
                end
            else
                log(("inotifywait not available; polling every %.2fs"):format(options.poll_interval or 1.0))
                poll_loop(ctx, options)
            end
        end

        log("watcher stopped")
    end)

    M.release_lock(state_dir)

    if not ok then
        log("ERROR: watcher crashed: " .. tostring(err))
        return 1
    end
    return exit_code
end

return M
