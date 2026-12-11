local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")
local T = require("ffi/util").template

local sync = require("librarysync/sync")
local util = require("librarysync/util")
local extras = require("librarysync/extras")
local more = require("librarysync/more")
local dlog = require("librarysync/debuglog")
local progressmod = require("librarysync/progress")
local conflicts = require("librarysync/conflicts")

local VERSION = "2.13.2"

-- The running background sync. Module-level, so it survives the switch between the file
-- browser's and the reader's plugin instances.
local Job = require("librarysync/shared")

local function notify(text)
    local ok, Notification = pcall(require, "ui/widget/notification")
    if ok and type(Notification) == "table" and Notification.notify then
        Notification:notify(text)
    else
        UIManager:show(InfoMessage:new{ text = text, timeout = 3 })
    end
end

local LibrarySync = WidgetContainer:extend{
    name = "librarysync",
    is_doc_only = false,
}

-- v2.7 screens: progress conflicts, wishlist, kept offline, time left, update notice
require("librarysync/screens")(LibrarySync, { Job = Job, notify = notify, version = VERSION })
-- v2.11: browse-only (☁) books as placeholders in the mirrored collections
require("librarysync/cloud")(LibrarySync, { Job = Job })

local function defaultBase()
    -- Kindle: top-level "Library" folder on the user store.
    if lfs.attributes("/mnt/us", "mode") == "directory" then return "/mnt/us/Library" end
    local home = G_reader_settings:readSetting("home_dir") or DataStorage:getDataDir()
    return home .. "/Library"
end

function LibrarySync:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/librarysync.lua")
    self.state_path = DataStorage:getSettingsDir() .. "/librarysync_state.lua"
    dlog.path = DataStorage:getSettingsDir() .. "/librarysync_debug.log"
    Dispatcher:registerAction("librarysync_now", {
        category = "none", event = "LibrarySyncNow", title = _("Library sync: sync now"), general = true,
    })
    Dispatcher:registerAction("librarysync_browse", {
        category = "none", event = "LibraryBrowse", title = _("Library: browse"), general = true,
    })
    Dispatcher:registerAction("librarysync_recent", {
        category = "none", event = "LibraryRecent", title = _("Library: new on this device"), general = true,
    })
    Dispatcher:registerAction("librarysync_stats", {
        category = "none", event = "LibraryStats", title = _("Library: reading stats"), general = true,
    })
    Dispatcher:registerAction("librarysync_status", {
        category = "none", event = "LibrarySyncStatus", title = _("Library sync: show sync status"), general = true,
    })
    self.ui.menu:registerToMainMenu(self)
    pcall(self.installCloud, self)
    -- Automatic sync: check soon after start, then every hour (and on Wi-Fi / resume events).
    self.auto_timer = function()
        self:autoCheck()
        UIManager:scheduleIn(3600, self.auto_timer)
    end
    UIManager:scheduleIn(15, self.auto_timer)
    -- v2.13.1: series collections are no longer made; remove the ones made before, once
    local old_mode = self:get("collections", "off")
    if (old_mode == "series" or old_mode == "both") and self.ui.file_chooser then
        UIManager:scheduleIn(5, function() pcall(self.updateCollections, self, true) end)
    end
    -- Once per KOReader launch, open the catalog over the file manager.
    if self.ui.file_chooser and self:get("open_on_start", false) and not LibrarySync.started then
        LibrarySync.started = true
        UIManager:scheduleIn(1, function()
            if self:get("server", "") ~= "" then self:browse() end
        end)
    end
end

function LibrarySync:onLibrarySyncNow() self:syncNow() return true end
function LibrarySync:onLibraryRecent() self:showRecent() return true end
function LibrarySync:onLibraryStats() self:showStats() return true end

function LibrarySync:onCloseWidget()
    if self.auto_timer then UIManager:unschedule(self.auto_timer) end
    if Job.plugin == self then Job.plugin = nil end  -- the next instance (file browser or reader) takes over
end

local AUTO_LABELS = { off = _("off"), wifi = _("when Wi-Fi connects"), daily = _("once a day") }
local AUTO_NEXT = { off = "wifi", wifi = "daily", daily = "off" }
local MIN_FREE = { 50, 100, 250, 500, 1000 }
local PREVIEW = { 10, 25, 50, 1, 0 }
local JUMP_LABELS = { ask = _("ask"), always = _("always"), never = _("never") }
local JUMP_NEXT = { ask = "always", always = "never", never = "ask" }
-- v2.13.1: only the Library's own shelves are mirrored (Siva: no extra collections). The old
-- "series" and "both" choices read as "shelves"; the series collections made before are removed.
local COLL_LABELS = { off = _("off"), shelves = _("on") }
local COLL_NEXT = { off = "shelves", shelves = "off" }
local BUDGETS = { 0, 1, 2, 4, 8, 16 }          -- GB
local REMOVE_DAYS = { 0, 1, 7, 14, 30, 90 }
local FORMATS = { "epub", "kepub", "azw3", "mobi", "pdf", "all" }
local FORMAT_LABEL = { epub = "EPUB", kepub = "KEPUB", azw3 = "AZW3", mobi = "MOBI", pdf = "PDF", all = _("all formats"),
                       default = _("as the default") }
local NEXT_LABELS = { ask = _("ask"), auto = _("add to Read later"), off = _("off") }
local NEXT_NEXT = { ask = "auto", auto = "off", off = "ask" }
local BATTERY = { 0, 10, 20, 30, 50 }
local BANDWIDTH_LABELS = { off = _("off"), small = _("covers first, big books last"),
                           trusted = _("big books only on trusted Wi-Fi") }
local BANDWIDTH_NEXT = { off = "small", small = "trusted", trusted = "off" }
local LARGE_MB = { 10, 25, 50, 100 }

