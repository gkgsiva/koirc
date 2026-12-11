-- Incremental OPDS sync: walks the server's folders and downloads every book
-- into <base>/<folder name>/<file name>.
local ltn12 = require("ltn12")
local xml = require("librarysync/xml")
local util = require("librarysync/util")
local httpmod = require("librarysync/http")
local extras = require("librarysync/extras")
local more = require("librarysync/more")
local conflicts = require("librarysync/conflicts")
local wishlist = require("librarysync/wishlist")
local update = require("librarysync/update")
local progressmod = require("librarysync/progress")
local ondemand = require("librarysync/ondemand")
local libapi = require("librarysync/libapi")

local M = {}

local ACQ = "http://opds-spec.org/acquisition"

local function is_acq(rel) return rel and rel:sub(1, #ACQ) == ACQ end

-- Fetch and parse one feed.
local function fetch_feed(cfg, url)
    local body = {}
    local code, hdrs = cfg.transport(url, cfg.headers, ltn12.sink.table(body))
    if not code then return nil, tostring(hdrs) end
    if code == 401 or code == 403 then return nil, "login refused (HTTP " .. code .. "): check the user name, password or token" end
    if code ~= 200 then return nil, "HTTP " .. tostring(code) .. " for " .. url end
    local text = table.concat(body)
    if not text:find("<feed", 1, true) then return nil, "not an OPDS feed: " .. url end
    return xml.parse(text)
end
M.fetch_feed = fetch_feed

--- "Dune #2 - file.epub" when the book is in a series (unless the name already starts with it).
function M.series_name(fname, series, number)
    if not series or series == "" then return fname end
    if fname:lower():sub(1, #series) == series:lower() then return fname end
    local num = number and number ~= "" and (" #" .. number:gsub("%.0+$", "")) or ""
    return series .. num .. " - " .. fname
end

--- File format of an acquisition link: "epub", "kepub", "pdf"... (a "x.kepub.epub" is kepub).
function M.ext_of(path, mime)
    local low = tostring(path or ""):lower()
    if low:match("%.kepub%.epub$") or low:match("%.kepub$") or tostring(mime or ""):find("kepub", 1, true) then
        return "kepub"
    end
    return low:match("%.(%w+)$") or ""
end

-- Formats in the order taken when the preferred one is not offered.
M.FORMAT_ORDER = { "epub", "kepub", "azw3", "mobi", "pdf", "cbz", "fb2", "txt" }

--- Format preference of a Library folder: cfg.folder_formats[name], else cfg.format, else
-- "epub". "all" keeps every format the server offers.
function M.format_pref(cfg, folder)
    local p = folder and cfg.folder_formats and cfg.folder_formats[folder]
    if not p or p == "default" then p = cfg.format end
    return p or "epub"
end

--- One file per book, in the preferred format (or the first of FORMAT_ORDER the server has).
function M.pick_format(files, pref)
    if pref == "all" or #files <= 1 then return files end
    local rank = { [pref] = 0 }
    for i, e in ipairs(M.FORMAT_ORDER) do if rank[e] == nil then rank[e] = i end end
    local best, br = nil, math.huge
    for i, f in ipairs(files) do
        local r = (rank[f.ext] or 100) + i / 1000
        if r < br then best, br = f, r end
    end
    return { best }
end

--- The downloadable files of one OPDS book entry: { {key=, name=, url=, size=, series=, number=} }.
function M.book_files(cfg, page_url, book)
    local out = {}
    local sname, snum = xml.series(book)
    local folders = xml.folders(book)
    for _, link in ipairs(book.links) do
        if is_acq(link.rel) then
            local path = link.href:gsub("[?#].*$", "")
            local id = path:match("/files/(%d+)")
            local fname = util.url_decode(path:match("([^/]+)$") or "")
            if fname == "" or fname:match("^%d+$") then fname = book.title end
            if cfg.series_in_names ~= false then fname = M.series_name(fname, sname, snum) end
            local source, on_demand, group, pages = ondemand.from_link(link)
            out[#out + 1] = {
                key = id and ("dl" .. id) or path,
                name = util.safe_name(fname, "book"),
                url = util.resolve(page_url, link.href),
                size = tonumber(link.length),
                series = sname, number = snum, title = book.title, folders = folders,
                ext = M.ext_of(path, link.type),
                source = source, on_demand = on_demand, group = group, pages = pages,
            }
        end
    end
    return out
end

--- List the server's folders and the files in each.
-- Returns { {name=, files={ {key=, name=, url=, size=} }} } or nil, err.
local function read_folder(cfg, folder, progress)
    local page, seen = folder.url, {}
    while page and not seen[page] do
        seen[page] = true
        if progress and progress("Reading folder " .. folder.name) == false then return nil, "cancelled" end
        local feed, perr = fetch_feed(cfg, page)
        if not feed then return nil, perr end
        folder.entries = folder.entries or {}
        for _, book in ipairs(feed.entries) do
            folder.entries[#folder.entries + 1] = { entry = book, page = page }
            local pref = M.format_pref(cfg, folder.name)
            for _, file in ipairs(M.pick_format(M.book_files(cfg, page, book), pref)) do
                folder.files[#folder.files + 1] = file
            end
        end
        local nxt = xml.link(feed, "next")
        page = nxt and util.resolve(page, nxt.href) or nil
    end
    return folder
end

-- What kind of Library folder a /opds/folders entry is, from its text ("List · 5 books").
local KINDS = { ["Series"] = "series", ["List"] = "list", ["Your folder"] = "own",
                ["Collection"] = "collection", ["Files in no other folder"] = "others" }
function M.folder_kind(content)
    local label = tostring(content or ""):match("^(.-)%s+·") or ""
    return KINDS[label]
end

--- The book count of a /opds/folders entry ("List · 5 books" -> 5), or nil.
function M.folder_count(content)
    return tonumber(tostring(content or ""):match("·%s*(%d+)"))
end

--- Kind, count, id and editable of a /opds/folders entry, into folder (in place): from the
-- Library's <library:folder id= kind= count= editable=/> (v2.13 contract), else from its text.
function M.folder_info(folder, e)
    local lf = e.library_folder or {}
    folder.kind = (lf.kind and lf.kind ~= "") and lf.kind or M.folder_kind(e.content)
    folder.count = tonumber(lf.count or "") or M.folder_count(e.content)
    folder.id = tonumber(lf.id or "")
    folder.editable = lf.editable == "true" or nil
    return folder
end

local read_all  -- below

--- The books of a Library folder found in /opds/all (each book entry names its folders as
-- categories, and its series), or nil when the count differs from the folder's own count
-- ("List · 5 books"): then the folder is read itself.
function M.folder_from_all(cfg, folder, all)
    if not (all and folder.count) then return nil end
    local entries, files = {}, {}
    local pref = M.format_pref(cfg, folder.name)
    for _, it in ipairs(all) do
        local e = it.entry
        local inside = false
        for _, n in ipairs(xml.folders(e)) do if n == folder.name then inside = true break end end
        if not inside and folder.kind == "series" then inside = (xml.series(e)) == folder.name end
        if inside then
            entries[#entries + 1] = it
            for _, file in ipairs(M.pick_format(M.book_files(cfg, it.page, e), pref)) do files[#files + 1] = file end
        end
    end
    if #entries ~= folder.count then return nil end
    return entries, files
end

function M.crawl(cfg, progress)
    if cfg.only then
        -- one folder (the browser's "Download everything in this folder"): no need to walk the root
        local folder, err = read_folder(cfg, { name = cfg.only.name, url = cfg.only.url, files = {} }, progress)
        if not folder then return nil, err end
        return { folder }
    end
    local root = cfg.server .. "/opds"
    local rootfeed, err = fetch_feed(cfg, root)
    if not rootfeed then return nil, err end
    -- Find the "Folders" subsection by its path, falling back to the known one.
    local folders_url = cfg.server .. "/opds/folders"
    for _, e in ipairs(rootfeed.entries) do
        local l = xml.link(e, "subsection")
        if l and l.href:match("/folders/?$") then folders_url = util.resolve(root, l.href) end
    end
    local ff, ferr = fetch_feed(cfg, folders_url)
    if not ff then return nil, ferr end
    -- Full sync (v2.12): the whole catalog (/opds/all) is read once, first. A folder whose books
    -- can all be told from it (same count) is not read page by page as well; build_catalog
    -- uses the same list. An older Library without /opds/all: every folder is read.
    local all
    if cfg.catalog_path and not cfg.read_every_folder then
        local aerr
        all, aerr = read_all(cfg, cfg.server .. "/opds/all", progress, "Reading the catalog")
        if aerr == "cancelled" then return nil, aerr end
        cfg.all_entries = all or false
    end
    local out = {}
    for _, e in ipairs(ff.entries) do
        local l = xml.link(e, "subsection")
        if l then
            local folder = { name = e.title, files = {}, url = util.resolve(folders_url, l.href) }
            M.folder_info(folder, e)
            local entries, files = nil, nil
            if not (cfg.skip_folders and cfg.skip_folders[e.title]) then
                entries, files = M.folder_from_all(cfg, folder, all)
            end
            if cfg.skip_folders and cfg.skip_folders[e.title] then
                folder.skipped = true  -- listed (the browser shows it), not read or downloaded
            elseif entries then
                folder.entries, folder.files, folder.from_all = entries, files, true
            else
                local rerr
                folder, rerr = read_folder(cfg, folder, progress)
                if not folder then return nil, rerr end
            end
            out[#out + 1] = folder
        end
    end
    return out
end

--- One catalog book from an OPDS entry (nil when it has no file).
function M.entry_book(cfg, page, e)
    local files = M.book_files(cfg, page, e)
    if #files == 0 then return nil end
    local sname, snum = xml.series(e)
    local cover = xml.link(e, "http://opds-spec.org/image")
    return {
        id = e.id ~= "" and e.id or e.title, title = e.title, authors = e.authors or {}, updated = e.updated or "",
        display_title = (e.display_title and e.display_title ~= "") and e.display_title or nil,
        series = sname, number = snum, folders = xml.folders(e), files = files,
        progress = e.progress, last_read = util.iso_time(e.last_read), added = e.added,
        status = (e.status and e.status ~= "") and e.status or nil,
        reading_status = (e.reading_status and e.reading_status ~= "") and e.reading_status or nil,
        my_rating = e.my_rating, pages = e.pages,
        cover = cover and cover.href and util.resolve(page, cover.href) or nil,
    }
end

--- Read every page of a book feed: list of parsed entries, or nil, err.
function read_all(cfg, url, progress, label)
    local out, page, seen = {}, url, {}
    while page and not seen[page] do
        seen[page] = true
        if progress and progress(label) == false then return nil, "cancelled" end
        local feed, err = fetch_feed(cfg, page)
        if not feed then return nil, err end
        for _, e in ipairs(feed.entries) do out[#out + 1] = { entry = e, page = page } end
        local nxt = xml.link(feed, "next")
        page = nxt and util.resolve(page, nxt.href) or nil
    end
    return out
end

--- Build the on-device copy of the catalog that the Library browser shows (it never asks the
-- server itself). folders: the crawl, for folder order and links.
-- Returns { synced_at, books = { {id, title, authors, updated, series, number, folders, files} },
--           reading = { [id] = true }, folders = { {name, url} } }.
function M.build_catalog(cfg, folders, progress)
    -- full_at: the last full sync (a weekly one follows the quick ones, see main.lua autoCheck)
    local cat = { synced_at = os.time(), full_at = os.time(), books = {}, reading = {}, folders = {} }
    for _, f in ipairs(folders) do
        cat.folders[#cat.folders + 1] = { name = f.name, url = f.url, kind = f.kind, count = f.count, id = f.id, editable = f.editable }
    end
    local summaries = {}
    local function add(list)
        local seen = {}
        for _, b in ipairs(cat.books) do seen[b.id] = true end
        for _, it in ipairs(list) do
            local e = it.entry
            local b = M.entry_book(cfg, it.page, e)
            if b and not seen[b.id] then
                seen[b.id] = true
                if e.summary and e.summary ~= "" then summaries[b.id] = e.summary end
                cat.books[#cat.books + 1] = b
            end
        end
    end
    -- read by the crawl already (false: this Library has no /opds/all)
    local all = cfg.all_entries
    if all == nil then all = read_all(cfg, cfg.server .. "/opds/all", progress, "Reading the catalog") end
    if all then
        add(all)
        cat.complete = true  -- every book on the server (cleanup relies on it)
    else
        -- older server without /opds/all: the books in folders
        local list = {}
        for _, f in ipairs(folders) do
            for _, e in ipairs(f.entries or {}) do list[#list + 1] = e end
        end
        add(list)
    end
    cat.reading = M.read_reading(cfg, progress, cat) or {}
    cat.newest = ""
    for _, b in ipairs(cat.books) do if (b.updated or "") > cat.newest then cat.newest = b.updated end end
    return cat, summaries
end

--- Books started on the server ("Continue reading"): set of ids. With cat, also brings the
-- progress and last-read time of those books up to date in it (a quick sync sees no others).
function M.read_reading(cfg, progress, cat)
    local reading = read_all(cfg, cfg.server .. "/opds/reading", progress, "Reading the catalog")
    if not reading then return nil end
    local out, index = {}, {}
    for i, b in ipairs(cat and cat.books or {}) do index[b.id] = i end
    for _, it in ipairs(reading) do
        local id = it.entry.id ~= "" and it.entry.id or it.entry.title
        out[id] = true
        local b = index[id] and cat.books[index[id]]
        if b then
            b.progress = it.entry.progress or b.progress
            b.last_read = util.iso_time(it.entry.last_read) or b.last_read
            if it.entry.status and it.entry.status ~= "" then b.status = it.entry.status end
            if it.entry.reading_status and it.entry.reading_status ~= "" then b.reading_status = it.entry.reading_status end
            if it.entry.my_rating then b.my_rating = it.entry.my_rating end
        end
    end
    return out
end

--- Quick sync's look at the folder list (one request): folders new on the server, or whose
-- book count changed, are read again and the catalog's book memberships brought up to date;
-- folders gone from the server are dropped. Folders from catalogs older than the counts are
-- only read when new. Returns { {name=, files=} } for the folders read (skipped ones: none),
-- "cancelled", or nil when the list could not be read (the quick sync goes on without it).
function M.refresh_folders(cfg, cat, progress)
    if progress and progress("Looking for new folders") == false then return "cancelled" end
    local url = cfg.server .. "/opds/folders"
    local ff = fetch_feed(cfg, url)
    if not ff then return nil end
    local old = {}
    for _, f in ipairs(cat.folders or {}) do old[f.name] = f end
    local list, seen, read = {}, {}, {}
    for _, e in ipairs(ff.entries) do
        local l = xml.link(e, "subsection")
        if l and e.title and e.title ~= "" and not seen[e.title] then
            seen[e.title] = true
            local f = { name = e.title, url = util.resolve(url, l.href) }
            M.folder_info(f, e)
            local was = old[f.name]
            list[#list + 1] = f
            local changed = not was or (was.count ~= nil and was.count ~= f.count)
            if changed and not (cfg.skip_folders and cfg.skip_folders[f.name]) then read[#read + 1] = f end
        end
    end
    if #list == 0 and #(cat.folders or {}) > 0 then return nil end  -- odd answer: keep what we have
    local index = {}
    for i, b in ipairs(cat.books or {}) do index[b.id] = i end
    local out = {}
    for _, f in ipairs(read) do
        local folder, ferr = read_folder(cfg, { name = f.name, url = f.url, files = {} }, progress)
        if not folder then
            if ferr == "cancelled" then return "cancelled" end
            f.count = (old[f.name] or {}).count  -- read again next time
        else
            local inside = {}
            for _, it in ipairs(folder.entries or {}) do
                local e = it.entry
                local id = e.id ~= "" and e.id or e.title
                inside[id] = true
                if not index[id] then
                    local b = M.entry_book(cfg, it.page, e)
                    if b then cat.books[#cat.books + 1] = b index[id] = #cat.books end
                end
            end
            for _, b in ipairs(cat.books) do
                b.folders = b.folders or {}
                local at
                for i, n in ipairs(b.folders) do if n == f.name then at = i break end end
                if inside[b.id] and not at then
                    b.folders[#b.folders + 1] = f.name
                elseif at and not inside[b.id] then
                    table.remove(b.folders, at)
                end
            end
            out[#out + 1] = { name = f.name, files = folder.files }
        end
    end
    -- folders no longer on the server: out of the catalog and out of its books
    for name in pairs(old) do
        if not seen[name] then
            for _, b in ipairs(cat.books or {}) do
                for i = #(b.folders or {}), 1, -1 do
                    if b.folders[i] == name then table.remove(b.folders, i) end
                end
            end
        end
    end
    cat.folders = list
    return out
end

--- Quick sync: only the books added (or given a new file) since the last sync, found at the
-- top of /opds/recent. Updates the saved catalog in place and returns folders for M.plan,
-- or nil when a full sync is needed (no catalog yet). Folders new on the server or whose book
-- count changed are read again (M.refresh_folders); books swapped between folders with no
-- count change, and books removed from the server, are only seen by a full sync.
function M.quick_crawl(cfg, progress)
    local cat = cfg.catalog_path and util.load_table(cfg.catalog_path)
    if not (cat and cat.books and cat.newest and cat.newest ~= "") then return nil end
    local new, page, seen = {}, cfg.server .. "/opds/recent", {}
    while page and not seen[page] do
        seen[page] = true
        if progress and progress("Looking for new books") == false then return nil, "cancelled" end
        local feed, err = fetch_feed(cfg, page)
        if not feed then return nil, err end
        local older = false
        for _, e in ipairs(feed.entries) do
            if (e.updated or "") <= cat.newest then older = true break end
            new[#new + 1] = { entry = e, page = page }
        end
        if older then break end
        local nxt = xml.link(feed, "next")
        page = nxt and util.resolve(page, nxt.href) or nil
    end
    -- merge into the catalog
    local index = {}
    for i, b in ipairs(cat.books) do index[b.id] = i end
    local summaries = cfg.summaries_path and util.load_table(cfg.summaries_path) or {}
    local by_folder, order = {}, {}
    for _, it in ipairs(new) do
        local e = it.entry
        local b = M.entry_book(cfg, it.page, e)
        if b then
            local id, files = b.id, b.files
            if index[id] then cat.books[index[id]] = b else cat.books[#cat.books + 1] = b index[id] = #cat.books end
            if e.summary and e.summary ~= "" then summaries[id] = e.summary end
            if (b.updated or "") > cat.newest then cat.newest = b.updated end
            for _, fname in ipairs(b.folders) do
                if not (cfg.skip_folders and cfg.skip_folders[fname]) then
                    if not by_folder[fname] then by_folder[fname] = {} order[#order + 1] = fname end
                    for _, f in ipairs(M.pick_format(files, M.format_pref(cfg, fname))) do table.insert(by_folder[fname], f) end
                end
            end
        end
    end
    -- folders, lists and collections made or changed on the server since the last sync (a
    -- collection made in the web app holds books that are not new, so /opds/recent misses them)
    local changed = M.refresh_folders(cfg, cat, progress)
    if changed == "cancelled" then return nil, "cancelled" end
    for _, ch in ipairs(type(changed) == "table" and changed or {}) do
        if not by_folder[ch.name] then order[#order + 1] = ch.name end
        by_folder[ch.name] = ch.files  -- every file of the folder (new books' files among them)
    end
    -- keep folder names known to the catalog
    local known = {}
    for _, f in ipairs(cat.folders or {}) do known[f.name] = true end
    for _, fname in ipairs(order) do
        if not known[fname] then
            cat.folders[#cat.folders + 1] = { name = fname }
            known[fname] = true
        end
    end
    cat.reading = M.read_reading(cfg, progress, cat) or cat.reading
    cat.synced_at = os.time()
    util.save_table(cfg.catalog_path, cat)
    if cfg.summaries_path then util.save_table(cfg.summaries_path, summaries) end
    local folders = {}
    for _, fname in ipairs(order) do folders[#folders + 1] = { name = fname, files = by_folder[fname] } end
    return folders, nil, #new
end

--- Turn the crawl into download items: one per server file, with every local place it belongs.
-- Folder and file names are made unique so two different files never share a path.
function M.plan(folders, base)
    local items, by_key, taken = {}, {}, {}
    local used_dirs = {}
    for _, f in ipairs(folders) do
        local dir = util.safe_name(f.name, "Folder")
        local low = dir:lower()
        if used_dirs[low] and used_dirs[low] ~= f.name then
            dir = dir .. " (" .. ((f.url or ""):match("/(%d+)/?$") or tostring(#items)) .. ")"
        end
        used_dirs[dir:lower()] = f.name
        for _, file in ipairs(f.files) do
            local it = by_key[file.key]
            if not it then
                it = { key = file.key, url = file.url, size = file.size, name = file.name, dests = {}, folder = f.name }
                by_key[file.key] = it
                items[#items + 1] = it
            end
            local path = base .. "/" .. dir .. "/" .. file.name
            if taken[path:lower()] and taken[path:lower()] ~= file.key then
                local stem, ext = file.name:match("^(.*)(%.[^.]+)$")
                stem, ext = stem or file.name, ext or ""
                path = base .. "/" .. dir .. "/" .. stem .. " (" .. file.key:gsub("^dl", "") .. ")" .. ext
            end
            if not taken[path:lower()] then
                taken[path:lower()] = file.key
                it.dests[#it.dests + 1] = path
            end
        end
    end
    return items
end

-- Append the file `from` to the file `to` in small chunks (a big book never sits in memory
-- at once: the Kindle's background process has little to spare). Returns true or nil, err.
local function append_file(from, to)
    local src = io.open(from, "rb")
    if not src then return nil, "cannot read " .. from end
    local dst = io.open(to, "ab")
    if not dst then src:close() return nil, "cannot write " .. to end
    local ok, err = true, nil
    while true do
        local d = src:read(65536)
        if not d then break end
        local okw, werr = dst:write(d)
        if not okw then ok, err = nil, tostring(werr) break end
    end
    src:close() dst:close()
    return ok, err
end
M._append_file = append_file

-- "bytes 100-199/300" -> 100, 199, 300 (total nil for "*").
local function content_range(hdrs)
    local v = hdrs and (hdrs["content-range"] or hdrs["Content-Range"])
    if not v then return nil end
    v = tostring(v)
    local s, e = v:match("bytes%s+(%d+)%-(%d+)")
    return tonumber(s), tonumber(e), tonumber(v:match("/%s*(%d+)%s*$"))
end

-- What a part file was started for (url and size), kept next to it as <part>.info, so a
-- partial download is only continued for the same file.
local function part_info(part) return util.load_table(part .. ".info") end
local function save_part_info(part, item)
    util.save_table(part .. ".info", { url = item.url, size = item.size, at = os.time() })
end
local function drop_part(part)
    os.remove(part)
    os.remove(part .. ".info")
end
M._drop_part = drop_part

-- One try at downloading url to dest through dest..".part"; continues a part file left by an
-- earlier try with a Range request. on_resume(have) is called when it continues from `have`.
-- Returns true, size, or nil + error (+ "net" when the connection failed and a retry may help).
-- The part file is kept after a cut-off connection, so the next try or sync continues it.
local function download_once(cfg, item, dest, tick, on_resume)
    local part = dest .. ".part"
    local have = util.file_size(part) or 0
    if have > 0 then
        local info = part_info(part)
        -- started for another file, or the server's copy changed size since: start again
        if (info and info.url and info.url ~= item.url) or (item.size and info and info.size and info.size ~= item.size)
            or (item.size and have > item.size) then
            drop_part(part)
            have = 0
        elseif item.size and have == item.size then
            -- the whole file arrived before the connection dropped: just move it into place
            os.remove(dest)
            if os.rename(part, dest) then os.remove(part .. ".info") return true, have end
        end
    end
    local headers = {}
    for k, v in pairs(cfg.headers) do headers[k] = v end
    local target = part
    if have > 0 then
        headers.Range = "bytes=" .. have .. "-"
        target = part .. ".new"
        if on_resume then on_resume(have) end
    else
        save_part_info(part, item)
    end
    local f, ferr = io.open(target, "wb")
    if not f then return nil, "cannot write " .. target .. ": " .. tostring(ferr) end
    local received = 0
    local cancelled, write_err = false, nil
    local function sink(chunk, err)
        if chunk == nil then return 1 end
        if chunk == "" then return 1 end
        local okw, werr = f:write(chunk)
        if not okw then write_err = tostring(werr) return nil, write_err end
        received = received + #chunk
        if tick and tick(have + received) == false then cancelled = true return nil, "cancelled" end
        return 1
    end
    local code, hdrs = cfg.transport(item.url, headers, sink)
    f:close()
    -- bytes that arrived for a continued download join the part file (when they really
    -- continue it: a 206 starting where the part ends, or a cut-off/cancelled transfer)
    local function keep_new()
        if target ~= part then
            if (util.file_size(target) or 0) > 0 then append_file(target, part) end
            os.remove(target)
        end
    end
    if write_err then
        -- disk full or card removed: drop the new bytes, keep the earlier part for a later resume
        os.remove(target)
        if target == part then drop_part(part) end
        return nil, "cannot write " .. dest .. " (" .. write_err .. "): is the storage full?"
    end
    if cancelled then
        if code == nil or code == 206 then keep_new() else os.remove(target) end
        return nil, "cancelled"
    end
    if not code then
        -- keep what arrived so the next try resumes from it
        keep_new()
        return nil, tostring(hdrs), "net"
    end
    if code == 416 and have > 0 then
        os.remove(target)
        local _s, _e, total = content_range(hdrs)
        if total and total == have then
            os.remove(dest)
            if os.rename(part, dest) then os.remove(part .. ".info") return true, have end
        end
        -- the part file is stale (the server's copy changed): start again from scratch
        drop_part(part)
        return nil, "partial file was out of date, starting again", "net"
    end
    local total
    if code == 206 and have > 0 then
        local s, _e, t = content_range(hdrs)
        total = t
        if s and s ~= have then
            -- not the piece that was asked for: throw both away and fetch it whole
            os.remove(target) drop_part(part)
            return nil, "the server sent the wrong part of the file, starting again", "net"
        end
        local oka, aerr = append_file(target, part)
        os.remove(target)
        if not oka then return nil, "cannot write " .. part .. " (" .. tostring(aerr) .. ")" end
    elseif code == 200 then
        -- the whole file (a server without Range support answers that way): replaces the part
        if have > 0 then os.remove(part) os.rename(target, part) save_part_info(part, item) end
    else
        os.remove(target)
        if code == 401 or code == 403 then return nil, "login refused (HTTP " .. code .. ")" end
        if code == 404 then drop_part(part) return nil, "file no longer on the server (HTTP 404)" end
        -- a gateway or a busy server (Heroku's router, a proxy): worth another try; a plain 500
        -- (the file is broken on the server) is not
        if code == 502 or code == 503 or code == 504 or code == 408 or code == 429 then
            return nil, "HTTP " .. tostring(code), "net"
        end
        return nil, "HTTP " .. tostring(code)
    end
    local size = util.file_size(part) or 0
    local expect = item.size or total or tonumber(hdrs and (hdrs["content-length"] or hdrs["Content-Length"]))
    if code == 206 then expect = item.size or total end
    if size == 0 then drop_part(part) return nil, "empty file received", "net" end
    if expect and size ~= expect then
        if size > expect then drop_part(part) end
        return nil, string.format("incomplete (%d of %d bytes)", size, expect), "net"
    end
    os.remove(dest)
    if not os.rename(part, dest) then return nil, "cannot move file into place" end
    os.remove(part .. ".info")
    return true, size
end

M.RETRY_WAITS = { 2, 5, 10, 20 }   -- seconds between tries of one book on a flaky connection

-- Download with resume: a connection that drops (flaky Wi-Fi, a server hiccup) is retried a
-- few times, each try continuing from the bytes already saved instead of starting again.
-- cfg.tries (default 4), cfg.sleep(secs) (default socket.sleep). on_retry(try, have, err).
-- Returns true, size, or nil + error.
local function download(cfg, item, dest, tick, on_resume, on_retry)
    local tries = cfg.tries or 4
    local sleep = cfg.sleep
    if not sleep then
        local ok, socket = pcall(require, "socket")
        sleep = ok and socket.sleep or function() end
    end
    local ok, a, kind
    for try = 1, tries do
        ok, a, kind = download_once(cfg, item, dest, tick, on_resume)
        if ok then return true, a end
        if a == "cancelled" or kind ~= "net" or try == tries then break end
        local have = util.file_size(dest .. ".part") or 0
        if on_retry and on_retry(try + 1, have, a) == false then return nil, "cancelled" end
        sleep(M.RETRY_WAITS[try] or 20)
    end
    return nil, a
end
M._download = download

local function done(state, item, dest)
    local rec = state.files[item.key]
    local size = util.file_size(dest)
    if not size or size == 0 then return false end
    if item.size and size ~= item.size then return false end
    return rec ~= nil and rec[dest] == size or (item.size ~= nil and size == item.size)
end

M.done = done

--- Local path of a file shown in Library folder `dir` (nil = straight in the download folder).
function M.dest(cfg, dir, file)
    -- the name again through safe_name: a catalog saved by v2.13 or older can hold a name cut in
    -- the middle of a letter, which the Kindle refuses (v2.13.2)
    local name = util.safe_name(file.name, "book")
    if not dir or dir == "" then return cfg.base .. "/" .. name end
    return cfg.base .. "/" .. util.safe_name(dir, "Folder") .. "/" .. name
end

local function present(path, file)
    local size = util.file_size(path)
    return size and size > 0 and (not file.size or file.size == size)
end

-- Load the state file, apply fn(state), save it again. Re-reading first keeps what another
-- writer (a background sync, a single download) saved in the meantime.
local function update_state(cfg, fn)
    if not cfg.state_path then return end
    local st = util.load_table(cfg.state_path) or {}
    st.files = st.files or {}
    fn(st)
    util.save_table(cfg.state_path, st)
end
M.update_state = update_state

--- Download one file into its folder (and nothing else). Returns path or nil, err.
-- Used by the browser; records the file in the sync state so Sync now skips it.
function M.download_one(cfg, dir, file, progress, dest)
    cfg.transport = cfg.transport or httpmod.get
    cfg.headers = cfg.headers or httpmod.auth_headers(cfg)
    dest = dest or M.dest(cfg, dir, file)
    util.mkdirs(dest:match("^(.*)/[^/]*$"))
    local ok, e = download(cfg, file, dest, progress)
    if not ok then return nil, e end
    update_state(cfg, function(st)
        local rec = st.files[file.key] or {}
        rec[dest] = util.file_size(dest)
        st.files[file.key] = rec
        if st.removed then st.removed[file.key] = nil end  -- fetched on purpose: sync it again
        if st.skip_dests then st.skip_dests[dest] = nil end
    end)
    pcall(more.add_recent, cfg.recent_path, { { name = file.name, path = dest, key = file.key, folder = dir } })
    return dest
end

--- Where a file shown in folder `dir` lives locally, and whether it is already there.
function M.local_path(cfg, dir, file)
    local dest = M.dest(cfg, dir, file)
    return dest, present(dest, file) and true or false
end

--- An existing local copy of a file seen anywhere in the catalog (Recently added, Series...):
-- a path the sync state recorded for it, else its place in any of its Library folders.
-- state: a loaded state table (optional; pass one when checking many files).
function M.find_local(cfg, file, state)
    local rec = state and state.files and state.files[file.key]
    if rec then
        for path in pairs(rec) do
            if present(path, file) then return path end
        end
    end
    for _, dir in ipairs(file.folders or {}) do
        local p = M.dest(cfg, dir, file)
        if present(p, file) then return p end
    end
end

--- Library download id of a file key ("dl12" -> 12).
local function download_id(key) return tonumber((key or ""):match("^dl(%d+)$")) end

--- Server file key of a local book path, from the sync state (nil if the plugin did not fetch it).
function M.key_for_path(state, path)
    for key, rec in pairs(state and state.files or {}) do
        if rec[path] then return key end
    end
end

-------------------------------------------------------------------------------
-- v2.13: the Library's devices, per-device settings, change feed, queue and stats
-------------------------------------------------------------------------------

--- At the start of a sync: register the device, take the Library's settings for it (over the
-- device's own, for this run; main.lua applies the saved copy too), and read the change feed:
-- a quick sync that would miss something (books removed, moved out of a folder, replaced)
-- becomes a full one. Fills res.device_id, res.library_settings, res.changes_token, res.full_because.
function M.library_start(cfg, state, res, progress)
    if not cfg.server then return end
    if cfg.device_path then
        if progress and progress("Checking this device on the Library") == false then return end
        local id = libapi.register(cfg)
        res.device_id = id
        if id and cfg.server_settings_path and cfg.library_settings ~= false then
            local s = libapi.fetch_settings(cfg, id)
            if s then
                libapi.merge_settings(cfg, s)
                local n = 0
                for _ in pairs(s.folder_rules or {}) do n = n + 1 end
                res.library_settings = n
            end
        end
    end
    local token = state.changes_token
    local ch, why = libapi.changes(cfg, token)
    if ch then
        if token and ch.full and cfg.quick then
            cfg.quick = nil
            res.kind = "full"
            res.full_because = ch.why or "changes on the Library"
        end
        res.changes_token = ch.token
        if not res.changes_token and ch.full then
            local now = libapi.changes(cfg, nil)  -- the token was too old: start again from now
            res.changes_token = now and now.token or nil
        end
    elseif why ~= "unsupported" then
        res.changes_error = why
    end
end

--- The Library's Send to / Remove from this device queue: downloads the books sent (browse
-- only or not: they were asked for), removes the ones to remove, and confirms each.
-- Returns { sent = n, removed = n, failed = { "name: why" } } or nil.
function M.device_queue(cfg, id, progress)
    local items, err = libapi.queue(cfg, id)
    if not items then return err ~= "unsupported" and { error = err } or nil end
    if #items == 0 then return nil end
    local out = { sent = 0, removed = 0, failed = {}, names = {} }
    for _, it in ipairs(items) do
        if progress and progress("Books sent from the Library") == false then break end
        local file, folder = libapi.queue_file(cfg, it)
        if it.action == "send" then
            local state = util.load_table(cfg.state_path or "") or {}
            local have = M.find_local(cfg, file, state)
            local ok, p, derr = true, have, nil
            if not have then ok, p, derr = pcall(M.download_one, cfg, folder, file, progress) end
            if not ok then p, derr = nil, p end
            if p then
                out.sent = out.sent + 1
                out.names[#out.names + 1] = file.title
                -- a browse-only book asked for on purpose: keep it like one tapped open
                pcall(ondemand.note_fetched, cfg, file.key)
                libapi.queue_done(cfg, id, it.id, true)
            else
                out.failed[#out.failed + 1] = file.name .. ": " .. tostring(derr)
                -- left waiting when the network failed (tried again next sync); a lasting
                -- error is reported back
                if derr and not tostring(derr):lower():find("timeout") and not tostring(derr):find("closed") then
                    libapi.queue_done(cfg, id, it.id, false, derr)
                end
            end
        else
            local state = util.load_table(cfg.state_path or "") or {}
            local paths, size = {}, 0
            for p, sz in pairs((state.files or {})[file.key] or {}) do
                if p ~= cfg.open_path and util.file_size(p) then paths[#paths + 1] = p size = size + (tonumber(sz) or 0) end
            end
            if #paths == 0 then
                local p = M.find_local(cfg, file, state)
                if p and p ~= cfg.open_path then paths[1] = p end
            end
            if #paths > 0 then
                extras.remove_books(cfg, { { key = file.key, paths = paths, size = size, file = file, title = file.title } }, "library")
                out.removed = out.removed + 1
                out.names[#out.names + 1] = file.title
            end
            -- not on the device (or open right now: kept) counts as done
            libapi.queue_done(cfg, id, it.id, true)
        end
    end
    return out
end

--- Reading stats to the Library (POST /api/devices/<id>/stats), only the days that changed.
function M.push_stats(cfg, id)
    if not (cfg.stats_path and cfg.state_path) then return nil end
    local stats = util.load_table(cfg.stats_path)
    if not (stats and stats.days and next(stats.days)) then return 0 end
    local state = util.load_table(cfg.state_path) or {}
    local sent = state.stats_sent or {}
    local n, err = libapi.push_stats(cfg, id, stats, sent)
    if n and n > 0 then update_state(cfg, function(st) st.stats_sent = sent end) end
    return n, err
end

--- Send the reading positions saved while reading ({ [key] = {percent=, at=, tz=} } in
-- cfg.positions_path) to the Library server, which passes them on to Hardcover.
-- Sent ones are removed; ones that fail stay for the next sync. Returns the number sent.
function M.push_positions(cfg, progress)
    local pending = util.load_table(cfg.positions_path)
    if not pending or next(pending) == nil then return 0, 0 end
    local sent, sent_pct = {}, {}
    -- conflicts: before sending, look at the Library's place; when another device moved it
    -- (to somewhere else) since this device last sent or saw it, keep both and let the user pick
    local check = cfg.conflicts_path ~= nil
    local state = check and cfg.state_path and util.load_table(cfg.state_path) or {}
    local remote = check and cfg.remote_path and util.load_table(cfg.remote_path) or {}
    local cat = check and cfg.catalog_path and util.load_table(cfg.catalog_path) or nil
    local found = 0
    for key, p in pairs(pending) do
        local id = download_id(key)
        local skip = false
        if id and type(p) == "table" and p.percent and check and not p.force then
            if progress and progress("Checking reading progress") == false then break end
            local out = {}
            local code = cfg.transport(cfg.server .. "/api/downloads/" .. id .. "/position", cfg.headers, ltn12.sink.table(out))
            if code == 200 then
                local body = table.concat(out)
                local r = { percent = util.json_number(body, "percent"), at = util.json_number(body, "updated_at") }
                local seen = remote[key]
                local known = { sent_at = (state.sent_at or {})[key], sent_pct = (state.sent_pct or {})[key],
                                -- a place pulled by an earlier sync was offered here when the book opened
                                seen_at = seen and seen.at or nil }
                if r.percent and r.at and conflicts.is_conflict(p, r, known) then
                    local book = cat and extras.book_of(cat, key)
                    conflicts.add(cfg, key, { name = p.name or (book and book.title) or key,
                        ["local"] = { percent = p.percent, at = p.at }, remote = { percent = r.percent, at = math.floor(r.at) },
                        found_at = os.time() })
                    skip = true
                    found = found + 1
                end
            elseif code == 403 then
                check = false  -- an account that may only use OPDS: no place to compare with
            end
        end
        if skip then
            -- kept on the device until the user picks a place
        elseif id and type(p) == "table" and p.percent then
            if progress and progress("Sending reading progress") == false then break end
            local body = string.format('{"percent": %.4f, "at": %d, "tz": %d', p.percent, p.at or os.time(), p.tz or 0)
            -- v2.13: the exact place too (a Library that does not keep them ignores them)
            if type(p.xpointer) == "string" and p.xpointer ~= "" then body = body .. ', "xpointer": ' .. util.json_quote(p.xpointer) end
            if tonumber(p.page) then body = body .. string.format(', "page": %d', p.page) end
            if tonumber(p.pages) then body = body .. string.format(', "pages": %d', p.pages) end
            local dev = cfg.device_path and util.load_table(cfg.device_path)
            if dev and tonumber(dev.id) then body = body .. string.format(', "device": %d', dev.id) end
            body = body .. "}"
            local code = (cfg.send or httpmod.send)("PUT", cfg.server .. "/api/downloads/" .. id .. "/position", cfg.headers, body)
            if code == 200 or code == 404 then sent[key] = p.at sent_pct[key] = p.percent end  -- 404: gone from the server
        elseif not id then
            sent[key] = type(p) == "table" and p.at or true
        end
    end
    -- re-read: the reader may have saved a newer place meanwhile; keep that one
    local now = util.load_table(cfg.positions_path) or {}
    local n = 0
    for key, at in pairs(sent) do
        if now[key] and (now[key].at == at or at == true) then now[key] = nil end
        n = n + 1
    end
    util.save_table(cfg.positions_path, now)
    -- remember when each place was sent: a place read on another device is only newer than that
    update_state(cfg, function(st)
        st.sent_at = st.sent_at or {}
        st.sent_pct = st.sent_pct or {}
        for key, at in pairs(sent) do
            if type(at) == "number" then st.sent_at[key] = at st.sent_pct[key] = sent_pct[key] end
        end
    end)
    -- a place sent on purpose ends any conflict over it
    for key in pairs(sent) do conflicts.drop(cfg, key) end
    return n, found
end

M.FINISHED = 0.98
M.PULL_MAX = 100

--- Two-way progress: fetch the server's reading place of the downloaded books that were read
-- somewhere since we last looked (the catalog's last-read time says which), and save them in
-- cfg.remote_path as { [key] = {percent=, at=} }. The reader offers to jump there when the book
-- opens. Accounts that may only use OPDS get the catalog's per-book progress instead.
-- Returns the number of books with a newer place.
function M.pull_positions(cfg, cat, progress)
    if not (cfg.remote_path and cat and cat.books) then return 0 end
    local state = (cfg.state_path and util.load_table(cfg.state_path)) or {}
    local files, seen = state.files or {}, state.remote_seen or {}
    local remote = util.load_table(cfg.remote_path) or {}
    local n, asked, opds_only = 0, 0, false
    local newseen = {}
    for _, b in ipairs(cat.books) do
        if b.last_read then
            for _, f in ipairs(b.files or {}) do
                local id = download_id(f.key)
                if id and files[f.key] and b.last_read > (seen[f.key] or 0) and asked < M.PULL_MAX then
                    if progress and progress("Getting reading progress") == false then break end
                    local percent, at, xp, dev_name
                    if not opds_only then
                        asked = asked + 1
                        local out = {}
                        local code = cfg.transport(cfg.server .. "/api/downloads/" .. id .. "/position",
                            cfg.headers, ltn12.sink.table(out))
                        local body = table.concat(out)
                        if code == 200 then
                            percent, at = util.json_number(body, "percent"), util.json_number(body, "updated_at")
                            local okj, jv = pcall(require("librarysync/json").decode, body)
                            if okj and type(jv) == "table" then
                                xp = type(jv.xpointer) == "string" and jv.xpointer or nil
                                dev_name = type(jv.device_name) == "string" and jv.device_name or nil
                            end
                        elseif code == 403 then
                            opds_only = true
                        end
                    end
                    if opds_only then percent, at = b.progress, b.last_read end
                    if percent and at then
                        local old = remote[f.key]
                        if not old or at > (old.at or 0) then
                            remote[f.key] = { percent = percent, at = math.floor(at),
                                              xpointer = xp ~= "" and xp or nil, device = dev_name ~= "" and dev_name or nil }
                            n = n + 1
                        end
                    end
                    if percent or opds_only then newseen[f.key] = b.last_read end
                end
            end
        end
    end
    if next(newseen) then
        util.save_table(cfg.remote_path, remote)
        update_state(cfg, function(st)
            st.remote_seen = st.remote_seen or {}
            for k, v in pairs(newseen) do st.remote_seen[k] = v end
        end)
    end
    return n
end

--- Per-folder rules (cfg.folder_rules[name] = "unread" | N): which files of each ruled folder
-- may be downloaded, and the downloaded-book candidates past the newest N.
-- "unread": books not finished. N: the N books added last.
-- Returns allowed[folder] = { [key] = true }, over[folder] = { {file=, book=} }.
function M.rule_sets(rules, cat)
    local allowed, over = {}, {}
    if not (rules and cat and cat.books) then return allowed, over end
    for folder, rule in pairs(rules) do
        local books = {}
        for _, b in ipairs(cat.books) do
            for _, f in ipairs(b.folders or {}) do
                if f == folder then books[#books + 1] = b break end
            end
        end
        local set, extra = {}, {}
        local n = tonumber(rule)
        if rule == "unread" then
            for _, b in ipairs(books) do
                if (b.progress or 0) < M.FINISHED then
                    for _, f in ipairs(b.files or {}) do set[f.key] = true end
                end
            end
        elseif n then
            table.sort(books, function(a, b)
                local x, y = a.added or a.updated or "", b.added or b.updated or ""
                if x ~= y then return x > y end
                return (a.title or "") < (b.title or "")
            end)
            for i, b in ipairs(books) do
                for _, f in ipairs(b.files or {}) do
                    if i <= n then set[f.key] = true else extra[#extra + 1] = { file = f, book = b } end
                end
            end
        else
            set = nil
        end
        if set then allowed[folder], over[folder] = set, extra end
    end
    return allowed, over
end

--- Apply the folder rules to a crawl (in place). Files not allowed are left out.
function M.apply_rules(folders, allowed)
    for _, f in ipairs(folders) do
        local set = allowed[f.name]
        if set then
            local keep = {}
            for _, file in ipairs(f.files or {}) do
                if set[file.key] then keep[#keep + 1] = file end
            end
            f.files = keep
        end
    end
end

--- Books on the device that a sync would remove, for the sync preview: books gone from the
-- server (or from that folder), and books that fell out of a "newest N" folder and were never
-- started. Only books the plugin downloaded; paths in state.kept (unticked before) are left.
-- Returns { {path=, name=, size=, why=} }.
function M.removals(cfg, cat, state, over)
    local out, seen = {}, {}
    local kept = state.kept or {}
    local paths = M.cleanup_candidates(cfg, cat, state) or {}
    for _, p in ipairs(paths) do
        if not kept[p] then
            seen[p] = true
            out[#out + 1] = { path = p, name = p:match("([^/]+)$"), size = util.file_size(p), why = "gone" }
        end
    end
    local pins = extras.pins(cfg)
    for folder, list in pairs(over or {}) do
        for _, o in ipairs(list) do
            local p = M.dest(cfg, folder, o.file)
            local rec = state.files and state.files[o.file.key]
            if rec and rec[p] and not seen[p] and not kept[p] and not pins[o.file.key] and (o.book.progress or 0) == 0
               and not o.book.last_read and not (cfg.started and cfg.started(p)) and util.file_size(p) then
                seen[p] = true
                out[#out + 1] = { path = p, name = o.file.name, size = util.file_size(p), why = "old", folder = folder }
            end
        end
    end
    table.sort(out, function(a, b) return a.path < b.path end)
    return out
end

--- Read-later queue (cfg.queue_path): { [key] = {file=, dir=, title=, at=} }, filled on the
-- device (also offline) and downloaded by the next sync.
function M.queue_add(cfg, dir, file, title)
    local q = util.load_table(cfg.queue_path) or {}
    q[file.key] = { file = file, dir = dir, title = title or file.name, at = os.time() }
    util.save_table(cfg.queue_path, q)
end

function M.queue_remove(cfg, key)
    local q = util.load_table(cfg.queue_path) or {}
    q[key] = nil
    util.save_table(cfg.queue_path, q)
end

-- Queue entries as download items (added to items in place, merged by key).
local function add_queue(cfg, items)
    local q = cfg.queue_path and util.load_table(cfg.queue_path)
    if not q then return 0 end
    local by = {}
    for _, it in ipairs(items) do by[it.key] = it end
    local n = 0
    for key, e in pairs(q) do
        if type(e) == "table" and e.file then
            local dest = e.path or M.dest(cfg, e.dir, e.file)
            local it = by[key]
            if not it then
                it = { key = key, url = e.file.url, size = e.file.size, name = e.file.name, dests = {}, folder = e.dir }
                items[#items + 1] = it
                by[key] = it
            end
            it.queued = true
            local has = false
            for _, d in ipairs(it.dests) do if d == dest then has = true end end
            if not has then table.insert(it.dests, 1, dest) end
            n = n + 1
        end
    end
    return n
end

--- Books the plugin downloaded that the server no longer has in that place: the book was
-- removed from the server, or from that folder. Only paths in the sync state are considered,
-- so files you added yourself are never listed. Returns a list of paths, or nil, reason.
function M.cleanup_candidates(cfg, cat, state)
    if not (cat and cat.complete) then return nil, "run a full sync first" end
    local expected = {}
    for _, b in ipairs(cat.books) do
        for _, f in ipairs(b.files or {}) do
            expected[M.dest(cfg, nil, f)] = true
            for _, dir in ipairs(b.folders or {}) do expected[M.dest(cfg, dir, f)] = true end
            -- names made unique by the sync ("x (12).epub") belong to the book too
            local stem, ext = f.name:match("^(.*)(%.[^.]+)$")
            for _, dir in ipairs(b.folders or {}) do
                expected[cfg.base .. "/" .. util.safe_name(dir, "Folder") .. "/" .. (stem or f.name)
                    .. " (" .. f.key:gsub("^dl", "") .. ")" .. (ext or "")] = true
            end
        end
    end
    local out = {}
    local moved = state and state.moved or {}
    local pins = extras.pins(cfg)
    for key, rec in pairs(state and state.files or {}) do
        for path in pairs(rec) do
            -- books you moved (bulk "Move to a folder") are yours now; pinned ones stay
            if not expected[path] and not moved[path] and not pins[key] and util.file_size(path) then out[#out + 1] = path end
        end
    end
    table.sort(out)
    return out
end

--- Delete the given paths and forget them in the sync state. Returns the number removed.
function M.cleanup(cfg, paths)
    local gone = {}
    local n = 0
    for _, p in ipairs(paths) do
        if os.remove(p) or not util.file_size(p) then gone[p] = true n = n + 1 end
    end
    update_state(cfg, function(st)
        for key, rec in pairs(st.files) do
            for p in pairs(gone) do rec[p] = nil end
            if next(rec) == nil then st.files[key] = nil end
        end
    end)
    return n
end

--- Items of a plan that still need a download (some place missing), as a key set.
function M.todo(state, items)
    local out = {}
    for _, it in ipairs(items) do
        for _, d in ipairs(it.dests) do
            if not done(state, it, d) then out[it.key] = true break end
        end
    end
    return out
end

local LOG_KEEP = 10

--- Add one sync to the log (cfg.log_path): newest first, the last LOG_KEEP kept.
function M.write_log(cfg, entry)
    if not cfg.log_path then return end
    local log = util.load_table(cfg.log_path) or {}
    table.insert(log, 1, entry)
    while #log > LOG_KEEP do table.remove(log) end
    util.save_table(cfg.log_path, log)
end

--- Run a sync.
-- cfg: server, auth/username/password/token, base, transport (optional), state_path,
--      progress(text, done, total) -> false to stop.
--   Optional: catalog_path, summaries_path, positions_path (push), remote_path (pull),
--   folder_rules, skip_folders, queue_path (read later), plan_path + preview_min (stop with
--   res.preview when that many books would download, or anything would be removed),
--   use_plan (download the saved plan: exclude = {key=true} unticked, remove = {paths}),
--   retry (with use_plan: only the unfinished and failed items, and the queue), log_path.
-- Returns { downloaded, skipped, failed = { {name=, error=} }, total, cancelled, error, ... }.
function M.run(cfg)
    cfg.transport = cfg.transport or httpmod.get
    cfg.headers = cfg.headers or httpmod.auth_headers(cfg)
    local tracker = progressmod.new(cfg.clock)
    local raw_progress = cfg.progress or function() end
    -- every progress call also hands over the tracker (books, bytes, speed, time left)
    local function progress(text, a, b)
        tracker:setPhase(text)
        return raw_progress(text, a, b, tracker)
    end
    local res = { downloaded = 0, skipped = 0, failed = {}, total = 0, added = {}, removed = {},
                  kind = cfg.retry and "retry" or cfg.use_plan and "reviewed" or cfg.only and "folder"
                      or cfg.quick and "quick" or "full", started_at = os.time(), auto = cfg.auto or nil }
    local state = (cfg.state_path and util.load_table(cfg.state_path)) or {}
    state.files = state.files or {}
    local items, removals = nil, {}
    local cat
    res.auto_removed = {}
    local function finish()
        res.finished_at = os.time()
        -- a newer plugin release on GitHub? (at most once a day, only when the sync got through)
        if cfg.update_path and not cfg.push_only and not res.error and not res.confirm and not res.preview then
            local saved = util.load_table(cfg.update_path)
            if update.due(saved, res.finished_at) then
                local oku, u = pcall(update.check, cfg, cfg.update_transport or cfg.transport, res.finished_at)
                if oku and u and u.latest and cfg.version and update.newer(u.latest, cfg.version) then
                    res.update = u.latest
                end
            end
        end
        if not res.preview and not res.confirm and not cfg.push_only then
            M.write_log(cfg, {
                at = res.finished_at, kind = res.kind, auto = res.auto, added = res.added, removed = res.removed,
                failed = res.failed, skipped = res.skipped, error = res.error, cancelled = res.cancelled,
                storage_full = res.storage_full, positions = res.positions, pulled = res.pulled,
                declined = res.declined, waiting_removals = res.waiting_removals, new_books = res.new_books,
                statuses = res.statuses, notes = res.notes, status_pulled = res.status_pulled,
                auto_removed = res.auto_removed, meta = res.meta_paths and #res.meta_paths or nil,
                next_queued = res.next_queued, status_unsupported = res.status_unsupported,
                deferred = res.deferred, conflicts = res.conflicts, wish = res.wish,
                wish_arrived = res.wish_arrived, resumed = res.resumed, browse_only = res.browse_only,
            })
        end
        return res
    end

    -- Book status, rating, highlights and notes read from KOReader's data, then everything
    -- waiting is sent: places, statuses and ratings, highlights and notes.
    local function push_all(only)
        local okc, cerr = pcall(extras.collect, cfg, state, only)
        if not okc then res.collect_error = tostring(cerr) end
        if cfg.positions_path then
            local okp, n, found = pcall(M.push_positions, cfg, progress)
            if okp then
                res.positions = n
                if (found or 0) > 0 then res.conflicts = found end
            else
                res.positions_error = tostring(n)
            end
        end
        if cfg.send_status ~= false and cfg.status_path then
            local ok, n, unsupported = pcall(extras.push_status, cfg, progress)
            if ok then res.statuses, res.status_unsupported = n, unsupported or nil end
        end
        if cfg.notes_path then
            local ok, n = pcall(extras.push_notes, cfg, progress)
            res.notes = ok and n or 0
        end
    end

    if cfg.push_only then
        -- a book was just closed: send what changed, nothing else
        res.kind = "push"
        push_all(cfg.only_paths)
        return finish()
    end

    if cfg.use_plan then
        local plan = cfg.plan_path and util.load_table(cfg.plan_path) or {}
        cat = cfg.catalog_path and util.load_table(cfg.catalog_path) or nil
        items = {}
        local failed, pending = state.failed or {}, state.pending or {}
        for _, it in ipairs(plan.items or {}) do
            local want = not (cfg.exclude and cfg.exclude[it.key])
            if want and cfg.retry then
                want = pending[it.key] or (failed[it.key] and (failed[it.key].tries or 0) < 5)
            end
            if want then items[#items + 1] = it end
        end
        add_queue(cfg, items)
        more.drop_skipped(items, state.skip_dests)
        removals = cfg.remove or {}
    else
        if not cfg.only then
            -- books marked finished in KOReader (also from the file browser) go out as 100%
            if cfg.collect_finished then pcall(cfg.collect_finished, state) end
            -- v2.13: this device on the Library (Devices page; first, so places sent say which
            -- device), its settings from there, and what changed since the last sync. Each is
            -- skipped when the Library does not have it.
            M.library_start(cfg, state, res, progress)
            push_all()
            -- wishes made on the device go to the Library's typed list (it searches for them)
            if cfg.wishlist_path then
                local okw, wres = pcall(wishlist.push, cfg, progress)
                if okw then res.wish = wres else res.wish = { error = tostring(wres) } end
            end
        end
        local folders, err, quick_new
        if cfg.quick and not cfg.only then
            folders, err, quick_new = M.quick_crawl(cfg, progress)
            if folders then res.quick, res.new_books = true, quick_new end
        end
        if not folders and err == nil then folders, err = M.crawl(cfg, progress) end
        if not folders then
            res.error = err
            res.cancelled = err == "cancelled"
            return finish()
        end
        if not cfg.only and not res.quick and cfg.catalog_path then
            local summaries
            cat, summaries = M.build_catalog(cfg, folders, progress)
            util.save_table(cfg.catalog_path, cat)
            if cfg.summaries_path then util.save_table(cfg.summaries_path, summaries or {}) end
        elseif not cfg.only and cfg.catalog_path then
            cat = util.load_table(cfg.catalog_path)
        end
        local over = {}
        if not cfg.only and cat then
            local allowed
            allowed, over = M.rule_sets(cfg.folder_rules, cat)
            M.apply_rules(folders, allowed)
            local okp, pulled = pcall(M.pull_positions, cfg, cat, progress)
            res.pulled = okp and pulled or 0
            state = util.load_table(cfg.state_path or "") or state  -- push/pull saved to it
            state.files = state.files or {}
            local okn, queued = pcall(extras.next_requests, cfg, cat, state, progress)
            res.next_queued = okn and queued and #queued > 0 and queued or nil
            if not okn then res.next_error = tostring(queued) end
            -- finished books past "Remove finished books after N days" (kept on the undo list)
            local okr, names = pcall(extras.auto_remove, cfg, cat, state)
            if okr then for _, n in ipairs(names or {}) do res.auto_removed[#res.auto_removed + 1] = n end end
            -- browse-only books: finished ones past "Remove after finishing", then the cache cap
            local oko, onames = pcall(ondemand.tidy_up, cfg, cat, state)
            if oko then for _, n in ipairs(onames or {}) do res.auto_removed[#res.auto_removed + 1] = n end end
        end
        -- wished-for books that are in the catalog now: on Read later, so they come along
        if not cfg.only and cat and cfg.wishlist_path and cfg.queue_path then
            local oka, arrived = pcall(wishlist.arrivals, cfg, cat, function(files)
                return M.pick_format(files, M.format_pref(cfg, nil))
            end)
            if oka then
                for _, a in ipairs(arrived or {}) do
                    if not (state.files[a.file.key] and next(state.files[a.file.key])) then
                        M.queue_add(cfg, (a.book.folders or {})[1], a.file, a.book.title)
                    end
                    res.wish_arrived = res.wish_arrived or {}
                    res.wish_arrived[#res.wish_arrived + 1] = a.book.title
                end
            end
        end
        -- browse-only books (PDFs, Telegram files, books you marked): only when you open one.
        -- "Download everything in this folder" (cfg.only) asked for all of them.
        local od = cfg.only and {} or ondemand.keys(cfg, folders, cat)
        ondemand.drop(folders, od)
        if cat then res.browse_only = ondemand.waiting(cfg, cat, state, od) end
        items = M.plan(folders, cfg.base)
        if not cfg.only then
            -- what an earlier sync left unfinished or failed (a quick sync would not see it again)
            local old = cfg.plan_path and util.load_table(cfg.plan_path)
            if old and old.items then
                local have = {}
                for _, it in ipairs(items) do have[it.key] = true end
                for _, it in ipairs(old.items) do
                    if not have[it.key] and not od[it.key]
                       and ((state.pending or {})[it.key] or (state.failed or {})[it.key]) then
                        items[#items + 1] = it
                        have[it.key] = true
                    end
                end
            end
            add_queue(cfg, items)
            -- places a book was moved away from, or removed from as a duplicate: not filled again
            more.drop_skipped(items, state.skip_dests)
            if cat then removals = M.removals(cfg, cat, state, over) end
            local todo = M.todo(state, items)
            if cfg.plan_path then
                local list = {}
                local gone = state.removed or {}
                for _, it in ipairs(items) do
                    if todo[it.key] and not (gone[it.key] and not it.queued) then
                        list[#list + 1] = it
                        it.declined = (state.declined or {})[it.key] and not it.queued or nil
                    end
                end
                util.save_table(cfg.plan_path, { at = os.time(), items = list, removals = removals })
                local count, bytes, unknown = 0, 0, 0
                for _, it in ipairs(list) do
                    if not it.declined then
                        count = count + 1
                        if it.size and it.size > 0 then bytes = bytes + it.size else unknown = unknown + 1 end
                    end
                end
                res.preview_bytes, res.preview_unknown = bytes, unknown
                if cfg.preview_min and cfg.preview_min > 0 and (count >= cfg.preview_min or #removals > 0) then
                    res.preview, res.preview_count, res.preview_removals = true, count, #removals
                    return finish()
                end
                -- "ask before downloading": stop here with the numbers; Start downloads this plan
                if cfg.confirm and count > 0 then
                    res.confirm, res.preview_count = true, count
                    res.waiting_removals = #removals > 0 and #removals or nil
                    return finish()
                end
            end
            -- nothing to review: never delete without asking
            res.waiting_removals = #removals > 0 and #removals or nil
            removals = {}
        end
    end
    -- unticked before, or removed as finished (and not queued since): not downloaded
    local declined, gone = state.declined or {}, state.removed or {}
    local kept = {}
    for _, it in ipairs(items) do
        if gone[it.key] and not it.queued then
            -- a finished book removed from the device (see the undo list)
        elseif declined[it.key] and not it.queued then
            res.declined = (res.declined or 0) + 1
        else
            kept[#kept + 1] = it
        end
    end
    -- bandwidth-friendly: small books first; big ones wait for a trusted Wi-Fi network
    local later
    items, later = more.order_items(kept, cfg.small_first, cfg.defer_over)
    if #later > 0 then
        local todo_later = M.todo(state, later)
        local n = 0
        for _, it in ipairs(later) do if todo_later[it.key] then n = n + 1 end end
        res.deferred = n > 0 and n or nil
    end
    res.total = #items
    -- covers and book info before the books themselves (bandwidth-friendly mode)
    local meta_done = false
    if cfg.meta_first and cfg.refresh_meta and cat and not cfg.only and not cfg.use_plan then
        local okm, paths = pcall(extras.refresh_meta, cfg, cat, state, progress, cfg.meta_force)
        res.meta_paths = okm and paths or nil
        if not okm then res.meta_error = tostring(paths) end
        meta_done = true
    end
    util.mkdirs(cfg.base)

    local todo_keys = M.todo(state, items)
    local track = not cfg.only
    if track then
        update_state(cfg, function(st)
            st.pending = st.pending or {}
            for k in pairs(todo_keys) do st.pending[k] = true end
        end)
    end
    local changed = {}
    local finished_keys, failed_now = {}, {}
    local function save(finished)
        update_state(cfg, function(st)
            for k in pairs(changed) do st.files[k] = state.files[k] end
            if track then
                st.pending = st.pending or {}
                st.failed = st.failed or {}
                for k in pairs(finished_keys) do st.pending[k] = nil st.failed[k] = nil end
                for k, e in pairs(failed_now) do
                    st.pending[k] = nil
                    local old = st.failed[k] or {}
                    st.failed[k] = { name = e.name, error = e.error, tries = (old.tries or 0) + 1, at = os.time() }
                end
            end
            if finished then st.last_sync = os.time() end
        end)
        changed, finished_keys, failed_now = {}, {}, {}
    end

    local downloaded_queue = {}
    local recent = {}
    do
        local planned = {}
        for _, it in ipairs(items) do
            if todo_keys[it.key] and not ((state.removed or {})[it.key] and not it.queued) then
                planned[#planned + 1] = it
            end
        end
        tracker:plan(planned)
    end
    for i, it in ipairs(items) do
        local todo, have = {}, nil
        for _, d in ipairs(it.dests) do
            if done(state, it, d) then have = have or d else todo[#todo + 1] = d end
        end
        if (state.removed or {})[it.key] and not it.queued then
            -- removed just now to make room: leave it
        elseif #todo == 0 then
            res.skipped = res.skipped + 1
            finished_keys[it.key] = true
            if it.queued then downloaded_queue[it.key] = true end
        else
            if progress(string.format("%d/%d  %s", i, #items, it.name), i, #items) == false then
                res.cancelled = true
                break
            end
            -- storage guard: stop before the device fills up (the rest waits for the next sync)
            local free = cfg.free_space and cfg.free_space(cfg.base)
            if free and free - (it.size or 0) < (cfg.min_free or 0) then
                res.storage_full = true
                res.error = string.format("storage nearly full (%.0f MB free, keeping %.0f MB)",
                    free / 1048576, (cfg.min_free or 0) / 1048576)
                break
            end
            -- storage budget: make room by removing the oldest finished books (undo list)
            if cfg.budget and cfg.budget > 0 then
                local okb, fits, names = pcall(extras.make_room, cfg, cat, state, it.size, it.key)
                if okb then
                    for _, n in ipairs(names or {}) do res.auto_removed[#res.auto_removed + 1] = n end
                    if not fits then
                        res.storage_full, res.budget_full = true, true
                        res.error = string.format("the Library storage budget (%s) is full and no more finished books can be removed",
                            util.mb(cfg.budget))
                        break
                    end
                end
            end
            local ok, e
            local source = have
            if have then tracker:skip(it.size) else tracker:begin(it.name, it.size) end
            if source then
                ok = true
            else
                local first = todo[1]
                util.mkdirs(first:match("^(.*)/[^/]*$"))
                ok, e = download(cfg, it, first, function(n)
                    tracker:bytes(n)
                    return progress(string.format("%d/%d  %s  %.1f MB", i, #items, it.name, n / 1048576), i, #items)
                end, function(have)
                    -- continuing a partial file: those bytes are not counted in the speed
                    tracker:resume(have)
                    res.resumed = (res.resumed or 0) + 1
                    res.resumed_bytes = (res.resumed_bytes or 0) + have
                end, function(try, have)
                    return progress(string.format("%d/%d  %s  connection lost, resuming at %.1f MB (try %d)",
                        i, #items, it.name, have / 1048576, try), i, #items)
                end)
                if ok then source = first table.remove(todo, 1) end
            end
            if e == "cancelled" then res.cancelled = true break end
            if not have then
                tracker:finish(ok and true or false, ok and util.file_size(source or "") or nil)
            end
            if source then
                for _, d in ipairs(todo) do
                    util.mkdirs(d:match("^(.*)/[^/]*$"))
                    if not util.copy_file(source, d) then ok = nil e = "cannot copy to " .. d end
                end
                local rec = state.files[it.key] or {}
                for _, d in ipairs(it.dests) do
                    local sz = util.file_size(d)
                    if sz then rec[d] = sz end
                end
                state.files[it.key] = rec
                changed[it.key] = true
            end
            if ok then
                res.downloaded = res.downloaded + 1
                res.added[#res.added + 1] = it.name
                recent[#recent + 1] = { name = it.name, path = source, key = it.key, folder = it.folder }
                finished_keys[it.key] = true
                if it.queued then downloaded_queue[it.key] = true end
            else
                res.failed[#res.failed + 1] = { name = it.name, error = tostring(e) }
                failed_now[it.key] = { name = it.name, error = tostring(e) }
            end
            save()
        end
    end
    tracker:doneDownloading()
    res.bytes = tracker.bytes_done
    res.fetched_bytes = math.max(0, tracker.bytes_done - (tracker.resumed or 0))
    res.download_secs = tracker.started_dl and (tracker.now() - tracker.started_dl) or nil
    if res.cancelled and track then
        -- stopped on purpose: do not pick it up again by itself on the next Wi-Fi connection
        update_state(cfg, function(st) st.pending = {} end)
    end
    pcall(more.add_recent, cfg.recent_path, recent)
    if next(downloaded_queue) and cfg.queue_path then
        local q = util.load_table(cfg.queue_path) or {}
        for k in pairs(downloaded_queue) do q[k] = nil end
        util.save_table(cfg.queue_path, q)
    end
    -- removals the user ticked in the sync preview
    if #removals > 0 and not res.cancelled then
        local paths = {}
        for _, r in ipairs(removals) do paths[#paths + 1] = r.path or r end
        M.cleanup(cfg, paths)
        for _, r in ipairs(removals) do
            local p = r.path or r
            if not util.file_size(p) then res.removed[#res.removed + 1] = r.name or p:match("([^/]+)$") end
        end
    end
    save(not res.cancelled and not res.storage_full)
    -- statuses set elsewhere, for the books on the device (also the ones just downloaded)
    if cat and not cfg.only and not cfg.use_plan then
        state = util.load_table(cfg.state_path or "") or state
        local oks, ns = pcall(extras.pull_status, cfg, cat, state)
        res.status_pulled = oks and ns or 0
    end
    -- covers and book info of the books on the device (only the ones that changed)
    if cfg.refresh_meta and cat and not cfg.only and not res.cancelled and not meta_done then
        state = util.load_table(cfg.state_path or "") or state
        local okm, paths = pcall(extras.refresh_meta, cfg, cat, state, progress, cfg.meta_force)
        res.meta_paths = okm and paths or nil
        if not okm then res.meta_error = tostring(paths) end
    end
    -- v2.13: books sent to / removed from this device on the Library, and reading stats
    if not cfg.only and not cfg.retry and not res.cancelled and not res.error and res.device_id then
        local okq, q = pcall(M.device_queue, cfg, res.device_id, progress)
        if okq then res.device_queue = q else res.device_queue = { error = tostring(q) } end
        local okst, n = pcall(M.push_stats, cfg, res.device_id)
        res.stats_sent = okst and n or nil
    end
    -- the change feed's position, kept only when the sync got through
    if res.changes_token and not res.error and not res.cancelled and not cfg.only then
        update_state(cfg, function(st) st.changes_token = res.changes_token end)
    end
    -- covers for the ☁ placeholders in the mirrored collections (v2.12)
    if cfg.refresh_meta and cfg.cloud_dir and cfg.collections_mode and cfg.collections_mode ~= "off"
       and cat and not cfg.only and not res.cancelled then
        local okc, n = pcall(require("librarysync/collections").fetch_covers, cfg, cat,
            util.load_table(cfg.state_path or "") or state, cfg.collections_mode, progress)
        res.cloud_covers = okc and n or nil
    end
    return finish()
end

return M
