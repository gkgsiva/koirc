--- Browse-only books: listed in the Library from the on-device catalog, downloaded only when
-- you open one (tap → Download and open). Sync, background sync, quick sync, "Download
-- everything in this folder" and the sync preview leave them out.
--
-- A file is browse only when (first match wins):
--   1. you marked the book yourself (cfg.ondemand_path: { [key] = "browse" | "sync" });
--      "sync" brings one book back into normal syncing whatever else says;
--   2. the Library marks the file (acquisition link library:on_demand="1"), or the file came
--      from a Telegram channel (library:source="telegram") and "Files from Telegram" is on;
--   3. its format is one of cfg.ondemand_formats (PDF by default);
--   4. every Library folder the book is in is set to "Browse only" (Folders to sync).
-- Books already on the device stay; Read later, Keep offline and Next in series still fetch
-- a browse-only book at the next sync, because you asked for that one.
local util = require("librarysync/util")

local M = {}

M.DEFAULT_FORMATS = { pdf = true }
M.FORMATS = { "pdf", "cbz", "epub", "kepub", "azw3", "mobi" }
M.FORMAT_SET = {}
for _, f in ipairs(M.FORMATS) do M.FORMAT_SET[f] = true end

local function truthy(v) return v == true or v == "1" or v == "true" end

--- Per-book marks: { [key] = "browse" | "sync" }. Cached on the cfg table for one run.
function M.marks(cfg)
    if not cfg then return {} end
    if cfg._ondemand_marks == nil then
        cfg._ondemand_marks = cfg.ondemand_path and util.load_table(cfg.ondemand_path) or {}
    end
    return cfg._ondemand_marks
end

function M.set_mark(cfg, key, mark)
    local marks = cfg.ondemand_path and util.load_table(cfg.ondemand_path) or {}
    marks[key] = mark
    if cfg.ondemand_path then util.save_table(cfg.ondemand_path, marks) end
    cfg._ondemand_marks = marks
end

--- Is this file browse only? folders: the Library folders the book is in (default file.folders).
-- Returns true/false and why: "book", "server", "telegram", "format", "folder".
function M.is(cfg, file, folders)
    if not (cfg and file) then return false end
    local mark = M.marks(cfg)[file.key]
    if mark == "sync" then return false, "book" end
    if mark == "browse" then return true, "book" end
    return M.rule(cfg, file, folders)
end

--- The general rule alone (server flag, Telegram, format, folders), without your own marks.
function M.rule(cfg, file, folders)
    if not (cfg and file) then return false end
    if file.on_demand then return true, "server" end
    if file.source == "telegram" and cfg.ondemand_telegram ~= false then return true, "telegram" end
    local formats = cfg.ondemand_formats or {}  -- main.lua passes the setting (PDF by default)
    if file.ext and formats[file.ext] then return true, "format" end
    folders = folders or file.folders
    local skip = cfg.skip_folders
    if skip and folders and #folders > 0 then
        for _, f in ipairs(folders) do
            if not skip[f] then return false end
        end
        return true, "folder"
    end
    return false
end

--- Link attributes the Library may send (newer servers): source, on-demand flag, and (Library
-- v1.58.0) the Telegram group a file came from and the file's own page count.
function M.from_link(link)
    local src = link["library:source"]
    local group = link["library:group"]
    local pages = tonumber(link["library:pages"])
    return (src and src ~= "") and src or nil, truthy(link["library:on_demand"]) or nil,
        (group and group ~= "") and group or nil, (pages and pages > 0) and math.floor(pages) or nil
end

--- Keys of browse-only files among the crawl (folders) and the catalog, as a set.
function M.keys(cfg, folders, cat)
    local set = {}
    for _, f in ipairs(folders or {}) do
        for _, file in ipairs(f.files or {}) do
            -- the folder rule is the catalog's job (a book may sit in a synced folder too)
            if M.is(cfg, file, file.folders or { f.name }) then set[file.key] = true end
        end
    end
    for _, b in ipairs(cat and cat.books or {}) do
        for _, file in ipairs(b.files or {}) do
            if set[file.key] == nil and M.is(cfg, file, b.folders) then set[file.key] = true end
        end
    end
    return set
