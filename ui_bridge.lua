-- Optional in-process UI bridge for live reload on stock Xournal++ 1.3.8.
--
-- The watcher and the embedded plugin talk through two tiny files in the
-- plugin state directory:
--   ui-request   written atomically by the watcher (or Apply Now)
--   ui-response  written atomically by xppui.so inside Xournal++
--
-- xppui.so runs a GLib timeout on Xournal++'s main loop, drives the normal
-- Preferences dialog (set recolor widgets, click Ok), and lets Xournal++ save
-- settings.xml and update the UI itself. No signal is sent.

local sync = require("sync")

local M = {}

local sequence = 0

local function sleep(seconds)
    os.execute("sleep " .. string.format("%.3f", seconds))
end

local function debug_log(message)
    if os.getenv("XOURNALPP_RECOLOR_SYNC_DEBUG") == "1" then
        io.stderr:write("[ui_bridge] " .. message .. "\n")
        io.stderr:flush()
    end
end

local function next_id(pid)
    sequence = sequence + 1
    return tostring(pid or sync.getpid()) .. "-" .. tostring(os.time()) .. "-" .. tostring(sequence)
end

function M.paths(state_dir)
    return {
        request = state_dir .. "/ui-request",
        processing = state_dir .. "/ui-request.processing",
        response = state_dir .. "/ui-response",
        ready = state_dir .. "/ui-bridge.ready",
    }
end

