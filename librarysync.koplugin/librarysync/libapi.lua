-- The Library server calls added in v2.13 (see prompts/library-management-improvements.md in the
-- project, which is the contract): devices, the Send to / Remove from Kindle queue, the change
-- feed, per-device settings, reading stats, shelf editing, wishes for non-admin accounts.
--
-- Every call treats 404, 405 and 501 as "this Library does not have it yet" and returns nil,
-- "unsupported": the plugin then carries on as before. No KOReader dependencies (the sync
-- process and the specs use it); cfg.transport (GET) and cfg.send (other methods) as in sync.lua.
local ltn12 = require("ltn12")
local util = require("librarysync/util")
local json = require("librarysync/json")

local M = {}

local MISSING = { [404] = true, [405] = true, [501] = true }

local function decode(body)
    local ok, v = pcall(json.decode, body or "")
    if ok and type(v) == "table" then return v end
end

--- GET a JSON answer. Returns the table, or nil and "unsupported" / "gone" (410) / an error.
local function get(cfg, path)
    local out = {}
    local code, err = cfg.transport(cfg.server .. path, cfg.headers, ltn12.sink.table(out))
    if not code then return nil, tostring(err) end
    if MISSING[code] then return nil, "unsupported" end
    if code == 410 then return nil, "gone" end
    if code ~= 200 then return nil, "HTTP " .. tostring(code) end
    local v = decode(table.concat(out))
    if not v then return nil, "not JSON" end
    return v
end
M.get = get

--- POST/PUT/DELETE with a JSON body. Returns the decoded answer (or {}), or nil and a reason.
local function send(cfg, method, path, body)
    local httpmod = require("librarysync/http")
    local code, resp = (cfg.send or httpmod.send)(method, cfg.server .. path, cfg.headers, body or "{}")
    if not code then return nil, tostring(resp) end
    if MISSING[code] then return nil, "unsupported" end
    if code == 403 then return nil, "refused" end
    if code < 200 or code >= 300 then
        local v = decode(resp)
        return nil, (v and v.error) and tostring(v.error) or ("HTTP " .. tostring(code))
    end
    return decode(resp) or {}, code
end
M.send = send

-- JSON for the few nested bodies (lists of flat objects).
local function list_json(key, items)
    local parts = {}
    for i, it in ipairs(items) do parts[i] = util.json_object(it) end
    return "{" .. util.json_quote(key) .. ": [" .. table.concat(parts, ", ") .. "]}"
end
M.list_json = list_json

-------------------------------------------------------------------------------
-- Devices
-------------------------------------------------------------------------------