end

--- Take browse-only files out of a crawl (in place). Returns how many were taken out.
function M.drop(folders, set)
    local n = 0
    for _, f in ipairs(folders or {}) do
        local keep = {}
        for _, file in ipairs(f.files or {}) do
            if set[file.key] then n = n + 1 else keep[#keep + 1] = file end
        end
        f.files = keep
    end
    return n
end

--- Browse-only books of the catalog that are not on the device: count and total bytes.
function M.waiting(cfg, cat, state, set)
    set = set or M.keys(cfg, nil, cat)
    local n, bytes = 0, 0
    local files = state and state.files or {}
    for _, b in ipairs(cat and cat.books or {}) do
        for _, file in ipairs(b.files or {}) do
            if set[file.key] and not (files[file.key] and next(files[file.key])) then
                n = n + 1
                bytes = bytes + (tonumber(file.size) or 0)
            end
        end
    end
    return n, bytes
end

function M.size_text(bytes)
    bytes = tonumber(bytes)
    if not bytes or bytes <= 0 then return "" end
    if bytes >= 1073741824 then return string.format("%.1f GB", bytes / 1073741824) end
    if bytes < 1048576 then return string.format("%d KB", math.max(1, math.floor(bytes / 1024 + 0.5))) end
    return string.format("%.1f MB", bytes / 1048576)
end


-------------------------------------------------------------------------------
-- v2.9: tidy titles, Telegram groups, download cache, finished-and-removed, warnings
-------------------------------------------------------------------------------

local BOOK_EXT = { pdf = true, epub = true, kepub = true, azw3 = true, azw = true, mobi = true, cbz = true,
                   cbr = true, djvu = true, fb2 = true, txt = true, rtf = true, doc = true, docx = true, zip = true }

--- A messy file name as a readable title: "The_Martian_final (2).pdf" -> "The Martian".
-- Takes off a book extension, copy markers at the end ((2), [1], _final, -final, (final), _copy,
-- " - Copy"), and uses spaces for underscores (and for dots, in a name with no spaces).
-- A tidy title comes back as it was.
function M.tidy(s)
    if type(s) ~= "string" or s == "" then return s end
    local t = s
    local base, ext = t:match("^(.+)%.([%w]+)$")
    if base and BOOK_EXT[ext:lower()] then t = base end
    local before
    repeat
        before = t
        t = t:gsub("%s*%(%d+%)$", ""):gsub("%s*%[%d+%]$", "")
        t = t:gsub("[_%-]+[Ff][Ii][Nn][Aa][Ll]$", ""):gsub("%s*%([Ff][Ii][Nn][Aa][Ll]%)$", "")
        t = t:gsub("[_%-]+[Cc][Oo][Pp][Yy]$", ""):gsub("%s+%-%s+[Cc]opy$", ""):gsub("%s*%([Cc]opy%)$", "")
        t = t:gsub("[%s_%-]+$", "")
    until t == before
    if t:find("_", 1, true) then t = t:gsub("_+", " ") end
    if not t:find(" ", 1, true) and select(2, t:gsub("%.", "")) >= 2 then t = t:gsub("%.", " ") end
    t = t:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return t ~= "" and t or s
end

--- The Telegram group of a file ("@name"), or "" for a Telegram file of an older Library that
-- does not name it; nil when the file is not from Telegram.
function M.group_of(file)
    if not file then return nil end
    if file.group then
        local g = tostring(file.group)
        return g:match("^%-?%d+$") and g or ("@" .. g:gsub("^@", ""))
    end
    if file.source == "telegram" then return "" end
end

--- Books of the catalog by Telegram group: sorted { {name=, books=} } (name "" = not named).
function M.groups(cat)
    local by, order = {}, {}
    for _, b in ipairs(cat and cat.books or {}) do
        local seen = {}
        for _, f in ipairs(b.files or {}) do
            local g = M.group_of(f)
            if g and not seen[g] then
                seen[g] = true
                if not by[g] then by[g] = {} order[#order + 1] = g end
                table.insert(by[g], b)
            end
        end
    end
    table.sort(order, function(a, b)
        if (a == "") ~= (b == "") then return b == "" end
        return a:lower() < b:lower()
    end)
    local out = {}
    for _, g in ipairs(order) do out[#out + 1] = { name = g, books = by[g] } end
    return out
end

-- The download cache: browse-only books fetched on demand, { [key] = time fetched or opened }.
function M.cache(cfg)
    return cfg and cfg.ondemand_cache_path and util.load_table(cfg.ondemand_cache_path) or {}
end

function M.note_fetched(cfg, key, now)
    if not (cfg and cfg.ondemand_cache_path and key) then return end
    local c = M.cache(cfg)
    c[key] = now or os.time()
    util.save_table(cfg.ondemand_cache_path, c)
end

local function forget(cfg, keys)
    if not (cfg and cfg.ondemand_cache_path) then return end
    local c = M.cache(cfg)
    for k in pairs(keys) do c[k] = nil end
    util.save_table(cfg.ondemand_cache_path, c)
end

-- A cached book as extras.remove_books wants it, or nil when it is not here or must stay
-- (open in the reader, kept offline, on Read later, or in protect).
local function removable(cfg, cat, state, key, protect)
    if protect and protect[key] then return nil end
    local pins = cfg.pins_path and util.load_table(cfg.pins_path) or {}
    local queue = cfg.queue_path and util.load_table(cfg.queue_path) or {}
    if pins[key] or queue[key] then return nil end
    local rec = (state.files or {})[key]
    if not rec then return nil end
    local paths, size = {}, 0
    for p, sz in pairs(rec) do
        if cfg.open_path and p == cfg.open_path then return nil end
        paths[#paths + 1] = p
        size = size + (tonumber(sz) or 0)
    end
    if #paths == 0 then return nil end
    table.sort(paths)
    local book, file
    for _, b in ipairs(cat and cat.books or {}) do
        for _, f in ipairs(b.files or {}) do if f.key == key then book, file = b, f end end
    end
    return { key = key, paths = paths, size = size, file = file,
             title = book and book.title or paths[1]:match("([^/]+)$") }
end

--- Cached browse-only books that are on the device, oldest fetched first.
function M.cached_books(cfg, cat, state, protect)
    local list = {}
    for key, at in pairs(M.cache(cfg)) do
        local b = removable(cfg, cat, state, key, protect)
        if b then b.at = tonumber(at) or 0 list[#list + 1] = b end
    end
    table.sort(list, function(a, b) if a.at ~= b.at then return a.at < b.at end return a.key < b.key end)
    return list
end

--- "Keep at most N": the oldest cached books beyond cfg.ondemand_keep (0/nil = no cap).
function M.over_cap(cfg, cat, state, protect)
    local keep = tonumber(cfg.ondemand_keep) or 0
    if keep <= 0 then return {} end
    local list = M.cached_books(cfg, cat, state, nil)
    local n = #list
    local out = {}
    for _, b in ipairs(list) do
        if n <= keep then break end
        if not (protect and protect[b.key]) then out[#out + 1] = b n = n - 1 end
    end
    return out
end

--- Finished browse-only books past "Remove after finishing" (cfg.ondemand_remove_days; 0 = off).
function M.finished_due(cfg, cat, state, now)
    local days = tonumber(cfg.ondemand_remove_days) or 0
    if days <= 0 then return {} end
    now = now or os.time()
    local extras = require("librarysync/extras")
    local cached = M.cache(cfg)
    local folders = {}
    for _, b in ipairs(cat and cat.books or {}) do
        for _, f in ipairs(b.files or {}) do folders[f.key] = { file = f, folders = b.folders } end
    end
    local out = {}
    for _, b in ipairs(extras.finished_books(cfg, cat, state)) do
        local c = folders[b.key]
        local browse = cached[b.key] or (c and M.is(cfg, c.file, c.folders))
        if browse and b.finished_at <= now - days * 86400 then out[#out + 1] = b end
    end
    return out
end

--- After a sync (and after an on-demand download): remove finished browse-only books past their
-- time, then the oldest cached ones over the cap. Both go on the Removed books list (undo) and
-- stay in the Library list with ☁. Returns the titles removed.
function M.tidy_up(cfg, cat, state, protect, now)
    local extras = require("librarysync/extras")
    local names = {}
    local due = M.finished_due(cfg, cat, state, now)
    if #due > 0 then
        local n = extras.remove_books(cfg, due, "browse", state)
        for _, t in ipairs(n) do names[#names + 1] = t end
    end
    local over = M.over_cap(cfg, cat, state, protect)
    if #over > 0 then
        local n = extras.remove_books(cfg, over, "cache", state)
        for _, t in ipairs(n) do names[#names + 1] = t end
    end
    local gone = {}
    for k in pairs(M.cache(cfg)) do if not (state.files or {})[k] then gone[k] = true end end
    forget(cfg, gone)
    return names
end

--- Storage guard before an on-demand download of `need` bytes: when the free space would drop
-- below cfg.min_free, or the Library would pass cfg.budget, the oldest cached browse-only books
-- go first (then, for the budget, the finished books as a sync would). protect: the key being
-- downloaded, or a set of keys to leave alone. Returns ok, titles removed, and the reason in
-- plain words when it still does not fit.
function M.make_room(cfg, cat, state, need, protect)
    local extras = require("librarysync/extras")
    need = tonumber(need) or 0
    local key = type(protect) == "string" and protect or nil
    if key then protect = { [key] = true } end
    local names = {}
    local function free_ok()
        if not (cfg.free_space and cfg.min_free and cfg.min_free > 0) then return true end
        local free = cfg.free_space(cfg.base)
        return not free or free - need >= cfg.min_free
    end
    local function budget_ok()
        local budget = tonumber(cfg.budget) or 0
        return budget <= 0 or extras.used_bytes(state) + need <= budget
    end
    local list = M.cached_books(cfg, cat, state, protect)
    local i = 1
    while not (free_ok() and budget_ok()) and list[i] do
        local n = extras.remove_books(cfg, { list[i] }, "cache", state)
        for _, t in ipairs(n) do names[#names + 1] = t end
        i = i + 1
    end
    if not budget_ok() then
        local _ok, more_names = extras.make_room(cfg, cat, state, need, key)
        for _, t in ipairs(more_names or {}) do names[#names + 1] = t end
    end
    if not free_ok() then
        return false, names, string.format("not enough free space (keeps %s free)", M.size_text(cfg.min_free))
    end
    if not budget_ok() then
        return false, names, string.format("over the storage budget of %s", M.size_text(cfg.budget))
    end
    return true, names
end

--- Reasons to ask before a download (each a short phrase), or an empty list.
-- opts: size (bytes), large (bytes; files at least this big count as big), trusted_set (any
-- trusted networks set), on_trusted (on one now), power ({capacity, charging} or nil),
-- min_battery (percent).
function M.warnings(opts)
    local out = {}
    local size, large = tonumber(opts.size), tonumber(opts.large)
    if size and large and large > 0 and size >= large then
        if opts.trusted_set and not opts.on_trusted then
            out[#out + 1] = string.format("it is %s and this is not a trusted Wi-Fi network (a phone hotspot or mobile data counts)", M.size_text(size))
        elseif not opts.trusted_set and opts.always_big then
            out[#out + 1] = string.format("it is %s", M.size_text(size))
        end
    end
    local p = opts.power
    local min = tonumber(opts.min_battery) or 0
    if p and not p.charging and p.capacity and min > 0 and p.capacity < min and (not size or size >= 5 * 1048576) then
        out[#out + 1] = string.format("the battery is at %d%%", p.capacity)
    end
    return out
end

--- Bytes of an unfinished download of `file` to `dest` (its .part file), or 0. A part that
-- belongs to another file or a different copy on the server does not count.
function M.partial(dest, file)
    if not dest then return 0 end
    local part = dest .. ".part"
    local have = util.file_size(part) or 0
    if have <= 0 then return 0 end
    local info = util.load_table(part .. ".info")
    if info and ((info.url and file.url and info.url ~= file.url)
        or (info.size and file.size and info.size ~= file.size)) then return 0 end
    if file.size and have >= file.size then return 0 end
    return have
end

return M
