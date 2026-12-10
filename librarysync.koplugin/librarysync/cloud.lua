-- Browse-only (☁) books in KOReader collections (v2.11). Added to the LibrarySync widget by
-- main.lua:  require("librarysync/cloud")(LibrarySync, { Job = })
--
-- collections.lua puts a placeholder ("<title> ☁.html", in settings/librarysync-cloud) in a
-- mirrored collection for each of its browse-only books that is not on the device. Here:
--   * opening a placeholder, from wherever KOReader or ZenOS opens a book, asks "Download?"
--     like a tap in the Library list, downloads the book (resuming a stopped download) and
--     opens it; the collection then holds the real file in the placeholder's place;
--   * long-press on a placeholder offers Download; on a downloaded browse-only book, "Remove
--     download (keep ☁)", which deletes the file and puts the placeholder back;
--   * on ZenOS the placeholders are also a book source (common/book_sources), so ZenOS opens
--     them through us without marking them as being read, and shows their title and author.
-- Placeholders are opened through ReaderUI.showReader / switchDocument everywhere else (stock
-- KOReader, older ZenOS): that is where every way of opening a book ends up.
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local _ = require("gettext")
local T = require("ffi/util").template

local util = require("librarysync/util")
local ondemand = require("librarysync/ondemand")
local coll = require("librarysync/collections")

return function(LS, ctx)

local Job = ctx.Job
local hooked = false

-- The active instance; between instances (the file browser closing as a book opens) the last
-- one, so a placeholder never slips through to the reader as a page.
local function plugin() return Job.plugin or Job.last_plugin end

--- The catalog book and file for a key, or nil.
local function findBook(cfg, key)
    local cat = util.load_cached(cfg.catalog_path)
    for _, b in ipairs(cat and cat.books or {}) do
        for _, f in ipairs(b.files or {}) do
            if f.key == key then return b, f end
        end
    end
end

-- Close the long-press dialog of whichever list it came from.
local function closeFileDialogs()
    for _, mod in ipairs({ "apps/filemanager/filemanager", "apps/filemanager/filemanagercollection",
                           "apps/filemanager/filemanagerhistory", "apps/filemanager/filemanagerfilesearcher" }) do
        pcall(function()
            local W = require(mod)
            local m = W.getMenuInstance and W.getMenuInstance()
            if m and m.file_dialog then
                UIManager:close(m.file_dialog)
                m.file_dialog = nil
            end
        end)
    end
end

function LS:cloudDir()
    local DataStorage = require("datastorage")
    return DataStorage:getSettingsDir() .. "/librarysync-cloud"
end

-- The placeholder folder as written, and its real path when that differs (a symlinked or
-- bind-mounted storage: KOReader may hand us either form).
local real_dir
local function realDir(dir)
    if real_dir == nil then
        local ok, ffiutil = pcall(require, "ffi/util")
        -- the settings folder always exists (the placeholder folder only after a mirror)
        local parent, name = dir:match("^(.*)/([^/]+)$")
        local r = parent and ok and ffiutil.realpath and ffiutil.realpath(parent) or nil
        r = type(r) == "string" and (r .. "/" .. name) or nil
        real_dir = (r and r ~= dir) and r or false
    end
    return real_dir or nil
end

