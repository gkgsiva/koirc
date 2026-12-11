--[[--
Mirror the Library's shelves (lists, collections and your own folders) and series into
KOReader collections, holding the books of each that are on the device. Read them from
KOReader's collections view (in ZenOS: the Collections tab).

Only what this plugin added is ever taken out again: books you add to a mirrored collection
yourself stay, and collections you made are never removed. `managed` (saved in
settings/librarysync_collections.lua) remembers, per collection, the files the plugin put there.

Browse-only books (Telegram files, PDFs, ...) that are not on the device get a placeholder:
KOReader drops collection entries whose file is missing, so each one is a small stub file in
cfg.cloud_dir (in the settings folder, so the Library's own folders and the file browser never
show it), named "<title> ☁.html". main.lua opens a stub by downloading the real book (see
LibrarySync:openCloud); the next mirror then puts the real file in the stub's place (same
position), and removing the download puts the stub back. cfg.cloud_dir unset: no placeholders.

The planning part (groups, desired, apply) has no KOReader dependencies and is tested in
spec/run.lua; KOReader's ReadCollection is used through a small adapter:
    exists(name), ensure(name), has(name, path), add(name, path), remove(name, path),
    isEmpty(name), removeCollection(name), and optional replace(name, from, to)
]]

local ltn12 = require("ltn12")
local util = require("librarysync/util")
local ondemand = require("librarysync/ondemand")

local M = {}

-- Folder kinds that are shelves. Series folders come from the "series" choice instead, and the
-- server's "Files in no other folder" is not a shelf.
local SHELF = { list = true, collection = true, own = true }

local function num(n) return tonumber(n or "") or math.huge end

