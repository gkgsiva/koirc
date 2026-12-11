-- UI smoke test: main.lua + browser.lua with stubbed KOReader modules, against spec/server.py.
-- luajit spec/ui.lua
package.path = "./librarysync.koplugin/?.lua;" .. package.path
local tmp = (os.getenv("TMPDIR") or "/tmp") .. "/ls-ui-" .. os.time() .. math.random(1e6)
os.execute("mkdir -p '" .. tmp .. "'")
local port = 18751

local shown, opened, scheduled = {}, {}, {}
local function widget(name)
    local W = { name = name }
    function W:new(o) o = o or {} o.kind = name return setmetatable(o, { __index = W }) end
    return W
end
local Menu = widget("Menu")
local unnamed = {}  -- ZenOS shrinks unnamed full-screen lists: every plugin list needs a name
function Menu:new(o)
    if not o.name and o.covers_fullscreen then unnamed[#unnamed + 1] = tostring(o.title) end
    o.kind = "Menu" o.page, o.perpage = 1, 10 return setmetatable(o, { __index = Menu })
end
function Menu:switchItemTable(title, items, n, _, sub)
    if title then self.title = title end
    self.item_table, self.subtitle = items, sub or self.subtitle
    self.page = n and n > 0 and math.floor((n - 1) / self.perpage) + 1 or 1
end
function Menu:updateItems() self.updated = (self.updated or 0) + 1 end
local InputDialog = widget("InputDialog")
function InputDialog:onShowKeyboard() end
function InputDialog:getInputText() return self.input end

local stubs = {
    ["datastorage"] = { getSettingsDir = function() return tmp end, getDataDir = function() return tmp end },
    ["dispatcher"] = { registerAction = function() end },
    ["ui/widget/infomessage"] = widget("InfoMessage"),
    ["ui/widget/confirmbox"] = widget("ConfirmBox"),
    ["ui/widget/inputdialog"] = InputDialog,
    ["ui/widget/menu"] = Menu,
    ["ui/widget/textviewer"] = widget("TextViewer"),
    ["ui/widget/buttondialog"] = widget("ButtonDialog"),
    ["ui/widget/imageviewer"] = widget("ImageViewer"),
    ["ui/event"] = { new = function(_, name, arg) return { name = name, arg = arg } end },
    ["readcollection"] = { coll = {}, addCollection = function(self, n) self.coll[n] = {} end,
        addItem = function(self, f, n) self.coll[n][f] = { file = f } end,
        removeItem = function(self, f, n) self.coll[n][f] = nil end,
        removeCollection = function(self, n) self.coll[n] = nil end,
        write = function(self) self.written = (self.written or 0) + 1 end },
    ["luasettings"] = { open = function() local d = {} return { data = d,
        readSetting = function(_, k) return d[k] end, saveSetting = function(_, k, v) d[k] = v end, flush = function() end } end },
    ["ui/network/manager"] = { runWhenOnline = function(_, f) f() end },
    ["ui/trapper"] = { wrap = function(_, f) f() end, info = function() return true end, clear = function() end },
    ["ui/uimanager"] = {
        show = function(_, w) shown[#shown + 1] = w end,
        close = function(_, w) for i = #shown, 1, -1 do if shown[i] == w then table.remove(shown, i) end end end,
        scheduleIn = function(_, t, f) scheduled[#scheduled + 1] = f end,
        nextTick = function(_, f) f() end, forceRePaint = function() end,
    },
    ["ui/widget/container/widgetcontainer"] = { extend = function(_, t) t.new = function(cls, o) return setmetatable(o or {}, { __index = cls }) end return t end },
    ["libs/libkoreader-lfs"] = { attributes = function(p) local f = io.open(p) if f then f:close() return "file" end end },
    ["gettext"] = function(s) return s end,
    ["ffi/util"] = { template = function(s, ...) local a = { ... } return (s:gsub("%%(%d)", function(i) return tostring(a[tonumber(i)]) end)) end },
    ["device"] = { screen = { getWidth = function() return 600 end, getHeight = function() return 800 end } },
    ["apps/reader/readerui"] = { showReader = function(_, p) opened[#opened + 1] = p end },
    ["apps/filemanager/filemanager"] = { addFileDialogButtons = function(W, id, f) W.rows = W.rows or {} W.rows[id] = f end },
}
for k, v in pairs(stubs) do package.preload[k] = function() return v end end
_G.G_reader_settings = { readSetting = function() return tmp end }

local function last(kind) for i = #shown, 1, -1 do if shown[i].kind == kind then return shown[i] end end end
local function find(menu, text)
    for _, it in ipairs(menu.item_table) do if (it.text or "Stop the running sync"):find(text, 1, true) then return it end end
    error("no item " .. text)
end
local util = require("librarysync/util")
local function sync_key(st, path) return require("librarysync/sync").key_for_path(st, path) end
local function eq(a, b, m) if a ~= b then error((m or "") .. " expected " .. tostring(b) .. ", got " .. tostring(a), 2) end end

os.execute(string.format("python3 -I spec/server.py %d >/dev/null 2>&1 &", port))
local socket = require("socket")
for _ = 1, 50 do local c = socket.tcp() if c:connect("127.0.0.1", port) then c:close() break end socket.sleep(0.1) end

local ok, err = pcall(function()
    local LS = require("main")
    LS.path = "plugins/librarysync.koplugin"  -- KOReader's PluginLoader sets this on the module
    local menu_items = {}
    local p = LS:new{ ui = { menu = { registerToMainMenu = function(_, w) w:addToMainMenu(menu_items) end } } }
    p:init()
    p:set("server", "http://127.0.0.1:" .. port) p:set("username", "me") p:set("password", "pw")
    p:set("base", tmp .. "/Library")
    p:set("tidy_titles", false)  -- the fake Library's titles are file names; v2.9 tidying is checked below

    local requests = 0
    local http = require("librarysync/http")
    local real = http.get
    http.get = function(...) requests = requests + 1 return real(...) end
    local real_quick = http.quick
    http.quick = function(...) requests = requests + 1 return real_quick(...) end

    -- before any sync: nothing to browse, no server contact
    p:browse()
    local m = last("Menu")
    find(m, "Nothing here yet")
    eq(requests, 0, "browsing before a sync makes no request")
    m.close_callback()

    -- settings opened from the Library show On/Off and update in place
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "Settings"))
    local s = last("Menu")
    eq(s.title, "Library sync settings")
    local it = find(s, "Put series in file names")
    eq(it.mandatory, "On")
    s:onMenuSelect(it)
    eq(find(s, "Put series in file names").mandatory, "Off")
    s:onMenuSelect(find(s, "Put series in file names"))
    assert(find(s, "User name").dim == nil and find(s, "API token").dim, "dims the unused login")
    s.close_callback()

    -- sync (no fork in the stub -> foreground) saves the catalog
    p:set("background", false)
    m:onMenuSelect(find(m, "Sync everything now"))
    -- first it asks: how many books, their size, about how long (a guess: no speed measured yet)
    local cb = last("ConfirmBox")
    assert(cb and cb.text:find("Books to download: 4", 1, true) and cb.text:find("Size: ≥ ", 1, true)
        and cb.text:find("a guess", 1, true), cb and cb.text)
    eq(cb.ok_text, "Start")
    assert(not io.open(tmp .. "/Library/Sci_Fi_ Classics/Dune Saga #1 - Dune.epub"), "nothing downloaded before Start")
    cb.ok_callback()
    local msg = last("InfoMessage").text
    assert(msg:find("Downloaded: 3") and msg:find("Failed: 1"), msg)
    assert(io.open(tmp .. "/Library/Sci_Fi_ Classics/Dune Saga #1 - Dune.epub"))
    eq(m.title, "Library", "browser refreshed after the sync")
    assert(m.subtitle:find("Last sync"), tostring(m.subtitle))
    p:set("confirm_start", false)  -- the rest of the test syncs straight away

    -- browse everything from the saved copy: no requests at all
    requests = 0
    m:onMenuSelect(find(m, "Folders"))
    m:onMenuSelect(find(m, "Reads"))
    eq(m.title, "Reads")
    eq(find(m, "Shared").mandatory, "✓ ")
    m.onReturn() m.onReturn()
    m:onMenuSelect(find(m, "Recently added"))
    eq(m.item_table[2].text, "Loose.epub", "newest first")
    eq(m.item_table[2].mandatory, "", "book outside folders is not synced")
    m.onReturn()
    m:onMenuSelect(find(m, "Series"))
    m:onMenuSelect(find(m, "Dune Saga"))
    eq(m.item_table[1].text, "Dune Saga #1 – Dune.epub") eq(m.item_table[1].mandatory, "✓ ")
    m.onReturn() m.onReturn()
    m:onMenuSelect(find(m, "Authors"))
    m:onMenuSelect(find(m, "Jane Austen"))
    find(m, "Emma")
    m.onReturn() m.onReturn()
    eq(find(m, "Continue reading").mandatory, "1")
    m:onMenuSelect(find(m, "Search"))
    local d = last("InputDialog") d.input = "emma"
    d.buttons[1][3].callback()
    eq(m.title, "Search: emma") find(m, "Emma")
    eq(requests, 0, "browsing makes no request")

    -- tapping a book that is on the device opens it
    m:onMenuSelect(find(m, "Emma"))
    eq(opened[1], tmp .. "/Library/Reads/Emma & Co.epub")

    -- a book not on the device: asks, then fetches just that one
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "All books"))
    m:onMenuSelect(find(m, "Loose"))
    last("ButtonDialog").buttons[1][1].callback()
    assert(io.open(tmp .. "/Library/Loose.epub"), "no folder: into the download folder")
    eq(find(m, "Loose").mandatory, "✓ ")

    -- long-press a book: details from the saved catalog, with Open
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "Series"))
    m:onMenuSelect(find(m, "Dune Saga"))
    m:onMenuHold(m.item_table[1])
    local tv = last("TextViewer")
    assert(tv.text:find("by Frank Herbert") and tv.text:find("Folders: Sci/Fi: Classics")
        and tv.text:find("On this device") and tv.text:find("About Dune.epub"), tv.text)
    local nb = #tv.buttons_table
    eq(tv.buttons_table[nb][2].text, "Open")
    eq(tv.buttons_table[nb - 1][1].text, "Keep offline")
    eq(nb, 3, "on the device, no cover in this feed: only Shelves on the top row (v2.13)")
    eq(#tv.buttons_table[1], 1) eq(tv.buttons_table[1][1].text, "Shelves…")
    -- v2.13 shelves: tick a list the Library lets you edit; the catalog follows
    do
        local cpath = p:config().catalog_path
        local cat0 = dofile(cpath)
        for _i, fo in ipairs(cat0.folders) do if fo.name == "Reads" then fo.id, fo.editable = 11, true end end
        require("librarysync/util").save_table(cpath, cat0)
        local did = {}
        local real_api = require("librarysync/libapi")
        package.loaded["librarysync/libapi"] = setmetatable({
            add_to_folder = function(_c, fid, bid) did[#did + 1] = "add " .. fid .. " " .. bid return {} end,
            remove_from_folder = function(_c, fid, bid) did[#did + 1] = "remove " .. fid .. " " .. bid return {} end,
        }, { __index = real_api })
        tv.buttons_table[1][1].callback()
        local sd = last("ButtonDialog")
        local tick
        for _i, row in ipairs(sd.buttons) do if row[1].text == "☐ Reads" then tick = row[1] end end
        assert(tick, "Reads offered, not ticked")
        tick.callback()
        eq(did[1], "add 11 1")
        local now = dofile(cpath)
        local dune
        for _i, b in ipairs(now.books) do if b.title == "Dune.epub" then dune = b end end
        local inreads = false
        for _i, n in ipairs(dune.folders) do if n == "Reads" then inreads = true end end
        assert(inreads, "catalog: Dune is on Reads now")
        local sd2 = last("ButtonDialog")
        local untick
        for _i, row in ipairs(sd2.buttons) do if row[1].text == "☑ Reads" then untick = row[1] end end
        assert(untick, "shown ticked") untick.callback()
        eq(did[2], "remove 11 1")
        package.loaded["librarysync/libapi"] = real_api
        sd = last("ButtonDialog")
        for _i, row in ipairs(sd.buttons) do if row[1].text == "Close" then row[1].callback() end end
    end
    m.close_callback()

    -- v2.8 browse only: mark a book, remove its download, then one tap downloads and opens it
    local function btn(v, text)
        for _i, row in ipairs(v.buttons_table) do for _j, b in ipairs(row) do if b.text == text then return b end end end
        error("no button " .. text)
    end
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "All books"))
    m:onMenuHold(find(m, "Loose"))
    btn(last("TextViewer"), "Browse only").callback()
    m:onMenuHold(find(m, "Loose"))
    tv = last("TextViewer")
    assert(tv.text:find("Browse only (you set it)", 1, true), tv.text)
    btn(tv, "Sync this one")
    btn(tv, "Remove download").callback()
    assert(last("ConfirmBox").text:find("stays in the Library list", 1, true), last("ConfirmBox").text)
    last("ConfirmBox").ok_callback()
    eq(io.open(tmp .. "/Library/Loose.epub"), nil, "download removed")
    eq(find(m, "Loose").mandatory, "☁ ", "browse only: just the name and a cloud")
    m:onMenuSelect(find(m, "Loose"))
    local odd = last("ConfirmBox")
    assert(odd.text:find("Download “Loose.epub”?", 1, true) and odd.text:find("1 KB", 1, true), odd.text)
    eq(odd.ok_text, "Download")
    local nopen0 = #opened
    odd.ok_callback()
    eq(#opened, nopen0 + 1, "opened right after the download")
    eq(opened[#opened], tmp .. "/Library/Loose.epub")
    -- tap it again: it is here now -> Open or Remove from this device (no second question)
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "All books"))
    eq(find(m, "Loose").mandatory, "✓ ")
    m:onMenuSelect(find(m, "Loose"))
    local hd = last("ButtonDialog")
    assert(hd.title:find("is downloaded", 1, true), hd.title)
    eq(hd.buttons[1][1].text, "Open") eq(hd.buttons[2][1].text, "Remove from this device")
    hd.buttons[2][1].callback()
    eq(io.open(tmp .. "/Library/Loose.epub"), nil, "removed from the device")
    eq(find(m, "Loose").mandatory, "☁ ", "back to just the name")
    m:onMenuSelect(find(m, "Loose"))
    last("ConfirmBox").ok_callback()
    assert(io.open(tmp .. "/Library/Loose.epub"), "downloaded again")
    -- settings: formats (PDF by default), Telegram, the books set by hand (tap clears the mark)
    local odm = p:browseOnlyMenu()
    assert(odm[1].text == "PDF files" and odm[1].checked_func(), "PDF browse only by default")
    eq(odm[3].checked_func(), false, "EPUB")
    odm[3].callback() eq(odm[3].checked_func(), true, "EPUB on") odm[3].callback()
    local byhand
    for _i, it in ipairs(odm) do if it.text_func and it.text_func():find("set yourself") then byhand = it end end
    eq(byhand.text_func(), "Books you set yourself: 1")
    p:showBrowseOnly()
    local bm = last("Menu")
    eq(bm.name, "librarysync_list")
    bm:onMenuSelect(find(bm, "Loose"))
    eq(byhand.text_func(), "Books you set yourself: 0")
    last("Menu").close_callback()

    -- folders to sync: toggle one off; the folder list says so
    p:chooseFolders()
    local fm = last("Menu")
    eq(fm.title, "Folders to sync")
    eq(find(fm, "Reads").mandatory, "Everything")
    fm:onMenuSelect(find(fm, "Reads"))
    eq(find(fm, "Reads").mandatory, "Unread only")
    eq(p:config().folder_rules.Reads, "unread")
    fm:onMenuSelect(find(fm, "Reads")) eq(find(fm, "Reads").mandatory, "Newest 5")
    eq(p:config().folder_rules.Reads, 5)
    for _ = 1, 3 do fm:onMenuSelect(find(fm, "Reads")) end
    eq(find(fm, "Reads").mandatory, "Browse only")
    assert(p:config().skip_folders.Reads) eq(p:config().folder_rules.Reads, nil)
    fm.close_callback()
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "Folders"))
    eq(find(m, "Reads").mandatory, "not synced · 2")
    m.close_callback()
    p:set("skip_folders", {})
    p:set("folder_rules", {})

    -- cleanup: everything is still on the server
    p:cleanupBooks()
    assert(last("InfoMessage").text:find("Nothing to remove"), last("InfoMessage").text)

    -- reading: the place of a synced book is saved for the next sync
    local r = LS:new{ ui = { menu = { registerToMainMenu = function() end },
        document = { file = tmp .. "/Library/Reads/Emma & Co.epub", getPageCount = function() return 200 end },
        doc_settings = { readSetting = function() return nil end } } }
    r:init()
    r:onReaderReady()
    r:onPageUpdate(50)
    eq(dofile(tmp .. "/librarysync_positions.lua").dl2.percent, 0.25, "the first place is written")
    -- v2.11.1: later places stay in memory (written at most every 10 minutes) until the close
    r.last_note = 0
    r:onPageUpdate(60)
    eq(dofile(tmp .. "/librarysync_positions.lua").dl2.percent, 0.25, "not written a minute later")
    r.last_note = 0
    r:onPageUpdate(50)
    r:onCloseDocument()
    local pos = dofile(tmp .. "/librarysync_positions.lua")
    eq(pos.dl2.percent, 0.25) eq(pos.dl2.tz % 1, 0)
    p:set("background", false)
    p:syncNow()
    -- the Library has this book at 50 % from another device, which this one never fetched:
    -- a conflict, nothing sent until a place is picked
    local sum = last("InfoMessage").text
    assert(sum:find("different places: 1") and not sum:find("Reading progress sent"), sum)
    eq(dofile(tmp .. "/librarysync_positions.lua").dl2.percent, 0.25, "kept on the device")
    local cl = p:showConflicts()
    assert(cl.name == "librarysync_list", "named list (ZenOS)")
    eq(cl.item_table[1].mandatory, "here 25% · Library 50%")
    cl:onMenuSelect(cl.item_table[1])
    local bd = last("ButtonDialog")
    assert(bd.title:find("read in two places"), bd.title)
    bd.buttons[1][1].callback()  -- keep this device's place
    eq(dofile(tmp .. "/librarysync_positions.lua").dl2.force, true)
    eq(p:conflictCount(), 0)
    p:syncNow()
    assert(last("InfoMessage").text:find("Reading progress sent: 1"), last("InfoMessage").text)

    -- background sync: a "forked" job (run in-process here), polled until done
    local fu = stubs["ffi/util"]
    local done = false
    p:set("background", true)
    fu.runInSubProcess = function(f) f() return 4242 end
    fu.isSubProcessDone = function() return done end
    p:syncNow()
    eq(require("librarysync/shared").pid, 4242, "job running")
    -- the status opens by itself (here as a message: the window widgets are not stubbed)
    local st = last("InfoMessage").text
    assert(st:find("^Library sync\n") and (st:find("Books:", 1, true) or st:find("Running for", 1, true)), st)
    local sitem = nil
    for _, it in ipairs(menu_items.librarysync_settings.sub_item_table) do
        local t = it.text_func and it.text_func() or it.text or ""
        if t:find("^Sync status") then sitem = t end
    end
    assert(sitem and not sitem:find("not running"), tostring(sitem))
    p:syncNow()
    assert(last("InfoMessage").text:find("already running"), "second sync refused")
    find({ item_table = menu_items.librarysync_settings.sub_item_table, }, "Stop the running sync")
    done = true
    table.remove(scheduled)()
    eq(require("librarysync/shared").pid, nil, "job finished")
    assert(last("InfoMessage").text:find("Failed: 1"), "summary shown: " .. last("InfoMessage").text)

    -- automatic sync: quick sync when Wi-Fi connects, quiet, at most once an hour
    local NM = stubs["ui/network/manager"]
    NM.isConnected = function() return true end
    p:set("auto_sync", "off")
    p:set("retry_on_wifi", false)
    p:autoCheck(true)
    eq(require("librarysync/shared").pid, nil, "off: nothing")
    p:set("auto_sync", "wifi")
    local before = #shown
    p:onNetworkConnected()
    table.remove(scheduled)()  -- the 5 s settle delay
    eq(require("librarysync/shared").pid, 4242, "auto sync started")
    eq(#shown, before, "no pop-up for an automatic sync")
    table.remove(scheduled)()  -- poll: done
    eq(require("librarysync/shared").pid, nil)
    p:onNetworkConnected() table.remove(scheduled)()
    eq(require("librarysync/shared").pid, nil, "not again within the hour")
    -- v2.12: quick syncs on Wi-Fi, but a full one when the last full sync is a week old
    do
        local got
        local rs = p.runSync
        p.runSync = function(_s, c) got = c end
        local cpath = p:config().catalog_path
        local cat = dofile(cpath)
        assert(cat.full_at, "a full sync notes its time")
        p:set("auto_last", 0)
        p:autoCheck(true)
        eq(got.quick, true, "full sync this week: quick")
        local saved = cat.full_at
        cat.full_at = os.time() - 8 * 86400
        require("librarysync/util").save_table(cpath, cat)
        p:set("auto_last", 0) got = nil
        p:autoCheck(true)
        eq(got.quick, nil, "a week old: full")
        cat.full_at = saved
        require("librarysync/util").save_table(cpath, cat)
        p.runSync = rs
        p:set("auto_last", os.time())
    end
    p:set("auto_sync", "daily") p:set("auto_last", 0)
    p:autoCheck(false)
    eq(require("librarysync/shared").pid, nil, "daily: last sync is recent")
    p:set("auto_sync", "off")

    -- storage line and the free-space setting
    assert(p:storageText():find("^Storage: Library %d+ MB · "), p:storageText())
    local item
    for _, it in ipairs(menu_items.librarysync_settings.sub_item_table) do
        if it.text_func and it.text_func():find("Keep free") then item = it end
    end
    item.callback() eq(p:get("min_free_mb"), 250)

    -- mark as finished from the reader menu
    local saved = {}
    local r2 = LS:new{ ui = { menu = { registerToMainMenu = function() end },
        document = { file = tmp .. "/Library/Reads/Emma & Co.epub", getPageCount = function() return 200 end },
        doc_settings = { readSetting = function() return nil end, saveSetting = function(_, k, v) saved[k] = v end } } }
    r2:init()
    local mi = {}
    r2:addToMainMenu(mi)
    mi.librarysync_finished.callback()
    eq(saved.summary.status, "complete")
    eq(dofile(tmp .. "/librarysync_positions.lua").dl2.percent, 1)
    assert(last("InfoMessage").text:find("next sync"), last("InfoMessage").text)

    -- resume and retry when Wi-Fi connects (auto sync off): the failed book, in the background
    p:set("retry_on_wifi", true) p:set("auto_sync", "off")
    -- (the conflict check above ran one more sync: the broken book is back to 2 tries here)
    require("librarysync/sync").update_state({ state_path = tmp .. "/librarysync_state.lua" },
        function(st) st.failed.dl4.tries = 2 end)
    local SH = require("librarysync/shared")
    done = false
    p:onNetworkConnected()
    table.remove(scheduled)()
    eq(SH.pid, 4242, "retry job started")
    done = true
    table.remove(scheduled)()
    eq(SH.pid, nil)
    local log = dofile(tmp .. "/librarysync_log.lua")
    eq(log[1].kind, "retry") eq(log[1].failed[1].name, "Broken.epub")
    eq(dofile(tmp .. "/librarysync_state.lua").failed.dl4.tries >= 2, true)
    p:onNetworkConnected() table.remove(scheduled)()
    eq(SH.pid, nil, "not again within 10 minutes")
    p:set("background", false)

    -- sync log screen
    p:showLog()
    local lv = last("TextViewer")
    assert(lv.text:find("Resume and retry") and lv.text:find("Broken.epub — "), lv.text)
    lv.buttons_table[1][2].callback()
    assert(last("TextViewer").title:find("2 of"), last("TextViewer").title)

    -- read later: marked from the browser, downloaded by the next sync
    os.remove(tmp .. "/Library/Loose.epub")
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "All books"))
    m:onMenuSelect(find(m, "Loose"))
    local bd = last("ButtonDialog")
    assert(bd.buttons[2][1].text:find("Read later"), bd.buttons[2][1].text)
    bd.buttons[2][1].callback()
    eq(find(m, "Loose").mandatory, "⏳ ", "queued mark")
    m.onReturn()
    eq(find(m, "Read later").mandatory, "1")
    m:onMenuSelect(find(m, "Read later"))
    find(m, "Loose")
    m.close_callback()
    p:syncNow()
    assert(io.open(tmp .. "/Library/Loose.epub"), "read-later book downloaded at the sync")
    eq(next(dofile(tmp .. "/librarysync_queue.lua")), nil)

    -- search the server: finds books, with a download for the ones not on the device
    requests = 0
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "Search"))
    d = last("InputDialog") d.input = "dune"
    d.buttons[1][2].callback()
    eq(m.title, "Server: dune") eq(requests, 1, "one search request")
    eq(find(m, "Dune").mandatory, "✓ ")
    m.close_callback()

    -- sync preview: a big sync stops and lists what will download, untick, start
    p:set("preview_min", 1)
    os.remove(tmp .. "/Library/Reads/Emma & Co.epub")
    p:syncNow()
    local pm = last("Menu")
    eq(pm.title, "Sync preview")
    local emma = find(pm, "Emma")
    assert(emma.text:find("^☑"), emma.text)
    pm:onMenuSelect(emma)
    assert(find(pm, "Emma").text:find("^☐"), "unticked")
    assert(pm.item_table[1].text:find("download 1 books"), pm.item_table[1].text)  -- Broken stays ticked
    pm:onMenuSelect(pm.item_table[1])
    eq(io.open(tmp .. "/Library/Reads/Emma & Co.epub"), nil, "unticked: not downloaded")
    assert(dofile(tmp .. "/librarysync_state.lua").declined.dl2, "remembered")
    p:set("preview_min", 0)

    -- two-way progress: a place read elsewhere is offered when the book opens
    p:set("preview_min", 0)
    local key_path = tmp .. "/Library/Sci_Fi_ Classics/Dune Saga #1 - Dune.epub"
    local rp = tmp .. "/librarysync_remote.lua"
    local f = io.open(rp, "wb") f:write("return { dl1 = { percent = 0.6, at = " .. (os.time() + 100) .. " } }") f:close()
    local events = {}
    local r3 = LS:new{ ui = { menu = { registerToMainMenu = function() end },
        handleEvent = function(_, e) events[#events + 1] = e end,
        document = { file = key_path, getPageCount = function() return 100 end },
        doc_settings = { readSetting = function(_, k) if k == "percent_finished" then return 0.1 end end } } }
    r3:init()
    r3:onReaderReady()
    table.remove(scheduled)()
    local cb = last("ConfirmBox")
    assert(cb.text:find("60%%") and cb.text:find("10%%"), cb.text)
    cb.ok_callback()
    eq(events[1].name, "GotoPercent") eq(events[1].arg, 60)
    r3:onReaderReady()
    local before2 = #shown
    table.remove(scheduled)()
    eq(#shown, before2, "asked only once")

    -- collections: shelves and series mirrored into KOReader's collections
    local RC = stubs["readcollection"]
    local it2
    for _, x in ipairs(menu_items.librarysync_settings.sub_item_table) do
        if x.text_func and x.text_func():find("KOReader collections from") then it2 = x end
    end
    it2.callback()  -- off -> shelves
    eq(p:get("collections"), "shelves")
    assert(RC.coll.Reads and next(RC.coll.Reads), "Reads shelf has books")
    eq(RC.coll["Sci/Fi: Classics"], nil, "series folder is not a shelf")
    eq(RC.coll["Dune Saga"], nil, "no series collections (v2.13.1)")
    -- v2.13.1: an old "both" made series collections; now only the Library's shelves stay
    local collmod = require("librarysync/collections")
    p:set("collections", "both")
    collmod.mirror(p:config(), "both", p:dataPath("collections"))
    eq(p:get("collections"), "shelves", "old both reads as shelves")
    collmod.mirror(p:config(), "both", p:dataPath("collections"))  -- as v2.13 would have
    assert(RC.coll["Dune Saga"] and next(RC.coll["Dune Saga"]), "series collection made before")
    p:set("collections", "both")
    p:updateCollections(true)
    eq(p:get("collections"), "shelves")
    eq(RC.coll["Dune Saga"], nil, "old series collection removed")
    assert(RC.coll.Reads and next(RC.coll.Reads), "shelf kept")
    it2.callback()  -- shelves -> off
    eq(p:get("collections"), "off")
    eq(RC.coll.Reads, nil, "shelf removed when turned off")

    -- v2.3 ----------------------------------------------------------------
    -- settings groups open as their own lists; removal settings ask before they turn on
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "Settings"))
    s = last("Menu")
    local grp = find(s, "Finished books and storage")
    eq(grp.mandatory, "›")
    s:onMenuSelect(grp)
    local gs = last("Menu")
    eq(gs.title, "Finished books and storage")
    gs:onMenuSelect(find(gs, "Storage budget"))
    local ask = last("ConfirmBox")
    assert(ask.text:find("1 GB") and ask.text:find("Removed books"), ask.text)
    eq(p:get("budget_gb", 0), 0, "not on before the answer")
    ask.ok_callback()
    eq(p:get("budget_gb"), 1)
    assert(find(gs, "Storage budget").text:find("1 GB"), "list updated")
    local nconfirm = #shown
    gs:onMenuSelect(find(gs, "Storage budget"))
    eq(p:get("budget_gb"), 2, "no question once it is on") eq(#shown, nconfirm)
    for _ = 1, 4 do gs:onMenuSelect(find(gs, "Storage budget")) end
    eq(p:get("budget_gb"), 0, "back to off")
    assert(p:storageText():find("^Storage: Library"), p:storageText())
    gs.close_callback() s.close_callback() m.close_callback()

    -- format per folder
    p:chooseFormats()
    local ff = last("Menu")
    eq(ff.title, "Format per folder") eq(find(ff, "Reads").mandatory, "as the default")
    ff:onMenuSelect(find(ff, "Reads"))
    eq(find(ff, "Reads").mandatory, "EPUB") eq(p:config().folder_formats.Reads, "epub")
    ff.close_callback()
    p:set("folder_formats", {})

    -- the reader's "Library: this book" menu: rate, did not finish, next in series
    local book = {}
    local r4 = LS:new{ ui = { menu = { registerToMainMenu = function() end },
        document = { file = tmp .. "/Library/Reads/Emma & Co.epub", getPageCount = function() return 200 end },
        doc_settings = { readSetting = function(_, k) return book[k] end, saveSetting = function(_, k, v) book[k] = v end } } }
    r4:init()
    local mi4 = {}
    r4:addToMainMenu(mi4)
    local sub = mi4.librarysync_book.sub_item_table
    sub[1].callback()
    local rd = last("ButtonDialog")
    eq(rd.buttons[2][1].text, "★★★★")
    rd.buttons[2][1].callback()
    eq(book.summary.rating, 4)
    local stat = dofile(tmp .. "/librarysync_status.lua")
    eq(stat.dl2.rating, 4)
    sub[2].callback()
    eq(book.summary.status, "abandoned")
    eq(dofile(tmp .. "/librarysync_status.lua").dl2.status, "dnf")
    assert(last("InfoMessage").text:find("did not finish"), last("InfoMessage").text)

    -- next in series: Dune #1 has no #2 in the Library: offer to ask for it at the next sync
    p:offerNext("dl1")
    local nq = last("ConfirmBox")
    assert(nq.text:find("Dune Saga") and nq.text:find("next sync"), nq.text)
    nq.ok_callback()
    assert(dofile(tmp .. "/librarysync_state.lua").next_wanted.dl1, "asked for at the next sync")
    local before3 = #shown
    p:offerNext("dl1")
    eq(#shown, before3, "offered once")

    -- removed books: the undo list brings one back at the next sync
    local loose = { key = "dl5", name = "Loose.epub", url = "http://127.0.0.1:" .. port .. "/opds/files/5/Loose.epub", size = 1000 }
    local uf = io.open(tmp .. "/librarysync_removed.lua", "wb")
    uf:write('return { { key = "dl5", title = "Loose", why = "days", at = 1, size = 1000, paths = { "' .. tmp .. '/Library/Loose.epub" }, file = { key = "dl5", name = "Loose.epub", url = "' .. loose.url .. '", size = 1000 } } }')
    uf:close()
    p:browse() m = last("Menu")
    eq(find(m, "Removed books").mandatory, "1")
    m:onMenuSelect(find(m, "Removed books"))
    local rm = last("Menu")
    eq(rm.title, "Removed books")
    rm:onMenuSelect(find(rm, "Loose"))
    local rb = last("ButtonDialog")
    rb.buttons[2][1].callback()
    eq(dofile(tmp .. "/librarysync_queue.lua").dl5.path, tmp .. "/Library/Loose.epub")
    assert(find(rm, "Nothing removed"), "list emptied")
    rm.close_callback() m.close_callback()

    -- statuses from the Library are written to KOReader's book status
    local SIDE = {}
    package.loaded["docsettings"] = {
        hasSidecarFile = function(_, path) return SIDE[path] ~= nil end,
        open = function(_, path)
            local d = SIDE[path] or {}
            SIDE[path] = d
            return { readSetting = function(_, k) return d[k] end, saveSetting = function(_, k, v) d[k] = v end, flush = function() end }
        end,
    }
    local rsf = io.open(tmp .. "/librarysync_remote_status.lua", "wb")
    rsf:write('return { dl1 = "read" }') rsf:close()
    eq(p:applyRemoteStatus(), 1)
    eq(SIDE[key_path].summary.status, "complete")
    eq(dofile(tmp .. "/librarysync_status.lua").dl1.sent_status, "read", "not sent back")
    eq(next(dofile(tmp .. "/librarysync_remote_status.lua")), nil)
    -- the newer form: status and rating (half stars show as whole ones, and are not sent back)
    rsf = io.open(tmp .. "/librarysync_remote_status.lua", "wb")
    rsf:write('return { dl1 = { status = "dnf", rating = 3.5 } }') rsf:close()
    eq(p:applyRemoteStatus(), 1)
    eq(SIDE[key_path].summary.status, "abandoned") eq(SIDE[key_path].summary.rating, 4)
    local s1 = dofile(tmp .. "/librarysync_status.lua").dl1
    eq(s1.sent_status, "dnf") eq(s1.rating, 4) eq(s1.sent_rating, 4)

    -- sync on close: with Wi-Fi on, a quiet background push right after the book closes
    local SH2 = require("librarysync/shared")
    done = false
    local nshown = #shown
    r4:set("server", "http://127.0.0.1:" .. port) r4:set("username", "me") r4:set("password", "pw")
    r4:set("base", tmp .. "/Library")
    r4:onCloseDocument()
    table.remove(scheduled)()  -- 2 s after closing
    eq(SH2.pid, 4242, "push started")
    done = true
    table.remove(scheduled)()  -- poll: done
    eq(SH2.pid, nil)
    eq(#shown, nshown, "nothing shown for the push")
    NM.isConnected = function() return false end
    local nsched = #scheduled
    r4:onCloseDocument()
    eq(#scheduled, nsched, "no Wi-Fi: nothing (sent at the next sync)")

    -- v2.5: battery and charger rules hold automatic syncs; the override and Sync now do not
    NM.isConnected = function() return true end
    local battery = { cap = 10, charging = false }
    stubs["device"].getPowerDevice = function() return {
        getCapacity = function() return battery.cap end, isCharging = function() return battery.charging end } end
    p:set("auto_sync", "wifi") p:set("auto_last", 0)
    p:autoCheck(true)
    eq(SH2.pid, nil, "low battery: no automatic sync")
    eq(p:get("auto_last"), 0)
    assert(p:powerText():find("on hold") and p:powerText():find("10 %%"), p:powerText())
    local tmp_items = {}
    p:addToMainMenu(tmp_items)
    local held = false
    for _i, it in ipairs(tmp_items.librarysync_settings.sub_item_table) do
        if it.text_func and it.text_func():find("automatic syncs on hold", 1, true) then held = true end
    end
    assert(held, "the sync status says why")
    battery.charging = true
    eq(p:powerAllowed(), true, "charging allows it")
    battery.charging = false
    p:set("charger_only", true) battery.cap = 90
    eq(p:powerAllowed(), false, "charger only")
    p:openGroup("Battery, Wi-Fi and data")
    local bw = last("Menu")
    eq(bw.title, "Battery, Wi-Fi and data")
    bw:onMenuSelect(find(bw, "Ignore battery and charger rules"))
    eq(p:get("power_override"), true)
    eq(find(bw, "Automatic syncs only while charging").dim, true, "dimmed under the override")
    done = false
    p:autoCheck(true)
    eq(SH2.pid, 4242, "override: the automatic sync runs")
    done = true
    table.remove(scheduled)()
    eq(SH2.pid, nil)
    bw:onMenuSelect(find(bw, "Bandwidth-friendly mode"))
    eq(p:get("bandwidth"), "small")
    local bc = p:config() p:applyBandwidth(bc)
    eq(bc.small_first, true) eq(bc.defer_over, nil)
    bw:onMenuSelect(find(bw, "Bandwidth-friendly mode"))
    bc = p:config() p:applyBandwidth(bc)
    eq(bc.defer_over, 25 * 1048576, "no trusted network known: big books wait")
    NM.getCurrentNetwork = function() return { ssid = "Home" } end
    bw:onMenuSelect(find(bw, "Trusted Wi-Fi"))
    eq(p:get("trusted_wifi")[1], "Home")
    bc = p:config() p:applyBandwidth(bc)
    eq(bc.defer_over, nil, "trusted network: everything goes")
    bw.close_callback()
    p:set("bandwidth", "off") p:set("power_override", false) p:set("charger_only", false)

    -- reading goal on the Library screen
    p:set("goal_year", 10) p:set("goal_month", 2)
    local sf = dofile(tmp .. "/librarysync_status.lua")
    sf.dl2 = { status = "read", finished_at = os.time() }
    local wf = io.open(tmp .. "/librarysync_status.lua", "wb")
    wf:write("return " .. (function(t)
        local out = {}
        for k, v in pairs(t) do
            out[#out + 1] = string.format("[%q]={status=%q,finished_at=%d}", k, tostring(v.status), tonumber(v.finished_at or v.at or 0))
        end
        return "{" .. table.concat(out, ",") .. "}"
    end)(sf))
    wf:close()
    package.loaded["docsettings"] = nil
    p:browse() m = last("Menu")
    local gl = m.item_table[1].text
    assert(gl:find("🎯") and gl:find("of 10 books") and gl:find("of 2"), gl)
    m:onMenuSelect(m.item_table[1])
    eq(last("Menu").title, "Goals and reading stats")
    last("Menu").close_callback()

    -- new on this device: what syncs brought in, tap to open
    m:onMenuSelect(find(m, "New on this device"))
    local nm = last("Menu")
    eq(nm.title, "New on this device")
    local first = nm.item_table[1]
    assert(first.text and not first.text:find("Nothing yet"), "lists the downloads")
    local nopen = #opened
    first.callback()
    eq(#opened, nopen + 1, "opened in one tap")

    -- select several books: mark as finished, read later
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "All books"))
    m:onMenuSelect(find(m, "Select several books"))
    m:onMenuSelect(find(m, "Dune"))
    m:onMenuSelect(find(m, "Loose"))
    assert(find(m, "Dune").text:find("^☑") and find(m, "Emma").text:find("^☐"), "ticks shown")
    m:onMenuSelect(find(m, "Do with 2 ticked books"))
    local bd = last("ButtonDialog")
    assert(bd.title:find("2 books ticked"), bd.title)
    bd.buttons[1][1].callback()
    local stf = dofile(tmp .. "/librarysync_status.lua")
    eq(stf.dl1.status, "read") eq(stf.dl5.status, "read")
    assert(not find(m, "Dune").text:find("☑"), "selection ended")
    m:onMenuSelect(find(m, "Select several books"))
    m:onMenuSelect(find(m, "Tick all in this list"))
    m.onReturn()
    eq(m.title, "All books", "back leaves the selection, not the list")
    m.close_callback()

    -- reading stats: page turns while reading
    local r5 = LS:new{ ui = { menu = { registerToMainMenu = function() end },
        document = { file = tmp .. "/x.epub", getPageCount = function() return 10 end },
        doc_settings = { readSetting = function() end, saveSetting = function() end } } }
    r5:init()
    r5:onReaderReady()
    r5:onPageUpdate(1) r5:onPageUpdate(2) r5:onPageUpdate(3)
    r5:onCloseDocument()
    -- (4: two turns here and two in the v2.11.1 place check above)
    r5:showStats()
    assert(last("TextViewer").text:find("Today: 4 pages"), last("TextViewer").text)

    -- test connection: plain words, the version and what is supported
    done = true
    p:testConnection()
    eq(last("InfoMessage").text, "Checking the Library server…", "wait message while the check runs")
    table.remove(scheduled)()
    local tc = last("TextViewer")
    eq(tc.title, "Test connection: all good")
    assert(tc.text:find("✓ Signed in") and tc.text:find("version 1.33.0") and tc.text:find("Battery"), tc.text)
    assert(not last("InfoMessage") or last("InfoMessage").text ~= "Checking the Library server…", "wait message closed")
    -- the check wrote its steps to the debug log as it went
    local dl = io.open(tmp .. "/librarysync_debug.log", "rb"):read("*a")
    assert(dl:find("health: GET http://127.0.0.1:" .. port .. "/opds", 1, true) and dl:find("verdict all good", 1, true), dl)
    -- the check stops cleanly when the background process dies without a result
    fu.runInSubProcess = function() return 4243 end
    p:testConnection()
    table.remove(scheduled)()
    eq(last("TextViewer").title, "Test connection: failed")
    fu.runInSubProcess = function(f) f() return 4242 end
    -- save debug log: a file in the Library folder, passwords hidden, the path shown
    os.execute("mkdir -p '" .. tmp .. "/Library'")
    p:set("token", "sekrit-token")
    local crash = io.open(tmp .. "/crash.log", "wb") crash:write("old line\nlast crash line\n") crash:close()
    local lfs_stub = stubs["libs/libkoreader-lfs"]
    local attr0 = lfs_stub.attributes
    lfs_stub.attributes = function(path, what) if path == tmp .. "/Library" then return "directory" end return attr0(path, what) end
    local dpath = p:saveDebugLog()
    lfs_stub.attributes = attr0
    eq(dpath, tmp .. "/Library/librarysync-debug.txt")
    assert(last("InfoMessage").text:find(dpath, 1, true), last("InfoMessage").text)
    local rep = io.open(dpath, "rb"):read("*a")
    assert(rep:find("== State ==", 1, true) and rep:find("progress conflicts:", 1, true), rep)
    assert(rep:find("Plugin version: 2.13", 1, true) and rep:find("last crash line", 1, true)
        and rep:find("health: GET", 1, true), rep)
    assert(not rep:find("sekrit") and not rep:find('"pw"', 1, true) and rep:find("password = (set, hidden)", 1, true), rep)

    -- duplicates: the same book twice on the device, keep one
    local L = stubs["libs/libkoreader-lfs"]
    local real_attr = L.attributes
    L.dir = function(d)
        local h = assert(io.popen("ls -a '" .. d .. "' 2>/dev/null"))
        local names = {}
        for l in h:lines() do names[#names + 1] = l end
        h:close()
        local i = 0
        return function() i = i + 1 return names[i] end
    end
    L.attributes = function(path, what)
        local h = io.popen("[ -d '" .. path .. "' ] && echo directory || ([ -f '" .. path .. "' ] && echo file)")
        local mode = h:read("*l") h:close()
        return mode
    end
    local dupe = tmp .. "/Library/Dune.epub"
    local df = io.open(dupe, "wb") df:write("copy") df:close()
    p:showDuplicates()
    local dm = last("Menu")
    eq(dm.title, "Duplicates on this device")
    local dupe_item = find(dm, "Dune")
    assert(dupe_item.mandatory:find("2 copies"), dupe_item.mandatory)
    dm:onMenuSelect(dupe_item)
    local kd = last("ButtonDialog")
    local keep_btn
    for _i, row in ipairs(kd.buttons) do if row[1].text:find("Keep Dune.epub") then keep_btn = row[1] end end
    keep_btn.callback()
    last("ConfirmBox").ok_callback()
    assert(io.open(dupe), "kept")
    eq(io.open(key_path), nil, "the other copy deleted")
    local stx = dofile(tmp .. "/librarysync_state.lua")
    assert(stx.skip_dests[key_path], "not downloaded again")
    eq(sync_key(stx, dupe), "dl1", "the Library book lives in the copy kept")
    L.attributes, L.dir = real_attr, nil

    -- v2.7 screens: wishlist, kept offline, update notice, time left; every list is named
    p:addWish("Persuasion")
    last("InputDialog").buttons[1][2].callback()
    assert(last("InfoMessage").text:find("author"), "asks for the author")
    p:addWish("Persuasion by Jane Austen")
    last("InputDialog").buttons[1][2].callback()
    eq(require("librarysync/wishlist").count(p:wishCfg()), 1)
    p:showWishlist()
    local wm = last("Menu")
    eq(wm.name, "librarysync_list") eq(wm.title, "Wishlist")
    eq(find(wm, "Persuasion by Jane Austen").mandatory, "sent at the next sync")
    wm.close_callback()
    p:setPinned("dl1", true)
    p:showPinned()
    local pm = last("Menu")
    eq(pm.name, "librarysync_list")
    assert(find(pm, "Dune"), "pinned book listed")
    pm.close_callback()
    util.save_table(tmp .. "/librarysync_update.lua", { latest = "v9.0", checked_at = os.time(), notes = "* **big** change" })
    assert(p:updateLine():find("v9.0"), p:updateLine())
    p:showUpdate()
    assert(last("TextViewer").text:find("Storefront") and last("TextViewer").text:find("• big change", 1, true), last("TextViewer").text)
    p:browse()
    local root = last("Menu")
    assert(root.item_table[1].text:find("Update available"), root.item_table[1].text)
    assert(find(root, "Wishlist").mandatory == "1")
    assert(find(root, "Kept offline").mandatory == "1")
    root.close_callback()
    local mi7 = {}
    r2:addToMainMenu(mi7)
    local tl
    for _i, it in ipairs(mi7.librarysync_book.sub_item_table) do
        if it.text_func then tl = it.text_func() end
    end
    assert(tl and tl:find("pages"), tostring(tl))

    -- v2.9 browse only: Telegram groups, tidy titles, page count, cover, size question, download ahead
    os.execute(string.format("python3 -I spec/server.py %d tg,tg9 >/dev/null 2>&1 &", port + 1))
    for _ = 1, 50 do local c = socket.tcp() if c:connect("127.0.0.1", port + 1) then c:close() break end socket.sleep(0.1) end
    p:set("server", "http://127.0.0.1:" .. (port + 1))
    p:set("base", tmp .. "/Library29")
    p:set("tidy_titles", true)
    p:set("skip_folders", {}) p:set("folder_rules", {})
    p:set("trusted_wifi", { "Office" })   -- the stub's network is "Home": not a trusted one now
    p:set("large_mb", 0.001)            -- about 1 KB: the test files count as big
    p:syncNow()
    if last("ConfirmBox") and last("ConfirmBox").ok_text == "Start" then last("ConfirmBox").ok_callback() end
    p:browse() m = last("Menu")
    local tgi = find(m, "Telegram groups")
    eq(tgi.mandatory, "2")
    m:onMenuSelect(tgi)
    eq(m.item_table[1].text, "@mybooks") eq(m.item_table[2].text, "@pdfgroup")
    m:onMenuSelect(find(m, "@pdfgroup"))
    local mart = find(m, "The Martian")
    eq(mart.text, "The Martian", "messy file name tidied")
    assert(mart.mandatory:find("☁", 1, true), mart.mandatory)
    -- search inside the group, and only books not on the device
    m:onMenuSelect(find(m, "Search in this group"))
    local sd = last("InputDialog")
    sd.input = "martian"
    sd.buttons[1][2].callback()
    eq(m.title, "@pdfgroup: martian")
    find(m, "The Martian")
    m.onReturn()
    m:onMenuSelect(find(m, "Only books not on this device"))
    find(m, "☑ Only books not on this device")
    find(m, "The Martian")
    -- details: group, original name, pages unknown -> Page count asks the Library
    m:onMenuHold(find(m, "The Martian"))
    tv = last("TextViewer")
    assert(tv.text:find("From: Telegram group @pdfgroup", 1, true) and tv.text:find("Name in the Library: The_Martian_final (2).pdf", 1, true)
        and tv.text:find("Pages: not known yet", 1, true), tv.text)
    btn(tv, "Cover").callback()
    local iv = last("ImageViewer")
    assert(iv and io.open(iv.file, "rb"):read("*a") == "JPEGDATA", "cover shown")
    btn(tv, "Page count").callback()
    tv = last("TextViewer")
    assert(tv.text:find("Length: 321 pages", 1, true), tv.text)
    -- tap: big on a network that is not trusted -> asks first, then downloads and opens
    local n0 = #opened
    m:onMenuSelect(find(m, "The Martian"))
    local ask = last("ConfirmBox")
    assert(ask.text:find("321 pages", 1, true), ask.text)
    assert(ask.text:find("not a trusted Wi-Fi network", 1, true), ask.text)
    eq(#opened, n0, "nothing before the answer")
    ask.ok_callback()
    -- v2.12: it downloads in the background; it opens when the download process is done
    assert(last("InfoMessage").text:find("in the background", 1, true), last("InfoMessage").text)
    done = true
    table.remove(scheduled)()
    eq(#opened, n0 + 1)
    assert(opened[#opened]:find("The_Martian_final", 1, true), opened[#opened])
    local cache = util.load_table(tmp .. "/librarysync_ondemand_cache.lua")
    assert(cache and cache.dl10, "noted in the download cache")
    -- download ahead: tick two browse-only books in All books, Download now
    p:browse() m = last("Menu")
    m:onMenuSelect(find(m, "All books"))
    assert(find(m, "Scan").mandatory:find("☁", 1, true))
    m:onMenuSelect(find(m, "Select several books"))
    m:onMenuSelect(find(m, "Scan"))
    m:onMenuSelect(find(m, "Notes"))
    m:onMenuSelect(find(m, "ticked books"))
    local bd = last("ButtonDialog")
    local dn
    for _i, row in ipairs(bd.buttons) do if row[1].text:find("Download now", 1, true) then dn = row[1] end end
    assert(dn and dn.text:find("2 not on the device", 1, true), dn and dn.text)
    dn.callback()
    local cfm = last("ConfirmBox")
    assert(cfm.text:find("Download 2 books", 1, true), cfm.text)
    cfm.ok_callback()
    assert(last("InfoMessage").text:find("Downloaded 2 of 2 books.", 1, true), last("InfoMessage").text)
    assert(io.open(tmp .. "/Library29/Reads/Scan.pdf") and io.open(tmp .. "/Library29/Reads/Notes.pdf"), "both here")
    eq(find(m, "Scan").mandatory:find("☁", 1, true), nil, "no longer a cloud")
    m.close_callback()
    -- settings
    local odm2 = p:browseOnlyMenu()
    local labels = {}
    for _i, it in ipairs(odm2) do labels[#labels + 1] = it.text_func and it.text_func() or it.text end
    local all = table.concat(labels, "|")
    assert(all:find("Remove after finishing: off", 1, true) and all:find("Keep downloaded: all", 1, true)
        and all:find("Ask before a download", 1, true) and all:find("Tidy messy file names", 1, true), all)
    -- v2.9.1: new book info is written into the cover browser's entry; only a new cover drops it
    do
        local deleted, set = {}, {}
        package.loaded["bookinfomanager"] = {
            deleteBookInfo = function(_, path) deleted[path] = true end,
            setBookInfoProperties = function(_, path, props) set[path] = props end,
        }
        local DS = {}
        package.loaded["docsettings"] = DS
        DS.findCustomMetadataFile = function(_, path) return path .. ".sdr/custom_metadata.lua" end
        DS.openSettingsFile = function()
            return { readSetting = function(_, k) return k == "custom_props" and { title = "New", series = "S" } or nil end }
        end
        eq(p:updateCoverBrowser({ "/a.epub", "/b.epub", covers = { ["/b.epub"] = true } }), 1)
        package.loaded["docsettings"] = nil
        package.loaded["bookinfomanager"] = nil
        assert(deleted["/b.epub"] and not deleted["/a.epub"], "only the new cover is dropped")
        eq(set["/a.epub"].title, "New") eq(set["/a.epub"].series, "S") eq(set["/a.epub"].authors, false)
        -- with the cover browser's database at hand: one transaction, one statement for the lot
        local sql, bound = {}, {}
        local db = { exec = function(_, q) sql[#sql + 1] = q end,
            prepare = function(_, q) sql[#sql + 1] = q return {
                bind = function(st, ...) bound[#bound + 1] = { ... } return st end,
                step = function() end, clearbind = function(st) return st end, reset = function() end } end }
        package.loaded["bookinfomanager"] = { db_conn = db, openDbConnection = function() end,
            deleteBookInfo = function(_, path) deleted[path] = "db" end, setBookInfoProperties = function() error("not used") end }
        package.loaded["docsettings"] = DS
        p:updateCoverBrowser({ "/x/a.epub", "/x/b.epub", "/x/c.epub", covers = { ["/x/c.epub"] = true } })
        package.loaded["docsettings"] = nil
        package.loaded["bookinfomanager"] = nil
        eq(sql[1], "BEGIN;") eq(sql[#sql], "COMMIT;") eq(#bound, 2) eq(deleted["/x/c.epub"], "db")
        eq(bound[1][1], "New") eq(bound[1][6], "/x/") eq(bound[1][7], "a.epub")
    end
    os.execute("pkill -f 'spec/server.py " .. (port + 1) .. "'")

    -- v2.11: browse-only books in a mirrored collection are ☁ placeholders; opening one asks,
    -- downloads and opens it, and long-press "Remove download (keep ☁)" puts the placeholder back
    os.execute(string.format("python3 -I spec/server.py %d tgcoll >/dev/null 2>&1 &", port + 2))
    for _ = 1, 50 do local c = socket.tcp() if c:connect("127.0.0.1", port + 2) then c:close() break end socket.sleep(0.1) end
    p:set("server", "http://127.0.0.1:" .. (port + 2))
    p:set("base", tmp .. "/Library211")
    p:set("collections", "shelves")
    p:installCloud()  -- the file browser's instance again (the reader instances above share no settings here)
    p:syncNow()
    if last("ConfirmBox") and last("ConfirmBox").ok_text == "Start" then last("ConfirmBox").ok_callback() end
    p:updateCollections(true)
    local picks = RC.coll["Telegram picks"]
    assert(picks, "collection made")
    local stub
    for path in pairs(picks) do if path:find("Telegram Novel ☁.html", 1, true) then stub = path end end
    assert(stub and p:isCloudStub(stub) and io.open(stub), "placeholder file in the collection")
    -- opened from the collection (KOReader ends every open in ReaderUI:showReader)
    local n1 = #opened
    require("apps/reader/readerui"):showReader(stub)
    eq(#opened, n1, "nothing opened before the answer")
    local dq = last("ConfirmBox")
    assert(dq.text:find("Download “Telegram Novel.epub”?", 1, true), dq.text)
    dq.ok_callback()
    table.remove(scheduled)()  -- v2.12: the download process is done
    local real = tmp .. "/Library211/Telegram picks/Telegram Novel.epub"
    eq(opened[#opened], real, "the downloaded book opens: " .. tostring(last("InfoMessage") and last("InfoMessage").text) .. " / " .. tostring(last("ConfirmBox") and last("ConfirmBox").text))
    -- v2.11.1: the collection is updated a moment after the book opened, not before
    assert(picks[stub] and not picks[real], "the book opens first")
    scheduled[#scheduled]()
    assert(picks[real] and not picks[stub], "the file took the placeholder's place")
    -- long-press on it: Remove download (keep ☁)
    local FM = stubs["apps/filemanager/filemanager"]
    eq(FM.rows.librarysync_cloud(tmp .. "/Library211/Telegram picks/Other.epub", true), nil, "not on other books")
    local row = FM.rows.librarysync_cloud(real, true)
    assert(row and row[1].text:find("keep ☁", 1, true), "Remove offered")
    row[1].callback()
    last("ConfirmBox").ok_callback()
    eq(io.open(real), nil, "file deleted")
    assert(picks[stub] and not picks[real], "placeholder back in the collection")
    local srow = FM.rows.librarysync_cloud(stub, true)
    assert(srow and srow[1].text:find("Download", 1, true), "placeholder long-press offers Download")
    -- v2.12: a tap while it downloads says how far it got, and Stop asks the download to stop
    do
        local SH = require("librarysync/shared")
        SH.dl = { key = "dl11", name = "Telegram Novel.epub", size = 1300 }
        require("apps/reader/readerui"):showReader(stub)
        local rb = last("ConfirmBox")
        assert(rb.text:find("Downloading “Telegram Novel.epub”", 1, true), rb.text)
        rb.cancel_callback()
        local stopf = io.open(tmp .. "/librarysync_dl_stop")
        assert(stopf, "stop asked") stopf:close()
        os.remove(tmp .. "/librarysync_dl_stop")
        SH.dl = nil
    end
    -- v2.11.1 safety net: a placeholder that opened as a page anyway is closed and asked about
    do
        local closed = 0
        local ui0 = p.ui
        p.ui = { document = { file = stub }, onClose = function() closed = closed + 1 end }
        local nb = #shown
        p:onReaderReady()
        eq(closed, 1, "the page is closed")
        scheduled[#scheduled]()
        local q = last("ConfirmBox")
        assert(#shown > nb and q.text:find("Download “Telegram Novel.epub”?", 1, true), q.text)
        p.ui = ui0
    end
    os.execute("pkill -f 'spec/server.py " .. (port + 2) .. "'")
    eq(#unnamed, 0, "unnamed full-screen lists: " .. table.concat(unnamed, ", "))
end)
os.execute("pkill -f 'spec/server.py " .. port .. "'")
os.execute("rm -rf '" .. tmp .. "'")
if not ok then print("FAIL ui smoke\n     " .. tostring(err)) os.exit(1) end
print("ok   ui smoke: browse, download, back, settings, sync")