function M.format_request(updates, id)
    local lines = { "id=" .. tostring(id) }
    if updates.enabled ~= nil then
        lines[#lines + 1] = "enabled=" .. (updates.enabled and "1" or "0")
    end
    if updates.sidebar ~= nil then
        lines[#lines + 1] = "sidebar=" .. (updates.sidebar and "1" or "0")
    end
    if updates.light ~= nil then
        lines[#lines + 1] = "light=" .. string.format("%d", updates.light)
    end
    if updates.dark ~= nil then
        lines[#lines + 1] = "dark=" .. string.format("%d", updates.dark)
    end
    return table.concat(lines, "\n") .. "\n"
end

function M.write_request(state_dir, updates, id)
    local paths = M.paths(state_dir)
    return sync.atomic_write(paths.request, M.format_request(updates, id))
end

function M.parse_response(text)
    if type(text) ~= "string" then
        return nil
    end
    local response = {}
    for line in text:gmatch("[^\r\n]+") do
        local key, value = line:match("^%s*([^=]+)=(.*)$")
        if key then
            response[key:match("^%s*(.-)%s*$")] = value:match("^%s*(.-)%s*$")
        end
    end
    if not response.id then
        return nil
    end
    return response
end

function M.read_response(state_dir)
    local paths = M.paths(state_dir)
    local text = sync.read_file(paths.response)
    if not text then
        return nil
    end
    return M.parse_response(text)
end

--- Record that this Xournal++ process has loaded xppui.so and its timer.
function M.mark_ready(state_dir, pid)
    local paths = M.paths(state_dir)
    return sync.atomic_write(paths.ready, "pid=" .. tostring(pid) .. "\nversion=1\n")
end

function M.clear_ready(state_dir)
    local paths = M.paths(state_dir)
    os.remove(paths.ready)
end

function M.ready_pid(state_dir)
    local paths = M.paths(state_dir)
    local text = sync.read_file(paths.ready)
    if not text then
        return nil
    end
    return text:match("pid=(%d+)")
end

--- Is the UI bridge known to be loaded in the given live Xournal++ process?
function M.is_ready(state_dir, pid)
    if not state_dir or pid == nil then
        return false
    end
    local owner = M.ready_pid(state_dir)
    return owner ~= nil and owner == tostring(pid)
end

--- Load xppui.so into the embedded Xournal++ process and start its timer.
--- The exported C functions do not use the Lua API, so package.loadlib works
--- with any embedded Lua version.
--- @return boolean ok, string|nil error
function M.start(plugin_dir, state_dir)
    if M._apply_now then
        return true
    end
    if os.getenv("XOURNALPP_RECOLOR_SYNC_NO_UI_BRIDGE") == "1" then
        return false, "UI bridge disabled by XOURNALPP_RECOLOR_SYNC_NO_UI_BRIDGE"
    end
    if type(package.loadlib) ~= "function" then
        return false, "this Lua runtime has no package.loadlib"
    end

    local library_path = plugin_dir .. "/xppui.so"
    if not sync.file_exists(library_path) then
        return false, "optional UI bridge is not built (" .. library_path .. " missing)"
    end

    local start_fn, err = package.loadlib(library_path, "xppui_start")
    if type(start_fn) ~= "function" then
        return false, "cannot load xppui_start from " .. library_path .. ": " .. tostring(err)
    end
    local apply_fn, apply_err = package.loadlib(library_path, "xppui_apply_now")
    if type(apply_fn) ~= "function" then
        return false, "cannot load xppui_apply_now from " .. library_path .. ": " .. tostring(apply_err)
    end

    local ok, call_err = pcall(start_fn)
    if not ok then
        return false, "failed to start the UI bridge timer: " .. tostring(call_err)
    end

    -- Keep references to the loaded functions for the lifetime of the process.
    M._start_fn = start_fn
    M._apply_now = apply_fn

    local marked, mark_err = M.mark_ready(state_dir, sync.getpid())
    if not marked then
        return false, "UI bridge started but the ready marker could not be written: " .. tostring(mark_err)
    end
    return true
end

function M.loaded()
    return M._apply_now ~= nil
end

--- Apply immediately from the embedded process (used by "Apply Now").
--- The watcher-driven timer cannot run while the main thread is blocked, so
--- this invocation processes the request synchronously inside Xournal++.
--- @return table|nil result, string|nil error
function M.direct_apply(state_dir, updates)
    if not M._apply_now then
        return nil, "UI bridge is not loaded in Xournal++"
    end

    local id = next_id(sync.getpid())
    local written, write_err = M.write_request(state_dir, updates, id)
    if not written then
        return nil, "cannot write UI bridge request: " .. tostring(write_err)
    end

    local ok, call_err = pcall(M._apply_now)
    if not ok then
        return nil, "UI bridge call failed: " .. tostring(call_err)
    end

    local response = M.read_response(state_dir)
    if not response then
        return nil, "UI bridge produced no response"
    end
    if response.id ~= id then
        return nil, "UI bridge response id mismatch"
    end
    if response.ok == "1" then
        return { id = id, response = response }
    end
    return nil, response.error or "UI bridge rejected the request"
end

--- Ask the running Xournal++ process (via its timer) to apply updates.
--- Retries a few times while the Preferences dialog is already open.
--- @param state_dir string
--- @param updates table
--- @param options table|nil { pid=..., attempts=?, polls=?, poll_delay=?, retry_delay=? }
--- @return table|nil result, string|nil error
function M.request_and_wait(state_dir, updates, options)
    options = options or {}
    local attempts = options.attempts or 3
    local polls = options.polls or 20
    local poll_delay = options.poll_delay or 0.04
    local retry_delay = options.retry_delay or 0.15
    local last_error = nil
    -- Keep the same id across retries: xppui.so caches successful ids, so a
    -- late success is replayed instead of opening the Preferences dialog twice.
    -- Use this process's pid (not the target Xournal++ pid): the embedded
    -- "Apply Now" path also generates ids in Xournal++'s process, and two
    -- processes with the same pid prefix could otherwise collide in the same
    -- second.
    local id = next_id(sync.getpid())

    for attempt = 1, attempts do
        local written, write_err = M.write_request(state_dir, updates, id)
        if not written then
            return nil, "cannot write UI bridge request: " .. tostring(write_err)
        end
        debug_log(("wrote request id=%s attempt=%d"):format(id, attempt))

        local retryable = false
        for poll = 1, polls do
            local response = M.read_response(state_dir)
            debug_log(("poll=%d response=%s/%s"):format(poll, response and tostring(response.id) or "nil",
                response and tostring(response.ok) or "nil"))
            if response and response.id == id then
                if response.ok == "1" then
                    return { id = id, response = response }
                end
                last_error = response.error or "UI bridge rejected the request"
                if response.retryable == "1" then
                    retryable = true
                    break
                end
                return nil, last_error
            end
            sleep(poll_delay)
        end

        if attempt < attempts then
            if retryable then
                sleep(retry_delay)
            else
                -- No response at all: maybe the main loop was briefly busy.
                sleep(poll_delay)
            end
        end
    end

    return nil, last_error
        or "timed out waiting for the Xournal++ UI bridge (is xppui.so loaded and Xournal++ running?)"
end

return M