-- The value after cur in a list (wrapping round).
local function cycle(list, cur)
    for i, v in ipairs(list) do if v == cur then return list[i % #list + 1] end end
    return list[1]
end

local function wifiOn()
    local ok, on = pcall(function() return NetworkMgr:isConnected() end)
    return ok and on
end

--- Start an automatic sync when it is due. Never turns Wi-Fi on by itself.
--  "wifi": a quick sync each time Wi-Fi connects (at most once an hour).
--  "daily": a full sync when Wi-Fi is on and the last sync is a day old.
function LibrarySync:autoCheck(wifi_event)
    local mode = self:get("auto_sync", "off")
    if Job.pid or self:get("server", "") == "" then return end
    if mode == "off" then
        if wifi_event then self:retryCheck() end
        return
    end
    if not (wifi_event or wifiOn()) then return end
    local now = os.time()
    local last_try = self:get("auto_last", 0)
    if now - last_try < 3600 then
        if wifi_event then self:retryCheck() end
        return
    end
    local cfg = self:config()
    if mode == "wifi" then
        if not wifi_event then return end
        -- a quick sync, but a full one once a week: quick syncs do not see books removed from
        -- the server, or moved between folders when no folder's count changed (v2.12)
        local cat = util.load_cached(cfg.catalog_path)
        local full_due = not (cat and cat.full_at) or now - cat.full_at >= 7 * 86400
        if not full_due then cfg.quick = true end
    else
        local st = util.load_cached(self.state_path)
        if st and st.last_sync and now - st.last_sync < 86400 then
            if wifi_event then self:retryCheck() end
            return
        end
    end
    if not self:powerAllowed() then return end
    self:set("auto_last", now)
    cfg.auto = true
    self:runSync(cfg)
end

--- Downloads left unfinished (the device slept, Wi-Fi dropped, KOReader closed) or failed, and
-- books marked "Read later", waiting for a connection.
function LibrarySync:retryWaiting()
    local st = util.load_cached(self.state_path) or {}
    local n = 0
    for _k in pairs(st.pending or {}) do n = n + 1 end
    for _k, f in pairs(st.failed or {}) do if (f.tries or 0) < 5 then n = n + 1 end end
    for _k in pairs(util.load_table(self:dataPath("queue")) or {}) do n = n + 1 end
    return n
end

--- On a new Wi-Fi connection: resume and retry those in the background (at most every 10 min).
function LibrarySync:retryCheck()
    if Job.pid or not self:get("retry_on_wifi", true) or self:get("server", "") == "" then return end
    local now = os.time()
    if now - self:get("retry_last", 0) < 600 then return end
    if self:retryWaiting() == 0 then return end
    if not self:powerAllowed() then return end
    self:set("retry_last", now)
    local cfg = self:config()
    cfg.use_plan, cfg.retry, cfg.auto = true, true, true
    self:runSync(cfg)
end

function LibrarySync:onNetworkConnected()
    -- give the connection a moment to settle
    UIManager:scheduleIn(5, function() self:autoCheck(true) end)
end
function LibrarySync:onResume()
    UIManager:scheduleIn(10, function() self:autoCheck(false) end)
end

--- Battery level and charging, or nil when the device cannot tell.
function LibrarySync:powerState()
    local ok, p = pcall(function()
        local powerd = require("device"):getPowerDevice()
        if not powerd then return nil end
        local cap = powerd.getCapacity and powerd:getCapacity()
        local charging = powerd.isCharging and powerd:isCharging()
        if cap == nil and charging == nil then return nil end
        return { capacity = tonumber(cap), charging = charging and true or false }
    end)
    return ok and p or nil
end

--- May an automatic sync (on Wi-Fi, daily, resume and retry) run now? Sync now always may.
-- "Ignore battery and charger rules" (power_override) turns the check off.
function LibrarySync:powerAllowed()
    local ok, why = more.power_ok({
        override = self:get("power_override", false),
        charger_only = self:get("charger_only", false),
        min_battery = self:get("min_battery", 20),
    }, self:powerState())
    Job.power_held = not ok and { why = why, at = os.time() } or nil
    return ok
end

function LibrarySync:powerText()
    local p = self:powerState()
    local now
    if not p then
        now = _("Battery: unknown on this device")
    else
        now = T(_("Battery now: %1 %"), p.capacity or "?") .. (p.charging and (" · " .. _("charging")) or "")
    end
    local ok, why = more.power_ok({
        override = self:get("power_override", false),
        charger_only = self:get("charger_only", false),
        min_battery = self:get("min_battery", 20),
    }, p)
    return now .. " · " .. (ok and _("automatic syncs allowed") or T(_("automatic syncs on hold: %1"), _(why)))
end

--- The Wi-Fi network's name, or nil when the device does not tell.
local function currentSsid()
    local ok, net = pcall(function() return NetworkMgr:getCurrentNetwork() end)
    if ok and type(net) == "table" and net.ssid and net.ssid ~= "" then return net.ssid end
    local okp, name = pcall(function()
        local h = io.popen("iwgetid -r 2>/dev/null")
        if not h then return nil end
        local out = h:read("*l")
        h:close()
        return out
    end)
    if okp and name and util.trim(name) ~= "" then return util.trim(name) end
end

--- Bandwidth-friendly mode for a sync about to run: covers and book info first, then the books
-- smallest first; "trusted": books over the size limit only on a trusted Wi-Fi network.
function LibrarySync:applyBandwidth(cfg)
    local mode = self:get("bandwidth", "off")
    cfg.small_first = mode ~= "off"
    cfg.meta_first = mode ~= "off"
    cfg.defer_over = nil
    if mode == "trusted" and not more.trusted(self:get("trusted_wifi", {}), currentSsid()) then
        cfg.defer_over = self:get("large_mb", 25) * 1048576
    end
end

--- Why to ask before downloading a browse-only file of `size` bytes now (v2.9): a big file on a
-- network that is not trusted, or a low battery. Empty when nothing to ask (or asking is off).
function LibrarySync:downloadWarnings(size)
    local ask = self:get("ondemand_ask", "untrusted")
    if ask == "off" then return {} end
    local list = self:get("trusted_wifi", {})
    local trusted_set = #list > 0
    return require("librarysync/ondemand").warnings({
        size = size, large = self:get("large_mb", 25) * 1048576,
        trusted_set = trusted_set, on_trusted = trusted_set and more.trusted(list, currentSsid()) or false,
        always_big = ask == "always",
        power = self:powerState(), min_battery = self:get("min_battery", 20),
    })
end

--- Add or remove the Wi-Fi network the device is on to the trusted ones.
function LibrarySync:toggleTrusted()
    local ssid = currentSsid()
    if not ssid then
        UIManager:show(InfoMessage:new{ text = _("Cannot read the Wi-Fi network's name on this device (or Wi-Fi is off). Connect first; if it still fails, use “covers first, big books last” instead.") })
        return
    end
    local list = self:get("trusted_wifi", {})
    for i, s in ipairs(list) do
        if s == ssid then
            table.remove(list, i)
            self:set("trusted_wifi", list)
            notify(T(_("“%1” is no longer trusted."), ssid))
            return
        end
    end
    list[#list + 1] = ssid
    self:set("trusted_wifi", list)
    notify(T(_("“%1” is now a trusted network."), ssid))
end

--- Reading goals: "2026: 12 of 30 books (2 ahead) · November: 1 of 3", or nil without goals.
function LibrarySync:goalLine()
    local g = more.goal_progress({ year = self:get("goal_year", 0), month = self:get("goal_month", 0) },
        util.load_table(self:dataPath("status")) or {})
    local parts = {}
    if g.year then
        local diff = math.floor(g.year.done - g.year.pace + 0.5)
        parts[#parts + 1] = T(_("%1: %2 of %3 books"), os.date("%Y"), g.year.done, g.year.goal)
            .. (g.year.done >= g.year.goal and " ✓" or diff > 0 and T(_(" (%1 ahead)"), diff)
                or diff < 0 and T(_(" (%1 behind)"), -diff) or _(" (on track)"))
    end
    if g.month then
        parts[#parts + 1] = T(_("%1: %2 of %3"), os.date("%B"), g.month.done, g.month.goal)
            .. (g.month.done >= g.month.goal and " ✓" or "")
    end
    if #parts == 0 then return nil end
    return table.concat(parts, " · ")
end

--- Ask for a whole number (0 = off) and save it under key.
function LibrarySync:askNumber(title, key, hint, after)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = tostring(self:get(key, 0)),
        input_hint = hint,
        input_type = "number",
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local n = tonumber(util.trim(dialog:getInputText() or "")) or 0
                self:set(key, math.max(0, math.floor(n)))
                UIManager:close(dialog)
                if after then after() end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- Reading stats: page turns are counted in memory (shared by the reader's and the file
-- browser's plugin instances) and written to settings/librarysync_stats.lua every 10 minutes,
-- when a book closes and before the device sleeps (fewer writes while reading: v2.11.1).
function LibrarySync:statsTick(page)
    if not self:get("keep_stats", true) or page == nil then return end
    Job.stats = Job.stats or { days = {} }
    self.stats_sess = self.stats_sess or {}
    more.stats_tick(Job.stats, self.stats_sess, page)
    local now = os.time()
    if now - (Job.stats_flushed or 0) >= 600 then self:flushStats() end
end

function LibrarySync:flushStats()
    Job.stats_flushed = os.time()
    local mem = Job.stats
    if not (mem and next(mem.days or {})) then return end
    Job.stats = { days = {} }
    local p = self:dataPath("stats")
    local saved = util.load_table(p) or { days = {} }
    more.stats_merge(saved, mem)
    more.stats_prune(saved)
    util.save_table(p, saved)
end

function LibrarySync:statsToday()
    self:flushStats()
    local s = more.stats_summary(util.load_table(self:dataPath("stats")) or {}, os.time(), 1, 1)
    return s.today
end

--- Pages and reading time per day and per week (kept on this device).
function LibrarySync:showStats()
    self:flushStats()
    local stats = util.load_table(self:dataPath("stats")) or { days = {} }
    local s = more.stats_summary(stats, os.time(), 7, 6)
    local lines = {}
    local function row(label, p, secs)
        return T(_("%1: %2 pages · %3"), label, p, more.duration(secs))
    end
    lines[#lines + 1] = row(_("Today"), s.today.pages, s.today.secs)
    lines[#lines + 1] = row(_("This week"), s.weeks[1].pages, s.weeks[1].secs)
    local goal = self:goalLine()
    if goal then lines[#lines + 1] = "🎯 " .. goal end
    lines[#lines + 1] = ""
    lines[#lines + 1] = _("Last 7 days")
    for _i, d in ipairs(s.days) do
        lines[#lines + 1] = "• " .. os.date("%a %d %b", d.t) .. "  " .. T(_("%1 pages · %2"), d.pages, more.duration(d.secs))
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = _("Weeks (Monday to Sunday)")
    for i, w in ipairs(s.weeks) do
        lines[#lines + 1] = "• " .. (i == 1 and _("this week") or T(_("from %1"), w.from)) .. "  "
            .. T(_("%1 pages · %2"), w.pages, more.duration(w.secs))
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = _("Counted while you read any book in KOReader: one page per page turn, and the time on each page (up to 5 minutes; longer counts as a break). Kept on this device: the Library has no place for reading stats yet.")
    local TextViewer = require("ui/widget/textviewer")
    local viewer
    viewer = TextViewer:new{
        title = _("Reading stats"),
        text = table.concat(lines, "\n"),
        buttons_table = {{
            { text = _("Clear stats"), callback = function()
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = _("Clear all reading stats kept by the Library plugin on this device?"),
                    ok_text = _("Clear"),
                    ok_callback = function()
                        Job.stats = { days = {} }
                        util.save_table(self:dataPath("stats"), { days = {} })
                        UIManager:close(viewer)
                    end,
                })
            end },
            { text = _("Close"), callback = function() UIManager:close(viewer) end },
        }},
    }
    UIManager:show(viewer)
end

--- What recent syncs (and single downloads) brought in, newest first: tap to open.
function LibrarySync:showRecent()
    local Menu = require("ui/widget/menu")
    local menu
    local function close()
        local m = menu
        menu = nil
        if m then UIManager:close(m) end
    end
    local items = {}
    for _i, e in ipairs(util.load_table(self:dataPath("recent")) or {}) do
        local here = util.file_size(e.path) ~= nil
        items[#items + 1] = {
            text = (here and "" or "✗ ") .. (e.name or e.path),
            mandatory = os.date("%d %b %H:%M", e.at or 0) .. (here and "" or (" · " .. _("not here any more"))),
            callback = function()
                if util.file_size(e.path) then
                    close()
                    if Job.browser then Job.browser:close() end
                    self:openFile(e.path)
                else
                    UIManager:show(InfoMessage:new{ text = T(_("“%1” is no longer on this device (moved or removed)."), e.name or e.path), timeout = 3 })
                end
            end,
        }
    end
    if #items == 0 then
        items[1] = { text = _("Nothing yet. Books that syncs bring in are listed here, newest first.") }
    end
    menu = Menu:new{
        name = "librarysync_list",  -- named: ZenOS shrinks unnamed full-screen lists (second pager)
        title = _("New on this device"),
        subtitle = _("What recent syncs brought in · tap to open"),
        item_table = items, is_popout = false, covers_fullscreen = true,
        is_borderless = true, title_bar_fm_style = true,
        width = require("device").screen:getWidth(), height = require("device").screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end return true end,
        close_callback = close,
    }
    UIManager:show(menu)
end

local function started(path)
    local ok, DocSettings = pcall(require, "docsettings")
    return ok and type(DocSettings) == "table" and DocSettings.hasSidecarFile and DocSettings:hasSidecarFile(path) or false
end

--- The same book on the device twice (two folders, or two formats): pick the one to keep.
function LibrarySync:showDuplicates()
    local cfg = self:config()
    local paths = more.walk(lfs, cfg.base)
    local groups = more.duplicates(paths, self:get("dup_ignored", {}))
    if #groups == 0 then
        UIManager:show(InfoMessage:new{ text = T(_("No duplicates in %1."), cfg.base), timeout = 4 })
        return
    end
    local Menu = require("ui/widget/menu")
    local menu
    local function close()
        local m = menu
        menu = nil
        if m then UIManager:close(m) end
    end
    local build
    local function rel(p) return p:sub(1, #cfg.base + 1) == cfg.base .. "/" and p:sub(#cfg.base + 2) or p end
    local function keep(g, k)
        local st = util.load_table(self.state_path) or {}
        local tracked = sync.key_for_path(st, k) ~= nil
        local moves, n = {}, 0
        for _i, p in ipairs(g.paths) do
            if p ~= k and (os.remove(p) or not util.file_size(p)) then
                n = n + 1
                -- the Library book now lives in the copy kept (when that one was not synced)
                moves[p] = (not tracked and sync.key_for_path(st, p)) and k or false
                if moves[p] then tracked = true end
            end
        end
        sync.update_state({ state_path = self.state_path }, function(s) more.note_moves(s, moves) end)
        notify(T(_("Kept %1, removed %2 other copies."), rel(k), n))
        pcall(function()
            local FileManager = require("apps/filemanager/filemanager")
            if FileManager.instance then FileManager.instance:onRefresh() end
        end)
        if Job.browser and Job.browser.menu then Job.browser:refresh() end
    end
    local function choose(g)
        local ButtonDialog = require("ui/widget/buttondialog")
        local dlg
        local suggested = more.suggest_keep(g.paths, started, self:get("format", "epub"))
        local buttons = {}
        for _i, p in ipairs(g.paths) do
            local size = util.file_size(p)
            buttons[#buttons + 1] = {{
                text = T(_("Keep %1"), rel(p)) .. (size and (" · " .. util.mb(size)) or "")
                    .. (started(p) and (" · " .. _("read here")) or "") .. (p == suggested and " ★" or ""),
                callback = function()
                    UIManager:close(dlg)
                    local ConfirmBox = require("ui/widget/confirmbox")
                    UIManager:show(ConfirmBox:new{
                        text = T(_("Keep %1 and delete the other %2 copies?\n\nReading data stays. Later syncs do not download them again."),
                            rel(p), #g.paths - 1),
                        ok_text = _("Delete the others"),
                        ok_callback = function()
                            keep(g, p)
                            if menu then menu:switchItemTable(nil, build(), 1) end
                        end,
                    })
                end,
            }}
        end
        buttons[#buttons + 1] = {{ text = _("Keep all (not the same book)"), callback = function()
            UIManager:close(dlg)
            local ign = self:get("dup_ignored", {})
            ign[g.id] = true
            self:set("dup_ignored", ign)
            if menu then menu:switchItemTable(nil, build(), 1) end
        end }}
        buttons[#buttons + 1] = {{ text = _("Cancel"), callback = function() UIManager:close(dlg) end }}
        dlg = ButtonDialog:new{ title = _("Which copy do you want to keep? (★ suggested)"), buttons = buttons }
        UIManager:show(dlg)
    end
    build = function()
        local items = {}
        for _i, g in ipairs(more.duplicates(more.walk(lfs, cfg.base), self:get("dup_ignored", {}))) do
            local exts, dirs = {}, {}
            for _j, p in ipairs(g.paths) do
                exts[(p:match("%.([^.]+)$") or ""):lower()] = true
                dirs[p:match("^(.*)/[^/]*$") or ""] = true
            end
            local ne, nd = 0, 0
            for _k in pairs(exts) do ne = ne + 1 end
            for _k in pairs(dirs) do nd = nd + 1 end
            local name = (g.paths[1]:match("([^/]+)$") or g.id):gsub("%.[^.]+$", "")
            items[#items + 1] = {
                text = name,
                mandatory = T(_("%1 copies"), #g.paths) .. (ne > 1 and (" · " .. _("formats")) or "")
                    .. (nd > 1 and (" · " .. _("folders")) or ""),
                callback = function() choose(g) end,
            }
        end
        if #items == 0 then items[1] = { text = _("No duplicates left.") } end
        return items
    end
    menu = Menu:new{
        name = "librarysync_list",  -- named: ZenOS shrinks unnamed full-screen lists (second pager)
        title = _("Duplicates on this device"),
        subtitle = _("The same book in two folders or formats · tap to keep one"),
        item_table = build(), is_popout = false, covers_fullscreen = true,
        is_borderless = true, title_bar_fm_style = true,
        width = require("device").screen:getWidth(), height = require("device").screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end return true end,
        close_callback = close,
    }
    UIManager:show(menu)
end

--- What the Library takes on the device (from the sizes the sync recorded) and what is free.
function LibrarySync:storageText()
    local st = util.load_cached(self.state_path)
    local used = 0
    for _k, rec in pairs(st and st.files or {}) do
        for _p, size in pairs(rec) do used = used + (tonumber(size) or 0) end
    end
    local free = util.free_space(self:get("base", defaultBase())) or util.free_space(DataStorage:getDataDir())
    local function mb(n) return n >= 1073741824 and string.format("%.1f GB", n / 1073741824) or string.format("%.0f MB", n / 1048576) end
    local budget = self:get("budget_gb", 0)
    if budget > 0 then
        return T(_("Storage: Library %1 of %2 GB · %3 free"), mb(used), budget, free and mb(free) or "?")
    end
    return T(_("Storage: Library %1 · %2 free"), mb(used), free and mb(free) or "?")
end

--- Mark the open book as finished: KOReader's own status, and 100% for the next sync.
function LibrarySync:markFinished()
    if not (self.ui and self.ui.document) then return end
    local ds = self.ui.doc_settings
    if ds then
        local summary = ds:readSetting("summary") or {}
        summary.status = "complete"
        summary.modified = os.date("%Y-%m-%d", os.time())
        ds:saveSetting("summary", summary)
        if ds.flush then ds:flush() end
    end
    self:notePosition(true, 1)
    if self.book_key then extras.set_local(self:config(), self.book_key, { status = "read", finished_at = os.time() }) end
    UIManager:show(InfoMessage:new{
        text = self.book_key and _("Marked as finished. The next sync tells the Library and Hardcover.")
            or _("Marked as finished (this book did not come from the Library, so nothing is sent)."),
        timeout = 3 })
    if self.book_key then
        local key = self.book_key
        UIManager:scheduleIn(3, function() self:offerNext(key) end)
    end
end

--- The Library key of the open book (nil when the plugin did not download it).
function LibrarySync:openKey()
    if not (self.ui and self.ui.document and self.ui.document.file) then return nil end
    if self.book_key == nil then
        self.book_key = sync.key_for_path(util.load_cached(self.state_path), self.ui.document.file) or false
    end
    return self.book_key or nil
end

--- Did not finish: KOReader's "On hold" status here, Did not finish on the Library.
function LibrarySync:markDnf()
    local ds = self.ui and self.ui.doc_settings
    if not ds then return end
    local summary = ds:readSetting("summary") or {}
    summary.status = "abandoned"
    summary.modified = os.date("%Y-%m-%d", os.time())
    ds:saveSetting("summary", summary)
    if ds.flush then ds:flush() end
    local key = self:openKey()
    if key then extras.set_local(self:config(), key, { status = "dnf" }) end
    UIManager:show(InfoMessage:new{
        text = key and _("Marked as did not finish (On hold in KOReader). The next sync tells the Library.")
            or _("Marked as on hold (this book did not come from the Library, so nothing is sent)."),
        timeout = 3 })
end

--- Rate the open book (1 to 5 stars): KOReader's own rating, sent to the Library at the next sync.
function LibrarySync:rateBook()
    local ds = self.ui and self.ui.doc_settings
    if not ds then return end
    local summary = ds:readSetting("summary") or {}
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    local function set(n)
        UIManager:close(dlg)
        summary = ds:readSetting("summary") or {}
        summary.rating = n
        ds:saveSetting("summary", summary)
        if ds.flush then ds:flush() end
        local key = self:openKey()
        if key and n then extras.set_local(self:config(), key, { rating = n }) end
        notify(n and T(_("Rated %1 ★. The next sync sends it to the Library."), n) or _("Rating cleared."))
    end
    local row = {}
    for i = 1, 5 do row[#row + 1] = { text = string.rep("★", i), callback = function() set(i) end } end
    dlg = ButtonDialog:new{
        title = summary.rating and T(_("Your rating: %1 ★"), summary.rating) or _("Rate this book"),
        buttons = { { row[1], row[2], row[3] }, { row[4], row[5] },
                    {{ text = _("Clear"), callback = function() set(nil) end },
                     { text = _("Cancel"), callback = function() UIManager:close(dlg) end }} },
    }
    UIManager:show(dlg)
end

--- After a book is finished: the next one of its series. On the device: offer to open it.
-- In the Library but not here: download now or put on Read later ("add to Read later": no
-- question). Not in the Library: ask the Library to look for it at the next sync.
function LibrarySync:offerNext(key)
    local mode = self:get("next_series", "ask")
    if mode == "off" or not key then return end
    LibrarySync.next_offered = LibrarySync.next_offered or {}
    if LibrarySync.next_offered[key] then return end
    LibrarySync.next_offered[key] = true
    local cfg = self:config()
    local cat = util.load_table(cfg.catalog_path)
    local book = extras.book_of(cat, key)
    if not (book and book.series and book.series ~= "") then return end
    local nb = extras.next_in_catalog(cat, book)
    local ConfirmBox = require("ui/widget/confirmbox")
    if not nb then
        local function want()
            sync.update_state(cfg, function(st)
                st.next_wanted = st.next_wanted or {}
                st.next_wanted[key] = { at = os.time() }
            end)
        end
        if mode == "auto" then
            want()
            notify(T(_("Library: the next book in %1 is not in the Library yet; the next sync asks for it."), book.series))
        else
            UIManager:show(ConfirmBox:new{
                text = T(_("The next book in %1 is not in your Library yet.\n\nAsk the Library to find it at the next sync?"), book.series),
                ok_text = _("Ask"), ok_callback = want,
            })
        end
        return
    end
    local dir = (nb.folders or {})[1]
    local file = sync.pick_format(nb.files or {}, sync.format_pref(cfg, dir))[1]
    if not file then return end
    local title = nb.title .. (nb.number and (" (#" .. nb.number:gsub("%.0+$", "") .. ")") or "")
    local path = sync.find_local(cfg, file, util.load_cached(self.state_path))
    if path then
        if mode == "auto" then
            notify(T(_("Next in %1 is on this device: %2"), book.series, title))
            return
        end
        UIManager:show(ConfirmBox:new{
            text = T(_("Next in %1: %2.\n\nOpen it now?"), book.series, title),
            ok_text = _("Open"), ok_callback = function() self:openFile(path) end,
        })
        return
    end
    if mode == "auto" then
        sync.queue_add(cfg, dir, file, nb.title)
        notify(T(_("Next in %1 added to Read later: %2"), book.series, title))
        return
    end
    local ButtonDialog = require("ui/widget/buttondialog")
    local dlg
    dlg = ButtonDialog:new{
        title = T(_("Next in %1: %2"), book.series, title),
        buttons = {
            {{ text = _("Download now"), callback = function()
                UIManager:close(dlg)
                require("librarysync/browser"):new(self):downloadNow({ file = file, book = nb }, dir)
            end }},
            {{ text = _("Read later (download at the next sync)"), callback = function()
                UIManager:close(dlg)
                sync.queue_add(cfg, dir, file, nb.title)
                notify(T(_("“%1” will download at the next sync."), nb.title))
            end }},
            {{ text = _("Not now"), callback = function() UIManager:close(dlg) end }},
        },
    }
    UIManager:show(dlg)
end

--- Statuses and ratings set elsewhere (another device, the web app, Hardcover), fetched by
-- the last sync: written to KOReader's book data (Finished, Reading, On hold for Did not
-- finish; the rating as whole stars). Returns the number of books changed.
--- Tell the cover browser about new book info. Title, authors and series are written straight
-- into its entry; only a book whose cover changed is dropped, so that it is read again. Dropping
-- every changed book (as before v2.9.1) made the file browser open each of them again, which
-- made folders slow to open and the device hang after a sync.
function LibrarySync:updateCoverBrowser(paths)
    local BIM = package.loaded["bookinfomanager"]
    if type(BIM) ~= "table" then return 0 end
    local covers = paths.covers or {}
    local okd, DocSettings = pcall(require, "docsettings")
    -- one transaction for the lot: each single write would wait for the flash storage
    local db = BIM.openDbConnection and pcall(BIM.openDbConnection, BIM) and BIM.db_conn
    local stmt
    if db then
        local ok = pcall(db.exec, db, "BEGIN;")
        if ok and BIM.setBookInfoProperties then
            local okp, st = pcall(db.prepare, db, "UPDATE bookinfo SET title=?, authors=?, series=?, series_index=?, "
                .. "description=? WHERE directory=? AND filename=?;")
            stmt = okp and st or nil
        elseif not ok then
            db = nil
        end
    end
    local n = 0
    for _i, p in ipairs(paths) do
        if covers[p] or not BIM.setBookInfoProperties then
            if BIM.deleteBookInfo then pcall(BIM.deleteBookInfo, BIM, p) n = n + 1 end
        else
            local file = okd and DocSettings.findCustomMetadataFile and DocSettings:findCustomMetadataFile(p)
            local custom = file and DocSettings.openSettingsFile(file)
            local props = custom and custom:readSetting("custom_props")
            if type(props) == "table" then
                local dir, name = p:match("^(.*/)([^/]+)$")
                if stmt and dir then
                    pcall(function()
                        stmt:bind(props.title, props.authors, props.series, props.series_index, props.description, dir, name)
                        stmt:step()
                        stmt:clearbind():reset()
                    end)
                else
                    pcall(BIM.setBookInfoProperties, BIM, p, {
                        title = props.title or false, authors = props.authors or false,
                        series = props.series or false, series_index = props.series_index or false,
                        description = props.description or false,
                    })
                end
            end
        end
    end
    if stmt and stmt.close then pcall(stmt.close, stmt) end
    if db then pcall(db.exec, db, "COMMIT;") end
    return n
end

function LibrarySync:applyRemoteStatus()
    local rp = self:dataPath("remote_status")
    local remote = util.load_table(rp)
    if not (remote and next(remote)) then return 0 end
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or type(DocSettings) ~= "table" then return 0 end
    local cfg = self:config()
    local st = util.load_table(self.state_path) or {}
    local open = self.ui and self.ui.document and self.ui.document.file
    local n, finished = 0, {}
    for key, r in pairs(remote) do
        if type(r) ~= "table" then r = { status = r } end  -- saved by v2.3
        local status = r.status
        local want = status and extras.TO_KOREADER[status]
        local stars = r.rating and math.max(1, math.min(5, math.floor(r.rating + 0.5))) or nil
        for path in pairs((st.files or {})[key] or {}) do
            if (want or stars) and util.file_size(path) then
                local ds = (open == path and self.ui.doc_settings) or DocSettings:open(path)
                local summary = ds:readSetting("summary") or {}
                local changed = false
                if want and summary.status ~= want and (status ~= "reading" or DocSettings:hasSidecarFile(path)) then
                    summary.status = want
                    changed = true
                end
                if stars and tonumber(summary.rating) ~= stars then
                    summary.rating = stars
                    changed = true
                end
                if changed then
                    summary.modified = os.date("%Y-%m-%d", os.time())
                    ds:saveSetting("summary", summary)
                    if open ~= path and ds.flush then ds:flush() end
                    n = n + 1
                end
            end
        end
        local fields = {}
        if status then fields.status, fields.sent_status = status, status end
        if stars then fields.rating, fields.sent_rating = stars, stars end
        if next(fields) then extras.set_local(cfg, key, fields) end
        if status == "read" then finished[key] = true end
    end
    sync.update_state({ state_path = self.state_path }, function(s)
        s.finished = s.finished or {}
        for k in pairs(finished) do s.finished[k] = true end
    end)
    util.save_table(rp, {})
    return n
end

--- Finished books removed by the storage budget or "Remove finished books after": tap one
-- to get it back (now or at the next sync), or take it off the list.
function LibrarySync:showRemoved()
    local cfg = self:config()
    local Menu = require("ui/widget/menu")
    local menu
    local function close()
        local m = menu
        menu = nil
        if m then UIManager:close(m) end
    end
    local build
    local function choose(e)
        local ButtonDialog = require("ui/widget/buttondialog")
        local dlg
        dlg = ButtonDialog:new{
            title = e.title,
            buttons = {
                {{ text = _("Download again now"), enabled = e.file ~= nil, callback = function()
                    UIManager:close(dlg)
                    extras.restore(cfg, e)
                    close()
                    local dir = e.paths and e.paths[1] and e.paths[1]:sub(#cfg.base + 2):match("^(.*)/[^/]*$")
                    require("librarysync/browser"):new(self):downloadNow({ file = e.file, dest = e.paths and e.paths[1] }, dir)
                end }},
                {{ text = _("Get it back at the next sync"), enabled = e.file ~= nil, callback = function()
                    UIManager:close(dlg)
                    extras.restore(cfg, e)
                    notify(T(_("“%1” will download at the next sync."), e.title))
                    if menu then menu:switchItemTable(nil, build(), 1) end
                end }},
                {{ text = _("Take off this list (stays removed)"), callback = function()
                    UIManager:close(dlg)
                    extras.forget_removed(cfg, e)
                    if menu then menu:switchItemTable(nil, build(), 1) end
                end }},
                {{ text = _("Cancel"), callback = function() UIManager:close(dlg) end }},
            },
        }
        UIManager:show(dlg)
    end
    build = function()
        local items = {}
        for _i, e in ipairs(util.load_table(cfg.removed_path) or {}) do
            items[#items + 1] = {
                text = e.title or "?",
                mandatory = (e.why == "budget" and _("storage budget") or e.why == "manual" and _("removed by you")
                    or e.why == "browse" and _("browse only, finished") or e.why == "cache" and _("browse-only cache")
                    or e.why == "library" and _("removed on the Library") or _("finished")) .. " · "
                    .. os.date("%Y-%m-%d", e.at or 0) .. (e.size and (" · " .. util.mb(e.size)) or ""),
                callback = function() choose(e) end,
            }
        end
        if #items == 0 then
            items[1] = { text = _("Nothing removed. Books removed by the storage budget, after N days or by you are listed here to bring back.") }
        end
        return items
    end
    menu = Menu:new{
        name = "librarysync_list",  -- named: ZenOS shrinks unnamed full-screen lists (second pager)
        title = _("Removed books"),
        subtitle = _("Tap a book to get it back. Reading data and notes were kept."),
        item_table = build(), is_popout = false, covers_fullscreen = true,
        is_borderless = true, title_bar_fm_style = true,
        width = require("device").screen:getWidth(), height = require("device").screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end return true end,
        close_callback = close,
    }
    UIManager:show(menu)
end

--- Format per Library folder: tap to step through as the default, EPUB, KEPUB, AZW3, MOBI,
-- PDF and all formats.
function LibrarySync:chooseFormats()
    local cat = util.load_table(self:config().catalog_path)
    if not (cat and cat.folders and #cat.folders > 0) then
        UIManager:show(InfoMessage:new{ text = _("Run a sync first: the list of folders comes from the server.") })
        return
    end
    local Menu = require("ui/widget/menu")
    local menu
    local steps = { "default", "epub", "kepub", "azw3", "mobi", "pdf", "all" }
    local function build()
        local items = {}
        local per = self:get("folder_formats", {})
        for i, f in ipairs(cat.folders) do
            items[#items + 1] = {
                text = f.name, mandatory = FORMAT_LABEL[per[f.name] or "default"] or tostring(per[f.name]),
                callback = function()
                    local cur = self:get("folder_formats", {})
                    local nxt = cycle(steps, cur[f.name] or "default")
                    cur[f.name] = nxt ~= "default" and nxt or nil
                    self:set("folder_formats", cur)
                    menu:switchItemTable(nil, build(), i)
                end,
            }
        end
        return items
    end
    menu = Menu:new{
        name = "librarysync_list",  -- named: ZenOS shrinks unnamed full-screen lists (second pager)
        title = _("Format per folder"),
        subtitle = T(_("Default: %1. Books in other formats too are taken in the first one they have."),
            FORMAT_LABEL[self:get("format", "epub")]),
        item_table = build(), is_popout = false, covers_fullscreen = true,
        is_borderless = true, title_bar_fm_style = true,
        width = require("device").screen:getWidth(), height = require("device").screen:getHeight(),
        onMenuSelect = function(_m, item) item.callback() return true end,
        close_callback = function()
            local m = menu
            menu = nil
            if m then UIManager:close(m) end
        end,
    }
    UIManager:show(menu)
end

--- Step a removal setting (storage budget, remove after N days), asking before it is turned on.
function LibrarySync:stepRemoval(key, list, text, tm)
    local cur = self:get(key, 0)
    local nxt = cycle(list, cur)
    local function apply()
        self:set(key, nxt)
        if tm and tm.updateItems then tm:updateItems() end
    end
    if cur == 0 and nxt ~= 0 then
        local ConfirmBox = require("ui/widget/confirmbox")
        UIManager:show(ConfirmBox:new{ text = T(text, nxt), ok_text = _("Turn on"), ok_callback = apply })
    else
        apply()
    end
end

function LibrarySync:get(k, d)
    local v = self.settings:readSetting(k)
    if v == nil then return d end
    return v
end

function LibrarySync:set(k, v)
    self.settings:saveSetting(k, v)
    self.settings:flush()
end

function LibrarySync:config()
    local cfg = self:baseConfig()
    -- v2.13: folder rules and formats set for this device on the Library's Devices page
    -- (saved by the last sync) go over the ones set here
    if cfg.library_settings ~= false then
        local okm, set = pcall(require("librarysync/libapi").merge_settings, cfg, util.load_cached(cfg.server_settings_path))
        cfg.library_set = okm and set or {}
    end
    return cfg
end

--- A short name for this device on the Library's Devices page.
local function deviceName()
    local ok, Device = pcall(require, "device")
    local model = ok and type(Device) == "table" and (Device.model or (Device.getDeviceModel and Device:getDeviceModel())) or nil
    return "KOReader" .. (type(model) == "string" and model ~= "" and (" (" .. model .. ")") or "")
end

function LibrarySync:baseConfig()
    return {
        server = util.normalize_server(self:get("server", "")),
        auth = self:get("auth", "basic"),
        username = self:get("username", ""),
        password = self:get("password", ""),
        token = self:get("token", ""),
        base = self:get("base", defaultBase()),
        series_in_names = self:get("series_in_names", true),
        state_path = self.state_path,
        catalog_path = DataStorage:getSettingsDir() .. "/librarysync_catalog.lua",
        summaries_path = DataStorage:getSettingsDir() .. "/librarysync_summaries.lua",
        positions_path = self:get("send_progress", true)
            and DataStorage:getSettingsDir() .. "/librarysync_positions.lua" or nil,
        skip_folders = self:get("skip_folders", {}),
        min_free = self:get("min_free_mb", 100) * 1048576,
        status_path = self:dataPath("status"),
        send_status = self:get("send_status", true),
        notes_path = self:get("send_notes", true) and self:dataPath("notes") or nil,
        remote_status_path = self:get("pull_status", true) and self:dataPath("remote_status") or nil,
        removed_path = self:dataPath("removed"),
        budget = self:get("budget_gb", 0) * 1073741824,
        remove_after_days = self:get("remove_after_days", 0),
        format = self:get("format", "epub"),
        folder_formats = self:get("folder_formats", {}),
        refresh_meta = self:get("refresh_meta", true),
        open_path = (function()
            local ok, ReaderUI = pcall(require, "apps/reader/readerui")
            local inst = ok and type(ReaderUI) == "table" and ReaderUI.instance
            return inst and inst.document and inst.document.file or (self.ui and self.ui.document and self.ui.document.file) or nil
        end)(),
        free_space = util.free_space,
        remote_path = self:get("pull_progress", true) and self:dataPath("remote") or nil,
        log_path = self:dataPath("log"),
        recent_path = self:dataPath("recent"),
        queue_path = self:dataPath("queue"),
        plan_path = self:dataPath("plan"),
        conflicts_path = self:dataPath("conflicts"),
        pins_path = self:dataPath("pins"),
        pages_path = self:dataPath("pages"),
        wishlist_path = self:dataPath("wishlist"),
        update_path = self:get("check_updates", true) and self:dataPath("update") or nil,
        version = VERSION,
        folder_rules = self:get("folder_rules", {}),
        ondemand_path = self:dataPath("ondemand"),
        ondemand_formats = self:get("ondemand_formats", { pdf = true }),
        ondemand_telegram = self:get("ondemand_telegram", true),
        cloud_dir = self:cloudDir(),
        -- the sync fetches covers for the ☁ placeholders of mirrored collections (v2.12)
        collections_mode = self:collectionsMode(),
        tidy_titles = self:get("tidy_titles", true),
        ondemand_cache_path = self:dataPath("ondemand_cache"),
        ondemand_keep = self:get("ondemand_keep", 0),
        ondemand_remove_days = self:get("ondemand_remove_days", 0),
        preview_min = self:get("preview_min", 10),
        -- v2.13: this device on the Library, its settings there, reading stats sent there
        device_path = self:dataPath("device"),
        device_name = self:get("device_name", nil) or deviceName(),
        server_settings_path = self:dataPath("server_settings"),
        library_settings = self:get("library_settings", true),
        stats_path = self:get("keep_stats", true) and self:get("send_stats", true) and self:dataPath("stats") or nil,
        started = function(path)
            -- opened in KOReader on this device (has reading data): never removed by a folder rule
            local ok, DocSettings = pcall(require, "docsettings")
            return ok and DocSettings.hasSidecarFile and DocSettings:hasSidecarFile(path) or false
        end,
    }
end

--- settings/librarysync_<name>.lua
function LibrarySync:dataPath(name)
    return DataStorage:getSettingsDir() .. "/librarysync_" .. name .. ".lua"
end

function LibrarySync:ask(title, key, hint, is_password, after)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = self:get(key, ""),
        input_hint = hint,
        text_type = is_password and "password" or nil,
        buttons = {{
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                self:set(key, util.trim(dialog:getInputText()))
                UIManager:close(dialog)
                if after then after() end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function LibrarySync:lastSyncText()
    local st = util.load_cached(self.state_path)
    if st and st.last_sync then return os.date("%Y-%m-%d %H:%M", st.last_sync) end
    return _("never")
end

function LibrarySync:addToMainMenu(menu_items)
    if self.ui and self.ui.document then
        menu_items.librarysync_finished = {
            text = _("Library: mark this book as finished"),
            sorting_hint = "tools",
            callback = function() self:markFinished() end,
        }
        menu_items.librarysync_book = {
            text = _("Library: this book"),
            sorting_hint = "tools",
            sub_item_table = {
                { text = _("Rate this book"), callback = function() self:rateBook() end },
                { text = _("Did not finish"), callback = function() self:markDnf() end },
                { text_func = function()
                      local ok, t = pcall(self.openBookTimeLeft, self)
                      return ok and t or _("Time left: unknown")
                  end,
                  keep_menu_open = true,
                  help_text = _("From this book's pages and your own reading speed (the reading stats of the last 30 days)."),
                  callback = function(tm) if tm and tm.updateItems then tm:updateItems() end end },
                { text = _("Keep this book offline"),
                  help_text = _("Cleanup, the storage budget and Remove finished books never remove a book kept offline."),
                  enabled_func = function() return self:openKey() ~= nil end,
                  checked_func = function() return self:isPinned(self:openKey()) end,
                  callback = function()
                      local key = self:openKey()
                      if key then self:setPinned(key, not self:isPinned(key)) end
                  end },
                { text = _("Next in series"), callback = function()
                    local key = self:openKey()
                    if LibrarySync.next_offered then LibrarySync.next_offered[key or ""] = nil end
                    if key then self:offerNext(key)
                    else UIManager:show(InfoMessage:new{ text = _("This book did not come from the Library."), timeout = 3 }) end
                end },
            },
        }
    end
    menu_items.librarysync = {
        text = _("Library"),
        sorting_hint = "tools",
        callback = function() self:browse() end,
    }
    menu_items.librarysync_settings = {
        text = _("Library sync settings"),
        sorting_hint = "tools",
        sub_item_table = {
            { text_func = function() return "⬆ " .. (self:updateLine() or "") end,
              enabled_func = function() return self:updateInfo() ~= nil end,
              callback = function() self:showUpdate() end },
            { text = _("Sync now"),
              help_text = _("Runs right away, whatever the battery and charger rules say (they only hold automatic syncs)."),
              callback = function() self:syncNow() end },
            { text = _("Quick sync (only new books)"),
              help_text = _("Only asks for the books added since the last sync, and reads again any collection, list or folder that is new or changed on the server. Run a full sync now and then to catch books removed from the server."),
              callback = function()
                  local cfg = self:checkReady()
                  if cfg then cfg.quick = true self:runSync(cfg) end
              end },
            { text_func = function() return T(_("Sync automatically: %1"), AUTO_LABELS[self:get("auto_sync", "off")] or _("off")) end,
              keep_menu_open = true,
              help_text = _("When Wi-Fi connects: a quick sync each time (at most once an hour), and a full sync once a week. Once a day: a full sync when Wi-Fi is on and the last one is a day old. Wi-Fi is never turned on for it."),
              callback = function(tm)
                  self:set("auto_sync", AUTO_NEXT[self:get("auto_sync", "off")] or "off")
                  if tm and tm.updateItems then tm:updateItems() end
              end },
            { text_func = function() return T(_("Last sync: %1 · show the sync log"), self:lastSyncText()) end,
              callback = function() self:showLog() end },
            { text_func = function()
                  if not Job.pid then
                      if Job.power_held then return T(_("Sync status: automatic syncs on hold (%1)"), _(Job.power_held.why)) end
                      return _("Sync status: not running")
                  end
                  return T(_("Sync status: %1"), self:jobProgress() or _("starting…"))
              end,
              keep_menu_open = true,
              help_text = _("Opens a window with the running sync: books done and still to go, size downloaded, the book being downloaded, speed and time left. It updates every few seconds."),
              callback = function(tm)
                  if Job.pid then self:showStatus() end
                  if tm and tm.updateItems then tm:updateItems() end
              end },
            { text = _("Ask before downloading (books, size, time)"), keep_menu_open = true,
              help_text = _("A sync you start first shows how many books it will download, their size and about how long it takes (from the speed measured in earlier syncs), with Start and Cancel. Automatic syncs never ask."),
              checked_func = function() return self:get("confirm_start", true) end,
              callback = function() self:set("confirm_start", not self:get("confirm_start", true)) end },
            { text = _("Show progress when a sync starts"), keep_menu_open = true,
              help_text = _("Opens the sync status window when you start a sync (automatic syncs never open it). Hide closes the window; the sync carries on."),
              checked_func = function() return self:get("show_progress", true) end,
              callback = function() self:set("show_progress", not self:get("show_progress", true)) end },
            { text = _("Stop the running sync"), keep_menu_open = true,
              enabled_func = function() return Job.pid ~= nil end,
              callback = function(tm)
                  self:stopJob()
                  if tm and tm.updateItems then tm:updateItems() end
              end },
            { text_func = function() return T(_("Server address: %1"), self:get("server", "") ~= "" and self:get("server") or _("not set")) end,
              keep_menu_open = true,
              callback = function(tm)
                  self:ask(_("Library server address"), "server", "https://library.example.com", false,
                      function() tm:updateItems() end)
              end },
            { text_func = function()
                  return T(_("Sign in with: %1"), self:get("auth", "basic") == "bearer" and _("API token") or _("user name and password"))
              end,
              keep_menu_open = true,
              callback = function(tm)
                  self:set("auth", self:get("auth", "basic") == "bearer" and "basic" or "bearer")
                  tm:updateItems()
              end },
            { text = _("User name"), keep_menu_open = true,
              enabled_func = function() return self:get("auth", "basic") == "basic" end,
              callback = function() self:ask(_("User name"), "username", "", false) end },
            { text = _("Password"), keep_menu_open = true,
              enabled_func = function() return self:get("auth", "basic") == "basic" end,
              callback = function() self:ask(_("Password"), "password", "", true) end },
            { text = _("API token"), keep_menu_open = true,
              enabled_func = function() return self:get("auth", "basic") == "bearer" end,
              callback = function() self:ask(_("API token"), "token", "", true) end },
            { text_func = function() return T(_("Download folder: %1"), self:get("base", defaultBase())) end,
              keep_menu_open = true,
              callback = function(tm)
                  local PathChooser = require("ui/widget/pathchooser")
                  UIManager:show(PathChooser:new{
                      select_directory = true, select_file = false, show_files = false,
                      path = self:get("base", defaultBase()),
                      onConfirm = function(path)
                          self:set("base", path)
                          tm:updateItems()
                      end,
                  })
              end },
            { text = _("Open the Library when KOReader starts"), keep_menu_open = true,
              checked_func = function() return self:get("open_on_start", false) end,
              callback = function() self:set("open_on_start", not self:get("open_on_start", false)) end },
            { text = _("Put series in file names"), keep_menu_open = true,
              checked_func = function() return self:get("series_in_names", true) end,
              callback = function() self:set("series_in_names", not self:get("series_in_names", true)) end },
            { text = _("Sync in the background"), keep_menu_open = true,
              help_text = _("Keep reading while the sync runs. Turn off to show the progress on screen instead."),
              checked_func = function() return self:get("background", true) end,
              callback = function() self:set("background", not self:get("background", true)) end },
            { text = _("Folders to sync (everything, unread only, newest N, browse only)"), callback = function() self:chooseFolders() end },
            { text = _("Browse only: download when opened"), sub_item_table = self:browseOnlyMenu() },
            { text_func = function()
                  local v = self:get("preview_min", 10)
                  return T(_("Preview before syncing: %1"), v == 0 and _("off") or v == 1 and _("always")
                      or T(_("%1 or more books"), v))
              end,
              keep_menu_open = true,
              help_text = _("Before a big sync, list what will download and what will be removed, with the total size, and let you untick books. Books are only ever removed from a preview."),
              callback = function(tm)
                  local cur, nxt = self:get("preview_min", 10), PREVIEW[1]
                  for i, v in ipairs(PREVIEW) do if v == cur then nxt = PREVIEW[i % #PREVIEW + 1] end end
                  self:set("preview_min", nxt)
                  if tm and tm.updateItems then tm:updateItems() end
              end },
            { text = _("Forget unticked books"), keep_menu_open = true,
              help_text = _("Books you unticked in a sync preview are left out of later syncs. This brings them back."),
              callback = function()
                  sync.update_state({ state_path = self.state_path }, function(st) st.declined, st.kept = {}, {} end)
                  UIManager:show(InfoMessage:new{ text = _("The next sync offers every book again."), timeout = 3 })
              end },
            { text = _("Resume and retry downloads when Wi-Fi connects"), keep_menu_open = true,
              help_text = _("Downloads cut off (Wi-Fi lost, device asleep) and failed ones are picked up in the background the next time Wi-Fi connects, with books marked Read later."),
              checked_func = function() return self:get("retry_on_wifi", true) end,
              callback = function() self:set("retry_on_wifi", not self:get("retry_on_wifi", true)) end },
            { text_func = function() return self:storageText() end, keep_menu_open = true,
              callback = function(tm) if tm and tm.updateItems then tm:updateItems() end end },
            { text_func = function() return T(_("Keep free at least: %1 MB"), self:get("min_free_mb", 100)) end,
              keep_menu_open = true,
              help_text = _("A sync pauses before a download would leave less free space than this."),
              callback = function(tm)
                  local cur, nxt = self:get("min_free_mb", 100), MIN_FREE[1]
                  for i, v in ipairs(MIN_FREE) do if v == cur then nxt = MIN_FREE[i % #MIN_FREE + 1] end end
                  self:set("min_free_mb", nxt)
                  if tm and tm.updateItems then tm:updateItems() end
              end },
            { text = _("Remove books deleted on the server"), callback = function() self:cleanupBooks() end },
            { text_func = function() return T(_("Wishlist: %1"), require("librarysync/wishlist").count(self:wishCfg(), true)) end,
              help_text = _("Books the Library does not have yet. The next sync sends them to the Library's Auto download list “From KOReader”; once the Library has one, a sync brings it here."),
              callback = function() self:showWishlist() end },
            { text_func = function() return T(_("Kept offline: %1 books"), self:pinnedCount()) end,
              help_text = _("Books kept offline are never removed by cleanup, the storage budget or Remove finished books."),
              callback = function() self:showPinned() end },
            { text = _("Find duplicates on this device"),
              help_text = _("The same book in two folders or in two formats: pick the copy to keep, the others are deleted (reading data stays) and not downloaded again."),
              callback = function() self:showDuplicates() end },
            { text = _("New on this device"), callback = function() self:showRecent() end },
            { text = _("Send reading progress to the Library"), keep_menu_open = true,
              help_text = _("While you read, your place is saved on the device. The next sync sends it to the Library server, which passes it on to Hardcover."),
              checked_func = function() return self:get("send_progress", true) end,
              callback = function() self:set("send_progress", not self:get("send_progress", true)) end },
            { text = _("Get reading progress from the Library"), keep_menu_open = true,
              help_text = _("At each sync, fetch the place reached on other devices (the web reader, a phone) for the books on this one. When you open such a book, it offers to go there."),
              checked_func = function() return self:get("pull_progress", true) end,
              callback = function() self:set("pull_progress", not self:get("pull_progress", true)) end },
            { text_func = function() return T(_("Progress conflicts: %1"), self:conflictCount()) end,
              help_text = _("Books read on this device and on another one since the last sync, at different places. Nothing is sent for them until you pick a place."),
              callback = function() self:showConflicts() end },
            { text_func = function() return T(_("Go to a place read elsewhere: %1"), JUMP_LABELS[self:get("jump_mode", "ask")] or _("ask")) end,
              keep_menu_open = true,
              enabled_func = function() return self:get("pull_progress", true) end,
              callback = function(tm)
                  self:set("jump_mode", JUMP_NEXT[self:get("jump_mode", "ask")] or "ask")
                  if tm and tm.updateItems then tm:updateItems() end
              end },
            { text_func = function() return T(_("KOReader collections from the Library: %1"), COLL_LABELS[self:get("collections", "off")] or _("off")) end,
              keep_menu_open = true,
              help_text = _("Each Library shelf (lists, collections, your folders) becomes a KOReader collection with the books you have on the device, updated after each sync. Browse-only books (☁, such as Telegram files) that are not downloaded show as ☁ placeholders: tap one to download and open it. Books you add to them yourself are kept."),
              callback = function(tm)
                  self:set("collections", COLL_NEXT[self:get("collections", "off")] or "off")
                  if tm and tm.updateItems then tm:updateItems() end
                  self:updateCollections()
              end },
            { text = _("Update KOReader collections now"),
              enabled_func = function() return self:get("collections", "off") ~= "off" end,
              callback = function() self:updateCollections() end },
            { text = _("Reading status, ratings and notes"), sub_item_table = {
                { text = _("Send reading status and ratings"), keep_menu_open = true,
                  help_text = _("Currently reading, Finished and Did not finish (the reader's Library: this book menu, or KOReader's own status), and your star rating and review, go to the Library at each sync."),
                  checked_func = function() return self:get("send_status", true) end,
                  callback = function() self:set("send_status", not self:get("send_status", true)) end },
                { text = _("Get reading status from the Library"), keep_menu_open = true,
                  help_text = _("Statuses set on other devices, in the web app or on Hardcover are written to KOReader's book status (Did not finish shows as On hold)."),
                  checked_func = function() return self:get("pull_status", true) end,
                  callback = function() self:set("pull_status", not self:get("pull_status", true)) end },
                { text = _("Send highlights and notes"), keep_menu_open = true,
                  help_text = _("New highlights and notes go to the Library's Notes page at each sync; edited notes are updated. Highlights deleted here stay on the server."),
                  checked_func = function() return self:get("send_notes", true) end,
                  callback = function() self:set("send_notes", not self:get("send_notes", true)) end },
                { text = _("Send progress when a book is closed"), keep_menu_open = true,
                  help_text = _("When you close a book and Wi-Fi is on, its place, status and notes are sent right away in the background. Wi-Fi is never turned on for it."),
                  checked_func = function() return self:get("sync_on_close", true) end,
                  callback = function() self:set("sync_on_close", not self:get("sync_on_close", true)) end },
            } },
            { text = _("Finished books and storage"), sub_item_table = {
                { text_func = function()
                      local v = self:get("budget_gb", 0)
                      return T(_("Storage budget: %1"), v == 0 and _("off") or T(_("%1 GB"), v))
                  end,
                  keep_menu_open = true,
                  help_text = _("When the Library would take more than this, the sync removes the finished books you finished longest ago to make room. They are listed under Removed books to bring back."),
                  callback = function(tm)
                      self:stepRemoval("budget_gb", BUDGETS, _("Keep the Library under %1 GB?\n\nWhen a sync needs room, it deletes the books you finished longest ago from this device (reading data and notes are kept). Each one is listed under Removed books, where you can get it back."), tm)
                  end },
                { text_func = function()
                      local v = self:get("remove_after_days", 0)
                      return T(_("Remove finished books after: %1"), v == 0 and _("off") or T(_("%1 days"), v))
                  end,
                  keep_menu_open = true,
                  help_text = _("At each sync, books finished at least this long ago are deleted from this device and listed under Removed books, where you can get them back."),
                  callback = function(tm)
                      self:stepRemoval("remove_after_days", REMOVE_DAYS, _("Remove books from this device %1 days after you finish them?\n\nEach sync deletes those books (reading data and notes are kept) and lists them under Removed books, where you can get them back."), tm)
                  end },
                { text_func = function()
                      local n = #(util.load_table(self:dataPath("removed")) or {})
                      return T(_("Removed books (undo): %1"), n)
                  end,
                  callback = function() self:showRemoved() end },
            } },
            { text = _("Formats, covers and series"), sub_item_table = {
                { text_func = function() return T(_("Preferred format: %1"), FORMAT_LABEL[self:get("format", "epub")] or "EPUB") end,
                  keep_menu_open = true,
                  help_text = _("When the Library has a book in several formats, only this one is downloaded (or the first of EPUB, KEPUB, AZW3, MOBI, PDF that it has). All formats downloads each."),
                  callback = function(tm)
                      self:set("format", cycle(FORMATS, self:get("format", "epub")))
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
                { text = _("Format per folder"), callback = function() self:chooseFormats() end },
                { text = _("Keep covers and book info up to date"), keep_menu_open = true,
                  help_text = _("Each sync gives the books on this device the Library's cover, title, authors, series and description (as KOReader's custom book info) when they change, without downloading the books again."),
                  checked_func = function() return self:get("refresh_meta", true) end,
                  callback = function() self:set("refresh_meta", not self:get("refresh_meta", true)) end },
                { text = _("Refresh all covers and book info now"),
                  callback = function()
                      local cfg = self:checkReady()
                      if not cfg then return end
                      cfg.refresh_meta, cfg.meta_force = true, true
                      self:runSync(cfg)
                  end },
                { text_func = function() return T(_("Next in series: %1"), NEXT_LABELS[self:get("next_series", "ask")] or _("ask")) end,
                  keep_menu_open = true,
                  help_text = _("When you finish a book, offer the next one of its series (open it, download it or put it on Read later), or add it to Read later without asking. When the Library does not have it, the next sync asks the Library to find it."),
                  callback = function(tm)
                      self:set("next_series", NEXT_NEXT[self:get("next_series", "ask")] or "ask")
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
            } },
            { text = _("Battery, Wi-Fi and data"), sub_item_table = {
                { text_func = function() return self:powerText() end, keep_menu_open = true,
                  callback = function(tm) if tm and tm.updateItems then tm:updateItems() end end },
                { text = _("Automatic syncs only while charging"), keep_menu_open = true,
                  help_text = _("Syncs on Wi-Fi, once a day and the retries wait until the device is plugged in. Sync now always runs."),
                  enabled_func = function() return not self:get("power_override", false) end,
                  checked_func = function() return self:get("charger_only", false) end,
                  callback = function() self:set("charger_only", not self:get("charger_only", false)) end },
                { text_func = function()
                      local v = self:get("min_battery", 20)
                      return T(_("Hold automatic syncs below battery: %1"), v == 0 and _("off") or (v .. " %"))
                  end,
                  keep_menu_open = true,
                  enabled_func = function() return not self:get("power_override", false) end,
                  help_text = _("When not charging and the battery is below this, automatic syncs wait (charging always allows them). Sync now always runs."),
                  callback = function(tm)
                      self:set("min_battery", cycle(BATTERY, self:get("min_battery", 20)))
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
                { text = _("Ignore battery and charger rules (sync anyway)"), keep_menu_open = true,
                  help_text = _("Override: automatic syncs run whatever the battery level and whether the device is charging."),
                  checked_func = function() return self:get("power_override", false) end,
                  callback = function(tm)
                      self:set("power_override", not self:get("power_override", false))
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
                { text_func = function() return T(_("Bandwidth-friendly mode: %1"), BANDWIDTH_LABELS[self:get("bandwidth", "off")] or _("off")) end,
                  keep_menu_open = true,
                  help_text = _("Covers first, big books last: each sync updates covers and book info first, then downloads the books smallest first. Big books only on trusted Wi-Fi: the same, and books over the size below wait until the device is on a trusted network (Read later books and single downloads always go)."),
                  callback = function(tm)
                      self:set("bandwidth", BANDWIDTH_NEXT[self:get("bandwidth", "off")] or "off")
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
                { text_func = function() return T(_("Big books: over %1 MB"), self:get("large_mb", 25)) end,
                  keep_menu_open = true,
                  -- also the size a browse-only download asks about (v2.9)
                  enabled_func = function()
                      return self:get("bandwidth", "off") == "trusted" or self:get("ondemand_ask", "untrusted") ~= "off"
                  end,
                  callback = function(tm)
                      self:set("large_mb", cycle(LARGE_MB, self:get("large_mb", 25)))
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
                { text_func = function()
                      local list = self:get("trusted_wifi", {})
                      return T(_("Trusted Wi-Fi: %1 · add or remove this network"),
                          #list == 0 and _("none") or table.concat(list, ", "))
                  end,
                  keep_menu_open = true,
                  callback = function(tm)
                      self:toggleTrusted()
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
                { text = _("Forget trusted networks"), keep_menu_open = true,
                  enabled_func = function() return #self:get("trusted_wifi", {}) > 0 end,
                  callback = function(tm)
                      self:set("trusted_wifi", {})
                      if tm and tm.updateItems then tm:updateItems() end
                  end },
            } },
            { text = _("Goals and reading stats"), sub_item_table = {
                { text_func = function() return self:goalLine() or _("No reading goal set") end, keep_menu_open = true,
                  callback = function(tm) if tm and tm.updateItems then tm:updateItems() end end },
                { text_func = function()
                      local v = self:get("goal_year", 0)
                      return T(_("Books this year: %1"), v == 0 and _("no goal") or v)
                  end,
                  keep_menu_open = true,
                  callback = function(tm)
                      self:askNumber(_("Books to finish this year (0 = no goal)"), "goal_year", "24",
                          function() if tm and tm.updateItems then tm:updateItems() end end)
                  end },
                { text_func = function()
                      local v = self:get("goal_month", 0)
                      return T(_("Books each month: %1"), v == 0 and _("no goal") or v)
                  end,
                  keep_menu_open = true,
                  callback = function(tm)
                      self:askNumber(_("Books to finish each month (0 = no goal)"), "goal_month", "2",
                          function() if tm and tm.updateItems then tm:updateItems() end end)
                  end },
                { text = _("Keep reading stats"), keep_menu_open = true,
                  help_text = _("Pages read and reading time per day and week, for every book you read in KOReader. Kept on this device, and sent to a Library that keeps them (Library features)."),
                  checked_func = function() return self:get("keep_stats", true) end,
                  callback = function() self:set("keep_stats", not self:get("keep_stats", true)) end },
                { text = _("Show reading stats"), callback = function() self:showStats() end },
                { text = _("Show reading time left in the Library"), keep_menu_open = true,
                  help_text = _("Lists and book details show about how long each book still takes you, from your reading speed (the stats above) and the book's length."),
                  checked_func = function() return self:get("show_time_left", true) end,
                  callback = function() self:set("show_time_left", not self:get("show_time_left", true)) end },
            } },
            { text = _("Library features"), sub_item_table = {
                { text_func = function()
                      local d = util.load_table(self:dataPath("device")) or {}
                      if d.id then return T(_("This device on the Library: %1 (no. %2)"), d.name or _("registered"), d.id) end
                      return _("This device on the Library: not yet (needs a newer Library)")
                  end, keep_menu_open = true,
                  help_text = _("Each sync makes this device known to the Library, for its Devices page: there you can send books to this device or take them off, and set its folders and formats. A Library without that page is left alone."),
                  callback = function(tm) if tm and tm.updateItems then tm:updateItems() end end },
                { text = _("Use settings from the Library"), keep_menu_open = true,
                  help_text = _("Folders to sync and formats set for this device on the Library's Devices page go over the ones set here (Folders to sync shows them as “Library”). Off: only the ones set here count."),
                  checked_func = function() return self:get("library_settings", true) end,
                  callback = function() self:set("library_settings", not self:get("library_settings", true)) end },
                { text = _("Send reading stats to the Library"), keep_menu_open = true,
                  help_text = _("At each sync, the pages and reading time per day (from Keep reading stats) go to the Library, for its reading-stats page. A Library without that page is left alone."),
                  checked_func = function() return self:get("send_stats", true) end,
                  callback = function() self:set("send_stats", not self:get("send_stats", true)) end },
            } },
            { text = _("Test connection"),
              help_text = _("Checks the address, the sign-in, the catalog, the account and the server version, and lists what the server supports and what is missing."),
              callback = function() self:testConnection() end },
            { text = _("Tell me when a new version is out"), keep_menu_open = true,
              help_text = _("Once a day, at the end of a sync, asks GitHub whether a newer Library sync is out. Only the version is asked for; nothing about you or your books is sent. Nothing is installed by itself."),
              checked_func = function() return self:get("check_updates", true) end,
              callback = function() self:set("check_updates", not self:get("check_updates", true)) end },
            { text = T(_("Check for updates now (this is v%1)"), VERSION), callback = function() self:checkUpdateNow() end },
            { text = _("Save debug log"),
              help_text = _("Writes librarysync-debug.txt to the Library folder (or the koreader folder): the plugin's recent log, the end of KOReader's crash.log, the plugin version and the settings with passwords and tokens hidden."),
              callback = function() self:saveDebugLog() end },
        },
    }
end

-- Per-folder rules, in the order a tap steps through them.
local RULES = { "all", "unread", 5, 10, 25, "off" }
local function ruleLabel(r)
    if r == "off" then return _("Browse only") end
    if r == "unread" then return _("Unread only") end
    if tonumber(r) then return T(_("Newest %1"), r) end
    return _("Everything")
end

--- What Sync now does with each Library folder: everything (the default; new folders too),
-- only unread (not finished) books, only the newest N, or nothing. Tap to change.
function LibrarySync:folderRule(name)
    if self:get("skip_folders", {})[name] then return "off" end
    return self:get("folder_rules", {})[name] or "all"
end

function LibrarySync:setFolderRule(name, rule)
    local skip, rules = self:get("skip_folders", {}), self:get("folder_rules", {})
    skip[name] = rule == "off" or nil
    rules[name] = (rule ~= "off" and rule ~= "all") and rule or nil
    self:set("skip_folders", skip)
    self:set("folder_rules", rules)
end

function LibrarySync:chooseFolders()
    local cat = util.load_table(self:config().catalog_path)
    if not (cat and cat.folders and #cat.folders > 0) then
        UIManager:show(InfoMessage:new{ text = _("Run a sync first: the list of folders comes from the server.") })
        return
    end
    local Menu = require("ui/widget/menu")
    local menu
    local function build()
        local items = {}
        local cfg = self:config()
        for _i, f in ipairs(cat.folders) do
            -- v2.13: set for this device on the Library's Devices page: shown, changed there
            local lib = cfg.library_set and cfg.library_set[f.name]
            local lib_rule = lib and ((cfg.skip_folders or {})[f.name] and "off" or (cfg.folder_rules or {})[f.name] or "all")
            items[#items + 1] = {
                text = f.name, mandatory = lib and (ruleLabel(lib_rule) .. " · " .. _("Library")) or ruleLabel(self:folderRule(f.name)),
                callback = lib and function()
                    UIManager:show(InfoMessage:new{ text = T(_("“%1” is set on the Library's Devices page for this device. Change it there, or turn off Settings ▸ Library features ▸ Use settings from the Library."), f.name) })
                end or function()
                    local cur, nxt = self:folderRule(f.name), RULES[1]
                    for i, r in ipairs(RULES) do if r == cur then nxt = RULES[i % #RULES + 1] end end
                    self:setFolderRule(f.name, nxt)
                    menu:switchItemTable(nil, build(), _i)
                end,
            }
        end
        return items
    end
    menu = Menu:new{
        name = "librarysync_list",  -- named: ZenOS shrinks unnamed full-screen lists (second pager)
        title = _("Folders to sync"),
        subtitle = _("Tap to change: Everything · Unread only · Newest N · Browse only (download when opened)"),
        item_table = build(), is_popout = false, covers_fullscreen = true,
        is_borderless = true, title_bar_fm_style = true,
        width = require("device").screen:getWidth(), height = require("device").screen:getHeight(),
        onMenuSelect = function(_m, item) item.callback() return true end,
        close_callback = function()
            local m = menu
            menu = nil
            if m then UIManager:close(m) end
        end,
    }
    UIManager:show(menu)
end

local KIND_LABEL = {
    full = _("Full sync"), quick = _("Quick sync"), folder = _("One folder"),
    reviewed = _("Sync after preview"), retry = _("Resume and retry"),
}

--- The sync log: what the last syncs added, removed and could not get, and why.
function LibrarySync:showLog(i)
    local log = util.load_table(self:dataPath("log")) or {}
    if #log == 0 then
        UIManager:show(InfoMessage:new{ text = _("No sync has run yet."), timeout = 3 })
        return
    end
    i = math.max(1, math.min(i or 1, #log))
    local e = log[i]
    local lines = {}
    lines[#lines + 1] = T(_("%1, %2%3"), os.date("%Y-%m-%d %H:%M", e.at or 0), KIND_LABEL[e.kind] or e.kind or "",
        e.auto and (" · " .. _("automatic")) or "")
    if e.error and not e.cancelled and not e.storage_full then
        lines[#lines + 1] = T(_("Failed: %1"), e.error)
    elseif e.storage_full then
        lines[#lines + 1] = T(_("Paused: %1"), e.error)
    elseif e.cancelled then
        lines[#lines + 1] = _("Stopped before the end.")
    else
        lines[#lines + 1] = _("Finished.")
    end
    local function list(title, names, max)
        names = names or {}
        lines[#lines + 1] = ""
        lines[#lines + 1] = T(title, #names)
        for j = 1, math.min(max, #names) do lines[#lines + 1] = "• " .. tostring(names[j]) end
        if #names > max then lines[#lines + 1] = T(_("… and %1 more"), #names - max) end
    end
    list(_("Added: %1"), e.added, 40)
    list(_("Removed: %1"), e.removed, 40)
    if #(e.auto_removed or {}) > 0 then list(_("Finished books removed (see Removed books): %1"), e.auto_removed, 40) end
    local failed = {}
    for _j, f in ipairs(e.failed or {}) do failed[#failed + 1] = tostring(f.name) .. " — " .. tostring(f.error) end
    list(_("Failed: %1"), failed, 40)
    lines[#lines + 1] = ""
    lines[#lines + 1] = T(_("Already there: %1"), e.skipped or 0)
    if (e.declined or 0) > 0 then lines[#lines + 1] = T(_("Left out (unticked in a preview): %1"), e.declined) end
    if (e.browse_only or 0) > 0 then lines[#lines + 1] = T(_("Browse only, not downloaded (open one to get it): %1"), e.browse_only) end
    if e.new_books then lines[#lines + 1] = T(_("New on the server: %1"), e.new_books) end
    if (e.positions or 0) > 0 then lines[#lines + 1] = T(_("Reading progress sent: %1"), e.positions) end
    if (e.pulled or 0) > 0 then lines[#lines + 1] = T(_("Newer places from other devices: %1"), e.pulled) end
    if (e.statuses or 0) > 0 then lines[#lines + 1] = T(_("Reading status and ratings sent: %1"), e.statuses) end
    if e.status_unsupported then lines[#lines + 1] = _("Did not finish and ratings kept on the device: this Library server is too old to take them.") end
    if (e.notes or 0) > 0 then lines[#lines + 1] = T(_("Highlights and notes sent: %1"), e.notes) end
    if (e.status_pulled or 0) > 0 then lines[#lines + 1] = T(_("Reading status and ratings from the Library: %1"), e.status_pulled) end
    if e.next_queued then lines[#lines + 1] = T(_("Next in series added to Read later: %1"), table.concat(e.next_queued, ", ")) end
    if e.meta and e.meta > 0 then lines[#lines + 1] = T(_("Covers and book info updated: %1"), e.meta) end
    if e.deferred then lines[#lines + 1] = T(_("Big books waiting for a trusted Wi-Fi network: %1"), e.deferred) end
    if e.waiting_removals then lines[#lines + 1] = T(_("Could be removed (needs a preview): %1"), e.waiting_removals) end
    if #(e.failed or {}) > 0 then
        lines[#lines + 1] = ""
        lines[#lines + 1] = _("Failed downloads are tried again at the next sync, and when Wi-Fi connects.")
    end
    local TextViewer = require("ui/widget/textviewer")
    local viewer
    viewer = TextViewer:new{
        title = T(_("Sync log (%1 of %2)"), i, #log),
        text = table.concat(lines, "\n"),
        buttons_table = {{
            { text = _("Newer"), enabled = i > 1, callback = function() UIManager:close(viewer) self:showLog(i - 1) end },
            { text = _("Older"), enabled = i < #log, callback = function() UIManager:close(viewer) self:showLog(i + 1) end },
            { text = _("Close"), callback = function() UIManager:close(viewer) end },
        }},
    }
    UIManager:show(viewer)
end

--- The sync preview: what will download and what will be removed, with the total size.
-- Untick items to leave them out; unticked downloads are remembered (shown unticked next time),
-- unticked removals are never offered again.
function LibrarySync:showPreview(cfg)
    local plan = util.load_table(self:dataPath("plan"))
    if not plan then return end
    local downloads, removals = plan.items or {}, plan.removals or {}
    local ticked = {}
    for _i, it in ipairs(downloads) do ticked[it.key] = not it.declined end
    for _i, r in ipairs(removals) do ticked[r.path] = true end
    local Menu = require("ui/widget/menu")
    local menu
    local function close()
        local m = menu
        menu = nil
        if m then UIManager:close(m) end
    end
    local function start()
        local st_declined, kept, exclude, remove = {}, {}, {}, {}
        for _i, it in ipairs(downloads) do
            if not ticked[it.key] then st_declined[it.key] = true exclude[it.key] = true end
        end
        for _i, r in ipairs(removals) do
            if ticked[r.path] then remove[#remove + 1] = r else kept[r.path] = true end
        end
        sync.update_state({ state_path = self.state_path }, function(st)
            st.declined = st.declined or {}
            for _i, it in ipairs(downloads) do st.declined[it.key] = st_declined[it.key] end
            st.kept = st.kept or {}
            for p in pairs(kept) do st.kept[p] = true end
        end)
        close()
        local c = self:config()
        c.use_plan, c.exclude, c.remove = true, exclude, remove
        self:runSync(c)
    end
    local function build()
        local n, size, unknown, rn, rsize = 0, 0, 0, 0, 0
        for _i, it in ipairs(downloads) do
            if ticked[it.key] then
                n = n + 1
                if it.size then size = size + it.size else unknown = unknown + 1 end
            end
        end
        for _i, r in ipairs(removals) do
            if ticked[r.path] then rn = rn + 1 rsize = rsize + (r.size or 0) end
        end
        local items = {
            { text = "▶ " .. T(_("Start: download %1 books (%2%3), remove %4 (%5)"), n,
                unknown > 0 and "≥ " or "", util.mb(size), rn, util.mb(rsize)), callback = start },
            { text = T(_("Time: %1"), progressmod.estimate_text(size, unknown, n, self:get("speed_bps"), _)), dim = true },
            { text = _("Tick all"), callback = function()
                for k in pairs(ticked) do ticked[k] = true end
                menu:switchItemTable(nil, build(), 3)
            end },
            { text = _("Untick all"), callback = function()
                for k in pairs(ticked) do ticked[k] = false end
                menu:switchItemTable(nil, build(), 4)
            end },
        }
        if #downloads > 0 then
            items[#items + 1] = { text = T(_("— Download (%1) —"), #downloads), dim = true }
            for _i, it in ipairs(downloads) do
                local idx = #items + 1
                items[idx] = {
                    text = (ticked[it.key] and "☑ " or "☐ ") .. it.name .. (it.queued and "  ⏳" or ""),
                    mandatory = (it.size and util.mb(it.size) or "?") .. (it.folder and (" · " .. it.folder) or ""),
                    callback = function()
                        ticked[it.key] = not ticked[it.key]
                        menu:switchItemTable(nil, build(), idx)
                    end,
                }
            end
        end
        if #removals > 0 then
            items[#items + 1] = { text = T(_("— Remove from this device (%1) —"), #removals), dim = true }
            for _i, r in ipairs(removals) do
                local idx = #items + 1
                items[idx] = {
                    text = (ticked[r.path] and "☑ " or "☐ ") .. (r.name or r.path),
                    mandatory = (r.why == "old" and _("past the newest in its folder") or _("no longer on the server"))
                        .. (r.size and (" · " .. util.mb(r.size)) or ""),
                    callback = function()
                        ticked[r.path] = not ticked[r.path]
                        menu:switchItemTable(nil, build(), idx)
                    end,
                }
            end
        end
        return items
    end
    menu = Menu:new{
        name = "librarysync_list",  -- named: ZenOS shrinks unnamed full-screen lists (second pager)
        title = _("Sync preview"),
        subtitle = _("Untick what you want to leave out, then Start"),
        item_table = build(), is_popout = false, covers_fullscreen = true,
        is_borderless = true, title_bar_fm_style = true,
        width = require("device").screen:getWidth(), height = require("device").screen:getHeight(),
        onMenuSelect = function(_m, item) if item.callback then item.callback() end return true end,
        close_callback = close,
    }
    self.preview_menu = menu
    UIManager:show(menu)
end


-- quiet: just do it and return the number changed.
--- The KOReader collections mode: "off" or "shelves" (an old "series" or "both" becomes "shelves").
function LibrarySync:collectionsMode()
    local m = self:get("collections", "off")
    if m == "series" or m == "both" then
        m = "shelves"
        self:set("collections", m)
    end
    return m
end

--- Mirror the Library's shelves as KOReader collections (or remove ours: "off").
function LibrarySync:updateCollections(quiet)
    local coll = require("librarysync/collections")
    local mode = self:collectionsMode()
    local n, details, names = coll.mirror(self:config(), mode, self:dataPath("collections"))
    if not quiet then
        if not n then
            UIManager:show(InfoMessage:new{ text = T(_("Could not update the collections:\n%1"), tostring(details)) })
        elseif mode == "off" then
            UIManager:show(InfoMessage:new{ text = _("Library collections removed. Books you added yourself are kept."), timeout = 4 })
        else
            local text = n == 0 and _("Nothing changed: the collections were already up to date.")
                or (T(_("%1 collections changed:"), n) .. "\n" .. table.concat(coll.describe(details, names, 12), "\n"))
            UIManager:show(InfoMessage:new{
                text = text .. "\n\n" .. _("Open them in KOReader's Collections (in ZenOS: the Collections tab).") })
        end
    end
    if n and n > 0 then
        pcall(function()
            local FileManager = require("apps/filemanager/filemanager")
            if FileManager.instance then FileManager.instance:onRefresh() end
        end)
    end
    return n
end

--- List the books the plugin downloaded that are no longer on the server (or no longer in
-- that folder), and delete them after a confirmation.
function LibrarySync:cleanupBooks()
    local cfg = self:config()
    local paths, why = sync.cleanup_candidates(cfg, util.load_table(cfg.catalog_path), util.load_table(cfg.state_path))
    if not paths then
        UIManager:show(InfoMessage:new{ text = T(_("Cannot check yet: %1."), why) })
        return
    end
    if #paths == 0 then
        UIManager:show(InfoMessage:new{ text = _("Nothing to remove: every downloaded book is still on the server."), timeout = 4 })
        return
    end
    local lines = {}
    for i = 1, math.min(12, #paths) do
        lines[#lines + 1] = "• " .. paths[i]:sub(#cfg.base + 2)
    end
    if #paths > 12 then lines[#lines + 1] = T(_("… and %1 more"), #paths - 12) end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("Delete %1 books that are no longer on the Library server (as of the last sync)?\n\n%2"),
            #paths, table.concat(lines, "\n")),
        ok_text = _("Delete"),
        ok_callback = function()
            local n = sync.cleanup(cfg, paths)
            UIManager:show(InfoMessage:new{ text = T(_("Removed %1 books."), n), timeout = 3 })
            local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
            if ok and FileManager.instance then FileManager.instance:onRefresh() end
            local b = Job.browser
            if b and b.menu then b:refresh() end
        end,
    })
end

-- Reading progress: remember the place of a book this plugin downloaded; the next sync sends it.
function LibrarySync:notePosition(force, forced_percent)
    if not (self.ui and self.ui.document and self.ui.document.file) then return end
    if not self:get("send_progress", true) then return end
    local now = os.time()
    if not force and self.last_note and now - self.last_note < 60 then return end
    local pages = self.ui.document.getPageCount and self.ui.document:getPageCount()
    local page = self.current_page
    local percent = forced_percent
    if not percent then
        if not (pages and pages > 0 and page) then return end
        percent = math.min(1, page / pages)
    end
    local ds = self.ui.doc_settings
    local summary = ds and ds.readSetting and ds:readSetting("summary")
    if summary and summary.status == "complete" then percent = 1 end
    if self.last_percent == percent and not force then return end
    local path = self.ui.document.file
    local key = self.book_key
    if key == nil then
        key = sync.key_for_path(util.load_cached(self.state_path), path) or false
        self.book_key = key
    end
    if not key then return end
    self.last_note, self.last_percent = now, percent
    local tz = math.floor((os.time() - os.time(os.date("!*t"))) / 60)
    -- kept in memory while reading; written when the book closes, the device sleeps, the book
    -- ends, or every 10 minutes (one file write per minute before v2.11.1)
    local rec = { percent = percent, at = now, tz = -tz, name = path:match("([^/]+)$") }
    -- v2.13: the exact place (EPUB and other reflowable books) and the page, for the Library
    pcall(function()
        local doc = self.ui.document
        if self.ui.rolling and doc.getXPointer then
            local xp = doc:getXPointer()
            if type(xp) == "string" and xp ~= "" then rec.xpointer = xp end
        end
    end)
    if page and pages and pages > 0 then rec.page, rec.pages = page, pages end
    self.note_pending = { key = key, rec = rec }
    if force or now - (self.note_written or 0) >= 600 then self:writePosition() end
    if force then pcall(self.notePages, self) end
end

--- Write the place kept in memory by notePosition (the next sync sends it).
function LibrarySync:writePosition()
    local n = self.note_pending
    if not n then return end
    self.note_pending = nil
    self.note_written = os.time()
    local positions_path = DataStorage:getSettingsDir() .. "/librarysync_positions.lua"
    local pending = util.load_table(positions_path) or {}
    pending[n.key] = n.rec
    util.save_table(positions_path, pending)
end

function LibrarySync:onReaderReady()
    -- a ☁ placeholder opened as a page: back out and ask "Download?" instead
    local okr, was = pcall(self.rescueOpenedStub, self)
    if okr and was then return end
    self.book_key, self.last_percent = nil, nil
    self.stats_sess = {}
    if (self:get("pull_progress", true) and self:get("jump_mode", "ask") ~= "never") or self:conflictCount() > 0 then
        UIManager:scheduleIn(1, function() self:checkRemotePosition() end)
    end
end


--- Two-way progress: when the book was read further (or back) on another device since this
-- one last saved its place, offer to go there. The place came from the last sync.
function LibrarySync:checkRemotePosition()
    if not (self.ui and self.ui.document and self.ui.document.file) then return end
    local path = self.ui.document.file
    local st = util.load_cached(self.state_path) or {}
    local key = sync.key_for_path(st, path)
    if not key then return end
    self.book_key = key
    -- read here and elsewhere since the last sync: let the user pick
    if conflicts.load({ conflicts_path = self:dataPath("conflicts") })[key] then
        self:resolveConflict(key)
        return
    end
    local remote_path = self:dataPath("remote")
    local remote = util.load_table(remote_path) or {}
    local r = remote[key]
    if not (r and r.percent and r.at) or r.handled then return end
    local pending = util.load_table(self:dataPath("positions")) or {}
    local local_at = math.max(pending[key] and pending[key].at or 0, (st.sent_at or {})[key] or 0)
    local function handled()
        local now = util.load_table(remote_path) or {}
        if now[key] then now[key].handled = true util.save_table(remote_path, now) end
    end
    if not r.jump and r.at <= local_at + 30 then handled() return end
    local ds = self.ui.doc_settings
    local cur = ds and ds.readSetting and tonumber(ds:readSetting("percent_finished")) or 0
    if math.abs(r.percent - cur) < 0.01 then handled() return end
    local function go()
        handled()
        local Event = require("ui/event")
        -- v2.13: the exact place when the Library kept it (EPUB), else the percentage
        if r.xpointer and self.ui.rolling then
            local okx = pcall(function() self.ui:handleEvent(Event:new("GotoXPointer", r.xpointer, r.xpointer)) end)
            if okx then return end
        end
        self.ui:handleEvent(Event:new("GotoPercent", r.percent * 100))
    end
    if self:get("jump_mode", "ask") == "always" or r.jump then
        go()
        notify(T(_("Library: went to %1% (read on another device)."), math.floor(r.percent * 100 + 0.5)))
        return
    end
    -- offered: reading on here after this counts as choosing this device's place (no conflict)
    do
        local now = util.load_table(remote_path) or {}
        if now[key] then now[key].offered = true util.save_table(remote_path, now) end
    end
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("You read this book to %1% on %4 (%2). Here you are at %3%.\n\nGo to %1%?"),
            math.floor(r.percent * 100 + 0.5), os.date("%Y-%m-%d %H:%M", r.at), math.floor(cur * 100 + 0.5),
            r.device or _("another device")),
        ok_text = _("Go there"), cancel_text = _("Stay here"),
        ok_callback = go, cancel_callback = handled,
    })
end
function LibrarySync:onPageUpdate(page)
    self.current_page = page
    self:notePosition(false)
    pcall(self.statsTick, self, page)
end
function LibrarySync:onCloseDocument()
    self:notePosition(true)
    pcall(self.writePosition, self)
    self.stats_sess = nil
    pcall(self.flushStats, self)
    local path = self.ui and self.ui.document and self.ui.document.file
    if path then self:pushOnClose(path) end
end
function LibrarySync:onSuspend()
    self:notePosition(true)
    pcall(self.writePosition, self)
    if self.stats_sess then self.stats_sess.at = nil end  -- time asleep is not reading time
    pcall(self.flushStats, self)
end
function LibrarySync:onEndOfBook()
    self:notePosition(true)
    local key = self:openKey()
    if key then UIManager:scheduleIn(2, function() self:offerNext(key) end) end
end

--- Sync on book close: send this book's place, status, rating and notes (and anything else
-- waiting) in the background right away, when Wi-Fi is already on.
function LibrarySync:pushOnClose(path)
    if not self:get("sync_on_close", true) or self:get("server", "") == "" then return end
    if Job.pid or not wifiOn() then return end
    if not sync.key_for_path(util.load_cached(self.state_path), path) then return end
    UIManager:scheduleIn(2, function()  -- KOReader saves the book's data as it closes
        if Job.pid or not wifiOn() then return end
        local cfg = self:config()
        cfg.push_only, cfg.auto, cfg.only_paths = true, true, { [path] = true }
        self:startJob(cfg)
    end)
end

function LibrarySync:checkReady()
    local cfg = self:config()
    if not cfg.server then
        UIManager:show(InfoMessage:new{ text = _("Set the server address first (Tools ▸ Library sync settings ▸ Server address).") })
        return nil
    end
    return cfg
end

--- Test connection: reachable, login, catalog, account, server version and which features the
-- server supports, in plain words.
-- The network part runs in a background process when KOReader can start one, so a hang or a
-- crash there cannot take KOReader down; every step is written to the debug log as it happens.
function LibrarySync:testConnection()
    dlog.write("test connection: start")
    local cfg = self:checkReady()
    if not cfg then dlog.write("test connection: no server address") return end
    dlog.write("test connection: server", cfg.server, "auth", cfg.auth)
    NetworkMgr:runWhenOnline(function()
        local ok_run, err_run = pcall(self.runHealthCheck, self, cfg)
        if not ok_run then
            dlog.write("test connection: error", err_run)
            pcall(function()
                UIManager:show(InfoMessage:new{ text = T(_("Test connection failed: %1\n\nTools ▸ Library sync settings ▸ Save debug log writes a log you can send."), tostring(err_run)) })
            end)
        end
    end)
end

local function healthLines(cfg)
    local hcfg = {}
    for k, v in pairs(cfg) do hcfg[k] = v end
    local httpmod = require("librarysync/http")
    hcfg.transport, hcfg.headers = httpmod.get, httpmod.auth_headers(hcfg)
    hcfg.log = dlog.write
    local ok, lines, verdict = pcall(more.health, hcfg)
    if not ok then
        dlog.write("test connection: health check error", lines)
        return { { ok = false, text = tostring(lines) } }, "failed"
    end
    dlog.write("test connection: verdict", verdict)
    return lines, verdict
end

function LibrarySync:runHealthCheck(cfg)
    local wait = InfoMessage:new{ text = _("Checking the Library server…") }
    local wait_open = true
    local function closeWait()
        if wait_open then
            wait_open = false
            pcall(function() UIManager:close(wait) end)
        end
    end
    UIManager:show(wait)
    pcall(function() UIManager:forceRePaint() end)

    local function show(lines, verdict)
        closeWait()
        local ok, err = pcall(function()
            local out = {}
            for _i, l in ipairs(type(lines) == "table" and lines or {}) do
                local text = type(l) == "table" and tostring(l.text or "") or tostring(l)
                out[#out + 1] = (type(l) == "table" and (l.ok == true and "✓ " or l.ok == false and "✗ ") or "• ") .. _(text)
            end
            out[#out + 1] = ""
            local okp, ptext = pcall(self.powerText, self)
            out[#out + 1] = okp and ptext or _("Battery: unknown on this device")
            out[#out + 1] = ""
            out[#out + 1] = _("Something wrong? Tools ▸ Library sync settings ▸ Save debug log writes a log you can send.")
            local TextViewer = require("ui/widget/textviewer")
            UIManager:show(TextViewer:new{
                title = T(_("Test connection: %1"), _(tostring(verdict or "?"))),
                text = table.concat(out, "\n"),
            })
        end)
        if not ok then
            dlog.write("test connection: could not show the result", err)
            UIManager:show(InfoMessage:new{ text = T(_("Test connection: %1"), tostring(verdict or "?")) })
        end
    end

    local ok_ffi, ffiutil = pcall(require, "ffi/util")
    if ok_ffi and ffiutil.runInSubProcess and ffiutil.isSubProcessDone then
        local result_path = DataStorage:getSettingsDir() .. "/librarysync_health.lua"
        os.remove(result_path)
        dlog.write("test connection: starting background check")
        local pid = ffiutil.runInSubProcess(function()
            local lines, verdict = healthLines(cfg)
            util.save_table(result_path, { lines = lines, verdict = verdict })
        end)
        if pid then
            local started_at = os.time()
            local function poll()
                if not ffiutil.isSubProcessDone(pid) then
                    if os.time() - started_at > 120 then
                        dlog.write("test connection: no answer after 2 minutes, stopping the check")
                        if ffiutil.terminateSubProcess then pcall(ffiutil.terminateSubProcess, pid) end
                        show({ { ok = false, text = "The check got no answer within 2 minutes. Check the address and that Wi-Fi is on." } }, "no answer")
                        return
                    end
                    UIManager:scheduleIn(1, poll)
                    return
                end
                local res = util.load_table(result_path)
                os.remove(result_path)
                if not res then
                    dlog.write("test connection: the background check ended without a result")
                    show({ { ok = false, text = "The check stopped without a result (it may have crashed). Save debug log and send it." } }, "failed")
                    return
                end
                show(res.lines, res.verdict)
            end
            UIManager:scheduleIn(1, poll)
            return
        end
        dlog.write("test connection: could not start a background process, checking here")
    end
    UIManager:nextTick(function()
        local lines, verdict = healthLines(cfg)
        show(lines, verdict)
    end)
end

--- Where "Save debug log" writes: the Library folder when it exists, else KOReader's folder.
function LibrarySync:debugLogPath()
    local base = self:get("base", defaultBase())
    if base and lfs.attributes(base, "mode") == "directory" then
        return base .. "/librarysync-debug.txt"
    end
    return DataStorage:getDataDir() .. "/librarysync-debug.txt"
end

function LibrarySync:saveDebugLog()
    dlog.write("save debug log")
    local device = nil
    pcall(function()
        local Device = require("device")
        device = tostring(Device.model or "?") .. (Device.isKindle and Device:isKindle() and " (Kindle)" or "")
            .. (Device.isKobo and Device:isKobo() and " (Kobo)" or "")
    end)
    pcall(function()
        local Version = require("version")
        device = (device or "?") .. ", KOReader " .. tostring(Version:getCurrentRevision())
    end)
    local data = DataStorage:getDataDir()
    local path = self:debugLogPath()
    local extra = {}
    pcall(function()
        local st = util.load_cached(self.state_path) or {}
        local n, pend, failed = 0, 0, 0
        for _k in pairs(st.files or {}) do n = n + 1 end
        for _k in pairs(st.pending or {}) do pend = pend + 1 end
        for _k in pairs(st.failed or {}) do failed = failed + 1 end
        extra[#extra + 1] = string.format("books synced: %d, waiting: %d, failed: %d, last sync: %s", n, pend, failed,
            st.last_sync and os.date("%Y-%m-%d %H:%M", st.last_sync) or "never")
        local log = util.load_table(self:dataPath("log")) or {}
        if log[1] then
            extra[#extra + 1] = string.format("last sync result: kind %s, added %d, failed %d, error %s",
                tostring(log[1].kind), #(log[1].added or {}), #(log[1].failed or {}), tostring(log[1].error))
            for _i, f in ipairs(log[1].failed or {}) do
                if _i > 5 then break end
                extra[#extra + 1] = "  failed: " .. tostring(f.name) .. ": " .. tostring(f.error)
            end
        end
        local w = require("librarysync/wishlist").load(self:wishCfg())
        extra[#extra + 1] = string.format("progress conflicts: %d, kept offline: %d, wishlist: %d (note %s)",
            self:conflictCount(), self:pinnedCount(), #w.items, tostring(w.note))
        local u = util.load_table(self:dataPath("update")) or {}
        extra[#extra + 1] = string.format("update check: latest %s, checked %s, error %s", tostring(u.latest),
            u.checked_at and os.date("%Y-%m-%d %H:%M", u.checked_at) or "never", tostring(u.error))
        extra[#extra + 1] = "background sync running: " .. tostring(Job.pid ~= nil)
    end)
    local ok, err = dlog.save(path, {
        version = VERSION,
        device = device,
        extra = extra,
        settings = self.settings.data or {},
        secrets = { self:get("password", ""), self:get("token", "") },
        crash_paths = { data .. "/crash.log", "./crash.log", "/mnt/onboard/.adds/koreader/crash.log",
            "/mnt/us/koreader/crash.log" },
    })
    if not ok then
        path = DataStorage:getDataDir() .. "/librarysync-debug.txt"
        ok, err = dlog.save(path, { version = VERSION, device = device, settings = self.settings.data or {},
            secrets = { self:get("password", ""), self:get("token", "") }, crash_paths = { data .. "/crash.log" } })
    end
    if ok then
        UIManager:show(InfoMessage:new{ text = T(_("Debug log saved to:\n%1\n\nCopy it to a computer (USB) and send it. Passwords and tokens are hidden."), path) })
    else
        UIManager:show(InfoMessage:new{ text = T(_("Could not save the debug log: %1"), tostring(err)) })
    end
    return ok and path or nil
end

function LibrarySync:browse()
    if not self.browser then self.browser = require("librarysync/browser"):new(self) end
    self.browser:start()
end
function LibrarySync:onLibraryBrowse() self:browse() return true end


--- Open one settings group by its name (from the Library list).
function LibrarySync:openGroup(text)
    local tmp = {}
    self:addToMainMenu(tmp)
    for i, it in ipairs(tmp.librarysync_settings.sub_item_table) do
        if it.text == text then return self:openSettings({ i }, text) end
    end
    self:openSettings()
end

function LibrarySync:openSettings(path, title)
    -- The settings live in the main menu; show them as a stand-alone menu here (used from
    -- inside the Library). Toggles show On/Off and the list is rebuilt after each change.
    -- path: indexes of the sub-menu to show (the groups open as their own list).
    local Menu = require("ui/widget/menu")
    local menu
    local function build()
        local tmp = {}
        self:addToMainMenu(tmp)
        local list = tmp.librarysync_settings.sub_item_table
        for _i, idx in ipairs(path or {}) do list = list[idx].sub_item_table end
        local items = {}
        for i, it in ipairs(list) do
            local enabled = not it.enabled_func or it.enabled_func()
            local item = { text = it.text_func and it.text_func() or it.text, dim = not enabled or nil }
            if it.checked_func then item.mandatory = it.checked_func() and _("On") or _("Off") end
            if it.sub_item_table then item.mandatory = "›" end
            item.callback = function()
                if not enabled then return end
                if it.sub_item_table then
                    local sub = {}
                    for _j, x in ipairs(path or {}) do sub[#sub + 1] = x end
                    sub[#sub + 1] = i
                    self:openSettings(sub, item.text)
                elseif it.keep_menu_open then
                    local function refresh()
                        if menu then menu:switchItemTable(nil, build(), -1) end
                    end
                    if it.callback then it.callback({ updateItems = refresh }) end
                    refresh()
                else
                    local m = menu
                    menu = nil
                    if m then UIManager:close(m) end
                    if it.callback then it.callback({ updateItems = function() end }) end
                end
            end
            items[#items + 1] = item
        end
        return items
    end
    menu = Menu:new{
        name = "librarysync_list",  -- named: ZenOS shrinks unnamed full-screen lists (second pager)
        title = title or _("Library sync settings"), item_table = build(), is_popout = false, covers_fullscreen = true,
        is_borderless = true, title_bar_fm_style = true,
        width = require("device").screen:getWidth(), height = require("device").screen:getHeight(),
        onMenuSelect = function(_m, item) item.callback() return true end,
        close_callback = function()
            local m = menu
            menu = nil
            if m then UIManager:close(m) end
        end,
    }
    UIManager:show(menu)
    -- one flashing refresh when the list opens clears what was on screen before (e-ink ghosting)
    if UIManager.setDirty then UIManager:setDirty(menu, "full") end
end

function LibrarySync:openFile(path)
    -- showReader closes the file browser (or the current book) itself once the book opens;
    -- closing the file browser first would leave nothing on screen if opening failed.
    require("apps/reader/readerui"):showReader(path)
end

function LibrarySync:syncNow() self:runSync(self:checkReady()) end

local function jobPaths()
    local dir = DataStorage:getSettingsDir()
    return dir .. "/librarysync_progress.txt", dir .. "/librarysync_stop", dir .. "/librarysync_result.lua"
end

--- The running background sync's progress (see librarysync/progress.lua), or nil.
function LibrarySync:jobSnapshot()
    local progress_path = jobPaths()
    return util.load_table(progress_path)
end

--- One line about the running background sync, or nil.
function LibrarySync:jobProgress()
    local snap = self:jobSnapshot()
    return snap and progressmod.short(snap, _) or nil
end

--- Before downloading: how many books, their size and about how long, with Start / Cancel.
function LibrarySync:confirmStart(res)
    local n, bytes, unknown = res.preview_count or 0, res.preview_bytes or 0, res.preview_unknown or 0
    local lines = {
        T(_("Books to download: %1"), n),
        T(_("Size: %1%2"), unknown > 0 and "≥ " or "", util.mb(bytes)),
        T(_("Time: %1"), progressmod.estimate_text(bytes, unknown, n, self:get("speed_bps"), _)),
    }
    if unknown > 0 then lines[#lines + 1] = T(_("(%1 books have no size listed)"), unknown) end
    if res.waiting_removals then
        lines[#lines + 1] = T(_("%1 books could be removed: turn on “Preview before syncing” to review them."), res.waiting_removals)
    end
    UIManager:show(require("ui/widget/confirmbox"):new{
        text = _("Ready to sync") .. "\n\n" .. table.concat(lines, "\n"),
        ok_text = _("Start"), cancel_text = _("Cancel"),
        ok_callback = function()
            local c = self:config()
            c.use_plan = true
            self:runSync(c)
        end,
    })
end

--- The sync status window: books, size, current book, speed and time left, every few seconds.
function LibrarySync:showStatus()
    if Job.status_view and not Job.status_view.closed then return Job.status_view end
    local function text()
        if not Job.pid then return _("No sync is running.") end
        return progressmod.format(self:jobSnapshot(), _)
    end
    local view = require("librarysync/statusview").show{
        title = _("Library sync"),
        get_text = text,
        running = function() return Job.pid ~= nil end,
        on_close = function() Job.status_view = nil end,
        buttons = function(v)
            return { {
                { text = _("Stop sync"), callback = function()
                    self:stopJob()
                    v:update()
                end },
                { text = _("Hide"), callback = function() v:onClose() end },
            } }
        end,
    }
    if not view then
        -- without the window widgets: a message with the status as it is now
        UIManager:show(InfoMessage:new{ text = T(_("Library sync\n%1"), text()), timeout = 8 })
        return true
    end
    Job.status_view = view
    return view
end
function LibrarySync:onLibrarySyncStatus() self:showStatus() return true end

function LibrarySync:stopJob()
    if not Job.pid then return end
    local _p, stop_path = jobPaths()
    local f = io.open(stop_path, "wb")
    if f then f:write("stop") f:close() end
    UIManager:show(InfoMessage:new{ text = _("Stopping the sync after the current step…"), timeout = 3 })
end


function LibrarySync:runSync(cfg)
    if not cfg then return end
    if Job.pid then
        if cfg.auto then return end
        UIManager:show(InfoMessage:new{
            text = T(_("A sync is already running.\n%1"), self:jobProgress() or ""), timeout = 4 })
        return
    end
    -- a sync you start asks first: how many books, their size and about how long it takes
    if not cfg.auto and not cfg.use_plan and not cfg.only and not cfg.push_only
        and self:get("confirm_start", true) then
        cfg.confirm = true
    end
    NetworkMgr:runWhenOnline(function()
        if Job.pid then return end
        pcall(self.applyBandwidth, self, cfg)
        if (cfg.auto or self:get("background", true)) and self:startJob(cfg) then return end
        if cfg.auto then return end  -- never block the screen for an automatic sync
        self:runForeground(cfg)
    end)
end

-- What the sync result says, for the closing message.
local function summary(res, cfg)
    local lines = {}
    if res.error and not res.cancelled and not res.storage_full then
        lines[#lines + 1] = T(_("Sync failed: %1"), res.error)
    else
        if res.storage_full then
            lines[#lines + 1] = res.budget_full
                and T(_("Sync paused: %1. Raise the storage budget, or finish or remove some books, and sync again."), res.error)
                or T(_("Sync paused: %1. Free some space (or lower “Keep free at least”) and sync again."), res.error)
        elseif res.cancelled then
            lines[#lines + 1] = _("Sync stopped. Run it again to continue.")
        elseif res.quick then
            lines[#lines + 1] = T(_("Quick sync finished: %1 new books on the server."), res.new_books or 0)
        else
            lines[#lines + 1] = _("Sync finished.")
        end
        if res.full_because then
            lines[#lines + 1] = T(_("A full sync instead of a quick one: %1."), res.full_because)
        end
        local dq = res.device_queue
        if dq and not dq.error then
            if (dq.sent or 0) > 0 then lines[#lines + 1] = T(_("Sent from the Library: %1"), table.concat(dq.names or {}, ", ")) end
            if (dq.removed or 0) > 0 then lines[#lines + 1] = T(_("Removed on the Library's request: %1"), dq.removed) end
            for _i, f in ipairs(dq.failed or {}) do lines[#lines + 1] = "• " .. f end
        end
        if (res.downloaded or 0) > 0 and (res.bytes or 0) > 0 then
            local secs = res.download_secs or 0
            lines[#lines + 1] = T(_("Downloaded: %1 (%2 in %3%4)"), res.downloaded, progressmod.mb(res.bytes),
                progressmod.duration(secs), secs > 0 and (", " .. progressmod.speed(res.bytes / secs)) or "")
        else
            lines[#lines + 1] = T(_("Downloaded: %1"), res.downloaded or 0)
        end
        lines[#lines + 1] = T(_("Already there: %1"), res.skipped or 0)
        local failed = res.failed or {}
        if #failed > 0 then
            lines[#lines + 1] = T(_("Failed: %1 (they will be retried next time)"), #failed)
            for i = 1, math.min(5, #failed) do
                lines[#lines + 1] = "• " .. tostring(failed[i].name) .. ": " .. tostring(failed[i].error)
            end
        end
        if #(res.removed or {}) > 0 then
            lines[#lines + 1] = T(_("Removed: %1"), #res.removed)
        end
        if (res.declined or 0) > 0 then
            lines[#lines + 1] = T(_("Left out (unticked in a preview): %1"), res.declined)
        end
        if res.waiting_removals then
            lines[#lines + 1] = T(_("%1 books could be removed: turn on “Preview before syncing” to review them."), res.waiting_removals)
        end
        if (res.positions or 0) > 0 then
            lines[#lines + 1] = T(_("Reading progress sent: %1 books"), res.positions)
        end
        if (res.pulled or 0) > 0 then
            lines[#lines + 1] = T(_("Newer places read on other devices: %1 books (offered when you open them)"), res.pulled)
        end
        if (res.statuses or 0) > 0 then lines[#lines + 1] = T(_("Reading status and ratings sent: %1 books"), res.statuses) end
        if res.status_unsupported then
            lines[#lines + 1] = _("This Library server is older and cannot take Did not finish or ratings; they are kept on the device and sent once it is updated.")
        end
        if (res.notes or 0) > 0 then lines[#lines + 1] = T(_("Highlights and notes sent: %1"), res.notes) end
        if (res.status_applied or 0) > 0 then lines[#lines + 1] = T(_("Reading status and ratings from the Library: %1 books"), res.status_applied) end
        if res.next_queued then
            lines[#lines + 1] = T(_("Next in series added to Read later: %1"), table.concat(res.next_queued, ", "))
        end
        if #(res.auto_removed or {}) > 0 then
            lines[#lines + 1] = T(_("Finished books removed: %1 (Library ▸ Removed books brings them back)"), #res.auto_removed)
            for i = 1, math.min(5, #res.auto_removed) do lines[#lines + 1] = "• " .. tostring(res.auto_removed[i]) end
        end
        if res.meta_paths and #res.meta_paths > 0 then
            lines[#lines + 1] = T(_("Covers and book info updated: %1"), #res.meta_paths)
        end
        if res.deferred then
            lines[#lines + 1] = T(_("Big books waiting for a trusted Wi-Fi network: %1"), res.deferred)
        end
        if (res.resumed or 0) > 0 then
            lines[#lines + 1] = T(_("Continued from where they were cut off: %1 books"), res.resumed)
        end
        if (res.conflicts or 0) > 0 then
            lines[#lines + 1] = T(_("Read here and on another device at different places: %1 books. Pick a place in Library ▸ Progress conflicts (or when you open them)."), res.conflicts)
        end
        local w = res.wish or {}
        if w.sent then lines[#lines + 1] = T(_("Wishlist: %1 books sent to the Library to find"), w.sent) end
        if w.unsupported then lines[#lines + 1] = _("Wishlist: this Library server cannot take wishes yet; they wait on the device.") end
        if w.refused == "admin" then lines[#lines + 1] = _("Wishlist: only an admin account can add to the Library's lists; the wishes wait on the device.") end
        if w.requested and w.sent then lines[#lines + 1] = T(_("Wishlist: %1 wishes sent to the Library for an admin to approve."), w.sent) end
        if w.error then lines[#lines + 1] = T(_("Wishlist not sent: %1 (tried again next sync)"), tostring(w.error)) end
        if res.wish_arrived then
            lines[#lines + 1] = T(_("Wished-for books now in the Library: %1"), table.concat(res.wish_arrived, ", "))
        end
        if res.update then lines[#lines + 1] = T(_("Library sync %1 is out: Library sync settings ▸ Update available."), res.update) end
        lines[#lines + 1] = T(_("Folder: %1"), cfg.base)
    end
    return table.concat(lines, "\n")
end

local function afterSync()
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if ok and FileManager.instance then FileManager.instance:onRefresh() end
    local b = Job.browser
    if b and b.menu then b:refreshMarks() end
end

--- Run the sync in a forked process so KOReader stays usable. Returns false if it cannot fork.
function LibrarySync:startJob(cfg)
    local ok_ffi, ffiutil = pcall(require, "ffi/util")
    if not ok_ffi or not ffiutil.runInSubProcess or not ffiutil.isSubProcessDone then return false end
    -- the place of the open book, kept in memory while reading: the sync sends it
    pcall(self.writePosition, self)
    if Job.plugin and Job.plugin ~= self then pcall(Job.plugin.writePosition, Job.plugin) end
    local progress_path, stop_path, result_path = jobPaths()
    os.remove(stop_path)
    os.remove(result_path)
    os.remove(progress_path)
    dlog.write("sync started", cfg.auto and "(automatic)" or "", cfg.push_only and "(push only)" or "")
    local pid = ffiutil.runInSubProcess(function()
        local last, stop = 0, false
        cfg.progress = function(text, _a, _b, tracker)
            local now = os.time()
            if now ~= last then
                last = now
                local snap = tracker and tracker:snapshot() or { phase = text }
                snap.text = text
                util.save_table(progress_path, snap)
                stop = lfs.attributes(stop_path, "mode") ~= nil
            end
            return not stop
        end
        local ok, res = pcall(sync.run, cfg)
        if not ok then res = { error = tostring(res), downloaded = 0, skipped = 0, failed = {} } end
        util.save_table(result_path, res)
    end)
    if not pid then return false end
    Job.pid = pid
    if not cfg.auto then
        if not (self:get("show_progress", true) and self:showStatus()) then
            notify(_("Library sync started in the background. Library sync settings ▸ Sync status shows its progress."))
        end
    end
    local function poll()
        if not ffiutil.isSubProcessDone(pid) then
            UIManager:scheduleIn(2, poll)
            return
        end
        local res = util.load_table(result_path)
            or { error = _("the sync process ended without a result"), downloaded = 0, skipped = 0, failed = {} }
        Job.pid = nil
        os.remove(stop_path)
        os.remove(progress_path)
        util.forget_cached()  -- the sync process wrote the state and catalog
        self:afterResult(cfg, res)
    end
    UIManager:scheduleIn(2, poll)
    return true
end

--- On-screen sync with a "tap to stop" progress message (setting "Sync in the background" off,
-- or when KOReader cannot start a background process).
function LibrarySync:runForeground(cfg)
    pcall(self.writePosition, self)
    if Job.plugin and Job.plugin ~= self then pcall(Job.plugin.writePosition, Job.plugin) end
    Trapper:wrap(function()
        Trapper:info(_("Library sync: reading the server…"))
        local last = 0
        cfg.progress = function(text, _a, _b, tracker)
            -- Trapper:info returns false when the user taps the message to stop.
            -- Throttled (every 3 seconds, gentle on e-ink): it is called for every received chunk.
            local now = os.time()
            if now - last < 3 then return true end
            last = now
            local body = tracker and progressmod.format(tracker:snapshot(), _) or text
            return Trapper:info(T(_("Library sync (tap to stop)\n%1"), body))
        end
        local ok, res = pcall(sync.run, cfg)
        if not ok then res = { error = tostring(res), failed = {} } end
        Trapper:clear()
        self:afterResult(cfg, res, true)
    end)
end

--- What happens when a sync ends (background or on screen): the sync preview when it asks for
-- one, else the summary, then collections and the open views are brought up to date.
function LibrarySync:afterResult(cfg, res, foreground)
    if Job.status_view then
        local v = Job.status_view
        Job.status_view = nil
        pcall(UIManager.close, UIManager, v)
    end
    dlog.write("sync finished:", res.error and ("error " .. tostring(res.error)) or "ok",
        "downloaded", res.downloaded, "failed", type(res.failed) == "table" and #res.failed or res.failed,
        "resumed", res.resumed or 0, "conflicts", res.conflicts or 0,
        "wish", res.wish and (res.wish.sent or res.wish.error or res.wish.refused or (res.wish.unsupported and "unsupported")) or "-",
        "update", res.update or "-")
    if type(res.failed) == "table" then
        for i, f in ipairs(res.failed) do
            if i > 5 then break end
            dlog.write("  failed:", tostring(f.name), tostring(f.error))
        end
    end
    if cfg.push_only then return end  -- sent quietly when a book was closed
    -- remember how fast this device downloads, for the estimates before the next sync
    local fetched = res.fetched_bytes or res.bytes or 0  -- resumed parts did not cross the network now
    if fetched >= 1048576 and (res.download_secs or 0) >= 5 then
        self:set("speed_bps", progressmod.blend_speed(self:get("speed_bps"), fetched / res.download_secs))
    end
    if res.confirm then
        if not cfg.auto then self:confirmStart(res) end
        afterSync()
        return
    end
    local ok_s, n_status = pcall(self.applyRemoteStatus, self)
    res.status_applied = ok_s and n_status or 0
    if res.meta_paths and #res.meta_paths > 0 then
        pcall(self.updateCoverBrowser, self, res.meta_paths)
    end
    if res.update and cfg.auto then
        notify(T(_("Library sync %1 is out. Library sync settings ▸ Update available."), res.update))
    end
    if cfg.auto and (res.conflicts or 0) > 0 then
        notify(T(_("Library: %1 books were read here and elsewhere. Pick a place in Library ▸ Progress conflicts."), res.conflicts))
    end
    if #(res.auto_removed or {}) > 0 and cfg.auto then
        notify(T(_("Library: removed %1 finished books. Library ▸ Removed books brings them back."), #res.auto_removed))
    end
    if res.preview then
        if cfg.auto then
            notify(T(_("Library: %1 books to download and %2 to remove are waiting. Open “Sync now” to review them."),
                res.preview_count or 0, res.preview_removals or 0))
        else
            self:showPreview(cfg)
        end
        afterSync()
        return
    end
    local quiet = not res.error and #(res.failed or {}) == 0
    if cfg.auto then
        -- automatic: a short note only when something happened
        if res.error then
            notify(T(_("Library auto-sync: %1"), res.error))
        elseif (res.downloaded or 0) > 0 then
            notify(T(_("Library: %1 new books downloaded."), res.downloaded))
        end
        local dq = res.device_queue
        if dq and ((dq.sent or 0) > 0 or (dq.removed or 0) > 0) then
            notify(T(_("Library: %1 books sent to this device, %2 removed."), dq.sent or 0, dq.removed or 0))
        end
    elseif foreground then
        UIManager:show(InfoMessage:new{ text = summary(res, cfg) })
    elseif quiet and (res.downloaded or 0) == 0 and not res.cancelled and #(res.removed or {}) == 0
        and #(res.auto_removed or {}) == 0 and not res.status_unsupported and not res.deferred
        and not res.update and (res.conflicts or 0) == 0 and not res.wish_arrived
        and not (res.device_queue and ((res.device_queue.sent or 0) > 0 or (res.device_queue.removed or 0) > 0))
        and not (res.wish and (res.wish.sent or res.wish.error or res.wish.refused or res.wish.unsupported)) then
        notify(_("Library sync: everything is already on the device."))
    else
        UIManager:show(InfoMessage:new{ text = summary(res, cfg), timeout = quiet and 6 or nil })
    end
    -- a push-only sync (on book close) changes no books: the collections stay as they are
    if self:get("collections", "off") ~= "off" and not res.error and not cfg.push_only then
        local ok, n = pcall(self.updateCollections, self, true)
        if ok and type(n) == "number" and n > 0 and not cfg.auto then
            notify(T(_("Library: %1 KOReader collections updated."), n))
        end
    end
    afterSync()
end

return LibrarySync
