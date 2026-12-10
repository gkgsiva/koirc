-- Downloads you tap (a ☁ book, a browse-only book, "Download now"), in a background process
-- (v2.12): KOReader stays usable while the book arrives, and it opens (or asks) when it is here.
-- Before v2.12 they ran on the main screen with a "tap to stop" message, so a slow server or a
-- Telegram file held the device until it was done.
--
-- One at a time; a tap while one runs waits its turn (Job.dl_queue). Job is the module-level
-- table shared by the file browser's and the reader's plugin instances (librarysync/shared).
local util = require("librarysync/util")
local sync = require("librarysync/sync")

local M = {}

local function paths()
    local ok, DataStorage = pcall(require, "datastorage")
    local dir = ok and DataStorage:getSettingsDir() or "."
    return dir .. "/librarysync_dl_progress.lua", dir .. "/librarysync_dl_stop", dir .. "/librarysync_dl_result.lua"
end

local function subprocess()
    local ok, ffiutil = pcall(require, "ffi/util")
    if ok and ffiutil.runInSubProcess and ffiutil.isSubProcessDone then return ffiutil end
end

--- Can downloads run in the background here?
function M.available() return subprocess() ~= nil end

--- The running download ({ key, name, size }) or nil.
function M.current(Job) return Job.dl end

--- Bytes of the running download that arrived so far (nil when unknown).
function M.bytes(Job)
    if not Job.dl then return nil end
    local snap = util.load_table((paths()))
    return snap and tonumber(snap.n) or nil
end

--- Ask the running download to stop (what arrived is kept; a tap continues it).
function M.stop(Job)
    if not Job.dl then return end
    local _p, stop_path = paths()
    local f = io.open(stop_path, "wb")
    if f then f:close() end
end

--- Is this file waiting its turn?
function M.queued(Job, key)
    for _, q in ipairs(Job.dl_queue or {}) do if q.key == key then return true end end
    return false
end

local start

local function next_in_queue(Job)
    local q = Job.dl_queue and table.remove(Job.dl_queue, 1)
    if q then start(Job, q) end
end

--- Start (or queue) a download. opts: cfg (with transport and headers), dir, file, dest,
-- on_done(path, err) (called on the main screen; err "cancelled" when stopped), schedule(secs,
-- fn) (UIManager:scheduleIn). Returns "started", "queued", or nil when there is no background
-- process here (the caller downloads in the foreground then).
start = function(Job, opts)
    local ffiutil = subprocess()
    if not ffiutil then return nil end
    if Job.dl then
        if Job.dl.key == opts.file.key or M.queued(Job, opts.file.key) then return "queued" end
        Job.dl_queue = Job.dl_queue or {}
        table.insert(Job.dl_queue, { key = opts.file.key, cfg = opts.cfg, dir = opts.dir, file = opts.file,
            dest = opts.dest, on_done = opts.on_done, schedule = opts.schedule })
        return "queued"
    end
    local progress_path, stop_path, result_path = paths()
    os.remove(stop_path)
    os.remove(result_path)
    os.remove(progress_path)
    local cfg, dir, file, dest = opts.cfg, opts.dir, opts.file, opts.dest
    local pid = ffiutil.runInSubProcess(function()
        local last, stop = 0, false
        local ok, p, err = pcall(sync.download_one, cfg, dir, file, function(n)
            local now = os.time()
            if now ~= last then
                last = now
                util.save_table(progress_path, { n = n })
                local f = io.open(stop_path, "rb")
                if f then f:close() stop = true end
            end
            return not stop
        end, dest)
        if not ok then p, err = nil, p end
        util.save_table(result_path, { path = p, err = err and tostring(err) or nil })
    end)
    if not pid then return nil end
    Job.dl = { pid = pid, key = file.key, name = file.name, size = file.size }
    local function poll()
        if not ffiutil.isSubProcessDone(pid) then
            opts.schedule(1, poll)
            return
        end
        local res = util.load_table(result_path) or { err = "the download process ended without a result" }
        os.remove(stop_path)
        os.remove(result_path)
        os.remove(progress_path)
        Job.dl = nil
        util.forget_cached()  -- the download process wrote the sync state
        local ok, e = pcall(opts.on_done, res.path, res.err)
        if not ok then pcall(function() require("logger").warn("librarysync: after download:", e) end) end
        next_in_queue(Job)
    end
    opts.schedule(1, poll)
    return "started"
end
M.start = start

return M