--- A placeholder path in the form the index uses (cloudDir/...), or nil when it is none.
function LS:cloudPath(path)
    if type(path) ~= "string" then return nil end
    local dir = self:cloudDir()
    if coll.is_stub(dir, path) then return path end
    local r = realDir(dir)
    if r and coll.is_stub(r, path) then return dir .. path:sub(#r + 1) end
end

function LS:isCloudStub(path)
    return self:cloudPath(path) ~= nil
end

--- Mirror the collections again after a browse-only book came or went, so its entry switches
-- between the file and the ☁ placeholder (in place). Quietly; nothing when mirroring is off.
function LS:cloudChanged()
    if self:get("collections", "off") == "off" then return end
    pcall(self.updateCollections, self, true)
end

--- cloudChanged a few seconds from now, once the book that was just downloaded has opened
-- (the collections update does not hold up opening it). Runs on whichever instance is active.
function LS:cloudChangedSoon()
    if self:get("collections", "off") == "off" then return end
    local me = self
    UIManager:scheduleIn(5, function()
        local p = Job.plugin or me
        if p.cloudChanged then pcall(p.cloudChanged, p) end
    end)
end

--- Open a placeholder: ask, download, open (or open the file when it is here already).
function LS:openCloud(stub)
    stub = self:cloudPath(stub) or stub
    local cfg = self:config()
    local info = coll.stub_index(cfg.cloud_dir)[stub]
    local book, file = nil, nil
    if info then book, file = findBook(cfg, info.key) end
    if not file then
        UIManager:show(InfoMessage:new{ text = T(_("“%1” is no longer in the Library, or the catalog is not synced yet. Run a sync and try again."),
            info and info.title or (stub:match("([^/]+)$") or stub)) })
        return true
    end
    local Browser = require("librarysync/browser")
    local br = Browser:new(self)
    local item = { file = file, book = book, folder_title = info.folder }
    local path = br:localCopy(cfg, item, br:loadState())
    if path then
        -- downloaded meanwhile (from the Library list): open the book, then fix the collection
        self:openFile(path)
        self:cloudChangedSoon()
        return true
    end
    local dir = info.folder or (file.folders or {})[1]
    br:askDownload(item, dir, ondemand.size_text(file.size), file.pages or book.pages,
        ondemand.partial(br:destOf(cfg, item), file))
    return true
end

--- The downloaded browse-only book at path, as { key, file, book }, or nil.
function LS:cloudBookAt(path)
    local cfg = self:config()
    if type(path) ~= "string" or path:sub(1, #cfg.base + 1) ~= cfg.base .. "/" then return nil end
    local state = util.load_cached(cfg.state_path) or {}
    for key, rec in pairs(state.files or {}) do
        if type(rec) == "table" and rec[path] then
            local b, f = findBook(cfg, key)
            if f and ondemand.is(cfg, f, b.folders) then return { key = key, file = f, book = b } end
            return nil
        end
    end
end

-- Long-press rows: Download on a placeholder; Remove download (keep ☁) on a downloaded one.
local function dialogRow(file, is_file)
    local p = plugin()
    if not (p and is_file) then return nil end
    local ok, row = pcall(function()
        if p:isCloudStub(file) then
            return {{ text = _("☁ Download from the Library"), callback = function()
                closeFileDialogs()
                p:openCloud(file)
            end }}
        end
        if p:get("collections", "off") == "off" then return nil end
        local found = p:cloudBookAt(file)
        if not found then return nil end
        return {{ text = _("Remove download (keep ☁)"), callback = function()
            closeFileDialogs()
            local Browser = require("librarysync/browser")
            Browser:new(p):removeDownload({ file = found.file, book = found.book }, file)
        end }}
    end)
    if ok then return row end
end

local function addDialogButtons()
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not (ok and FileManager.addFileDialogButtons) then return end
    for _, mod in ipairs({ "apps/filemanager/filemanager", "apps/filemanager/filemanagercollection",
                           "apps/filemanager/filemanagerhistory", "apps/filemanager/filemanagerfilesearcher" }) do
        pcall(function()
            FileManager.addFileDialogButtons(require(mod), "librarysync_cloud", dialogRow)
        end)
    end
end

-- Every way of opening a book ends in ReaderUI:showReader: a placeholder goes to openCloud.
local function hookReader()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    if not (ok and type(ReaderUI) == "table" and ReaderUI.showReader) then return end
    local orig = ReaderUI.showReader
    ReaderUI.showReader = function(self, file, ...)
        local p = plugin()
        if p and type(file) == "string" and p:isCloudStub(file) then
            local okc, err = pcall(p.openCloud, p, file)
            if not okc then
                UIManager:show(InfoMessage:new{ text = T(_("Could not open “%1”: %2"), file:match("([^/]+)$") or file, tostring(err)) })
            end
            return
        end
        return orig(self, file, ...)
    end
    -- from inside a book (collections in the reader): keep the open book until the download
    -- is here, rather than closing it first
    local orig_switch = ReaderUI.switchDocument
    if orig_switch then
        ReaderUI.switchDocument = function(self, file, ...)
            local p = plugin()
            if p and type(file) == "string" and p:isCloudStub(file) then
                pcall(p.openCloud, p, file)
                return
            end
            return orig_switch(self, file, ...)
        end
    end
end

-- ZenOS (newer versions): a book source owning the placeholders, so ZenOS hands their opening
-- to us before it marks a book as being read, and knows their title and author.
local function registerZenSource()
    local ok, BookSources = pcall(require, "common/book_sources")
    if not (ok and type(BookSources) == "table" and type(BookSources.register) == "function") then return end
    pcall(BookSources.register, "librarysync_cloud", {
        books = function() return {} end,
        owns = function(path) local p = plugin() return p ~= nil and p:isCloudStub(path) end,
        open = function(path)
            local p = plugin()
            if not (p and p:isCloudStub(path)) then return false end
            p:openCloud(path)
            return true
        end,
        bookInfo = function(path)
            local p = plugin()
            path = p and p:cloudPath(path)
            if not path then return nil end
            local info = coll.stub_index(p:cloudDir())[path]
            if not info then return nil end
            local bi = { title = "☁ " .. tostring(info.title or ""), authors = info.authors, series = info.series,
                         series_index = tonumber(info.number), has_meta = true }
            -- no cover of its own: say so; with one (v2.12), ZenOS finds it the usual way
            if not info.cover then bi.cover_fetched, bi.has_cover = true, false end
            return bi
        end,
    })
end

--- Safety net (v2.11.1): a placeholder that opened as a page anyway (a way of opening books
-- the hooks above do not see). Close it, take it out of History, go back to the file browser
-- and ask "Download?" as a tap would. Called from onReaderReady; true when it was one.
function LS:rescueOpenedStub()
    local ui = self.ui
    local file = ui and ui.document and ui.document.file
    local stub = self:cloudPath(file)
    if not stub then return false end
    local me = self
    UIManager:nextTick(function()
        pcall(function() ui:onClose() end)
        pcall(function()
            local FileManager = require("apps/filemanager/filemanager")
            local home = G_reader_settings and G_reader_settings:readSetting("home_dir") or me:config().base
            if FileManager.instance then FileManager.instance:reinit(home)
            else FileManager:showFiles(home) end
        end)
        pcall(function() require("readhistory"):removeItemByPath(file) end)
        pcall(function() require("docsettings"):open(file):purge() end)
        UIManager:scheduleIn(1, function()
            local p = plugin() or me
            local ok, err = pcall(p.openCloud, p, stub)
            if not ok then
                UIManager:show(InfoMessage:new{ text = T(_("Could not open “%1”: %2"), stub:match("([^/]+)$") or stub, tostring(err)) })
            end
        end)
    end)
    return true
end

--- Called from init (every plugin instance); the hooks are installed once.
function LS:installCloud()
    Job.plugin = self
    Job.last_plugin = self
    if hooked then return end
    hooked = true
    pcall(hookReader)
    pcall(addDialogButtons)
    pcall(registerZenSource)
end

end
