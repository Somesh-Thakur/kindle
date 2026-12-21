--[[--
Kindle Desk: to-dos, sticky notes and file push, synced through a private GitHub repo
that the dashboard at someshthakur.tech/kindle also edits.

Config: kindledesk.json ({token, owner, repo}) at the Kindle drive root or in koreader/settings.
Merge rules match docs/merge.js: per item, higher rev wins, then newer `updated`; deletes are tombstones.
--]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local JSON = require("json")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local mime = require("mime")
local socket = require("socket")
local socketutil = require("socketutil")
local _ = require("gettext")

local FILES_DIR = "/mnt/us/documents/KindleDesk"
local LOCK_DIR = "/mnt/us/lockscreen"
local CONFIG_PATHS = { "/mnt/us/kindledesk.json", DataStorage:getSettingsDir() .. "/kindledesk.json" }

-- ---------- merge (keep in step with docs/merge.js) ----------
local function toList(x)
    local out = {}
    if type(x) == "table" then
        for _i, v in pairs(x) do
            if type(v) == "table" and v.id then table.insert(out, v) end
        end
    end
    return out
end

local function newer(a, b)
    local ra, rb = a.rev or 0, b.rev or 0
    if ra ~= rb then return ra > rb and a or b end
    return (a.updated or 0) >= (b.updated or 0) and a or b
end

local function merge(local_items, remote_items)
    local by_id = {}
    for _i, it in ipairs(toList(remote_items)) do by_id[it.id] = it end
    for _i, it in ipairs(toList(local_items)) do
        local r = by_id[it.id]
        by_id[it.id] = r and newer(it, r) or it
    end
    local out = {}
    for _i, v in pairs(by_id) do table.insert(out, v) end
    table.sort(out, function(a, b) return (a.created or 0) < (b.created or 0) end)
    return out
end

-- true when merged adds nothing to remote (so no write is needed)
local function sameAs(merged, remote_items)
    local r = {}
    local n = 0
    for _i, it in ipairs(toList(remote_items)) do r[it.id] = it; n = n + 1 end
    if n ~= #merged then return false end
    for _i, it in ipairs(merged) do
        local o = r[it.id]
        if not o or o.rev ~= it.rev or o.updated ~= it.updated then return false end
    end
    return true
end

local function now_ms() return os.time() * 1000 end
local function uid() return string.format("%x%04x", os.time(), math.random(0, 0xffff)) end
local function urlpath(s)
    return (s:gsub("[^%w%-%._~/]", function(c) return string.format("%%%02X", c:byte()) end))
end

-- ---------- plugin ----------
local KindleDesk = WidgetContainer:extend{
    name = "kindledesk",
    is_doc_only = false,
}

function KindleDesk:init()
    math.randomseed(os.time())
    self.state = LuaSettings:open(DataStorage:getSettingsDir() .. "/kindledesk_state.lua")
    self.ui.menu:registerToMainMenu(self)
    Dispatcher:registerAction("kindledesk_home", { category = "none", event = "KindleDeskHome", title = _("Kindle Desk home screen"), general = true })
    UIManager:nextTick(function()
        self:applyLockscreen()
        self:bindHomeGesture()
        -- the file browser opens at start-up and whenever a book is closed: land on home instead
        if KindleDesk._skip_home_once then
            KindleDesk._skip_home_once = nil
        elseif not self.ui.document and self.state:readSetting("home_on_start", true) then
            self:showHome()
        end
    end)
end

function KindleDesk:onKindleDeskHome()
    self:showHome()
    return true
end

-- one-time: tap the top-left corner (in a book or the file browser) to open home
function KindleDesk:bindHomeGesture()
    local g = self.ui.gestures
    if self.state:readSetting("gesture_set") or not (g and g.data) then return end
    for _i, mode in ipairs({ "gesture_reader", "gesture_fm" }) do
        g.data[mode] = g.data[mode] or {}
        g.data[mode].tap_top_left_corner = { kindledesk_home = true }
    end
    g.updated = true
    g:onFlushSettings()
    self.state:saveSetting("gesture_set", true)
    self.state:flush()
end

-- images dropped in <Kindle drive>/lockscreen become the sleep screen (random pick if several)
function KindleDesk:applyLockscreen()
    if lfs.attributes(LOCK_DIR, "mode") ~= "directory" then return end
    local has_image = false
    for f in lfs.dir(LOCK_DIR) do
        if f:lower():match("%.png$") or f:lower():match("%.jpe?g$") then has_image = true break end
    end
    if not has_image then return end
    G_reader_settings:saveSetting("screensaver_type", "random_image")
    G_reader_settings:saveSetting("screensaver_dir", LOCK_DIR)
    G_reader_settings:makeFalse("screensaver_show_message")
    G_reader_settings:makeTrue("screensaver_rotate_auto_for_best_fit")
end

-- ---------- home screen ----------
function KindleDesk:showHome()
    if self.home then return end
    self.home = require("kdhome"):new{ desk = self }
    UIManager:show(self.home)
end

function KindleDesk:openTodos()
    local out = {}
    for _i, t in ipairs(self:items("todos")) do
        if not t.deleted and not t.done then table.insert(out, t) end
    end
    return out
end

function KindleDesk:counts()
    local notes = 0
    for _i, n in ipairs(self:items("notes")) do
        if not n.deleted then notes = notes + 1 end
    end
    local files = 0
    for _i in pairs(self.state:readSetting("files", {})) do files = files + 1 end
    return { open = #self:openTodos(), notes = notes, files = files }
end

function KindleDesk:lastBookTitle()
    local f = G_reader_settings:readSetting("lastfile")
    if not f or lfs.attributes(f, "mode") ~= "file" then return end
    return (f:match("([^/]+)$") or f):gsub("%.[^.]+$", ""):gsub("_B0%w+$", "")
end

function KindleDesk:openReader(home)
    local f = G_reader_settings:readSetting("lastfile")
    if home then home:onClose() end
    if self.ui.document then return end -- a book is already open underneath
    if f and lfs.attributes(f, "mode") == "file" then
        require("apps/reader/readerui"):showReader(f)
    end
end

function KindleDesk:openFiles(home)
    if home then home:onClose() end
    local FileManager = require("apps/filemanager/filemanager")
    if lfs.attributes(FILES_DIR, "mode") ~= "directory" then lfs.mkdir(FILES_DIR) end
    if FileManager.instance then
        FileManager.instance.file_chooser:changeToPath(FILES_DIR)
    else
        KindleDesk._skip_home_once = true -- we asked for the folder, not home
        if self.ui.document then self.ui:onClose() end
        FileManager:showFiles(FILES_DIR)
    end
end

function KindleDesk:loadConfig()
    for _i, p in ipairs(CONFIG_PATHS) do
        local f = io.open(p, "r")
        if f then
            local ok, cfg = pcall(JSON.decode, f:read("*a"))
            f:close()
            if ok and type(cfg) == "table" and cfg.token and cfg.owner and cfg.repo then return cfg end
            logger.warn("KindleDesk: bad config at", p)
        end
    end
end

function KindleDesk:items(kind) return toList(self.state:readSetting(kind, {})) end
function KindleDesk:setItems(kind, list)
    self.state:saveSetting(kind, list)
    self.state:flush()
end

-- ---------- GitHub API ----------
-- returns code, body-string (or filepath when downloading)
function KindleDesk:api(method, path, body, filepath)
    local cfg = self.cfg
    local sink = {}
    local req = {
        method = method,
        url = string.format("https://api.github.com/repos/%s/%s/contents/%s", cfg.owner, cfg.repo, urlpath(path)),
        headers = {
            ["Authorization"] = "Bearer " .. cfg.token,
            ["Accept"] = filepath and "application/vnd.github.raw" or "application/vnd.github+json",
            ["User-Agent"] = "KindleDesk-KOReader",
            ["X-GitHub-Api-Version"] = "2022-11-28",
        },
    }
    if body then
        req.source = ltn12.source.string(body)
        req.headers["Content-Type"] = "application/json"
        req.headers["Content-Length"] = tostring(#body)
    end
    local fh
    if filepath then
        fh = io.open(filepath, "wb")
        if not fh then return nil, "cannot write " .. filepath end
        req.sink = ltn12.sink.file(fh) -- closes fh when done
        socketutil:set_timeout(30, 900) -- up to 50 MB on slow Kindle Wi-Fi
    else
        req.sink = ltn12.sink.table(sink)
        socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    end
    local code, headers, status = socket.skip(1, http.request(req))
    socketutil:reset_timeout()
    if headers == nil then
        logger.warn("KindleDesk: network error", path, status or code)
        return nil, "network error"
    end
    return code, table.concat(sink)
end

function KindleDesk:getJSON(path)
    local code, body = self:api("GET", path)
    if code == 404 then return {}, nil end
    if code ~= 200 then error(string.format("GitHub %s on %s", tostring(code), path)) end
    local meta = JSON.decode(body)
    local content = mime.unb64((meta.content or ""):gsub("%s", "")) or ""
    local data = content ~= "" and JSON.decode(content) or {}
    return toList(data.items), meta.sha
end

function KindleDesk:syncKind(kind)
    for _i = 1, 4 do
        local remote, sha = self:getJSON(kind .. ".json")
        local merged = merge(self:items(kind), remote)
        self:setItems(kind, merged)
        if sameAs(merged, remote) then return end
        local payload = { message = "kindle: update " .. kind, content = mime.b64(JSON.encode({ items = merged })) }
        if sha then payload.sha = sha end
        local code = self:api("PUT", kind .. ".json", JSON.encode(payload))
        if code == 200 or code == 201 then return end
        if code ~= 409 and code ~= 422 then error(string.format("GitHub %s saving %s", tostring(code), kind)) end
        -- the dashboard wrote in between: re-fetch and merge again
    end
end

function KindleDesk:syncFiles()
    local code, body = self:api("GET", "files")
    local remote = {}
    if code == 200 then
        for _i, f in ipairs(JSON.decode(body)) do
            if f.type == "file" and f.name ~= ".keep" then remote[f.name] = f.sha end
        end
    elseif code ~= 404 then -- 404 = no files folder; anything else is an error, so delete nothing
        error(string.format("GitHub %s listing files", tostring(code)))
    end
    if lfs.attributes(FILES_DIR, "mode") ~= "directory" then lfs.mkdir(FILES_DIR) end
    local known = self.state:readSetting("files", {})
    local got, removed = 0, 0
    for name, sha in pairs(remote) do
        local dest = FILES_DIR .. "/" .. name
        if known[name] ~= sha or lfs.attributes(dest, "mode") ~= "file" then
            local c = self:api("GET", "files/" .. name, nil, dest .. ".part")
            if c == 200 then
                os.remove(dest)
                os.rename(dest .. ".part", dest)
                known[name] = sha
                got = got + 1
            else
                os.remove(dest .. ".part")
                logger.warn("KindleDesk: download failed", name, c)
            end
        end
    end
    for name in pairs(known) do
        if not remote[name] then -- deleted on the dashboard
            os.remove(FILES_DIR .. "/" .. name)
            known[name] = nil
            removed = removed + 1
        end
    end
    self.state:saveSetting("files", known)
    self.state:flush()
    if got > 0 or removed > 0 then
        local FileManager = require("apps/filemanager/filemanager")
        if FileManager.instance then FileManager.instance:onRefresh() end
    end
    return got, removed
end

-- quiet = no popups unless something failed
function KindleDesk:sync(quiet)
    self.cfg = self:loadConfig()
    if not self.cfg then
        if not quiet then
            UIManager:show(InfoMessage:new{ text = _("kindledesk.json not found.\nDownload it from the dashboard and copy it to the top of the Kindle drive.") })
        end
        return
    end
    local ok, err = pcall(function()
        self:syncKind("todos")
        self:syncKind("notes")
        self:syncFiles()
    end)
    self.state:saveSetting("last_sync", os.date("%d %b %H:%M"))
    self.state:flush()
    self:refreshViews()
    if not ok then
        logger.warn("KindleDesk: sync failed", err)
        if not quiet then UIManager:show(InfoMessage:new{ text = _("Sync failed: ") .. tostring(err) }) end
    elseif not quiet then
        UIManager:show(InfoMessage:new{ text = _("Synced ✓"), timeout = 2 })
    end
end

function KindleDesk:syncNow(after)
    NetworkMgr:runWhenOnline(function()
        local msg = InfoMessage:new{ text = _("Syncing…") }
        UIManager:show(msg)
        UIManager:forceRePaint()
        UIManager:close(msg)
        self:sync(false)
        if after then after() end
    end)
end

-- after a local edit: push right away if Wi-Fi is up, otherwise it goes out on the next sync
function KindleDesk:syncSoon()
    if NetworkMgr:isConnected() then
        UIManager:unschedule(self._quietSync)
        self._quietSync = self._quietSync or function() self:sync(true) end
        UIManager:scheduleIn(2, self._quietSync)
    end
end

function KindleDesk:onNetworkConnected() self:syncSoon() end

-- ---------- editing ----------
function KindleDesk:add(kind, fields)
    local list = self:items(kind)
    local t = now_ms()
    local it = { id = uid(), rev = 1, created = t, updated = t }
    for k, v in pairs(fields) do it[k] = v end
    table.insert(list, it)
    self:setItems(kind, list)
    self:refreshViews()
    self:syncSoon()
end

function KindleDesk:edit(kind, id, patch)
    local list = self:items(kind)
    for _i, it in ipairs(list) do
        if it.id == id then
            for k, v in pairs(patch) do it[k] = v end
            it.rev = (it.rev or 0) + 1
            it.updated = now_ms()
        end
    end
    self:setItems(kind, list)
    self:refreshViews()
    self:syncSoon()
end

function KindleDesk:askText(title, text, on_save, multiline, on_delete)
    local dlg
    local row = {
        { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
        { text = _("Save"), is_enter_default = not multiline, callback = function()
            local v = dlg:getInputText()
            UIManager:close(dlg)
            on_save(v)
        end },
    }
    if on_delete then
        table.insert(row, 1, { text = _("Delete"), callback = function() UIManager:close(dlg); on_delete() end })
    end
    dlg = InputDialog:new{
        title = title,
        input = text or "",
        allow_newline = multiline or false,
        fullscreen = multiline or false,
        buttons = { row },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- ---------- views ----------
function KindleDesk:makeMenu(title, on_left)
    local menu
    menu = Menu:new{
        title = title,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        title_bar_left_icon = "appbar.menu",
        onLeftButtonTap = on_left,
        onMenuSelect = function(_m, item) if item.callback then item.callback() end return true end,
        onMenuHold = function(_m, item) if item.hold_callback then item.hold_callback() end return true end,
    }
    return menu
end

function KindleDesk:todoItems()
    local out = { { text = _("+ Add task"), callback = function()
        self:askText(_("New task"), "", function(v)
            v = v:gsub("^%s+", ""):gsub("%s+$", "")
            if v ~= "" then self:add("todos", { text = v, done = false }) end
        end)
    end } }
    local open, done = {}, {}
    for _i, t in ipairs(self:items("todos")) do
        if not t.deleted then table.insert(t.done and done or open, t) end
    end
    for _i, group in ipairs({ open, done }) do
        for _i, t in ipairs(group) do
            table.insert(out, {
                text = (t.done and "☑  " or "☐  ") .. (t.text or ""),
                dim = t.done or nil,
                callback = function() self:edit("todos", t.id, { done = not t.done }) end,
                hold_callback = function() self:todoItemDialog(t) end,
            })
        end
    end
    return out
end

function KindleDesk:todoItemDialog(t)
    local dlg
    dlg = ButtonDialog:new{
        title = t.text,
        buttons = {
            { { text = _("Edit"), callback = function()
                UIManager:close(dlg)
                self:askText(_("Edit task"), t.text, function(v)
                    if v:match("%S") then self:edit("todos", t.id, { text = v }) end
                end)
            end } },
            { { text = _("Delete"), callback = function()
                UIManager:close(dlg)
                self:edit("todos", t.id, { deleted = true })
            end } },
        },
    }
    UIManager:show(dlg)
end

function KindleDesk:showTodos()
    local menu = self:makeMenu(_("To-do · ") .. os.date("%a %d %b"), function()
        local dlg
        dlg = ButtonDialog:new{
            buttons = {
                { { text = _("Clear completed (new day)"), callback = function()
                    UIManager:close(dlg)
                    UIManager:show(ConfirmBox:new{
                        text = _("Remove all ticked tasks?"),
                        ok_text = _("Clear"),
                        ok_callback = function()
                            for _i, t in ipairs(self:items("todos")) do
                                if t.done and not t.deleted then self:edit("todos", t.id, { deleted = true }) end
                            end
                        end,
                    })
                end } },
                { { text = _("Sync now"), callback = function() UIManager:close(dlg); self:syncNow() end } },
            },
        }
        UIManager:show(dlg)
    end)
    self.todo_menu = menu
    menu.close_callback = function() UIManager:close(menu); self.todo_menu = nil end
    menu:switchItemTable(nil, self:todoItems())
    UIManager:show(menu)
    self:syncSoon()
end

function KindleDesk:noteItems()
    local out = { { text = _("+ New note"), callback = function()
        self:askText(_("New note"), "", function(v)
            if v:match("%S") then self:add("notes", { text = v, color = "#fff3a8" }) end
        end, true)
    end } }
    for _i, n in ipairs(self:items("notes")) do
        if not n.deleted then
            local first = (n.text or ""):match("[^\n]*"):sub(1, 120)
            table.insert(out, {
                text = "•  " .. (first ~= "" and first or _("(empty)")),
                callback = function()
                    self:askText(_("Sticky note"), n.text, function(v)
                        if v ~= n.text then self:edit("notes", n.id, { text = v }) end
                    end, true, function()
                        UIManager:show(ConfirmBox:new{
                            text = _("Delete this note?"),
                            ok_text = _("Delete"),
                            ok_callback = function() self:edit("notes", n.id, { deleted = true }) end,
                        })
                    end)
                end,
            })
        end
    end
    return out
end

function KindleDesk:showNotes()
    local menu = self:makeMenu(_("Sticky notes"), function() self:syncNow() end)
    self.note_menu = menu
    menu.close_callback = function() UIManager:close(menu); self.note_menu = nil end
    menu:switchItemTable(nil, self:noteItems())
    UIManager:show(menu)
    self:syncSoon()
end

function KindleDesk:refreshViews()
    if self.todo_menu then self.todo_menu:switchItemTable(nil, self:todoItems(), -1) end
    if self.note_menu then self.note_menu:switchItemTable(nil, self:noteItems(), -1) end
    if self.home then self.home:refresh() end
end

function KindleDesk:addToMainMenu(menu_items)
    menu_items.kindledesk = {
        text = _("Kindle Desk"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Home screen"), callback = function() self:showHome() end },
            {
                text = _("Open home screen when KOReader starts"),
                checked_func = function() return self.state:readSetting("home_on_start", true) end,
                callback = function()
                    self.state:saveSetting("home_on_start", not self.state:readSetting("home_on_start", true))
                    self.state:flush()
                end,
                separator = true,
            },
            { text = _("To-do list"), callback = function() self:showTodos() end },
            { text = _("Sticky notes"), callback = function() self:showNotes() end },
            { text = _("Sync now (files, to-dos, notes)"), callback = function() self:syncNow() end },
            {
                text_func = function()
                    return _("Last sync: ") .. self.state:readSetting("last_sync", _("never"))
                end,
                enabled = false,
                separator = true,
            },
            {
                text = _("Open KindleDesk folder"),
                callback = function()
                    local FileManager = require("apps/filemanager/filemanager")
                    if lfs.attributes(FILES_DIR, "mode") ~= "directory" then lfs.mkdir(FILES_DIR) end
                    if FileManager.instance then
                        FileManager.instance.file_chooser:changeToPath(FILES_DIR)
                    else
                        FileManager:showFiles(FILES_DIR)
                    end
                end,
            },
        },
    }
end

return KindleDesk
