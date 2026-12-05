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

--- Link attributes the Library may send (newer servers): source and on-demand flag.
function M.from_link(link)
    local src = link["library:source"]
    return (src and src ~= "") and src or nil, truthy(link["library:on_demand"]) or nil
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

return M