--- Groups to mirror: { {name=, books={catalog books, in order}} }.
-- mode: "shelves", "series" or "both".
function M.groups(cat, mode)
    local out = {}
    if not (cat and cat.books) then return out end
    if mode == "shelves" or mode == "both" then
        local by = {}
        for _, b in ipairs(cat.books) do
            for _, f in ipairs(b.folders or {}) do
                by[f] = by[f] or {}
                table.insert(by[f], b)
            end
        end
        for _, f in ipairs(cat.folders or {}) do
            -- unknown kind (older server): every folder but the series ones is a shelf
            local shelf = f.kind and SHELF[f.kind] or (not f.kind)
            if shelf and by[f.name] then
                local books = by[f.name]
                table.sort(books, function(a, b) return (a.title or ""):lower() < (b.title or ""):lower() end)
                out[#out + 1] = { name = f.name, books = books, folder = f.name }
            end
        end
    end
    if mode == "series" or mode == "both" then
        local by, order = {}, {}
        for _, b in ipairs(cat.books) do
            if b.series and b.series ~= "" then
                if not by[b.series] then by[b.series] = {} order[#order + 1] = b.series end
                table.insert(by[b.series], b)
            end
        end
        table.sort(order, function(a, b) return a:lower() < b:lower() end)
        for _, name in ipairs(order) do
            local books = by[name]
            table.sort(books, function(a, b)
                if num(a.number) ~= num(b.number) then return num(a.number) < num(b.number) end
                return (a.title or "") < (b.title or "")
            end)
            out[#out + 1] = { name = name, books = books }
        end
    end
    return out
end

--- The file of a catalog book on the device: the copy in folder (if given), else any copy the
-- sync recorded. exists(path) checks it is there.
function M.local_file(cfg, state, book, folder, exists)
    for _, f in ipairs(book.files or {}) do
        local rec = state.files and state.files[f.key]
        if rec then
            if folder then
                local p = cfg.base .. "/" .. util.safe_name(folder, "Folder") .. "/" .. util.safe_name(f.name, "book")
                if rec[p] and exists(p) then return p end
            end
            local paths = {}
            for p in pairs(rec) do paths[#paths + 1] = p end
            table.sort(paths)
            for _, p in ipairs(paths) do if exists(p) then return p end end
        end
    end
end

--- The browse-only file of a book that should show as a placeholder (☁), or nil.
function M.cloud_file(cfg, book)
    for _, f in ipairs(book.files or {}) do
        if ondemand.is(cfg, f, book.folders) then return f end
    end
end

local function stubTitle(cfg, book, file)
    local t = book.title or file.name or ""
    if cfg.tidy_titles ~= false then t = book.display_title or ondemand.tidy(t) or t
    else
        local base, ext = t:match("^(.+)%.([%w]+)$")
        if base and ondemand.FORMAT_SET[ext:lower()] then t = base end
    end
    return t
end

--- Where a book's placeholder lives: cfg.cloud_dir/<key>/<title> ☁.html (a folder per key, so
-- two books with the same title never share a stub).
function M.stub_path(cfg, book, file)
    local key = tostring(file.key or "x"):gsub("[^%w%-_]", "_")
    return cfg.cloud_dir .. "/" .. key .. "/" .. util.safe_name(stubTitle(cfg, book, file), "Book") .. " ☁.html"
end

--- Is this path a placeholder? (any file under cloud_dir)
function M.is_stub(cloud_dir, path)
    return cloud_dir ~= nil and type(path) == "string" and path:sub(1, #cloud_dir + 1) == cloud_dir .. "/"
end

-- Where the book's file would be once downloaded (folder copy first, then each Library folder).
local function realCandidates(cfg, book, file, folder)
    local out, seen = {}, {}
    local function add(dir)
        local fname = util.safe_name(file.name, "book")
        local p = dir and (cfg.base .. "/" .. util.safe_name(dir, "Folder") .. "/" .. fname) or (cfg.base .. "/" .. fname)
        if not seen[p] then seen[p] = true out[#out + 1] = p end
    end
    if folder then add(folder) end
    for _, f in ipairs(book.folders or {}) do add(f) end
    add(nil)
    return out
end

local function joinAuthors(a)
    if type(a) == "table" then return #a > 0 and table.concat(a, "\n") or nil end
    return a
end

--- Collections that should exist: name -> array of paths (in order), and the order of names.
-- Also returns stubs (placeholder path -> { key, folder, title, authors, series, number, name })
-- and alts (path -> the other paths the same book had: its stub, or where its file would be),
-- so a book that is downloaded or removed keeps its place in the collection.
function M.desired(cfg, state, groups, exists)
    local desired, names, stubs, alts = {}, {}, {}, {}
    for _, g in ipairs(groups) do
        local name = util.trim(tostring(g.name or ""))
        if name ~= "" then
            local paths = desired[name]
            if not paths then
                paths = {}
                desired[name] = paths
                names[#names + 1] = name
            end
            local seen = {}
            for _, p in ipairs(paths) do seen[p] = true end
            for _, b in ipairs(g.books or {}) do
                local p = M.local_file(cfg, state, b, g.folder, exists)
                local cf = not p and cfg.cloud_dir and M.cloud_file(cfg, b)
                if p and cfg.cloud_dir then
                    -- its placeholder, if it had one (also when it is no longer browse only)
                    local a = {}
                    for _, f in ipairs(b.files or {}) do a[#a + 1] = M.stub_path(cfg, b, f) end
                    alts[p] = a
                elseif cf then
                    p = M.stub_path(cfg, b, cf)
                    alts[p] = realCandidates(cfg, b, cf, g.folder)
                    stubs[p] = stubs[p] or {
                        key = cf.key, folder = g.folder or (b.folders or {})[1], name = cf.name,
                        title = stubTitle(cfg, b, cf), authors = joinAuthors(b.authors),
                        series = b.series, number = b.number, size = cf.size,
                        cover = cfg.cloud_covers and cfg.cloud_covers[cf.key] or nil,
                    }
                end
                if p and not seen[p] then
                    seen[p] = true
                    paths[#paths + 1] = p
                end
            end
        end
    end
    return desired, names, stubs, alts
end

--- Make the collections match desired. Collections with no book on the device are not made.
-- Returns the new managed table, the set of changed names (nil when nothing changed), and
-- per name { added = n, removed = n, created = bool, deleted = bool }.
function M.apply(rc, desired, names, managed, alts)
    managed = managed or {}
    alts = alts or {}
    local new_managed, changed, details = {}, {}, {}
    local any = false
    local function note(name, field)
        local d = details[name]
        if not d then d = { added = 0, removed = 0 } details[name] = d end
        if field == "added" or field == "removed" then d[field] = d[field] + 1 else d[field] = true end
        changed[name] = true
        any = true
    end
    for _, name in ipairs(names) do
        local paths = desired[name]
        local mine, wanted = {}, {}
        for _, p in ipairs(paths) do wanted[p] = true end
        local old = managed[name] or {}
        if #paths > 0 then
            if not rc.exists(name) then rc.ensure(name) note(name, "created") end
            for _, p in ipairs(paths) do
                if not rc.has(name, p) then
                    -- the same book as a stub before (or as a file, now a stub): swap in place
                    local from
                    for _, a in ipairs(alts[p] or {}) do
                        if a ~= p and old[a] and not wanted[a] and rc.has(name, a) then from = a break end
                    end
                    local ok
                    if from and rc.replace then ok = rc.replace(name, from, p) else ok = rc.add(name, p) end
                    -- false: the file is not there (a placeholder that could not be written)
                    if ok ~= false then
                        note(name, "added")
                        mine[p] = true
                    end
                elseif old[p] then
                    mine[p] = true
                end
            end
        end
        for p in pairs(old) do
            if not wanted[p] and rc.exists(name) and rc.has(name, p) then
                rc.remove(name, p)
                note(name, "removed")
            end
        end
        if #paths == 0 and rc.exists(name) and next(old) and rc.isEmpty(name) then
            rc.removeCollection(name)
            note(name, "deleted")
        end
        if next(mine) then new_managed[name] = mine end
    end
    -- shelves or series gone from the Library (or mirroring turned off)
    for name, old in pairs(managed) do
        if desired[name] == nil and rc.exists(name) then
            for p in pairs(old) do
                if rc.has(name, p) then rc.remove(name, p) note(name, "removed") end
            end
            if rc.isEmpty(name) then rc.removeCollection(name) note(name, "deleted") end
        end
    end
    return new_managed, any and changed or nil, details
end

--- One line per changed collection, at most max, then "and n more".
function M.describe(details, names, max)
    local order, seen = {}, {}
    for _, n in ipairs(names or {}) do
        if details[n] and not seen[n] then seen[n] = true order[#order + 1] = n end
    end
    local rest = {}
    for n in pairs(details) do if not seen[n] then rest[#rest + 1] = n end end
    table.sort(rest)
    for _, n in ipairs(rest) do order[#order + 1] = n end
    local lines = {}
    for i, n in ipairs(order) do
        if i > (max or 12) then
            lines[#lines + 1] = string.format("… and %d more", #order - (max or 12))
            break
        end
        local d, parts = details[n], {}
        if d.deleted then
            parts[#parts + 1] = "removed"
        else
            if d.created then parts[#parts + 1] = "new" end
            if d.added > 0 then parts[#parts + 1] = "+" .. d.added end
            if d.removed > 0 then parts[#parts + 1] = "−" .. d.removed end
        end
        lines[#lines + 1] = "• " .. n .. ": " .. table.concat(parts, ", ")
    end
    return lines
end

--- KOReader's collections with the API this needs (KOReader 2024.04 and newer), or nil.
function M.readCollection()
    local ok, RC = pcall(require, "readcollection")
    if not ok or type(RC) ~= "table" or type(RC.coll) ~= "table" then return nil end
    if not RC.addCollection or not RC.addItem or not RC.removeItem or not RC.write then return nil end
    return RC
end

function M.adapter(RC)
    local ok, ffiutil = pcall(require, "ffi/util")
    local reals = {}
    local function real(p)
        local r = reals[p]
        if r then return r end
        r = ok and ffiutil.realpath and ffiutil.realpath(p) or p
        reals[p] = r
        return r
    end
    return {
        exists = function(name) return RC.coll[name] ~= nil end,
        ensure = function(name) if not RC.coll[name] then RC:addCollection(name) end end,
        has = function(name, p)
            local c = RC.coll[name]
            return c ~= nil and (c[p] ~= nil or c[real(p)] ~= nil)
        end,
        -- KOReader's addItem crashes on a file that is not there (v2.13.1): skip it instead
        add = function(name, p)
            local r = real(p)
            local lok, lfs = pcall(require, "libs/libkoreader-lfs")
            local attr = lok and r and lfs.attributes(r) or nil
            if lok and (type(attr) == "table" and attr.mode or attr) ~= "file" then
                pcall(function() require("librarysync/debuglog").write("collections: skipped missing file", p) end)
                return false
            end
            RC:addItem(r, name, type(attr) == "table" and attr or nil)
        end,
        -- keep the entry's position (order): a placeholder becomes its downloaded file, or back
        replace = function(name, from, to)
            local c = RC.coll[name]
            local k = c and (c[from] and from or (c[real(from)] and real(from)))
            local item = k and c[k]
            local lok, lfs = pcall(require, "libs/libkoreader-lfs")
            local r = real(to)
            local attr = lok and lfs.attributes(r) or nil
            if lok and (type(attr) == "table" and attr.mode or attr) ~= "file" then return false end
            if type(attr) ~= "table" then attr = nil end
            if not item then RC:addItem(r, name, attr) return end
            c[k] = nil
            c[r] = { file = r, text = (r:gsub(".*/", "")), order = item.order, attr = attr }
        end,
        remove = function(name, p)
            local c = RC.coll[name]
            if not c then return end
            if c[p] then c[p] = nil else RC:removeItem(real(p), name, true) end
        end,
        isEmpty = function(name) return next(RC.coll[name] or {}) == nil end,
        removeCollection = function(name)
            if RC.removeCollection then RC:removeCollection(name) else RC.coll[name] = nil end
        end,
    }
end

local function esc(s)
    return (tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

--- The placeholder's content: a tiny page with the book's title and author (the cover browser
-- shows them), and a line saying how to get the book if it is ever opened as a page.
function M.stub_html(info)
    local au = info.authors and tostring(info.authors):gsub("\n", ", ") or ""
    return table.concat({
        '<!DOCTYPE html><html><head><meta charset="utf-8"/><title>', esc(info.title), "</title>",
        au ~= "" and ('<meta name="author" content="' .. esc(au) .. '"/>') or "",
        "</head><body><h1>", esc(info.title), "</h1>",
        au ~= "" and ("<p>" .. esc(au) .. "</p>") or "",
        "<p>☁ This book is in your Library but not on this device yet. Tap it in the collection ",
        "(with the Library sync plugin on) to download it, or find it in Library ▸ browse.</p>",
        "</body></html>" })
end

-- Same content (plain values and nested tables)?
local function same(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
M.same = same

local function shq(p) return "'" .. p:gsub("'", "'\\''") .. "'" end

--- Write the placeholders that are missing, save the index (stub path -> info) and delete the
-- placeholders no longer wanted. Nothing is written when nothing changed.
-- hooks (KOReader only, optional): cover(stub, image) sets a placeholder's cover (when it is new
-- or its cover changed), purge(stub) drops what KOReader keeps about a removed one.
function M.write_stubs(cloud_dir, stubs, hooks)
    hooks = hooks or {}
    local index_path = cloud_dir .. "/index.lua"
    local old = util.load_cached(index_path) or {}
    if next(stubs) == nil and next(old) == nil then return end
    util.mkdirs(cloud_dir)
    for p, info in pairs(stubs) do
        local new = not util.file_size(p)
        if new then
            util.mkdirs((p:gsub("/[^/]*$", "")))
            local f, err = io.open(p, "wb")
            if f then f:write(M.stub_html(info)) f:close()
            else pcall(function() require("librarysync/debuglog").write("collections: could not write placeholder", p, err) end) end
        end
        if info.cover and hooks.cover and (new or (old[p] or {}).cover ~= info.cover) and util.file_size(info.cover) then
            pcall(hooks.cover, p, info.cover)
        end
    end
    -- folders that still hold a wanted placeholder (a book whose stub was renamed keeps its folder)
    local keep = {}
    for p in pairs(stubs) do keep[(p:gsub("/[^/]*$", ""))] = true end
    for p in pairs(old) do
        if not stubs[p] and M.is_stub(cloud_dir, p) then
            if hooks.purge then pcall(hooks.purge, p) end
            os.remove(p)
            -- its folder (cloud_dir/<key>), with anything KOReader kept next to it; v2.13.2: not
            -- when the book's new placeholder is in it (that removed freshly written ones)
            local dir = p:gsub("/[^/]*$", "")
            if M.is_stub(cloud_dir, dir) and dir ~= cloud_dir .. "/covers" and not keep[dir] then
                os.execute("rm -rf " .. shq(dir))
            end
        end
    end
    if not same(old, stubs) then util.save_table(index_path, stubs) end
end

--- Covers for the ☁ placeholders (run by the sync, which may use the network): downloads the
-- Library cover of each browse-only book in a mirrored collection that is not on the device
-- into cfg.cloud_dir/covers/<key>.<ext>, at most max per call. covers/index.lua remembers
-- key -> { url, path } (path nil when the download failed: not tried again until the cover
-- changes). Returns the number fetched.
function M.fetch_covers(cfg, cat, state, mode, progress, max)
    if not (cfg.cloud_dir and cat and cat.books and mode and mode ~= "off" and cfg.transport) then return 0 end
    local dir = cfg.cloud_dir .. "/covers"
    local idx_path = dir .. "/index.lua"
    local idx = util.load_table(idx_path) or {}
    local exists = function(p) return (util.file_size(p) or 0) > 0 end
    local n, changed, seen = 0, false, {}
    for _, g in ipairs(M.groups(cat, mode)) do
        for _, b in ipairs(g.books or {}) do
            local f = not seen[b] and b.cover and b.cover ~= "" and M.cloud_file(cfg, b)
            seen[b] = true
            local have = f and idx[f.key]
            if f and not (have and have.url == b.cover and (not have.path or exists(have.path)))
               and not M.local_file(cfg, state or {}, b, nil, exists) then
                if n >= (max or 60) then break end
                if progress and progress("Getting covers for ☁ books") == false then break end
                n = n + 1
                util.mkdirs(dir)
                local ext = (b.cover:gsub("[?#].*$", ""):match("%.(%a+)$") or "jpg"):lower()
                if ext ~= "png" and ext ~= "jpeg" and ext ~= "webp" and ext ~= "gif" then ext = "jpg" end
                local path = dir .. "/" .. tostring(f.key):gsub("[^%w%-_]", "_") .. "." .. ext
                local fh = io.open(path .. ".part", "wb")
                local ok = false
                if fh then
                    local same = util.origin(b.cover) == util.origin(cfg.server or "")
                    local okc, code = pcall(cfg.transport, b.cover,
                        same and cfg.headers or { ["User-Agent"] = "KOReader-LibrarySync" }, ltn12.sink.file(fh))
                    ok = okc and code == 200 and (util.file_size(path .. ".part") or 0) > 0
                end
                if ok then
                    os.remove(path)
                    ok = os.rename(path .. ".part", path) and true or false
                else
                    os.remove(path .. ".part")
                end
                idx[f.key] = { url = b.cover, path = ok and path or nil }
                changed = true
            end
        end
    end
    if changed then util.save_table(idx_path, idx) end
    return n
end

--- key -> cover image path, for the placeholders (from fetch_covers' index).
function M.cover_paths(cloud_dir)
    local out = {}
    for k, v in pairs(cloud_dir and util.load_cached(cloud_dir .. "/covers/index.lua") or {}) do
        if type(v) == "table" and v.path and util.file_size(v.path) then out[k] = v.path end
    end
    return out
end

-- KOReader's side of write_stubs: the placeholder's custom cover, and cleaning up after one.
local function koreaderHooks()
    local okd, DocSettings = pcall(require, "docsettings")
    if not (okd and type(DocSettings) == "table") then return nil end
    local function forget(p)
        local okb, BIM = pcall(require, "bookinfomanager")
        if okb and type(BIM) == "table" and BIM.deleteBookInfo then pcall(BIM.deleteBookInfo, BIM, p) end
    end
    return {
        cover = DocSettings.flushCustomCover and function(p, image)
            DocSettings:flushCustomCover(p, image)
            forget(p)  -- the cover browser looks at it again
        end or nil,
        purge = function(p)
            pcall(function() DocSettings:open(p):purge() end)
            forget(p)
        end,
    }
end

--- The saved placeholder index (stub path -> info).
function M.stub_index(cloud_dir)
    return cloud_dir and util.load_cached(cloud_dir .. "/index.lua") or {}
end

--- Bring the KOReader collections up to date. mode: "off" removes the mirrored ones.
-- Returns changed count, details, names; or nil, error.
function M.mirror(cfg, mode, managed_path, rc_override)
    local RC = rc_override and true or M.readCollection()
    if not RC then return nil, "This KOReader version has no named collections. Update KOReader to use this." end
    local rc = rc_override or M.adapter(RC)
    local desired, names, stubs, alts = {}, {}, {}, {}
    if mode ~= "off" then
        -- read only here: the copies kept in memory will do
        local cat = util.load_cached(cfg.catalog_path)
        local state = util.load_cached(cfg.state_path) or {}
        -- a book in several shelves and series is looked at once
        local seen = {}
        local exists = function(p)
            local e = seen[p]
            if e == nil then e = (util.file_size(p) or 0) > 0 seen[p] = e end
            return e
        end
        if cfg.cloud_dir then cfg.cloud_covers = M.cover_paths(cfg.cloud_dir) end
        desired, names, stubs, alts = M.desired(cfg, state, M.groups(cat, mode), exists)
    end
    -- placeholders first: a collection entry needs its file to be there
    if cfg.cloud_dir then M.write_stubs(cfg.cloud_dir, stubs, not rc_override and koreaderHooks() or nil) end
    local managed = util.load_table(managed_path) or {}
    local new_managed, changed, details = M.apply(rc, desired, names, managed, alts)
    if not same(managed, new_managed) then util.save_table(managed_path, new_managed) end
    if not changed then return 0, {}, names end
    local n = 0
    for _ in pairs(changed) do n = n + 1 end
    if not rc_override then
        local ok, err = pcall(RC.write, RC, changed)
        if not ok then return nil, tostring(err) end
    end
    return n, details, names
end

return M
