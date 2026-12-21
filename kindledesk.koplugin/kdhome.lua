--[[--
Kindle Desk home screen: clock, Sync button, four app tiles and an "Up next" task preview.
The plugin (main.lua) passes itself as `desk` and supplies the actions.
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local _ = require("gettext")
local Screen = Device.screen

-- one tappable app tile
local Tile = InputContainer:extend{
    w = 0, h = 0, icon_file = nil, label = "", sub = "", callback = nil,
}

function Tile:init()
    local b = Size.border.thick
    self.dimen = Geom:new{ x = 0, y = 0, w = self.w, h = self.h }
    self.ges_events = { TapTile = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    local icon = math.floor(math.min(self.w, self.h) * 0.40)
    self[1] = FrameContainer:new{
        bordersize = b,
        radius = Size.radius.window * 2,
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = self.w - 2 * b, h = self.h - 2 * b },
            VerticalGroup:new{
                align = "center",
                IconWidget:new{ file = self.icon_file, width = icon, height = icon, alpha = true },
                VerticalSpan:new{ width = Screen:scaleBySize(12) },
                TextWidget:new{ text = self.label, face = Font:getFace("cfont", 26), bold = true },
                VerticalSpan:new{ width = Screen:scaleBySize(4) },
                TextWidget:new{
                    text = self.sub,
                    face = Font:getFace("cfont", 16),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                    max_width = self.w - Screen:scaleBySize(24),
                },
            },
        },
    }
end

function Tile:onTapTile()
    if self.callback then self.callback() end
    return true
end

-- a tappable line of text (Up next tasks)
local Row = InputContainer:extend{ w = 0, child = nil, callback = nil }

function Row:init()
    local size = self.child:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.w, h = size.h + Screen:scaleBySize(16) }
    self.ges_events = { TapRow = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    self[1] = FrameContainer:new{
        bordersize = 0, margin = 0, padding = 0,
        padding_top = Screen:scaleBySize(8), padding_bottom = Screen:scaleBySize(8),
        HorizontalGroup:new{ self.child, HorizontalSpan:new{ width = self.w - size.w } },
    }
end

function Row:onTapRow()
    if self.callback then self.callback() end
    return true
end

local Home = InputContainer:extend{
    desk = nil,
    covers_fullscreen = true,
}

function Home:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self:build()
end

function Home:build()
    local desk = self.desk
    local W, H = self.dimen.w, self.dimen.h
    local pad = Screen:scaleBySize(22)
    local gap = Screen:scaleBySize(16)
    local inner = W - 2 * pad

    -- header: clock + date on the left, buttons on the right
    local left = VerticalGroup:new{
        align = "left",
        TextWidget:new{ text = os.date("%H:%M"), face = Font:getFace("cfont", 54), bold = true },
        TextWidget:new{ text = os.date("%A, %d %B"), face = Font:getFace("cfont", 18), fgcolor = Blitbuffer.COLOR_DARK_GRAY },
    }
    local sync_btn = Button:new{
        text = _("Sync now"),
        bordersize = Size.border.thick,
        radius = Size.radius.button,
        padding = Screen:scaleBySize(10),
        text_font_size = 20,
        text_font_bold = true,
        show_parent = self,
        callback = function() desk:syncNow(function() self:refresh() end) end,
    }
    local close_btn = Button:new{
        icon = "close",
        icon_width = Screen:scaleBySize(34),
        bordersize = 0,
        show_parent = self,
        callback = function() self:onClose() end,
    }
    local right = HorizontalGroup:new{ align = "center", sync_btn, HorizontalSpan:new{ width = gap }, close_btn }
    local spacer = math.max(0, inner - left:getSize().w - right:getSize().w)
    local header = HorizontalGroup:new{ align = "center", left, HorizontalSpan:new{ width = spacer }, right }

    -- tiles
    local counts = desk:counts()
    local tw = math.floor((inner - gap) / 2)
    local th = math.floor(math.min(tw * 0.9, (H - 2 * pad) * 0.30))
    local function tile(icon, label, sub, cb)
        return Tile:new{ w = tw, h = th, icon_file = desk.path .. "/icons/" .. icon .. ".svg", label = label, sub = sub, callback = cb }
    end
    local last = desk:lastBookTitle()
    local grid = VerticalGroup:new{
        HorizontalGroup:new{
            tile("todo", _("To-do"), counts.open == 0 and _("All done") or (counts.open .. _(" left")), function() desk:showTodos() end),
            HorizontalSpan:new{ width = gap },
            tile("notes", _("Notes"), counts.notes .. (counts.notes == 1 and _(" note") or _(" notes")), function() desk:showNotes() end),
        },
        VerticalSpan:new{ width = gap },
        HorizontalGroup:new{
            tile("reader", _("Reader"), last and (_("Continue: ") .. last) or _("Open library"), function() desk:openReader(self) end),
            HorizontalSpan:new{ width = gap },
            tile("files", _("Files"), counts.files .. _(" from dashboard"), function() desk:openFiles(self) end),
        },
    }

    -- up next
    local upnext = VerticalGroup:new{ align = "left",
        Row:new{ w = inner, callback = function() desk:showTodos() end,
            child = TextWidget:new{ text = _("UP NEXT  ›  tap a task to tick it"), face = Font:getFace("cfont", 16), bold = true, fgcolor = Blitbuffer.COLOR_DARK_GRAY } },
    }
    local shown = 0
    for _i, t in ipairs(desk:openTodos()) do
        if shown == 4 then break end
        table.insert(upnext, Row:new{ w = inner,
            child = TextWidget:new{ text = "☐  " .. t.text, face = Font:getFace("cfont", 22), max_width = inner },
            callback = function() desk:edit("todos", t.id, { done = true }) end,
        })
        shown = shown + 1
    end
    if shown == 0 then
        table.insert(upnext, TextWidget:new{ text = _("Nothing on your list. Nice."), face = Font:getFace("cfont", 22), fgcolor = Blitbuffer.COLOR_DARK_GRAY })
    end

    local footer = TextWidget:new{
        text = _("Last sync: ") .. desk.state:readSetting("last_sync", _("never")),
        face = Font:getFace("cfont", 14),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }

    self[1] = FrameContainer:new{
        width = W, height = H,
        bordersize = 0, margin = 0, padding = pad,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            header,
            VerticalSpan:new{ width = gap },
            LineWidget:new{ dimen = Geom:new{ w = inner, h = Size.line.thick } },
            VerticalSpan:new{ width = gap * 2 },
            grid,
            VerticalSpan:new{ width = gap * 2 },
            upnext,
            VerticalSpan:new{ width = gap },
            footer,
        },
    }
end

function Home:refresh()
    self:build()
    UIManager:setDirty(self, "ui")
end

-- tick the clock once a minute, but only repaint while we're the top screen
function Home:tick()
    if UIManager:getTopmostVisibleWidget() == self then self:refresh() end
    UIManager:scheduleIn(60 - tonumber(os.date("%S")), self._tick)
end

function Home:onShow()
    self._tick = self._tick or function() self:tick() end
    UIManager:scheduleIn(60 - tonumber(os.date("%S")), self._tick)
    UIManager:setDirty(self, "full")
    return true
end

function Home:onClose()
    UIManager:close(self)
    return true
end

function Home:onCloseWidget()
    if self._tick then UIManager:unschedule(self._tick) end
    self.desk.home = nil
end

-- coming back from a menu or after a sync: counts may have changed
function Home:onResume() self:refresh() end

return Home