--- This device: { key = random string kept on the device, id = the Library's id once known }.
function M.device(cfg)
    local d = cfg.device_path and util.load_table(cfg.device_path) or nil
    if not (d and d.key) then
        math.randomseed(os.time() + math.floor((os.clock() * 1e6) % 1e6))
        local t = {}
        for i = 1, 24 do t[i] = string.format("%x", math.random(0, 15)) end
        d = { key = table.concat(t) }
        if cfg.device_path then util.save_table(cfg.device_path, d) end
    end
    return d
end

--- The Library's id for this device (registers it the first time). nil, reason when the
-- Library has no devices yet.
function M.register(cfg)
    if not cfg.device_path then return nil, "off" end
    local d = M.device(cfg)
    if d.id and not cfg.device_refresh then return d.id end
    local v, err = send(cfg, "POST", "/api/devices", util.json_object({
        key = d.key, name = cfg.device_name or "KOReader", client = "KOReader-LibrarySync",
        version = tostring(cfg.version or "") }))
    if not v then return nil, err end
    local id = tonumber(v.id)
    if not id then return nil, "no id" end
    d.id, d.name, d.registered_at = id, v.name, os.time()
    util.save_table(cfg.device_path, d)
    return id
end

-------------------------------------------------------------------------------
-- Per-device settings (set on the Library's Devices page)
-------------------------------------------------------------------------------

--- The Library's rule ("all", "unread", "newest:10", "browse", "skip") as the plugin's
-- ("all", "unread", 10, "off"), or nil when unknown.
function M.rule_of(v)
    if v == "all" or v == "unread" then return v end
    if v == "browse" or v == "skip" or v == "off" then return "off" end
    local n = tonumber(tostring(v or ""):match("^newest:(%d+)$") or "")
    if n and n > 0 then return n end
end

--- Fetch this device's settings and save them in cfg.server_settings_path. Returns the table
-- (possibly empty), or nil and a reason.
function M.fetch_settings(cfg, id)
    if not (id and cfg.server_settings_path) then return nil, "off" end
    local v, err = get(cfg, "/api/devices/" .. id .. "/settings")
    if not v then
        if err == "unsupported" then util.save_table(cfg.server_settings_path, {}) end
        return nil, err
    end
    local s = { fetched_at = os.time(), updated_at = type(v.updated_at) == "string" and v.updated_at or nil,
                folder_rules = {}, formats = {} }
    for name, r in pairs(type(v.folder_rules) == "table" and v.folder_rules or {}) do
        local rule = M.rule_of(r)
        if type(name) == "string" and rule then s.folder_rules[name] = rule end
    end
    for name, f in pairs(type(v.formats) == "table" and v.formats or {}) do
        if type(name) == "string" and type(f) == "string" and f ~= "" then s.formats[name] = f:lower() end
    end
    if type(v.default_format) == "string" and v.default_format ~= "" then s.default_format = v.default_format:lower() end
    if type(v.telegram_browse_only) == "boolean" then s.telegram_browse_only = v.telegram_browse_only end
    util.save_table(cfg.server_settings_path, s)
    return s
end

--- Put the Library's settings over the device's in cfg (in place). Folders the Library names
-- take its rule and format; the rest keep the device's. Returns the set of folder names it set.
function M.merge_settings(cfg, s)
    local set = {}
    if type(s) ~= "table" then return set end
    local rules, skip, formats = {}, {}, {}
    for k, v in pairs(cfg.folder_rules or {}) do rules[k] = v end
    for k, v in pairs(cfg.skip_folders or {}) do skip[k] = v end
    for k, v in pairs(cfg.folder_formats or {}) do formats[k] = v end
    for name, rule in pairs(s.folder_rules or {}) do
        skip[name] = rule == "off" or nil
        rules[name] = (rule ~= "off" and rule ~= "all") and rule or nil
        set[name] = true
    end
    for name, f in pairs(s.formats or {}) do formats[name] = f set[name] = true end
    cfg.folder_rules, cfg.skip_folders, cfg.folder_formats = rules, skip, formats
    if s.default_format then cfg.format = s.default_format end
    if s.telegram_browse_only ~= nil then cfg.ondemand_telegram = s.telegram_browse_only end
    return set
end

-------------------------------------------------------------------------------
-- Send to / Remove from this device (the Library's per-device queue)
-------------------------------------------------------------------------------

--- The waiting queue items, or nil and a reason.
function M.queue(cfg, id)
    local v, err = get(cfg, "/api/devices/" .. id .. "/queue")
    if not v then return nil, err end
    local out = {}
    for _, it in ipairs(type(v.items) == "table" and v.items or {}) do
        if type(it) == "table" and tonumber(it.id) and (it.action == "send" or it.action == "remove")
           and tonumber(it.download_id) then
            out[#out + 1] = it
        end
    end
    return out
end

function M.queue_done(cfg, id, item_id, ok, err)
    local body = ok and '{"ok": true}' or util.json_object({ ok = false, error = tostring(err or "failed") })
    return send(cfg, "POST", "/api/devices/" .. id .. "/queue/" .. item_id .. "/done", body)
end

--- A queue item as a file the sync can download ({key, name, url, size, folders}).
function M.queue_file(cfg, it)
    local name = util.safe_name(tostring(it.name ~= nil and it.name ~= json.null and it.name or it.title or ("book " .. it.download_id)), "book")
    local folder = type(it.folder) == "string" and it.folder ~= "" and it.folder or nil
    local url = tostring(it.url or ("/opds/files/" .. it.download_id .. "/" .. util.url_encode(name)))
    return {
        key = "dl" .. math.floor(tonumber(it.download_id)), name = name,
        url = util.resolve(cfg.server .. "/opds", url), size = tonumber(it.size),
        folders = folder and { folder } or {}, title = type(it.title) == "string" and it.title or name,
        ext = (name:match("%.(%w+)$") or ""):lower(),
    }, folder
end

-------------------------------------------------------------------------------
-- Change feed
-------------------------------------------------------------------------------

-- Changes a quick sync cannot follow: something left, moved out or was replaced.
M.FULL_TYPES = { book_removed = true, file_changed = true, folder_removed = true, folder_renamed = true,
                 membership_removed = true }

--- Ask what changed since token. Returns { token=, full=bool, count=n, why= }, or nil and a
-- reason ("unsupported"). No token: just the current position (full = false).
function M.changes(cfg, token)
    local path = "/api/changes" .. (token and ("?since=" .. util.url_encode(token)) or "")
    local v, err = get(cfg, path)
    if not v then
        if err == "gone" then return { full = true, why = "the last sync is too long ago" } end
        return nil, err
    end
    local tok = v.token
    local res = { token = (type(tok) == "string" or type(tok) == "number") and tostring(tok) or nil, full = false, count = 0 }
    for _, c in ipairs(type(v.changes) == "table" and v.changes or {}) do
        res.count = res.count + 1
        if type(c) == "table" and M.FULL_TYPES[c.type] then
            res.full = true
            res.why = res.why or tostring(c.type):gsub("_", " ")
        end
    end
    if v.more == true then res.full, res.why = true, res.why or "many changes" end
    return res
end

-------------------------------------------------------------------------------
-- Reading stats
-------------------------------------------------------------------------------

--- Send the days whose numbers changed since they were last sent (at most 60 a time).
-- stats: { days = { [date] = {pages=, secs=} } }; sent: { [date] = "pages|secs" } (updated).
-- Returns the number sent, or nil and a reason.
function M.push_stats(cfg, id, stats, sent)
    local days = {}
    for date, d in pairs(stats and stats.days or {}) do
        local sig = tostring(d.pages or 0) .. "|" .. tostring(d.secs or 0)
        if sent[date] ~= sig then days[#days + 1] = { date = date, pages = d.pages or 0, seconds = d.secs or 0, sig = sig } end
    end
    if #days == 0 then return 0 end
    table.sort(days, function(a, b) return a.date > b.date end)
    while #days > 60 do table.remove(days) end
    local items = {}
    for i, d in ipairs(days) do items[i] = { date = d.date, pages = d.pages, seconds = d.seconds } end
    local v, err = send(cfg, "POST", "/api/devices/" .. id .. "/stats", list_json("days", items))
    if not v then return nil, err end
    for _, d in ipairs(days) do sent[d.date] = d.sig end
    return #days
end

-------------------------------------------------------------------------------
-- Shelves (lists and collections) from the device
-------------------------------------------------------------------------------

--- Make a list or collection. Returns { id=, title= } or nil, reason.
function M.create_folder(cfg, title, kind)
    local v, err = send(cfg, "POST", "/api/folders", util.json_object({ title = title, kind = kind or "list" }))
    if not v then return nil, err end
    if not tonumber(v.id) then return nil, "no id" end
    return { id = tonumber(v.id), title = type(v.title) == "string" and v.title or title }
end

function M.add_to_folder(cfg, folder_id, download_id)
    return send(cfg, "POST", "/api/folders/" .. folder_id .. "/books", util.json_object({ download_id = download_id }))
end

function M.remove_from_folder(cfg, folder_id, download_id)
    return send(cfg, "DELETE", "/api/folders/" .. folder_id .. "/books/" .. download_id, "{}")
end

-------------------------------------------------------------------------------
-- Wishes (accounts that may not edit the Auto download lists)
-------------------------------------------------------------------------------

--- Send one wish. Returns state ("pending", "approved", ...) or nil, reason.
function M.post_wish(cfg, title, author)
    local v, err = send(cfg, "POST", "/api/wishes", util.json_object({ title = title, author = author or "" }))
    if not v then return nil, err end
    return type(v.state) == "string" and v.state or "pending", tonumber(v.id)
end

--- The account's wishes: list of { id, title, author, state }, or nil, reason.
function M.wishes(cfg)
    local v, err = get(cfg, "/api/wishes")
    if not v then return nil, err end
    local out = {}
    for _, w in ipairs(type(v.items) == "table" and v.items or {}) do
        if type(w) == "table" then out[#out + 1] = w end
    end
    return out
end

return M
