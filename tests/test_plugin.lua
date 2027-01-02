-- PC-side plugin tests: load the real plugin main.lua with KOReader stubs.
-- Run via run_lua_tests.py (lupa). Globals in: __PLUGIN_PATH, __PLUGIN_DIR.
-- Globals out: _RESULTS (string), _FAILURES (number).

local records = {
    shown = {},
    shown_refresh = {},
    classes = {},
    font_calls = {},
    actions = {},
    qa = {},
    logs = {},
    http_requests = {},
    menu_registered = false,
}
_G.__records = records
_G.__fixture = nil
_G.__http_ok = true

local function make_class(name)
    local cls = { _class_name = name }
    cls.__index = cls
    function cls:extend(def)
        local sub = { _class_name = name }
        sub.__index = sub
        for k, v in pairs(def or {}) do
            sub[k] = v
        end
        setmetatable(sub, { __index = self })
        return sub
    end
    function cls:new(props)
        local o = {}
        setmetatable(o, { __index = self })
        for k, v in pairs(props or {}) do
            o[k] = v
        end
        o._class_name = self._class_name
        records.classes[#records.classes + 1] = o
        if self.init then
            self.init(o)
        end
        return o
    end
    return cls
end

local WidgetContainer = make_class("WidgetContainer")
function WidgetContainer:registerToMainMenu()
    records.menu_registered = true
end

local InfoMessage = make_class("InfoMessage")
local Menu = make_class("Menu")
local VerticalGroup = make_class("VerticalGroup")
local CenterContainer = make_class("CenterContainer")
local FrameContainer = make_class("FrameContainer")
function FrameContainer:getSize()
    local child = self[1]:getSize()
    local edge = 2 * ((self.padding or 0) + (self.bordersize or 0))
    return { w = child.w + edge, h = child.h + edge }
end
local ButtonTable = make_class("ButtonTable")

local ScrollTextWidget = make_class("ScrollTextWidget")
ScrollTextWidget.init = function(self)
    self.text_widget = { dialog = self.dialog }
end

local TextWidget = make_class("TextWidget")
TextWidget.getSize = function(self)
    return { w = #(tostring(self.text or "")) * 9, h = 20 }
end
local TextBoxWidget = make_class("TextBoxWidget")
TextBoxWidget.getTextHeight = function(self)
    return 100
end
TextBoxWidget.getSize = function(self)
    return { w = self.width or 0, h = 100 }
end
local HorizontalGroup = make_class("HorizontalGroup")
local HorizontalSpan = make_class("HorizontalSpan")
local VerticalSpan = make_class("VerticalSpan")
local LineWidget = make_class("LineWidget")
local ImageWidget = make_class("ImageWidget")
local InputContainer = make_class("InputContainer")
function InputContainer:init()
    self.key_events = {}
end
local GestureRange = make_class("GestureRange")
local Geom = make_class("Geom")

local MultiInputDialog = make_class("MultiInputDialog")
MultiInputDialog.onShowKeyboard = function(self) end
MultiInputDialog.getFields = function(self)
    return self._fields or {}
end

local ScreenStub = {
    getWidth = function() return 1236 end,
    getHeight = function() return 1648 end,
    getSize = function() return { x = 0, y = 0, w = 1236, h = 1648 } end,
    scaleBySize = function(_, n) return n * 2 end,
}

local UIManagerStub = {}
function UIManagerStub:show(w, refresh)
    records.shown[#records.shown + 1] = w
    records.shown_refresh[#records.shown_refresh + 1] = refresh or false
end
function UIManagerStub:close(w)
    for i = #records.shown, 1, -1 do
        if records.shown[i] == w then
            table.remove(records.shown, i)
        end
    end
end
function UIManagerStub:scheduleIn(_, fn)
    fn()
end
function UIManagerStub:forceRePaint() end
function UIManagerStub:getTopWidget()
    return records.shown[#records.shown]
end

local gettext_stub = setmetatable({}, {
    __call = function(_, s) return s end,
})
gettext_stub.gettext = function(s) return s end

local http_stub = { TIMEOUT = 30 }
http_stub.request = function(req)
    local body = nil
    if req.source then
        body = req.source()
    end
    _G.__last_http_url = req.url
    records.http_requests[#records.http_requests + 1] = {
        auth = req.headers.Authorization, redirect = req.redirect, url = req.url, method = req.method, body = body, proxy = req.proxy,
    }
    if _G.__http_refuse_first and not _G.__http_refused_done then
        _G.__http_refused_done = true
        return nil, "connection refused"
    end
    if _G.__http_ok then
        req.sink("chunk")
        return 1, _G.__http_code or 200
    end
    return nil, "timeout"
end

local ltn12_stub = {
    sink = {
        table = function(t)
            return function(chunk)
                if chunk then t[#t + 1] = chunk end
            end
        end,
    },
    source = {
        string = function(s)
            return function() return s end
        end,
    },
}

local json_stub = {
    decode = function(s)
        if _G.__fixture_fn then
            local fixture = _G.__fixture_fn(_G.__last_http_url or "")
            if fixture == nil then
                return nil, "fixture decode error"
            end
            return fixture
        end
        if _G.__fixture == nil then
            return nil, "fixture decode error"
        end
        return _G.__fixture
    end,
    encode = function(t) return "{}" end,
}

local font_stub = {
    getFace = function(_, name, size)
        records.font_calls[#records.font_calls + 1] = { name = name, size = size }
        return { font = name, size = size, orig_size = size }
    end,
}

local dispatcher_stub = {
    registerAction = function(_, name, def)
        records.actions[name] = def
    end,
}

local logger_stub = {
    warn = function(...)
        local parts = {}
        for i = 1, select("#", ...) do
            parts[#parts + 1] = tostring((select(i, ...)))
        end
        records.logs[#records.logs + 1] = table.concat(parts, " ")
    end,
    dbg = function() end,
    info = function() end,
}

local qa_stub = {
    register = function(desc)
        records.qa[desc.id] = desc
    end,
}

local preloads = {
    ["ui/size"] = { border = { window = 3 }, padding = { fullscreen = 32 } },
    ["ui/widget/container/widgetcontainer"] = WidgetContainer,
    ["ui/uimanager"] = UIManagerStub,
    ["ui/widget/infomessage"] = InfoMessage,
    ["ui/widget/menu"] = Menu,
    ["ui/widget/multiinputdialog"] = MultiInputDialog,
    ["ui/widget/scrolltextwidget"] = ScrollTextWidget,
    ["ui/widget/textboxwidget"] = TextBoxWidget,
    ["ui/widget/textwidget"] = TextWidget,
    ["ui/widget/horizontalgroup"] = HorizontalGroup,
    ["ui/widget/horizontalspan"] = HorizontalSpan,
    ["ui/widget/verticalspan"] = VerticalSpan,
    ["ui/widget/linewidget"] = LineWidget,
    ["ui/widget/imagewidget"] = ImageWidget,
    ["ui/widget/container/inputcontainer"] = InputContainer,
    ["ui/gesturerange"] = GestureRange,
    ["ui/geometry"] = Geom,
    ["ui/widget/buttontable"] = ButtonTable,
    ["ui/widget/verticalgroup"] = VerticalGroup,
    ["ui/widget/container/centercontainer"] = CenterContainer,
    ["ui/widget/container/framecontainer"] = FrameContainer,
    ["ui/widget/container/underlinecontainer"] = FrameContainer,
    ["device"] = {
        screen = ScreenStub,
        hasKeys = function(self) return self.keys end,
        hasDPad = function(self) return self.dpad end,
        input = { group = { PgFwd = { "RPgFwd", "LPgFwd" },
            PgBack = { "RPgBack", "LPgBack" }, Back = { "Back" } } },
    },
    ["ui/font"] = font_stub,
    ["dispatcher"] = dispatcher_stub,
    ["logger"] = logger_stub,
    ["socket.http"] = http_stub,
    ["ltn12"] = ltn12_stub,
    ["json"] = json_stub,
    ["gettext"] = gettext_stub,
    ["ffi/blitbuffer"] = { COLOR_WHITE = 1, COLOR_BLACK = 0, COLOR_GRAY_D = 221 },
    ["features/sui_quickactions"] = qa_stub,
}
for name, mod in pairs(preloads) do
    package.preload[name] = function()
        return mod
    end
end

-- ---------------------------------------------------------------- tests ----
local failures = 0
local lines = {}
local function check(name, cond, extra)
    if cond then
        lines[#lines + 1] = "PASS " .. name
    else
        failures = failures + 1
        lines[#lines + 1] = "FAIL " .. name .. (extra and (" -- " .. tostring(extra)) or "")
    end
end

local function last_of_class(name)
    for i = #records.classes, 1, -1 do
        if records.classes[i]._class_name == name then
            return records.classes[i]
        end
    end
    return nil
end

local function count_of_class(name)
    local n = 0
    for _, o in ipairs(records.classes) do
        if o._class_name == name then
            n = n + 1
        end
    end
    return n
end

local function last_infomessage_text()
    local m = last_of_class("InfoMessage")
    return m and tostring(m.text) or ""
end

local Agent = dofile(_G.__PLUGIN_PATH)
Agent.path = _G.__PLUGIN_DIR
Agent.ui = {
    menu = {
        registerToMainMenu = function()
            records.menu_registered = true
        end,
    },
}
Agent:init()

check("T1a menu registered", records.menu_registered == true)
local act = records.actions["kindle_agent_open"]
check("T1b dispatcher action kindle_agent_open", act ~= nil and act.event == "KindleAgentOpen", act and act.event)
local qa = records.qa["kindle_agent_open"]
check("T1c SimpleUI QA registered with icon", qa ~= nil and qa.icon == "nerd:EB30" and qa.kind == "dialog"
    and type(qa.execute) == "function", qa and tostring(qa.icon))

-- T2: custom sidebar builds tappable rows (project folder + thread rows)
local function rows_since(idx)
    local rows = {}
    for i = idx + 1, #records.classes do
        local o = records.classes[i]
        if o._class_name == "InputContainer" and o.onTap and not o.buttonLabel and not o.searchRow then
            rows[#rows + 1] = o
        end
    end
    return rows
end
local row_test = {}
function row_test.has_text(w, substr, depth, seen)
    if type(w) ~= "table" then return false end
    depth = depth or 0
    if depth > 16 then return false end
    seen = seen or {}
    if seen[w] then return false end
    seen[w] = true
    if type(w.text) == "string" and w.text:find(substr, 1, true) then return true end
    for _, v in pairs(w) do
        if type(v) == "table" and row_test.has_text(v, substr, depth + 1, seen) then return true end
    end
    return false
end
function row_test.has_image(w, needle, depth, seen)
    if type(w) ~= "table" then return false end
    depth = depth or 0
    if depth > 16 then return false end
    seen = seen or {}
    if seen[w] then return false end
    seen[w] = true
    if w._class_name == "ImageWidget" and type(w.file) == "string"
        and (not needle or w.file:find(needle, 1, true)) then
        return true
    end
    for _, v in pairs(w) do
        if type(v) == "table" and row_test.has_image(v, needle, depth + 1, seen) then return true end
    end
    return false
end
function row_test.block_lines(row)
    local content = row and (row.row_child or row[1])
    local inner = content and content[1]
    if inner and inner._class_name == "VerticalGroup" then
        return inner
    end
    return nil
end
function row_test.find_row(rows, substr)
    for _, r in ipairs(rows) do
        if row_test.has_text(r, substr) then return r end
    end
    return nil
end

local function textbox_with(substr, since)
    for i = #records.classes, (since or 0) + 1, -1 do
        local o = records.classes[i]
        if (o._class_name == "TextBoxWidget" or o._class_name == "TextWidget") and type(o.text) == "string"
            and o.text:find(substr, 1, true) then
            return o
        end
    end
    return nil
end
Agent._sidebarPage = 1
_G.__fixture = {
    threads = {
        { threadId = "t1", title = "Test One", status = "completed", model = "m1", waitingForInput = false },
        { threadId = "t2", title = "Waiting Thread", status = "running", model = "m2", waitingForInput = true },
    },
}
local rec_before2 = #records.classes
Agent:showThreads()
local srows = rows_since(rec_before2)
check("T2a sidebar rows built (2 per-chat thread blocks)", #srows >= 2, "rows=" .. #srows)
check("T2b sidebar widget recorded", Agent._sidebarWidget ~= nil)
check("T2c thread titles present", textbox_with("Test One") ~= nil and textbox_with("Waiting Thread") ~= nil)
check("Unknown wait is not called an approval", textbox_with("Waiting") ~= nil)
check("T2e per-chat project line present", textbox_with("No project") ~= nil)
local entries2 = Agent._sidebarEntries or {}
local e_kinds = {}
for _, e in ipairs(entries2) do
    e_kinds[#e_kinds + 1] = e.kind
end
check("T2f entries are plain threads (no project folders)", e_kinds[1] == "thread" and e_kinds[2] == "thread"
    and e_kinds[3] == nil, table.concat(e_kinds, ","))
check("T2h separator line built between chats (not inside a chat)", count_of_class("LineWidget") >= 1,
    "lines=" .. count_of_class("LineWidget"))
check("T2i provider icon widgets built for thread rows", count_of_class("ImageWidget") >= 2,
    "icons=" .. count_of_class("ImageWidget"))
do
    local single_row = row_test.find_row(srows, "Test One")
    local single_lines = row_test.block_lines(single_row)
    check("T2j single-machine row keeps provider icons on the title line",
        single_row ~= nil and single_row.dimen ~= nil and single_row.dimen.h == 140
        and single_lines ~= nil and #single_lines == 3
        and single_lines[3] and single_lines[3]._class_name == "HorizontalGroup"
        and row_test.has_text(single_lines[3], "Test One")
        and row_test.has_image(single_lines[3])
        and not row_test.has_image(single_row, "ui-machine.png"),
        single_row and ("h=" .. tostring(single_row.dimen and single_row.dimen.h)
            .. " lines=" .. tostring(single_lines and #single_lines)) or "row missing")
end

-- T2b: tapping the Test One block (1st SidebarRow) opens its thread
_G.__fixture = {
    thread = { title = "Test One", status = "completed", model = "m1" },
    messages = {
        { role = "user", text = "hi" },
        { role = "assistant", text = "hello" },
    },
    page = 1,
    pages = 1,
}
local boxes_before = count_of_class("TextBoxWidget")
if srows[1] and srows[1].onTapSelect then
    srows[1]:onTapSelect()
end
check("T2g row tap opens thread screen", count_of_class("TextBoxWidget") > boxes_before,
    "textbox count " .. count_of_class("TextBoxWidget"))

-- T3: list failure shows persistent error InfoMessage
_G.__http_ok = false
Agent:showThreads()
check("T3 list http failure shows error", last_infomessage_text():find("connection failed", 1, true) ~= nil,
    last_infomessage_text())
_G.__http_ok = true

-- T4: thread screen invariants (the three device crashes)
_G.__fixture = {
    thread = { title = "Test One", status = "completed", model = "m1" },
    messages = {
        { role = "user", text = "hi" },
        { role = "assistant", text = "hello" },
    },
    page = 1,
    pages = 1,
}
Agent:showThread("t1")
local frame = last_of_class("FrameContainer")
local btable = last_of_class("ButtonTable")
local boxes = count_of_class("TextBoxWidget")
check("T4a textbox blocks created", boxes > 0, "boxes=" .. boxes)
local function find_box(text)
    for i = #records.classes, 1, -1 do
        local o = records.classes[i]
        if (o._class_name == "TextBoxWidget" or o._class_name == "TextWidget") and o.text == text then
            return o
        end
    end
    return nil
end
local hello_box = find_box("hello")
local hi_box = find_box("hi")
-- R11 (reverted): assistant body is the print/sans cfont at 18
-- (Font:getFace returns the probed face object; stubs echo the
-- font name as .font). User prefers print text over serif.
check("T4b assistant box face cfont raw 18 full width", hello_box ~= nil and hello_box.face ~= nil
    and hello_box.face.font == "cfont" and hello_box.face.size == 18
    and hello_box.width == 1236 - 24,
    hello_box and (tostring(hello_box.width) .. " " .. tostring(hello_box.face and hello_box.face.size)))
check("T4c user bubble box hugs short text (240 frame, 216 box)", hi_box ~= nil
    and hi_box.width == 240 - 24,
    hi_box and hi_box.width)
local bubble_found = false
for _, o in ipairs(records.classes) do
    if o._class_name == "HorizontalGroup" and type(o[2]) == "table"
        and type(o[2][1]) == "table" and o[2][1].text == "hi" then
        bubble_found = o[2].background == 221 and o[2][1].bgcolor == 221 and o[2].radius == 22
    end
end
check("Sent prompt has matching gray text and rounded frame", bubble_found)
check("Composer is filled and answer stays white", find_box("Message...").bgcolor == 221
    and hello_box.bgcolor == nil)
check("T4e frame is fullscreen white", frame ~= nil and frame.width == 1236 and frame.height == 1648
    and frame.background ~= nil and frame.covers_fullscreen == true,
    frame and (tostring(frame.width) .. "x" .. tostring(frame.height)))
local top = records.shown[#records.shown]
-- Transient InfoMessage notes auto-dismiss on device (3s); the stub never
-- dismisses them, so skip any InfoMessage sitting on top.
while top and top._class_name == "InfoMessage" do
    table.remove(records.shown, #records.shown)
    top = records.shown[#records.shown]
end
check("T4f shown top widget wraps the fullscreen frame (swipe layer)",
    top ~= nil and top._class_name == "InputContainer" and top[1] == frame,
    top and top._class_name)
check("T4g lastThreadWidget recorded for autotest probe", Agent._lastThreadWidget == top)
check("T4h button table width equals content width", btable ~= nil and btable.width == 1236 - 24,
    btable and btable.width)
local btn_texts = {}
if btable and btable.buttons then
    for _, row in ipairs(btable.buttons) do
        for _, b in ipairs(row) do
            btn_texts[b.text] = true
        end
    end
end
for _, want in ipairs({ "Back", "Reload" }) do
    check("T4i button present: " .. want, btn_texts[want] == true)
end
function row_test.control_text(root, label, text)
    if root.buttonLabel == label then
        local child = root[1][1]
        return (child.text or child[#child].text) == text
    end
    for _, child in ipairs(root) do
        if row_test.control_text(child, label, text) then return true end
    end
    return false
end
check("Model opens independently without a chevron or unsupported effort",
    Agent:_findButton(top, "Model") and not Agent:_findButton(top, "Effort")
    and row_test.control_text(top, "Model", "M1"))
check("T4i1 composer box present, Message button moved off the button bar",
    find_box("Message...") ~= nil and btn_texts["Message"] ~= true)
check("T4i2 Older/Newer/Threads/Close scrapped in thread (Back + book paging)",
    btn_texts["Older"] ~= true and btn_texts["Newer"] ~= true
    and btn_texts["Threads"] ~= true and btn_texts["Close"] ~= true)
check("T4j Stop hidden when thread not running", btn_texts["Stop"] ~= true)

-- T5: thread http failure shows error, builds no screen
local boxes_before5 = count_of_class("TextBoxWidget")
_G.__http_ok = false
Agent:showThread("t1")
check("T5 thread failure shows error", last_infomessage_text():find("connection failed", 1, true) ~= nil,
    last_infomessage_text())
check("T5b thread failure builds no text boxes", count_of_class("TextBoxWidget") == boxes_before5)
_G.__http_ok = true

-- T6: compose Send posts form-encoded text
_G.__fixture = { ok = true, note = "Sent." }
Agent:compose("t1", function() end)
local dlg = last_of_class("MultiInputDialog")
check("T6a compose dialog created", dlg ~= nil)
dlg._fields = { "hello autotest world" }
local reqs_before = #records.http_requests
local send_btn = dlg.buttons and dlg.buttons[1] and dlg.buttons[1][2]
check("T6b send button exists", send_btn ~= nil and send_btn.text == "Send", send_btn and send_btn.text)
if send_btn then
    send_btn.callback()
end
local last_req = records.http_requests[#records.http_requests]
check("T6c send made one POST", #records.http_requests == reqs_before + 1 and last_req ~= nil
    and last_req.method == "POST", last_req and last_req.method)
check("T6d send url/method/body", last_req ~= nil and last_req.url:find("/api/t/t1/send", 1, true) ~= nil
    and last_req.body == "text=hello+autotest+world", last_req and (tostring(last_req.url) .. " body=" .. tostring(last_req.body)))

-- T7: empty compose sends nothing
Agent:compose("t1", function() end)
local dlg2 = last_of_class("MultiInputDialog")
dlg2._fields = { "" }
local reqs_before7 = #records.http_requests
dlg2.buttons[1][2].callback()
check("T7 empty message sends nothing", #records.http_requests == reqs_before7
    and last_infomessage_text():find("empty message", 1, true) ~= nil, last_infomessage_text())

-- T8: sidebar structure (pinned shelf, project folders, working/snoozed/
-- settled shelves), working status text, folder collapse, settled cap.
local function find_item(m, substr)
    if not m or not m.item_table then
        return nil, nil
    end
    for i, it in ipairs(m.item_table) do
        if tostring(it.text):find(substr, 1, true) then
            return it, i
        end
    end
    return nil, nil
end
local function entry_index(kind, key, val)
    for i, e in ipairs(Agent._sidebarEntries or {}) do
        if e.kind == kind and e[key] == val then
            return i
        end
    end
    return nil
end
;(function()
    local g = { id = "g", name = "Reader" }
    local other = { id = "other", name = "Reader" }
    local rows = {
        {threadId="a", title="Plain", section="active"},
        {threadId="b", title="Background", status="running", section="working", group=g, _machineIndex=2},
        {threadId="c", title="Other", section="active", group=other},
        {threadId="d", title="Pin", section="pinned", pinned=true, group=g, _machineIndex=1},
        {threadId="e", title="Later", section="snoozed", group=g},
    }
    _G.__fixture = {threads=rows}
    local before = #records.classes
    Agent:showThreads()
    local e = Agent._sidebarEntries
    check("Group pin crosses machines and keeps pinned member first",
        e[1].kind=="group" and e[1].section=="pinned" and #e[1].members==2 and e[2].t==rows[4] and e[3].t==rows[2])
    check("Same name, different group and groups first", e[4].group==other and e[6].t==rows[1])
    check("Snoozed outline closed independently", e[8] and e[8].collapsed and not e[9])
    local heading = rows_since(before)[1]
    local requests, schedule = #records.http_requests, UIManagerStub.scheduleIn
    UIManagerStub.scheduleIn = function() end -- keep the next background poll deferred
    heading.onTap()
    UIManagerStub.scheduleIn = schedule
    check("Group tap hides members without a fetch", requests == #records.http_requests and Agent._sidebarEntries[1].collapsed and Agent._sidebarEntries[2].group==other)
    check("Collapsed group reports its running member", Agent._sidebarEntries[1].badge=="Working")
    heading.onHold()
    local menu = last_of_class("Menu")
    check("Group hold offers group actions", find_item(menu,"Unpin group") and find_item(menu,"Edit group")
        and find_item(menu,"Ungroup threads"))
    local saved = Agent._machineSession
    local sent = {}
    Agent._machineSession = function(_, index)
        return { fetchJson = function(_, method, path, body)
            sent[#sent+1] = index .. ":" .. method .. ":" .. path .. ":" .. body
            return {ok=true}
        end }
    end
    find_item(menu, "Settle group").callback()
    Agent._machineSession = saved
    check("Settle targets only the displayed members on their own machines",
        #sent == 2 and sent[1]=="1:POST:/api/t/d/action:action=settle"
        and sent[2]=="2:POST:/api/t/b/action:action=settle")
    Agent._searchQuery = "reader"
    _G.__fixture.threadIds = {}
    Agent:showThreads()
    check("Group name search opens matches even with empty server results",
        Agent._sidebarEntries[2].t==rows[4] and not entry_index("thread","t",rows[1]))
    Agent._searchQuery, Agent._groupToggles = nil, nil
end)()
Agent._settledExpanded = nil
Agent._settledCollapsed = true
Agent._settledCollapsedInit = true
Agent._pinnedCollapsed = nil
Agent._workingCollapsed = nil
Agent._snoozedCollapsed = nil
Agent._sidebarPage = 1
_G.__fixture = {
    threads = {
        { threadId = "a1", title = "Active One", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "2m" },
        { threadId = "a2", title = "Active Two", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "3m" },
        { threadId = "a3", title = "Active Three", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "4m" },
        { threadId = "a4", title = "Active Four", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "5m" },
        { threadId = "a5", title = "Active Five", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "6m" },
        { threadId = "a6", title = "Active Six", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "7m" },
        { threadId = "a7", title = "Active Seven", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "8m" },
        { threadId = "a8", title = "Active Eight", status = "completed", model = "m1", section = "active",
          projectId = "proj1", projectName = "Proj One", projectInitials = "PO", ageLabel = "9m" },
        { threadId = "p1", title = "Pinned One", status = "completed", model = "m1", section = "pinned" },
        { threadId = "w1", title = "Working One", status = "running", model = "m1", section = "working" },
        { threadId = "s1", title = "Snoozed One", status = "completed", model = "m1", section = "snoozed",
          snoozedUntil = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() + 7200) },
        { threadId = "d1", title = "Settled 1", status = "completed", model = "m1", section = "settled" },
        { threadId = "d2", title = "Settled 2", status = "completed", model = "m1", section = "settled" },
        { threadId = "d3", title = "Settled 3", status = "completed", model = "m1", section = "settled" },
        { threadId = "d4", title = "Settled 4", status = "completed", model = "m1", section = "settled" },
        { threadId = "d5", title = "Settled 5", status = "completed", model = "m1", section = "settled" },
        { threadId = "d6", title = "Settled 6", status = "completed", model = "m1", section = "settled" },
        { threadId = "d7", title = "Settled 7", status = "completed", model = "m1", section = "settled" },
        { threadId = "d8", title = "Settled 8", status = "completed", model = "m1", section = "settled" },
        { threadId = "d9", title = "Settled 9", status = "completed", model = "m1", section = "settled" },
        { threadId = "d10", title = "Settled 10", status = "completed", model = "m1", section = "settled" },
        { threadId = "d11", title = "Settled 11", status = "completed", model = "m1", section = "settled" },
        { threadId = "d12", title = "Settled 12", status = "completed", model = "m1", section = "settled" },
    },
}
local rec_before8 = #records.classes
Agent:showThreads()
local i_pinned = nil
local i_active = nil
for i, e in ipairs(Agent._sidebarEntries or {}) do
    if e.kind == "thread" and e.t and e.t.threadId == "p1" then
        i_pinned = i
    end
    if e.kind == "thread" and e.t and e.t.threadId == "a1" then
        i_active = i
    end
end
local i_working = entry_index("section", "label", "Working (1)")
local i_snoozed = entry_index("section", "label", "Snoozed (1)")
local i_settled = entry_index("section", "label", "Settled (12)")
check("T8a order pinned<active<working<snoozed<settled",
    i_pinned ~= nil and i_active ~= nil and i_working ~= nil and i_snoozed ~= nil and i_settled ~= nil
    and i_pinned < i_active and i_active < i_working and i_working < i_snoozed and i_snoozed < i_settled,
    tostring(i_pinned) .. "," .. tostring(i_active) .. "," .. tostring(i_working) .. ","
        .. tostring(i_snoozed) .. "," .. tostring(i_settled))
local settled_threads = 0
local has_more7 = false
for _, e in ipairs(Agent._sidebarEntries or {}) do
    if e.kind == "thread" and e.t and tostring(e.t.title):find("Settled", 1, true) then
        settled_threads = settled_threads + 1
    end
    if e.kind == "more" and tostring(e.label):find("Show all 7", 1, true) then
        has_more7 = true
    end
end
check("T8b settled minimized by default (no settled threads shown)", settled_threads == 0 and not has_more7,
    "settled=" .. settled_threads)
local rec_before_p2 = #records.classes
Agent._sidebarPage = 2
Agent:showThreads()
check("T8c working status text present (page 2 render)", textbox_with("Working") ~= nil)
check("T8d snoozed wakes time present (page 2 render)", textbox_with("wakes ") ~= nil)
Agent._sidebarPage = 1
check("T8e project header text present", textbox_with("Proj One") ~= nil)
-- Settled expand via its shelf header row tap (last row created by the
-- page-2 render: entries end with the collapsed SETTLED section).
local p2rows = rows_since(rec_before_p2)
check("T8f sidebar rows exist on page 2", #p2rows >= 4, "rows=" .. #p2rows)
local settled_row = p2rows[#p2rows]
if settled_row and settled_row.onTapSelect then
    settled_row:onTapSelect()
end
local settled_after_tap = 0
for _, e in ipairs(Agent._sidebarEntries or {}) do
    if e.kind == "thread" and e.t and tostring(e.t.title):find("Settled", 1, true) then
        settled_after_tap = settled_after_tap + 1
    end
end
check("T8g settled header tap expands (capped at 10)",
    Agent._settledCollapsed ~= true and settled_after_tap == 10,
    "settled=" .. settled_after_tap)
Agent._settledExpanded = true
Agent:showThreads()
local settled7 = 0
for _, e in ipairs(Agent._sidebarEntries or {}) do
    if e.kind == "thread" and e.t and tostring(e.t.title):find("Settled", 1, true) then
        settled7 = settled7 + 1
    end
end
check("T8h expanded settled shows all 12", settled7 == 12, "settled=" .. settled7)
Agent._settledExpanded = nil
-- T8i: active threads are NOT grouped/capped by project anymore: all 8
-- proj1 chats appear, each with its own project line (no show-all entry).
Agent._sidebarPage = 1
Agent:showThreads()
local proj_threads = 0
local proj_more8 = false
local a7_entry = false
for _, e in ipairs(Agent._sidebarEntries or {}) do
    if e.kind == "thread" and e.t and e.t.projectId == "proj1" then
        proj_threads = proj_threads + 1
    end
    if e.kind == "thread" and e.t and e.t.threadId == "a7" then
        a7_entry = true
    end
    if e.kind == "more" and tostring(e.label):find("Show all 8", 1, true) then
        proj_more8 = true
    end
end
check("T8i all 8 active proj1 chats listed per-chat (no folder cap)",
    proj_threads == 8 and a7_entry and not proj_more8,
    "proj1=" .. proj_threads .. " more8=" .. tostring(proj_more8))

-- T9: model picker posts configure for the tapped model
_G.__fixture = {
    models = {
        { provider = "codex", model = "m1", favorite = true },
        { provider = "opencode", model = "m2", favorite = false },
    },
}
Agent._modelsCache = nil; Agent:showModels("t1", nil)
local mmenu = last_of_class("Menu")
local fav_item = find_item(mmenu, "M1")
check("T9a favorites first with star marker", fav_item.text == "M1" and mmenu.item_table[1] == fav_item
    and fav_item.mandatory:match("^ +$") and fav_item.state[3].file == Agent.path .. "/icons/ui-star.png" and not mmenu.item_table[2].mandatory)
check("Switch picker reserves space for the left provider icon", fav_item.state
    and fav_item.state[1].file == Agent.path .. "/icons/codex.png"
    and mmenu.state_w > fav_item.state[1].width and not find_item(mmenu, "Refresh models").state)
local reqs_before9 = #records.http_requests
if fav_item and fav_item.callback then
    fav_item.callback()
end
check("T9 model pick waits for Apply", #records.http_requests == reqs_before9)
find_item(last_of_class("Menu"), "Apply").callback()
local last_req9 = records.http_requests[#records.http_requests]
check("T9b configure POST made", #records.http_requests == reqs_before9 + 1 and last_req9 ~= nil
    and last_req9.method == "POST" and last_req9.url:find("/api/t/t1/configure", 1, true) ~= nil
    and last_req9.body == "provider=codex&model=m1&options=%5B%5D",
    last_req9 and (tostring(last_req9.url) .. " " .. tostring(last_req9.body)))

-- T10: new thread flow (project pick -> compose -> POST /api/threads -> open)
_G.__fixture = {
    projects = {
        { projectId = "p1", name = "Proj One", initials = "PO" },
    },
}
Agent:newThreadFlow()
local pmenu = last_of_class("Menu")
local proj_item = find_item(pmenu, "Proj One")
check("T10a project picker shown", proj_item ~= nil)
local dlg_before10 = count_of_class("MultiInputDialog")
if proj_item and proj_item.callback then
    proj_item.callback()
end
local ndilg = last_of_class("MultiInputDialog")
check("T10b compose dialog opened for new thread", ndilg ~= nil and count_of_class("MultiInputDialog") == dlg_before10 + 1)
if ndilg then
    ndilg._fields = { "hello new thread" }
    _G.__fixture = { models = { { provider = "codex", model = "m1", favorite = true } } }
    local reqs_before10 = #records.http_requests
    ndilg.buttons[1][2].callback()
    local mmenu10 = last_of_class("Menu")
    check("T10b2 model picker shown after message",
        mmenu10 ~= nil and find_item(mmenu10, "Default model") ~= nil)
    local def_item = mmenu10 and find_item(mmenu10, "Default model")
    if def_item and def_item.callback then
        def_item.callback()
        find_item(last_of_class("Menu"), "Start and send").callback()
    end
    local posted = nil
    for i = reqs_before10 + 1, #records.http_requests do
        local r = records.http_requests[i]
        if r.method == "POST" and r.url:find("/api/threads", 1, true) then
            posted = r
        end
    end
    check("T10c create POST body has projectId and text, no provider override", posted ~= nil
        and posted.body:find("projectId=p1", 1, true) ~= nil
        and posted.body:find("text=hello+new+thread", 1, true) ~= nil
        and posted.body:find("provider=", 1, true) == nil,
        posted and posted.body)
end
-- T10d: choosing a favorite model sends provider+model on create
if proj_item and proj_item.callback then
    proj_item.callback()
end
local ndilg2 = last_of_class("MultiInputDialog")
if ndilg2 then
    ndilg2._fields = { "second thread" }
    _G.__fixture = { models = { { provider = "codex", model = "m1", favorite = true,
        icon = "acp-goose" }, { provider = "unknown", model = "m2" } } }
    Agent._modelsCache = { data = _G.__fixture, at = os.time() }
    local reqs_before10d = #records.http_requests
    ndilg2.buttons[1][2].callback()
    local mmenu10d = last_of_class("Menu")
    local fav_item10 = mmenu10d and find_item(mmenu10d, "M1")
    check("T10d favorite model offered in create picker", fav_item10 ~= nil)
    check("New picker uses instance icon and unknown provider fallback", fav_item10.state
        and fav_item10.state[1].file == Agent.path .. "/icons/acp-goose.png"
        and fav_item10.state[3].file == Agent.path .. "/icons/ui-star.png"
        and mmenu10d.item_table[3].state.file == Agent.path .. "/icons/generic.png"
        and not mmenu10d.item_table[1].state)
    if fav_item10 and fav_item10.callback then
        fav_item10.callback()
        find_item(last_of_class("Menu"), "Start and send").callback()
    end
    local posted2 = nil
    for i = reqs_before10d + 1, #records.http_requests do
        local r = records.http_requests[i]
        if r.method == "POST" and r.url:find("/api/threads", 1, true) then
            posted2 = r
        end
    end
    check("T10e create POST includes chosen provider+model", posted2 ~= nil
        and posted2.body:find("provider=codex", 1, true) ~= nil
        and posted2.body:find("model=m1", 1, true) ~= nil,
        posted2 and posted2.body)
end

-- T11: threadclose autotest presses Back and clears the thread widget
_G.__fixture = {
    thread = { title = "Test One", status = "completed", model = "m1" },
    messages = {
        { role = "user", text = "hi" },
        { role = "assistant", text = "hello" },
    },
    page = 1,
    pages = 1,
}
Agent:runAutotest({ action = "threadclose", threadId = "t1" })
check("T11 threadclose clears lastThreadWidget", Agent._lastThreadWidget == nil,
    tostring(Agent._lastThreadWidget))

-- T12: usage screen lists providers with formatted totals; tapping a
-- provider opens its per-model breakdown.
_G.__fixture = {
    providers = {
        { provider = "opencode", label = "OpenCode", icon = "opencode", turns = 10, threads = 3,
          inputTokens = 2000000, outputTokens = 500000, totalTokens = 2500000, ageLabel = "now",
          models = {
              { model = "m-A", turns = 7, threads = 2, inputTokens = 1500000, outputTokens = 400000,
                totalTokens = 1900000, ageLabel = "now" },
              { model = "m-B", turns = 3, threads = 1, inputTokens = 500000, outputTokens = 100000,
                totalTokens = 600000, ageLabel = "1h" },
          } },
        { provider = "codex", label = "codex", icon = "codex", turns = 2, threads = 1,
          inputTokens = 1000, outputTokens = 200, totalTokens = 1200, ageLabel = "2h", models = {} },
    },
    totals = { turns = 12, threads = 4, inputTokens = 2001000, outputTokens = 500200, totalTokens = 2501200 },
}
Agent._usageDays = 30
local rec_before12 = #records.classes
Agent:showUsage()
check("T12a usage widget recorded", Agent._usageWidget ~= nil)
check("T12b provider labels present", textbox_with("OpenCode") ~= nil and textbox_with("codex") ~= nil)
check("T12c formatted token total present", textbox_with("2.5M") ~= nil)
-- R20-fix (device report): provider name box must be wide enough
-- for a single line — "Claude Code" wrapped at the old 210px and
-- detached the sessions count from the name. Pin the wide box
-- AND right-aligned sessions so the row reads as one line.
do
    -- Summary-row label box (430px single-line); the drill-in header
    -- renders the same label at content width, so match on width.
    local lbl12 = nil
    for _, o in ipairs(records.classes) do
        if o._class_name == "TextBoxWidget" and o.text == "OpenCode"
            and o.width == 430 then
            lbl12 = o
        end
    end
    local sess12 = textbox_with("3 sessions")
    check("T12f provider label box fits one line (wide)",
        lbl12 ~= nil, lbl12 and tostring(lbl12.width))
    check("T12g sessions right-aligned on the name line",
        sess12 ~= nil and sess12.alignment == "right",
        sess12 and tostring(sess12.alignment))
end
local last_req12 = records.http_requests[#records.http_requests]
check("T12d usage request uses days=30 window",
    last_req12 ~= nil and last_req12.url:find("/api/usage?days=30", 1, true) ~= nil,
    last_req12 and last_req12.url)
local urows = rows_since(rec_before12)
if urows[1] and urows[1].onTapSelect then
    urows[1]:onTapSelect()
end
check("T12e provider tap opens model breakdown", textbox_with("M A") ~= nil and textbox_with("M B") ~= nil)

-- T13: usage http failure shows error
_G.__http_ok = false
Agent._usageDataCache = nil
Agent:showUsage()
check("T13 usage failure shows error", last_infomessage_text():find("connection failed", 1, true) ~= nil,
    last_infomessage_text())
_G.__http_ok = true

-- Exercise the actual tap handler on a later page, including a queued refresh.
do
    local threads = {}
    for n = 1, 25 do
        threads[n] = {threadId = "s" .. n, title = "Search item " .. n, section = "active",
            status = "completed", projectName = "Example", ageLabel = "1m"}
    end
    _G.__fixture = { threads = threads }
    Agent._sidebarPage = 2
    Agent:showThreads()
    local sidebar, entries = Agent._sidebarWidget, Agent._sidebarEntries
    local tap = assert(Agent:_findButton(sidebar, "Search threads")).callback
    local count = #records.shown
    tap()
    local dialog = last_of_class("MultiInputDialog")
    check("Search overlays page 2", records.shown[count] == sidebar
        and records.shown[count + 1] == dialog and Agent._sidebarPage == 2)
    UIManagerStub._window_stack = { {widget = sidebar}, {widget = dialog} }
    Agent:showThreads(true)
    UIManagerStub._window_stack = nil
    dialog._fields = { "discard me" }
    dialog.buttons[1][1].callback()
    check("Cancel keeps exact sidebar and position", #records.shown == count
        and records.shown[count] == sidebar and Agent._sidebarEntries == entries
        and Agent._sidebarPage == 2 and Agent._searchQuery == nil)
    tap()
    local back = last_of_class("MultiInputDialog").buttons[1][1]
    assert(back.id == "close")
    back.callback()
    check("Back keeps page 2", records.shown[count] == sidebar
        and Agent._sidebarPage == 2 and #records.shown == count)
    tap()
    local submit = last_of_class("MultiInputDialog")
    submit._fields = { "  Search item 25  " }
    _G.__fixture = { threadIds = { "s25" }, contentOk = true }
    submit.enter_callback()
    local schedule = UIManagerStub.scheduleIn
    UIManagerStub.scheduleIn = function() end -- do not fire the next sync poll inline
    local sent = #records.http_requests
    Agent:showThreads(nil, true)
    check("Paging search results needs no network", #records.http_requests == sent)
    Agent:showSearchInput()
    local repeat_dialog = last_of_class("MultiInputDialog")
    repeat_dialog._fields = { "Search item 25" }
    repeat_dialog.enter_callback()
    check("Repeat submit checks fresh content", #records.http_requests == sent + 1)
    UIManagerStub.scheduleIn = schedule
    check("Enter applies search on page 1", Agent._sidebarPage == 1
        and Agent._searchQuery == "Search item 25" and Agent._sidebarWidget ~= sidebar)
end

-- T14: search dialog filters threads; Clear resets the filter.
_G.__fixture = {
    threads = {
        { threadId = "k1", title = "Kindle Project Plan", status = "completed", model = "m1",
          projectName = "Kindle Proj", projectInitials = "KP", ageLabel = "1m" },
        { threadId = "x1", title = "Other Thing", status = "completed", model = "m2",
          projectName = "Other", projectInitials = "OT", ageLabel = "2m" },
    },
}
Agent._searchQuery = nil
Agent._sidebarPage = 1
Agent:showThreads()
Agent:showSearchInput()
local sdlg = last_of_class("MultiInputDialog")
check("T14a search dialog shown", sdlg ~= nil)
if sdlg then
    sdlg._fields = { "kindle" }
    sdlg.buttons[1][3].callback()
end
local filtered_threads = 0
for _, e in ipairs(Agent._sidebarEntries or {}) do
    if e.kind == "thread" then
        filtered_threads = filtered_threads + 1
    end
end
check("T14b search sets query and filters to matches only",
    Agent._searchQuery == "kindle" and filtered_threads == 1,
    "q=" .. tostring(Agent._searchQuery) .. " threads=" .. filtered_threads)
Agent:showSearchInput()
local sdlg2 = last_of_class("MultiInputDialog")
if sdlg2 then
    sdlg2._fields = { "kindle" }
    sdlg2.buttons[1][2].callback()
end
local cleared_threads = 0
for _, e in ipairs(Agent._sidebarEntries or {}) do
    if e.kind == "thread" then
        cleared_threads = cleared_threads + 1
    end
end
check("T14c clear resets query and shows all", Agent._searchQuery == nil and cleared_threads == 2,
    "q=" .. tostring(Agent._searchQuery) .. " threads=" .. cleared_threads)

-- T15: icon footer buttons exist and are findable by label (autotest path)
local ui_icons = 0
for _, o in ipairs(records.classes) do
    if o._class_name == "ImageWidget" and type(o.file) == "string" and o.file:find("ui%-", 1, false) then
        ui_icons = ui_icons + 1
    end
end
check("T15a ui icon widgets built (search/footer)", ui_icons >= 3, "ui_icons=" .. ui_icons)
check("T15b Next footer button findable by label",
    Agent._sidebarWidget ~= nil and Agent:_findButton(Agent._sidebarWidget, "Next") ~= nil)

-- T16: thread header shows live activity when the agent is working
_G.__fixture = {
    thread = { title = "Live One", status = "running", running = true, activeRunId = "r1",
               liveActivity = "Running: make test", liveActivityKind = "command", model = "m1" },
    messages = { { role = "assistant", text = "hi" } },
    page = 1, pages = 1,
}
Agent:showThread("t1")
check("T16 live activity shown in thread header", textbox_with("Running: make test") ~= nil)
check("T16b Stop shown while running", Agent._lastThreadWidget ~= nil
    and Agent:_findButton(Agent._lastThreadWidget, "Stop") ~= nil)

-- T17: holding a thread row opens the action menu (Pin/Settle/Snooze...);
-- choosing Settle POSTs the action.
_G.__fixture = {
    threads = {
        { threadId = "h1", title = "Hold Me", status = "completed", model = "m1", section = "active",
          projectName = "Proj", projectInitials = "PJ", ageLabel = "1m",
          pinned = false, settled = false, snoozed = false },
    },
}
Agent._searchQuery = nil
Agent._sidebarPage = 1
local rec_before17 = #records.classes
Agent:showThreads()
local hrows = rows_since(rec_before17)
check("T17a thread row has hold handler", hrows[1] ~= nil and type(hrows[1].onHold) == "function")
if hrows[1] and hrows[1].onHoldSelect then
    hrows[1]:onHoldSelect()
end
local amenu = last_of_class("Menu")
check("T17b action menu shows Pin/Settle/Snooze",
    amenu ~= nil and find_item(amenu, "Pin") ~= nil and find_item(amenu, "Settle") ~= nil
    and find_item(amenu, "Snooze 1 hour") ~= nil)
local settle_item17 = amenu and find_item(amenu, "Settle")
local reqs_before17 = #records.http_requests
if settle_item17 and settle_item17.callback then
    settle_item17.callback()
end
local last_req17 = records.http_requests[#records.http_requests]
check("T17c settle POST made to action endpoint",
    last_req17 ~= nil and last_req17.method == "POST"
    and last_req17.url:find("/api/t/h1/action", 1, true) ~= nil
    and last_req17.body == "action=settle",
    last_req17 and (tostring(last_req17.url) .. " " .. tostring(last_req17.body)))

-- T18: usage Cost metric formats USD; metric toggle buttons are offered.
_G.__fixture = {
    providers = {
        { provider = "opencode", label = "OpenCode", icon = "opencode", turns = 10, threads = 3,
          inputTokens = 2000000, outputTokens = 500000, totalTokens = 2500000, costUsd = 252.68,
          ageLabel = "now", models = {} },
    },
    totals = { turns = 10, threads = 3, inputTokens = 2000000, outputTokens = 500000,
               totalTokens = 2500000, costUsd = 252.68 },
}
Agent._usageMetric = "cost"
Agent._usageDays = 30
Agent._usageDataCache = nil
Agent:showUsage()
check("T18a cost metric shows USD total", textbox_with("$252.68") ~= nil)
local metric_btn_found = false
for _, o in ipairs(records.classes) do
    if o._class_name == "ButtonTable" and type(o.buttons) == "table" then
        for _, row in ipairs(o.buttons) do
            if type(row) == "table" then
                for _, b in ipairs(row) do
                    if b.text == "[Cost]" or b.text == "[Limits]" or b.text == "[Tokens]" then
                        metric_btn_found = true
                    end
                end
            end
        end
    end
end
check("T18b metric toggle buttons present", metric_btn_found)
Agent._usageMetric = "tokens"

-- T19: pending approvals/questions in thread view + Approvals flow.
_G.__fixture = {
    thread = { title = "Pending Test", status = "running", model = "m2",
               providerLabel = "X", pendingRequestCount = 2, running = true },
    messages = { { role = "assistant", text = "working on it" } },
    items = {},
    pendingRequests = {
        { requestId = "req-a", kind = "approval", prompt = "Run rm -rf build?",
          title = "Approval needed", questions = {} },
        { requestId = "req-q", kind = "question", title = "Question",
          questions = { { id = "q1", header = "Pick", question = "Which color?",
                          multiSelect = false,
                          options = { { label = "Red", value = "red" },
                                      { label = "Blue", value = "blue" } } } } },
    },
    page = 1,
    pages = 1,
}
Agent:showThread("t1")
check("Waiting header names the next pending approval", textbox_with("Waiting for approval") ~= nil)
local appr_btn_found = false
for bi, bo in ipairs(records.classes) do
    if bo._class_name == "ButtonTable" and type(bo.buttons) == "table" then
        for bri, brow in ipairs(bo.buttons) do
            if type(brow) == "table" then
                for bbi, bb in ipairs(brow) do
                    if bb.text == "Approvals (2)" or bb.text == "Appr. (2)" then
                        appr_btn_found = true
                    end
                end
            end
        end
    end
end
check("T19b Approvals (2) button present", appr_btn_found)
local function menu_item_with(menu_obj, substr)
    if not menu_obj then
        return nil
    end
    for mi2, it2 in ipairs(menu_obj.item_table or {}) do
        if tostring(it2.text or ""):find(substr, 1, true) then
            return it2
        end
    end
    return nil
end
Agent:showApprovals("t1", _G.__fixture.pendingRequests, nil)
local top_menu = last_of_class("Menu")
check("T19c top menu lists approval and question",
    menu_item_with(top_menu, "Approval:") ~= nil and menu_item_with(top_menu, "Question:") ~= nil)
local appr_item = menu_item_with(top_menu, "Approval:")
if appr_item then appr_item.callback() end
local dec_menu = last_of_class("Menu")
local approve_item = menu_item_with(dec_menu, "Approve")
if approve_item then approve_item.callback() end
local last_req = records.http_requests[#records.http_requests] or {}
check("T19d Approve posts accept for req-a",
    tostring(last_req.url or ""):find("/approval", 1, true) ~= nil
    and tostring(last_req.body or ""):find("decision=accept", 1, true) ~= nil
    and tostring(last_req.body or ""):find("requestId=req-a", 1, true) ~= nil,
    tostring(last_req.url) .. " " .. tostring(last_req.body))
Agent:showApprovals("t1", _G.__fixture.pendingRequests, nil)
local top_menu2 = last_of_class("Menu")
local q_item = menu_item_with(top_menu2, "Question:")
if q_item then q_item.callback() end
local q_menu1 = last_of_class("Menu")
local ans_item = menu_item_with(q_menu1, "Answer questions")
if ans_item then ans_item.callback() end
local q_menu2 = last_of_class("Menu")
local red_item = menu_item_with(q_menu2, "Red")
if red_item then red_item.callback() end
local last_req2 = records.http_requests[#records.http_requests] or {}
check("T19e option pick posts structured answer for req-q",
    tostring(last_req2.url or ""):find("/answer", 1, true) ~= nil
    and tostring(last_req2.body or ""):find("requestId=req-q", 1, true) ~= nil
    and tostring(last_req2.body or ""):find("answersJson=", 1, true) ~= nil,
    tostring(last_req2.url) .. " " .. tostring(last_req2.body))

-- T20: success notes auto-dismiss; menus shown with full refresh.
local last_im = last_of_class("InfoMessage")
check("T20a success note has timeout=3", last_im ~= nil and last_im.timeout == 3,
    last_im and tostring(last_im.timeout))
Agent:showApprovals("t1", _G.__fixture.pendingRequests, nil)
check("T20b approvals menu shown with full refresh",
    records.shown_refresh[#records.shown_refresh] == "full",
    tostring(records.shown_refresh[#records.shown_refresh]))

-- T21: model picker marks the current model and offers Cancel.
_G.__fixture = {
    models = {
        { provider = "codex", model = "m1", favorite = false },
        { provider = "claudeAgent", model = "m2", favorite = true },
    },
}
Agent._modelsCache = nil; Agent:showModels("t1", nil, "codex", "m1")
local models_menu = last_of_class("Menu")
check("T21a current model marked [now]", menu_item_with(models_menu, "[now] M1") ~= nil)
check("T21b favorite star kept", menu_item_with(models_menu, "M2").state[3].file == Agent.path .. "/icons/ui-star.png")
Agent:showModels("t1", nil, "claudeAgent", "m2")
check("Current favorite keeps both markers", find_item(last_of_class("Menu"), "[now] M2").state[3].file
    == Agent.path .. "/icons/ui-star.png")
check("T21c model menu has Cancel", menu_item_with(models_menu, "Cancel") ~= nil)

-- T22: usage period order ascends; limits labels are not truncated at 40.
Agent._usageMetric = "tokens"
Agent._usageDays = 30
Agent._usageDataCache = nil
_G.__fixture = {
    providers = {
        { provider = "codex", label = "Codex", icon = "codex", turns = 1, threads = 1,
          inputTokens = 10, outputTokens = 5, totalTokens = 15, costUsd = 1.5,
          ageLabel = "now", models = {} },
    },
    totals = { turns = 1, threads = 1, inputTokens = 10, outputTokens = 5, totalTokens = 15,
               costUsd = 1.5, unpricedTokens = 0 },
}
Agent:showUsage()
local period_order = nil
for bli, blo in ipairs(records.classes) do
    if blo._class_name == "ButtonTable" and type(blo.buttons) == "table" then
        for bri2, brow2 in ipairs(blo.buttons) do
            if type(brow2) == "table" then
                for bbi2, bb2 in ipairs(brow2) do
                    if bb2.text == "1d" then
                        period_order = {}
                        for obi, obb in ipairs(brow2) do
                            period_order[#period_order + 1] = obb.text
                        end
                    end
                end
            end
        end
    end
end
check("T22a period order is 1d,7d,30d,90d,All",
    period_order ~= nil and period_order[1] == "1d" and period_order[2] == "7d"
    and period_order[3] == "[30d]" and period_order[4] == "90d" and period_order[5] == "All",
    period_order and table.concat(period_order, ","))
Agent._usageMetric = "limits"
_G.__fixture = {
    limits = {
        { label = string.rep("L", 60), provider = "codex", icon = "codex", maxUsedPct = 42,
          windows = { { label = "Weekly", usedPct = 42, resetLabel = "resets Dec 20" } } },
    },
    note = "",
}
Agent:showUsage()
check("T22b long limits label not truncated at 40", textbox_with(string.rep("L", 60)) ~= nil)
-- T22c: limits show REMAINING ("58% left" for 42% used), never used%.
check("T22c limits window shows percent left", textbox_with("58% left") ~= nil)
check("T22d limits never shows used percent", textbox_with("Weekly 42%") == nil)
Agent._usageMetric = "tokens"

-- T23: compose draft is saved on Cancel, prefilled on reopen, cleared on send.
local function dlg_button(dobj, blabel)
    if not dobj then
        return nil
    end
    for dbi, dbrow in ipairs(dobj.buttons or {}) do
        if type(dbrow) == "table" then
            for dbbi, dbb in ipairs(dbrow) do
                if dbb.text == blabel then
                    return dbb
                end
            end
        end
    end
    return nil
end
local draft_path_test = Agent.path .. "/../../settings/agentcompanion/" .. Agent._storagePrefix .. "draft-thread-drafttest.txt"
pcall(function() os.remove(draft_path_test) end)
local sent_text23 = nil
Agent:composeGeneric("Message to agent", function(text)
    sent_text23 = text
    return { ok = true, note = "Sent" }
end, nil, "thread-drafttest")
local dlg23 = last_of_class("MultiInputDialog")
dlg23._fields = { "my saved draft" }
local cancel23 = dlg_button(dlg23, "Cancel")
if cancel23 then cancel23.callback() end
local fh23 = io.open(draft_path_test, "r")
local draft_content23 = fh23 and fh23:read("*a") or nil
if fh23 then fh23:close() end
check("T23a Cancel saves draft to disk", draft_content23 == "my saved draft",
    tostring(draft_content23))
Agent:composeGeneric("Message to agent", function(text)
    sent_text23 = text
    return { ok = true, note = "Sent" }
end, nil, "thread-drafttest")
local dlg23b = last_of_class("MultiInputDialog")
check("T23b draft prefilled on reopen", dlg23b.fields[1].text == "my saved draft",
    tostring(dlg23b.fields[1].text))
dlg23b._fields = { "final text" }
local send23 = dlg_button(dlg23b, "Send")
if send23 then send23.callback() end
local fh23b = io.open(draft_path_test, "r")
check("T23c send clears draft file", fh23b == nil and sent_text23 == "final text")
if fh23b then fh23b:close() os.remove(draft_path_test) end

-- T24: Tailscale proxy config routes companion requests via the userspace
-- proxy to the tailnet base only (no LAN fallback through the proxy).
local profile24 = Agent._storagePrefix
local cfg_path24 = Agent.path .. "/config.lua"
local fh_cfg24 = io.open(cfg_path24, "r")
local orig_cfg24 = fh_cfg24 and fh_cfg24:read("*a") or nil
if fh_cfg24 then fh_cfg24:close() end
local fw24 = io.open(cfg_path24, "w")
fw24:write('return { base_url = "http://100.64.0.1:8765/testtoken", proxy = "http://127.0.0.1:1056" }\n')
fw24:close()
Agent:init()
check("Switching PC isolates caches and drafts", Agent._storagePrefix ~= profile24
    and Agent._modelsCache == nil and Agent._sidebarData == nil)
check("T24a proxy config loaded", Agent._proxyCfg == "http://127.0.0.1:1056",
    tostring(Agent._proxyCfg))
_G.__fixture = { threads = {} }
_G.__http_ok = true
local http_before24 = #records.http_requests
Agent:showThreads()
local req24 = records.http_requests[http_before24 + 1] or {}
check("Token travels only in header and redirects disabled", req24.auth == "Bearer testtoken"
    and not req24.url:find("testtoken", 1, true) and req24.redirect == false)
check("T24b request goes via proxy to tailnet base only",
    req24.proxy == "http://127.0.0.1:1056"
    and tostring(req24.url or ""):find("100.64.0.1", 1, true) ~= nil,
    tostring(req24.url) .. " proxy=" .. tostring(req24.proxy))
_G.__http_refuse_first = true
_G.__http_refused_done = false
local before_refusal = #records.http_requests
Agent:showThreads()
check("Proxy refusal never falls back to LAN", #records.http_requests == before_refusal + 1)
_G.__http_refuse_first = false
if orig_cfg24 then
    local fr24 = io.open(cfg_path24, "w")
    fr24:write(orig_cfg24)
    fr24:close()
end
Agent:init()
check("T24c proxy cleared after config restore", Agent._proxyCfg == nil and Agent._storagePrefix == profile24)

-- T25: Codex effort step in the model picker posts reasoningEffort.
_G.__fixture = {
    models = {
        { provider = "codex", driver = "codex", model = "m1", favorite = false,
          effortOption = "reasoningEffort", efforts = { "low", "medium", "high", "xhigh" } },
    },
}
Agent._modelsCache = nil; Agent:showModels("t1", nil, "codex", "m1", { { id = "reasoningEffort", value = "medium" } })
local models_menu25 = last_of_class("Menu")
local codex_item25 = menu_item_with(models_menu25, "M1")
if codex_item25 then codex_item25.callback() end
find_item(last_of_class("Menu"), "Effort:").callback()
local effort_menu25 = last_of_class("Menu")
check("T25a effort menu offers high with [now] on current",
    menu_item_with(effort_menu25, "high") ~= nil
    and menu_item_with(effort_menu25, "[now] medium") ~= nil)
local high_item25 = menu_item_with(effort_menu25, "high")
if high_item25 then high_item25.callback() end
find_item(last_of_class("Menu"), "Apply").callback()
local last_req25 = records.http_requests[#records.http_requests] or {}
check("T25b configure posts reasoningEffort=high",
    tostring(last_req25.body or ""):find("optionId=reasoningEffort", 1, true) ~= nil
    and tostring(last_req25.body or ""):find("optionValue=high", 1, true) ~= nil,
    tostring(last_req25.body))

-- T26: archived shelf header exists and starts collapsed.
Agent._archivedCollapsedInit = nil
Agent._archivedCollapsed = nil
_G.__fixture = {
    threads = {
        { threadId = "t9", title = "Live Thread", status = "completed", model = "m1",
          projectName = "No project", projectInitials = "NP", ageLabel = "1m",
          updatedAt = "2026-12-14T00:00:00Z" },
    },
    archived = {
        { threadId = "a1", title = "Old Archived Chat", status = "archived", model = "m1",
          section = "archived", archived = true, projectName = "No project",
          projectInitials = "NP", ageLabel = "9d", updatedAt = "2026-12-05T00:00:00Z" },
    },
}
Agent:showThreads()
check("T26a Archived shelf header rendered", textbox_with("Archived (1)") ~= nil)
check("T26b archived row hidden while collapsed", textbox_with("Old Archived Chat") == nil)

-- T27: context usage line in the thread header.
_G.__fixture = {
    thread = { title = "Ctx Test", status = "completed", model = "m1", providerLabel = "Codex",
               contextTokens = 138286, contextMaxTokens = 258400, options = {} },
    messages = { { role = "assistant", text = "hello" } },
    items = {},
    page = 1,
    pages = 1,
}
Agent:showThread("t1")
check("T27 context line shows percent and compact counts",
    textbox_with("Context 54%") ~= nil and textbox_with("138k/258k") ~= nil)

-- T28: a timed-out POST is never resubmitted to a second base URL.
_G.__http_ok = false
local reqs_before28 = #records.http_requests
Agent:compose("t1", nil)
local dlg28 = last_of_class("MultiInputDialog")
dlg28._fields = { "hello" }
local send28 = dlg_button(dlg28, "Send")
if send28 then send28.callback() end
check("T28 failed POST attempted on exactly one base",
    #records.http_requests == reqs_before28 + 1,
    "attempts=" .. (#records.http_requests - reqs_before28))
_G.__http_ok = true
pcall(function()
    os.remove(Agent.path .. "/../../settings/agentcompanion/" .. Agent._storagePrefix .. "draft-thread-t1.txt")
end)

-- T29: effort step gates on driver, not on the instance id string.
_G.__fixture = {
    models = {
        { provider = "codex-inst-x", driver = "codex", model = "m9", favorite = false,
          effortOption = "reasoningEffort", efforts = { "low", "medium", "high", "xhigh" } },
    },
}
Agent._modelsCache = nil; Agent:showModels("t1", nil, "codex-inst-x", "m9", nil)
local menu29 = last_of_class("Menu")
local item29 = menu_item_with(menu29, "M9")
if item29 then item29.callback() end
find_item(last_of_class("Menu"), "Effort:").callback()
local effort_menu29 = last_of_class("Menu")
check("T29 driver=codex instance shows effort menu",
    menu_item_with(effort_menu29, "Default") ~= nil
    and menu_item_with(effort_menu29, "high") ~= nil)

-- T30: local calendar presets must stay correct before 9am and at month end.
;(function()
    local clock = os.time
    local now = clock{year=2026,month=12,day=31,hour=7,min=30,sec=0}
    os.time = function(d) if d then return clock(d) end return now end
    local function menu()
        Agent:showThreadActions({threadId="t1", title="Snooze Test"})
        return last_of_class("Menu")
    end
    local function targets(label, year, month, day, hour)
        local item = assert(find_item(menu(), label))
        item.callback()
        local expected = os.date("!%Y-%m-%dT%H:%M:%SZ", clock{
            year=year,month=month,day=day,hour=hour,min=0,sec=0}):gsub(":", "%%3A")
        return records.http_requests[#records.http_requests].body:find("snoozeUntil=" .. expected, 1, true)
    end
    check("T30 snooze tonight targets 22:00 local time", targets("until tonight",2026,12,31,22))
    check("Tomorrow before 9am still means next day", targets("until tomorrow",2027,1,1,9))
    now = clock{year=2026,month=12,day=31,hour=23,min=30,sec=0}
    check("Past tonight preset is hidden", not find_item(menu(),"until tonight"))
    os.time = clock
end)()

-- T31: showThread reports fetch success/failure to the live-tail poll.
-- (Use an uncached thread id: with a cached page the paint-first path
-- keeps the cached screen on fetch failure and returns true.)
_G.__http_ok = false
local ok31_fail = Agent:showThread("t31-fresh-thread")
_G.__http_ok = true
local ok31_good = Agent:showThread("t1")
check("T31 showThread returns false on fetch failure, true on success",
    ok31_fail == false and ok31_good == true,
    "fail=" .. tostring(ok31_fail) .. " good=" .. tostring(ok31_good))

-- T32: stack membership helper (polls must not resurrect closed screens).
local fake_widget = {}
local blk32 = Agent:_inStack(fake_widget)
check("T32 _inStack true for widget when no window stack (stubs)",
    blk32 == true)

-- T33: queued-runs button + queue submenu posts queue_start.
_G.__fixture = {
    thread = { title = "Q Test", status = "running", model = "m1", running = true,
               activeRunId = "run:1", interactionMode = "default", runtimeMode = "auto",
               queuedRuns = { { runId = "run:q1", position = 1, text = "first queued" },
                              { runId = "run:q2", position = 2, text = "second queued" } } },
    messages = { { role = "assistant", text = "working" } },
    page = 1, pages = 1,
}
Agent:showThread("t1")
local function btn_with33(bt, substr)
    if not bt or not bt.buttons then return nil end
    for _, row in ipairs(bt.buttons) do
        for _, b in ipairs(row) do
            if tostring(b.text or ""):find(substr, 1, true) then return b end
        end
    end
    return nil
end
local queue_btn33 = btn_with33(last_of_class("ButtonTable"), "Queue")
check("T33a queue button present", queue_btn33 ~= nil)
if queue_btn33 then queue_btn33.callback() end
local qmenu33 = last_of_class("Menu")
local qitem33 = menu_item_with(qmenu33, "first queued")
check("T33b queue menu lists queued text", qitem33 ~= nil)
if qitem33 then qitem33.callback() end
local submenu33 = last_of_class("Menu")
local send_now33 = menu_item_with(submenu33, "Send now")
local promote33 = menu_item_with(submenu33, "Promote to steer")
check("T33c submenu has Send now + Promote to steer",
    send_now33 ~= nil and promote33 ~= nil)
local reqs33 = #records.http_requests
if send_now33 then send_now33.callback() end
local posted33 = false
for i33 = reqs33 + 1, #records.http_requests do
    local rq33 = records.http_requests[i33]
    if rq33.method == "POST" and tostring(rq33.body or ""):find("queue_start", 1, true) then
        posted33 = true
    end
end
check("T33d Send now posts queue_start", posted33)

-- T34: Model menu gains interaction/runtime mode items posting dispatch actions.
_G.__fixture = {
    models = { { provider = "codex", model = "m1", favorite = true } },
}
Agent._modelsCache = nil; Agent:showModels("t1", nil, "codex", "m1", nil, "default", "auto")
local mmenu34 = last_of_class("Menu")
local plan_item34 = menu_item_with(mmenu34, "Interaction: Plan")
check("T34a mode items present with [now] markers",
    plan_item34 ~= nil
    and menu_item_with(mmenu34, "[now] Interaction: Default") ~= nil
    and menu_item_with(mmenu34, "[now] Runtime: Auto") ~= nil
    and menu_item_with(mmenu34, "Runtime: Full access") ~= nil)
local reqs34 = #records.http_requests
if plan_item34 then plan_item34.callback() end
local posted34 = false
for i34 = reqs34 + 1, #records.http_requests do
    local rq34 = records.http_requests[i34]
    local bd34 = tostring(rq34.body or "")
    if rq34.method == "POST" and bd34:find("set_interaction_mode", 1, true)
        and bd34:find("mode=plan", 1, true) then
        posted34 = true
    end
end
check("T34b Plan item posts set_interaction_mode mode=plan", posted34)

-- T35: HTTP 403 (stale token) fails fast with a diagnosable token hint.
_G.__http_code = 403
Agent:showThreads()
check("T35 403 error mentions token rejected",
    last_infomessage_text():find("token rejected", 1, true) ~= nil,
    last_infomessage_text())
_G.__http_code = nil

-- T36: POST refused on first base retries the next base (pre-connect).
_G.__http_refuse_first = true
_G.__http_refused_done = false
local reqs36 = #records.http_requests
Agent:compose("t1", nil)
local dlg36 = last_of_class("MultiInputDialog")
dlg36._fields = { "hello again" }
local send36 = dlg_button(dlg36, "Send")
if send36 then send36.callback() end
check("T36 refused POST retried on next base (2 attempts)",
    #records.http_requests == reqs36 + 2,
    "attempts=" .. (#records.http_requests - reqs36))
_G.__http_refuse_first = false
pcall(function()
    os.remove(Agent.path .. "/../../settings/agentcompanion/" .. Agent._storagePrefix .. "draft-thread-t1.txt")
end)

-- T37: ANSI/control bytes in agent text are sanitized before widgets.
_G.__fixture = {
    thread = { title = "ANSI Test", status = "completed", model = "m1" },
    messages = {
        { role = "assistant", text = "\27[31mRED\27[0m plain\1ctrl\27[0m end" },
    },
    page = 1, pages = 1,
}
Agent:showThread("t1")
local ansi_box37 = nil
for _, o37 in ipairs(records.classes) do
    if o37._class_name == "TextBoxWidget" and type(o37.text) == "string"
        and o37.text:find("RED", 1, true) then
        ansi_box37 = o37
    end
end
check("T37 ANSI/control stripped from rendered text",
    ansi_box37 ~= nil and ansi_box37.text:find("\27", 1, true) == nil
    and ansi_box37.text:find("RED plainctrl end", 1, true) ~= nil,
    ansi_box37 and ansi_box37.text)

-- T38: running sidebar row shows elapsed Working time, not the live command.
_G.__fixture = {
    threads = {
        { threadId = "t1", title = "Run Test", status = "running", model = "m1",
          waitingForInput = false, activity = "Running: secretcmd",
          workingSince = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 45),
          projectName = "ProjX", ageLabel = "9m" },
    },
}
Agent:showThreads()
check("T38 running row shows Working 45s, not activity command",
    textbox_with("Working 45s") ~= nil and textbox_with("secretcmd") == nil)

do
    local function has_ring(label, suffix)
        for _, group in ipairs(records.classes) do
            if group[4] and group[4].text == label and group[2].file == Agent.path .. "/icons/ui-status" .. (suffix or "") .. ".png" then return true end
        end
    end
    check("Working ring precedes elapsed label", has_ring("Working 45s"))
    _G.__fixture.threads[1].section = "working"
    _G.__fixture.threads[1].status = "completed"
    _G.__fixture.threads[1].waitingOnTask = true
    _G.__fixture.threads[1].waitingSince = os.time() - 665
    Agent:showThreads()
    check("Working section remains with only a background wait",
        entry_index("section", "label", "Working (1)") ~= nil)
    check("Waiting ring uses task clock", has_ring("Waiting 11m", "-waiting"))
end

-- T39: thread screen composer bar + bottom strip + swipe paging.
_G.__fixture = {
    thread = { title = "Composer Test", status = "completed", model = "gpt-x",
               providerLabel = "Codex", providerIcon = "codex", providerInstanceId = "codex",
               contextTokens = 138000, contextMaxTokens = 258000,
               effortDescriptor = { id = "reasoningEffort", type = "select", label = "Reasoning",
                   options = { { id = "high", label = "High" }, { id = "ultra", label = "Ultra" } } },
               options = { { id = "reasoningEffort", value = "high" }, { id = "fast", value = false } } },
    messages = {
        { role = "user", text = "hi there" },
        { role = "assistant", text = "hello from agent" },
    },
    page = 1, pages = 1,
}
local rec39 = #records.classes
Agent:showThread("t1")
local top39 = Agent._lastThreadWidget
check("T39a top widget is swipe InputContainer with Swipe ges_event and onSwipe",
    top39 ~= nil and top39._class_name == "InputContainer"
    and top39.ges_events ~= nil and top39.ges_events.Swipe ~= nil
    and type(top39.onSwipe) == "function" and top39.covers_fullscreen == true)
do
    local strip = textbox_with("Context 53%")
    check("Status strip keeps context without repeating model or provider",
        strip and strip.text:find("138k/258k", 1, true)
        and not strip.text:find("GPT X", 1, true) and not strip.text:find("Codex", 1, true))
    local effort = Agent:_findButton(top39, "Effort")
    check("Independent model and effort controls", effort and Agent:_findButton(top39, "Model")
        and row_test.control_text(top39, "Effort", "High"))
    local requests = #records.http_requests
    effort.callback()
    local menu = last_of_class("Menu")
    check("Direct effort picker marks current option", find_item(menu, "[now] High") and find_item(menu, "Ultra"))
    find_item(menu, "Cancel").callback()
    check("Effort cancel does not configure", #records.http_requests == requests)
    local sent
    local configure = Agent.configureModel
    Agent.configureModel = function(_, tid, model, options)
        sent = { tid = tid, model = model, options = options }
    end
    effort.callback()
    find_item(last_of_class("Menu"), "Ultra").callback()
    check("Changing effort preserves provider, model and disabled switches", sent and sent.tid == "t1"
        and sent.model.provider == "codex" and sent.model.model == "gpt-x"
        and sent.options[1].id == "fast" and sent.options[1].value == false
        and sent.options[2].id == "reasoningEffort" and sent.options[2].value == "ultra")
    Agent.configureModel = configure
end
local composer39 = nil
for _, r39 in ipairs(rows_since(rec39)) do
    if r39[1] ~= nil and r39[1]._class_name == "FrameContainer" then
        composer39 = r39
    end
end
local dlg39_before = count_of_class("MultiInputDialog")
if composer39 and composer39.onTapSelect then
    composer39:onTapSelect()
end
check("T39c tapping composer box opens the compose dialog",
    composer39 ~= nil and count_of_class("MultiInputDialog") == dlg39_before + 1)

-- T39d: a saved draft shows as preview text inside the composer box.
Agent:compose("t1", function() end)
local dlg39d = last_of_class("MultiInputDialog")
if dlg39d then dlg39d._fields = { "draft preview text xyz" } end
local cancel39d = dlg39d and dlg_button(dlg39d, "Cancel")
if cancel39d then cancel39d.callback() end
Agent:showThread("t1")
check("T39d composer box previews the saved draft",
    textbox_with("draft preview text xyz") ~= nil)
pcall(function()
    os.remove(Agent.path .. "/../../settings/agentcompanion/" .. Agent._storagePrefix .. "draft-thread-t1.txt")
end)

-- T39e: book-style paging: swipe right = previous page, swipe left =
-- next page; edge taps mirror them; top-edge swipe-down opens the
-- KOReader menu; mid-screen vertical swipes are ignored.
do
local msgs39 = {}
for i39 = 1, 40 do
    msgs39[i39] = { role = "assistant", text = "filler message number " .. i39 }
end
_G.__fixture = {
    thread = { title = "Long Thread", status = "completed", model = "m1" },
    messages = msgs39,
    page = 1, pages = 1,
}
Agent:showThread("t1")
local w39 = Agent._lastThreadWidget
local ok39_prev = w39 and w39:onSwipe(nil, { direction = "right", pos = { x = 600, y = 800 } })
check("T39e1 swipe right moves to previous subpage",
    ok39_prev == true and Agent._lastThreadWidget ~= w39
    and textbox_with("Page 1 of") ~= nil)
local w39b = Agent._lastThreadWidget
local ok39_next = w39b and w39b:onSwipe(nil, { direction = "left", pos = { x = 600, y = 800 } })
check("T39e2 swipe left returns toward the live tail",
    ok39_next == true and w39b ~= nil and Agent._lastThreadWidget ~= w39b)
local w39c = Agent._lastThreadWidget
local ret39_down = w39c and w39c:onSwipe(nil, { direction = "down", pos = { x = 600, y = 800 } })
check("T39f mid-screen vertical swipe ignored (returns false, same widget)",
    ret39_down == false and Agent._lastThreadWidget == w39c)
local menu39_called = false
UIManagerStub._window_stack = { { widget = { menu = {
    onShowMenu = function() menu39_called = true end } } } }
local w39d = Agent._lastThreadWidget
local ret39_top = w39d and w39d:onSwipe(nil, { direction = "down", pos = { x = 600, y = 10 } })
UIManagerStub._window_stack = nil
check("T39g top-edge swipe down opens KOReader menu",
    ret39_top == true and menu39_called == true)
-- T39i: wider top zone (120px) + diagonal directions (8-way detector).
-- Physical top swipes failed on device: the 44px strip was too thin
-- for a finger and pairs() order let the full-screen Swipe zone win.
-- Wrapped in do/end: the test chunk is near Lua's 200-local limit.
do
menu39_called = false
UIManagerStub._window_stack = { { widget = { menu = {
    onShowMenu = function() menu39_called = true end } } } }
local w39i = Agent._lastThreadWidget
local ret39_wide = w39i and w39i:onSwipe(nil,
    { direction = "south", pos = { x = 600, y = 100 } })
local ret39_diag = w39i and w39i:onSwipe(nil,
    { direction = "southeast", pos = { x = 600, y = 60 } })
local ret39_diag2 = w39i and w39i:onSwipe(nil,
    { direction = "southwest", pos = { x = 300, y = 115 } })
UIManagerStub._window_stack = nil
check("T39i top zone 120px accepts south + diagonal downs",
    ret39_wide == true and ret39_diag == true and ret39_diag2 == true
    and menu39_called == true)
-- T39j: a diagonal down starting BELOW the top strip must still be
-- ignored (no menu, no paging), so mid-screen content swipes stay safe.
local ret39_mid = w39i and w39i:onSwipe(nil,
    { direction = "southeast", pos = { x = 600, y = 300 } })
check("T39j diagonal down below top strip ignored",
    ret39_mid == false and Agent._lastThreadWidget == w39i)
end
local w39e = Agent._lastThreadWidget
local ok39_tap = w39e and w39e.onTapNext and w39e:onTapNext()
check("T39h right-edge tap handler exists and consumes",
    ok39_tap == true and w39e.onTapPrev ~= nil)
end

do
-- T40: detail runs collapse into a "Worked for Xs" header (T3-style).
_G.__fixture = {
    thread = { title = "Worked Test", status = "completed", model = "m1",
               providerLabel = "Codex", options = {} },
    items = {
        { kind = "user", text = "fix the bug please" },
        { kind = "command", title = "ran the tests", detail = "42 passed",
          startedAt = "2026-12-14T10:00:00", completedAt = "2026-12-14T10:00:48" },
        { kind = "file", title = "Edited main.lua", detail = "patch text",
          startedAt = "2026-12-14T10:00:50", completedAt = "2026-12-14T10:01:02" },
        { kind = "subagent", title = "Subagent: explore", detail = "looking around", childThreadId = "explore-id",
          startedAt = "2026-12-14T10:01:05", completedAt = "2026-12-14T10:01:20" },
        { kind = "assistant", text = "Bug fixed. See the patch." },
    },
    page = 1, pages = 1,
}
rec40 = #records.classes
lines_before40 = count_of_class("LineWidget")
Agent:showThread("t1")
check("T40a worked header collapsed with duration, steps, subagent count",
    textbox_with("Worked for 1m 20s") ~= nil and textbox_with("3 steps") ~= nil
    and textbox_with("1 subagent") ~= nil)
check("T40b step details hidden while collapsed",
    textbox_with("ran the tests") == nil and textbox_with("42 passed") == nil)
check("T40c prompt bubble and answer visible with worked folded",
    find_box("fix the bug please") ~= nil and textbox_with("Bug fixed. See the patch.") ~= nil)
sep40_ok = false
for i40 = rec40 + 1, #records.classes do
    o40 = records.classes[i40]
    if o40._class_name == "LineWidget" and type(o40.dimen) == "table" and o40.dimen.w == 1212 then
        sep40_ok = true
    end
end
check("T40d separator line under header (with dimen)", sep40_ok
    and count_of_class("LineWidget") > lines_before40)

-- T41: tapping the worked header expands its steps inline.
worked_row41 = nil
for _, r41 in ipairs(rows_since(rec40)) do
    if r41[1] ~= nil and type(r41[1].text) == "string"
        and r41[1].text:find("Worked for", 1, true) then
        worked_row41 = r41
    end
end
if worked_row41 and worked_row41.onTapSelect then
    worked_row41:onTapSelect()
end
do
    local function tap(since, label)
        for _, row in ipairs(rows_since(since)) do
            if row[1] and row[1].text and row[1].text:find(label, 1, true) then
                row:onTapSelect()
                return true
            end
        end
    end
    check("T41a opening work shows labels without output",
        worked_row41 ~= nil and textbox_with("ran the tests", rec40) ~= nil
        and textbox_with("42 passed", rec40) == nil and textbox_with("patch text", rec40) == nil)
    local before = #records.classes
    check("T41b opening a command shows only its output",
        tap(rec40, "ran the tests") and textbox_with("42 passed", before) ~= nil
        and textbox_with("patch text", before) == nil)
    local opened = #records.classes
    check("T41c closing a command keeps its group open",
        tap(before, "ran the tests") and textbox_with("ran the tests", opened) ~= nil
        and textbox_with("42 passed", opened) == nil)

    local child = row_test.find_row(rows_since(opened), "Subagent: explore")
    before = #records.classes
    if child then child:onHoldSelect() end
    check("T41 child summary is available on hold", textbox_with("looking around", before) ~= nil)
    local show, target = Agent.showThread, nil
    Agent.showThread = function(_, tid) target = tid end
    child = row_test.find_row(rows_since(before), "Subagent: explore")
    if child then child:onTapSelect() end
    Agent.showThread = show
    check("T41 tapping a subagent still opens its thread", target == "explore-id")

    local fixture = { thread = { threadId = "fail", status = "completed", title = "Failure" },
        page = 1, pages = 1, items = {
            { kind = "command", title = "first test (exit 1)", detail = "failure log", runId = "r", ordinal = 5 },
            { kind = "todo", title = "Retry" },
            { kind = "tool", title = "second test", detail = "retry log", runId = "r" },
            { kind = "assistant", text = "Finished retrying." },
        } }
    before = #records.classes
    Agent:showThread("fail", 1, 1, true, false, fixture)
    check("T41d failures stay visible without dumping output",
        textbox_with("1 failed", before) ~= nil and textbox_with("failure log", before) == nil
        and textbox_with("Finished retrying.", before) ~= nil)
    opened = #records.classes
    check("T41e separate groups in the same run open independently",
        tap(before, "Worked") and textbox_with("first test", opened) ~= nil
        and textbox_with("second test", opened) == nil and textbox_with("failure log", opened) == nil)
    before = #records.classes
    check("T41f failed output remains accessible",
        tap(opened, "first test") and textbox_with("failure log", before) ~= nil)
    table.insert(fixture.items, 1, { kind = "command", title = "earlier test", detail = "other log",
        runId = "r", ordinal = 4 })
    before = #records.classes
    Agent:showThread("fail", 1, 1, true, false, fixture)
    check("T41g refreshed work keeps the selected command open",
        textbox_with("failure log", before) ~= nil and textbox_with("other log", before) == nil)
    fixture.items = {
        { kind = "command", title = "npm run build\n--verbose", detail = string.rep("compiled\n", 100),
          runId = "long" },
        { kind = "assistant", text = "The build succeeded." },
    }
    before = #records.classes
    Agent:showThread("fail", 1, 1, true, false, fixture)
    opened = #records.classes
    tap(before, "Worked")
    local label = textbox_with("Ran npm run build --verbose", opened)
    check("T41h multiline commands use one width-limited row and leave the answer visible",
        label and label._class_name == "TextWidget" and label.max_width
        and textbox_with("compiled", opened) == nil and textbox_with("The build succeeded.", opened) ~= nil)
    before = #records.classes
    check("T41i tapping the label restores the multiline command and output",
        tap(opened, "npm run build") and textbox_with("npm run build\n--verbose", before) ~= nil
        and textbox_with("compiled", before) ~= nil)
end

-- T42: effort can change for non-Codex providers, model kept.
_G.__fixture = {
    models = {
        { provider = "opencode", model = "ember-go/muse-ember-1.1-free", driver = "opencode",
          effortOption = "variant", efforts = { "low", "high", "max" }, favorite = true },
    },
}
Agent._modelsCache = nil; Agent:showModels("t1", nil, "opencode", "ember-go/muse-ember-1.1-free", { { id = "variant", value = "high" } })
menu42 = last_of_class("Menu")
keep42 = menu_item_with(menu42, "Options (keep model)")
check("T42a keep-model effort item present", keep42 ~= nil)
if keep42 then keep42.callback() end
find_item(last_of_class("Menu"), "Effort:").callback()
emenu42 = last_of_class("Menu")
check("T42b opencode effort menu offers max with [now] high",
    menu_item_with(emenu42, "max") ~= nil and menu_item_with(emenu42, "[now] high") ~= nil)
max42 = menu_item_with(emenu42, "max")
if max42 then max42.callback() end
find_item(last_of_class("Menu"), "Apply").callback()
last_req42 = records.http_requests[#records.http_requests] or {}
check("T42c keep-model effort posts variant=max for same model",
    tostring(last_req42.body or ""):find("optionId=variant", 1, true) ~= nil
    and tostring(last_req42.body or ""):find("optionValue=max", 1, true) ~= nil
    and tostring(last_req42.body or ""):find("model=ember-go", 1, true) ~= nil,
    tostring(last_req42.body))

-- T43: waiting takes priority over the running state.
_G.__fixture = {
    thread = { title = "Waiting Test", status = "running", model = "m1",
               pendingRequestCount = 1 },
    items = { { kind = "assistant", text = "working on it" } },
    page = 1, pages = 1,
}
Agent:showThread("t1")
check("Waiting takes priority over working", find_box("Waiting") ~= nil)

-- T44: an interrupted final run is labelled like T3 ("You stopped after...").
_G.__fixture = {
    thread = { title = "Stopped Test", status = "interrupted", model = "m1", options = {} },
    items = {
        { kind = "user", text = "do the thing" },
        { kind = "tool", title = "ran a tool",
          startedAt = "2026-12-14T10:00:00", completedAt = "2026-12-14T10:00:30" },
    },
    page = 1, pages = 1,
}
Agent:showThread("t1")
check("T44 interrupted run labelled You stopped after 30s",
    textbox_with("You stopped after 30s") ~= nil)

-- T45: the live run stays COLLAPSED while the agent works (T3-style,
-- user feedback 2026-12-17); only the one-line "now" row shows the
-- latest step. Tapping the header expands it; tapping again folds it.
_G.__fixture = {
    thread = { title = "Live Run", status = "running", running = true, model = "m1", options = {} },
    items = {
        { kind = "user", text = "check things" },
        { kind = "assistant", text = "Checking now." },
        { kind = "command", title = "ran the suite", detail = "ok output",
          startedAt = "2026-12-14T10:00:00", completedAt = "2026-12-14T10:00:20" },
    },
    page = 1, pages = 1,
}
Agent._expandedWorked = {}
rec45 = #records.classes
Agent:showThread("t1")
check("T45a live run collapsed with now-row while running",
    textbox_with("Working for 20s") ~= nil
    and textbox_with("> ran the suite") ~= nil)
wrow45 = nil
for _, r45 in ipairs(rows_since(rec45)) do
    if r45[1] ~= nil and type(r45[1].text) == "string"
        and r45[1].text:find("Working for", 1, true) then
        wrow45 = r45
    end
end
tap45 = #records.classes
if wrow45 and wrow45.onTapSelect then
    wrow45:onTapSelect()
end
suite_after45 = false
now_row_after45 = false
for i45 = tap45 + 1, #records.classes do
    o45 = records.classes[i45]
    if (o45._class_name == "TextBoxWidget" or o45._class_name == "TextWidget") and type(o45.text) == "string" then
        if o45.text:find("> ran the suite", 1, true) then
            now_row_after45 = true
        elseif o45.text:find("ran the suite", 1, true) then
            suite_after45 = true
        end
    end
end
-- After the tap the run is EXPANDED: bare step title present, the
-- "> now" row gone. T45c folds it back via a second header tap.
check("T45b tapping live worked header expands it",
    wrow45 ~= nil and suite_after45 == true and now_row_after45 == false)

do
    local before = #records.classes
    for _, row in ipairs(rows_since(tap45)) do
        if row[1] and row[1].text and row[1].text:find("Working for", 1, true) then
            row:onTapSelect()
            break
        end
    end
    check("T45c collapsing live work restores only the current activity",
        textbox_with("> ran the suite", before) ~= nil and textbox_with("ok output", before) == nil)
end

-- T46: sidebar shows running subagents only, never the historical total.
do
local before_sidebar = #records.classes
_G.__fixture = {
    threads = {
        { threadId = "t1", title = "Parent Chat", status = "completed", model = "m1",
          waitingForInput = false, projectName = "ProjX", ageLabel = "9m",
          childCount = 269, runningChildCount = 2 },
        { threadId = "t2", title = "Quiet Parent", status = "completed", model = "m2",
          waitingForInput = false, projectName = "ProjX", ageLabel = "8m",
          childCount = 40, runningChildCount = 0 },
    },
}
Agent:showThreads()
check("T46 sidebar shows running subagents only, not totals",
    textbox_with("2 sub running", before_sidebar) ~= nil and textbox_with("269", before_sidebar) == nil)
end

-- T47: thread header counts running subagents only.
_G.__fixture = {
    thread = { title = "Sub Test", status = "running", model = "m1", options = {} },
    children = {
        { threadId = "c1", title = "kid one", running = true },
        { threadId = "c2", title = "kid two", running = false },
        { threadId = "c3", title = "kid three", running = true },
    },
    items = { { kind = "assistant", text = "hi" } },
    page = 1, pages = 1,
}
Agent:showThread("t1")
check("T47 header counts running subagents only",
    textbox_with("Subagents running: 2") ~= nil and textbox_with("Subagents: 3") == nil)
end

-- T48: right-side row statuses (Approval / Input / Done / age-ago).
_G.__fixture = {
    threads = {
        { threadId = "t1", title = "Approval Chat", status = "completed", model = "m1",
          waitingForInput = true, waitingKind = "command_approval",
          projectName = "PX", ageLabel = "5m" },
        { threadId = "t2", title = "Input Chat", status = "completed", model = "m1",
          waitingForInput = true, waitingKind = "user_input",
          projectName = "PX", ageLabel = "6m" },
        { threadId = "t3", title = "Done Chat", status = "completed", model = "m1",
          unread = true, projectName = "PX", ageLabel = "7m" },
        { threadId = "t4", title = "Plain Chat", status = "completed", model = "m1",
          projectName = "PX", ageLabel = "9m" },
    },
}
Agent:showThreads()
check("T48 right statuses Approval/Needs input/Done/9m ago",
    find_box("Approval") ~= nil and find_box("Needs input") ~= nil
    and find_box("Done") ~= nil and find_box("9m ago") ~= nil)

do
    local previous = _G.__fixture
    local function check_icon(label, name)
        local found = false
        for _, group in ipairs(records.classes) do
            if group[4] and group[4].text == label and group[2]
                and group[2].file == Agent.path .. "/icons/ui-" .. name .. ".png" then found = true end
        end
        check("Sidebar glyph for " .. label, found)
    end
    check_icon("Approval", "status-approval")
    check_icon("Needs input", "status-input")
    check_icon("Done", "status-done")
    for _, case in ipairs({
        {"Failed", "status-failed", {attention="failed"}},
        {"Woke", "status-woke", {woke=true}},
        {"Request", "status-request", {sidebarState="request"}},
        {"Limited", "status-failed", {sidebarState="limited"}},
        {"Offline", "status-connection", {status="offline"}},
        {"Setting up", "status", {sidebarState="preparing"}},
        {"Goal", "status", {sidebarState="goal"}},
        {"Queued", "status", {status="queued"}},
    }) do
        local row = case[3]
        row.threadId, row.title = "status-test", "Test"
        _G.__fixture = {threads={row}}
        Agent:showThreads()
        check_icon(case[1], case[2])
    end
    _G.__fixture = previous
    Agent:showThreads()
end

check("Unread titles and status are bold, read titles are regular",
    find_box("Done Chat").bold and find_box("Done").bold and not find_box("Plain Chat").bold)
check("Thread title has a real bold font", find_box("Test One").bold or find_box("Waiting Test").bold)
do
    local rows = Agent._sidebarData.threads
    _G.__fixture = { thread = { title = "Done Chat", status = "completed", projectName = "Project" },
        items = { { kind = "assistant", text = "answer" } }, page = 1, pages = 1 }
    local top_widget = Agent._topWidget
    Agent._topWidget = function(self) return self._lastThreadWidget end
    Agent:showThread("t3")
    Agent._topWidget = top_widget
    check("Opening a finished thread clears Done in the cached sidebar", rows[3].unread == false)
    check("Finished thread has a bold heading and no Idle prefix", find_box("Done Chat").bold and find_box("Project"))
end

-- T49: identical thread refetch is hash-gated (same widget kept).
_G.__fixture = {
    thread = { title = "Gate Test", status = "completed", model = "m1", options = {} },
    items = { { kind = "assistant", text = "gate body" } },
    page = 1, pages = 1,
}
Agent:showThread("t1")
gate_w49 = Agent._lastThreadWidget
ok49 = Agent:showThread("t1")
check("T49 identical refetch keeps existing thread widget",
    ok49 == true and gate_w49 ~= nil and Agent._lastThreadWidget == gate_w49)

-- T50: T3-style block layout (disc bullets with hanging indent,
-- large headings, numbered lists) and compact context (1000000 -> 1m).
_G.__fixture = {
    thread = { title = "Blocks Test", status = "completed", model = "m1", options = {},
               contextTokens = 210000, contextMaxTokens = 1000000 },
    items = { { kind = "assistant", text = "\239\191\178##Tests run\239\191\179\n\n"
        .. "- Local checks \239\191\178pass\239\191\179 today\n"
        .. "  with a wrapped continuation line\n- CI green\n\n"
        .. "1. First step\n2. Second step\n\nClosing paragraph here." } },
    page = 1, pages = 1,
}
Agent:showThread("t50tid")
check("T50a disc bullet glyph box built", find_box("•") ~= nil)
item_box50 = textbox_with("wrapped continuation line")
check("T50b bullet item hangs in narrower column",
    item_box50 ~= nil and item_box50.width == 1236 - 24 - 30,
    item_box50 and tostring(item_box50.width))
head_box50 = textbox_with("Tests run")
check("T50c heading renders large (level 2 = 22)",
    head_box50 ~= nil and head_box50.face ~= nil and head_box50.face.size == 22,
    head_box50 and head_box50.face and tostring(head_box50.face.size))
check("T50d dash markers gone, numbered markers kept",
    find_box("- Local checks") == nil and find_box("1.") ~= nil and find_box("2.") ~= nil)
check("T50e context strip compacts 1000000 to 1m",
    textbox_with("210k/1m") ~= nil)

-- T51: _uidumpLines emits a structured tree (heading size + encoded
-- bullet glyph) for tests/ui_compare.py.
do
    local ok51, dump_lines51 = pcall(function()
        return Agent:_uidumpLines(Agent._lastThreadWidget)
    end)
    local joined51 = ok51 and table.concat(dump_lines51, "\n") or ""
    check("T51 uidump has heading size=22 and encoded bullet glyph",
        ok51 and joined51:find("DUMP|", 1, true) ~= nil
        and joined51:find("size=22", 1, true) ~= nil
        and joined51:find("<E2><80><A2>", 1, true) ~= nil,
        joined51:sub(1, 160))
end

-- T52: heading levels (server-encoded h1 = 25, legacy whole-line
-- bold = level 2 = 22).
do
    _G.__fixture = {
        thread = { title = "Levels", status = "completed", model = "m1", options = {} },
        items = { { kind = "assistant", text = "\239\191\178#Big Top Level\239\191\179\n\n"
            .. "body text\n\n\239\191\178Old Style Heading\239\191\179\n\nmore body" } },
        page = 1, pages = 1,
    }
    Agent:showThread("t52tid")
    big52 = textbox_with("Big Top Level")
    old52 = textbox_with("Old Style Heading")
    check("T52 heading levels h1=25 legacy=22",
        big52 ~= nil and big52.face ~= nil and big52.face.size == 25
        and old52 ~= nil and old52.face ~= nil and old52.face.size == 22,
        tostring(big52 and big52.face.size) .. "/" .. tostring(old52 and old52.face.size))
end

-- T53: loose list (blank line between items) widens the item gap.
do
    _G.__fixture = {
        thread = { title = "Loose", status = "completed", model = "m1", options = {} },
        items = { { kind = "assistant", text = "- one item\n\n- two item\n\nclosing para" } },
        page = 1, pages = 1,
    }
    Agent:showThread("t53tid")
    local found10 = false
    for _, o in ipairs(records.classes) do
        if o._class_name == "VerticalSpan" and o.width == 10 then
            found10 = true
        end
    end
    check("T53 loose list gap is 10px", found10)
end

-- T54: long replies chunk into small paging units (pages fill, no
-- half-empty screens) and a separator line sits above the model strip.
do
    local longline54 = string.rep("alpha ", 24)
    local parts54 = {}
    for i = 1, 20 do
        parts54[i] = longline54
    end
    _G.__fixture = {
        thread = { title = "Long", status = "completed", model = "m1", options = {},
                   contextTokens = 100, contextMaxTokens = 1000000 },
        items = { { kind = "assistant", text = table.concat(parts54, "\n") } },
        page = 1, pages = 1,
    }
    Agent:showThread("t54tid")
    -- Only the visible subpage is built, so chunking shows up as a
    -- subpage total >= 3 in the page label instead of box count.
    local subs54 = 0
    for _, o in ipairs(records.classes) do
        if o._class_name == "TextBoxWidget" and type(o.text) == "string" then
            local tot54 = o.text:match("^Page %d+ of (%d+)$")
            if tot54 then
                subs54 = tonumber(tot54) or 0
            end
        end
    end
    check("T54 long reply chunks into >=3 subpages", subs54 >= 3, tostring(subs54))
    check("T54 separator line above model strip (header + strip rules)",
        count_of_class("LineWidget") >= 2, tostring(count_of_class("LineWidget")))
end

-- T55: models menu opens from the disk cache with HTTP down
-- (cold-start lag measured 13s on device before this).
do
    local dir55 = Agent.path .. "/../../settings/agentcompanion"
    pcall(os.execute, 'mkdir "' .. dir55 .. '" 2>nul')
    _G.__fixture = { models = { { provider = "codex", model = "diskm1" } } }
    _G.__http_ok = true
    Agent._modelsCache = nil
    Agent:showModels("t1", nil)
    Agent._modelsCache = nil
    _G.__http_ok = false
    Agent:showModels("t1", nil)
    _G.__http_ok = true
    local menu55 = last_of_class("Menu")
    check("T55 models menu opens from disk cache with http down",
        menu55 ~= nil and find_item(menu55, "Diskm1") ~= nil)
    pcall(os.remove, dir55 .. "/" .. Agent._storagePrefix .. "models-cache-v2.json")
end

-- T56: successful configure patches the thread cache and reports
-- optimistic=true so the caller repaints without a refetch.
do
    _G.__fixture = {
        thread = { title = "Opt", status = "completed", model = "m1",
                   providerInstanceId = "codex", options = {
                       { id = "reasoningEffort", value = "low" } } },
        items = { { kind = "assistant", text = "body" } },
        page = 1, pages = 1,
        models = { { provider = "codex", model = "m2",
                     effortOption = "reasoningEffort", efforts = { "low", "high" } } },
    }
    _G.__http_ok = true
    Agent:showThread("t1")
    Agent._modelsCache = { data = { models = _G.__fixture.models }, at = os.time() }
    local after56 = nil
    local reqs56 = #records.http_requests
    Agent:showModels("t1", function(opt) after56 = opt end, "codex", "m1", { { id = "reasoningEffort", value = "low" } })
    local m56 = last_of_class("Menu")
    local item56 = m56 and find_item(m56, "M2")
    if item56 and item56.callback then item56.callback() end
    find_item(last_of_class("Menu"), "Effort:").callback()
    local em56 = last_of_class("Menu")
    local hi56 = em56 and find_item(em56, "high")
    if hi56 and hi56.callback then hi56.callback() end
    find_item(last_of_class("Menu"), "Apply").callback()
    local patched56 = false
    if Agent._threadDataCache then
        for _, ent56 in pairs(Agent._threadDataCache) do
            if type(ent56) == "table" and type(ent56.data) == "table"
                and type(ent56.data.thread) == "table"
                and ent56.data.thread.model == "m2" then
                patched56 = true
            end
        end
    end
    check("T56 configure optimistic patch, no refetch",
        after56 == true and patched56
        and #records.http_requests == reqs56 + 1,
        "after=" .. tostring(after56) .. " reqs=" .. tostring(#records.http_requests - reqs56))
end

-- T57: model picker shows short display labels; duplicate basenames
-- get a disambiguating tag; server-provided labels win.
do
    Agent._modelsCache = { data = { models = {
        { provider = "opencode", model = "opencode/muse-1" },
        { provider = "opencode", model = "ember-go/muse-1" },
        { provider = "codex", model = "gpt-x", label = "Pretty GPT" },
    } }, at = os.time() }
    Agent:showModels("t1", nil)
    local menu57 = last_of_class("Menu")
    check("T57 display labels: dup basenames tagged, server label wins",
        menu57 ~= nil
        and find_item(menu57, "Muse 1 (opencode)") ~= nil
        and find_item(menu57, "Muse 1 (ember-go)") ~= nil
        and find_item(menu57, "Pretty GPT") ~= nil)
end

-- T58: stale usage cache paints immediately with the network down (no
-- loading dialog, no error); refresh is deferred to a timer.
do
    _G.__http_ok = false
    Agent._usageDays = 30
    Agent._usageMetric = "tokens"
    Agent._usageDiskTried = true
    Agent._usageUpdatingSince = nil
    Agent._usageDataCache = { u30 = { at = os.time() - 1000, data = {
        providers = { { provider = "opencode", label = "StaleCacheProv", icon = "opencode",
            turns = 9, threads = 2, inputTokens = 1000, outputTokens = 500, totalTokens = 1500,
            ageLabel = "now", models = {} } },
        totals = { turns = 9, threads = 2, inputTokens = 1000, outputTokens = 500 },
    } } }
    local im_before58 = count_of_class("InfoMessage")
    local recs58 = #records.http_requests
    Agent:showUsage()
    check("T58 stale usage paints from cache with http down",
        textbox_with("StaleCacheProv") ~= nil
        and count_of_class("InfoMessage") == im_before58
        and #records.http_requests == recs58,
        "im=" .. tostring(count_of_class("InfoMessage") - im_before58)
            .. " reqs=" .. tostring(#records.http_requests - recs58))
    _G.__http_ok = true
    Agent._usageDataCache = nil
    Agent._usageDiskTried = true
end

-- T59: server "updating" placeholder (cold scan in flight) shows
-- progress text instead of fake zeros / "No usage", and is not cached.
do
    _G.__http_ok = true
    _G.__fixture = { updating = true, providers = {}, totals = {}, note = "Usage is updating" }
    Agent._usageDays = 30
    Agent._usageMetric = "tokens"
    Agent._usageDataCache = {}
    Agent._usageDiskTried = true
    Agent._usageUpdatingSince = nil
    local im_before59 = count_of_class("InfoMessage")
    local rec_before59 = #records.classes
    Agent:showUsage()
    local function new_tb59(substr)
        for i = rec_before59 + 1, #records.classes do
            local o = records.classes[i]
            if o._class_name == "TextBoxWidget" and type(o.text) == "string"
                and o.text:find(substr, 1, true) then
                return o
            end
        end
        return nil
    end
    check("T59 updating payload shows progress, not zeros/No usage",
        new_tb59("Updating usage") ~= nil
        and new_tb59("No usage in this period") == nil
        and new_tb59("in 0") == nil
        and Agent._usageDataCache["u30"] == nil,
        "upd=" .. tostring(new_tb59("Updating usage") ~= nil)
            .. " nousage=" .. tostring(new_tb59("No usage in this period") ~= nil)
            .. " in0=" .. tostring(new_tb59("in 0") ~= nil)
            .. " im=" .. tostring(count_of_class("InfoMessage") - im_before59)
            .. " cache=" .. tostring(Agent._usageDataCache and Agent._usageDataCache["u30"]))
    Agent._usageUpdatingSince = nil
    Agent._usageDataCache = nil
    Agent._usageDiskTried = true
end

-- The offline gallery must use the same PNGs at both sizes and close cleanly.
do
    local menu, seen = {}, {}
    local before, requests = #records.shown, #records.http_requests
    Agent:addToMainMenu(menu)
    menu.kindle_agent_gestures.callback()
    local help = records.shown[#records.shown]
    check("Offline gestures distinguish list actions from paging", help.text:find("Settle, Snooze", 1, true)
        and help.text:find("right edge", 1, true) and #records.http_requests == requests)
    require("ui/uimanager"):close(help)
    menu.kindle_agent_icons.callback()
    for page = 1, 30 do
        local frame = records.shown[#records.shown]
        local first = frame[1][4][1].file
        if seen[first] then break end
        for _, row in ipairs(frame[1]) do
            if row._class_name == "HorizontalGroup" then
                assert(row[1].width == 36 and row[3].width == 72 and row[1].file == row[3].file)
                assert(not row[5].text:find("(missing)", 1, true))
                seen[row[1].file] = true
            end
        end
        last_of_class("ButtonTable").buttons[1][3].callback()
    end
    for line in io.lines(Agent.path .. "/icons/providers.tsv") do
        local key = line:match("^%S+")
        assert(seen[Agent.path .. "/icons/" .. key .. ".png"], key)
    end
    last_of_class("ButtonTable").buttons[1][1].callback()
    last_of_class("ButtonTable").buttons[1][2].callback()
    check("Offline provider gallery", #records.shown == before and #records.http_requests == requests)
end

-- Dynamic model controls. All POSTs below go through the stub HTTP transport.
do
    local model = { provider = "personal-codex", model = "alpha", label = "Alpha",
        optionDescriptors = {
            { id = "reasoningEffort", label = "Reasoning", type = "select", defaultValue = "medium",
              options = { { id = "medium", label = "Medium" }, { id = "persistent", label = "Persistent" } } },
            { id = "serviceTier", label = "Speed", type = "select",
              options = { { id = "standard", label = "Standard", isDefault = true },
                  { id = "priority", label = "Fast", description = "Increased usage" } } },
            { id = "parallel", label = "Parallel", type = "boolean", currentValue = false },
        } }
    local current = {
        { id = "reasoningEffort", value = "persistent" },
        { id = "parallel", value = true },
        { id = "obsolete", value = "old" },
    }
    local function pick(name)
        local menu = last_of_class("Menu")
        local entry = find_item(menu, name)
        for i, item in ipairs(menu.item_table) do
            if item.text == name then entry = item break end
        end
        assert(entry, "missing menu item: " .. name)
        entry.callback()
    end
    local function has(name)
        return find_item(last_of_class("Menu"), name) ~= nil
    end
    -- Capture what the plugin passes to KOReader's JSON encoder, including
    -- native false. A deterministic stand-in also verifies form escaping.
    local saved_encode, encoded = json_stub.encode, nil
    json_stub.encode = function(t)
        if not t[1] or not t[1].id then return saved_encode(t) end
        encoded = t
        local fields = {}
        for i, opt in ipairs(t) do
            local value = type(opt.value) == "boolean" and tostring(opt.value) or string.format("%q", opt.value)
            fields[i] = string.format('{"id":"%s","value":%s}', opt.id, value)
        end
        return "[" .. table.concat(fields, ",") .. "]"
    end
    Agent._modelsCache = { data = { models = { model } }, at = os.time() }
    local original = { providerInstanceId = model.provider, model = model.model, options = current }
    Agent._threadDataCache = { ["opt:last"] = { data = { thread = original } } }
    Agent:showModels("opt", nil, model.provider, model.model, current)
    local before = #records.http_requests
    pick("Options (keep model)")
    check("Dynamic options show current and default", has("Reasoning: Persistent")
        and has("Speed: Default (Standard)") and has("Parallel: On"))
    pick("Parallel:")
    pick("Off")
    pick("Cancel")
    check("Option cancellation does not mutate state", #records.http_requests == before
        and current[2].value == true and original.options == current)
    pick("Alpha")
    pick("Speed:")
    pick("Fast (Increased usage)")
    pick("Parallel:")
    pick("Off")
    check("Staged controls wait for Apply", has("Speed: Fast") and has("Parallel: Off")
        and #records.http_requests == before)
    _G.__fixture = { ok = true, options = { { id = "serviceTier", value = "priority" } } }
    pick("Apply")
    local body = records.http_requests[#records.http_requests].body
    check("Dynamic options keep sibling values and encode false", encoded and #encoded == 3
        and encoded[1].value == "persistent" and encoded[2].value == "priority"
        and encoded[3].value == false and body:find("&options=%5B", 1, true)
        and body:find("%3Afalse", 1, true) and not body:find("optionId=", 1, true)
        and original.options == _G.__fixture.options)
    Agent:showModels("opt", nil, "other-instance", model.model, current)
    pick("Alpha")
    check("Changing provider resets previous model choices", has("Parallel: Default (Off)")
        and has("Reasoning: Default (Medium)"))
    pick("Apply")
    check("Reset explicitly sends []", records.http_requests[#records.http_requests].body:find(
        "options=%5B%5D", 1, true) ~= nil)
    Agent:showModels("opt", nil, model.provider, model.model, current)
    _G.__fixture = { models = { model, { provider = "other", model = "beta", label = "Beta" } } }
    pick("Refresh models")
    check("Manual refresh replaces catalog", has("Beta")
        and records.http_requests[#records.http_requests].url:find("/api/models?fresh=1", 1, true) ~= nil)
    pick("Cancel")
    _G.__fixture = { projects = { { projectId = "demo", name = "Example" } } }
    Agent:newThreadFlow()
    pick("Example")
    local dialog = last_of_class("MultiInputDialog")
    dialog._fields = { "test only" }
    dialog.buttons[1][2].callback()
    local count = #records.http_requests
    pick("Alpha")
    pick("Reasoning:")
    pick("Persistent")
    pick("Parallel:")
    pick("On")
    check("New thread waits for Start and send", #records.http_requests == count)
    _G.__fixture = { ok = false, note = "fake response" }
    pick("Start and send")
    local sent = records.http_requests[#records.http_requests]
    check("New thread POST carries dynamic controls", sent.method == "POST"
        and sent.url:find("/api/threads", 1, true) and sent.body:find("options=%5B", 1, true)
        and #encoded == 2 and encoded[1].value == "persistent" and encoded[2].value == true)
    json_stub.encode = saved_encode
end

-- Simulate asynchronous device timers. Running all scheduleIn callbacks
-- immediately would hide stale generations and skip paint-first navigation.
do
    local saved_schedule = UIManagerStub.scheduleIn
    local timers = {}
    function UIManagerStub:scheduleIn(delay, callback)
        timers[#timers + 1] = { delay = delay, callback = callback }
    end
    local function tick(delay)
        local pending = timers
        timers = {}
        for i, timer in ipairs(pending) do
            if timer.delay == delay then timer.callback() end
        end
    end
    local function requests(suffix)
        local count = 0
        for i, request in ipairs(records.http_requests) do
            if request.url:find(suffix, 1, true) then count = count + 1 end
        end
        return count
    end
    local function detail(page)
        return { thread = { title = "Timers", liveVersion = "v1", status = "completed" },
            items = { { kind = "assistant", text = "repeated content" } }, page = page, pages = 2 }
    end
    Agent._pfProbeDone = false
    Agent._sidebarWidget, Agent._lastThreadWidget = nil, nil
    Agent._threadDataCache = {}
    Agent._sidebarData = { threads = { { threadId = "timers", title = "Timers" } } }
    Agent._searchQuery = nil
    _G.__fixture = detail(2)
    assert(Agent:showThread("timers", nil, nil, true))
    local first = Agent._lastThreadWidget
    local before = requests("/timers/live")
    Agent:onResume()
    _G.__fixture = { version = "v1" }
    tick(2)
    check("Wake resumes exactly one live poll", requests("/timers/live") == before + 1)
    Agent:_findButton(first, "Back").callback()
    tick(4)
    Agent._sidebarData.threads[1].unread = true
    Agent:showThread("timers")
    check("Cached reopen clears the local Done badge", Agent._sidebarData.threads[1].unread == false)
    for _, timer in ipairs(timers) do if timer.delay == 0.6 then timer.callback() end end
    check("Cached reopen syncs the visit", requests("/timers/action") == 1)
    tick(2)
    check("Cached reopen restarts live updates", Agent._lastThreadWidget == first
        and requests("/timers/live") == before + 2)
    UIManagerStub._window_stack = { { widget = first } }
    Agent._threadDataCache["timers:1"] = { data = detail(1), at = os.time() }
    first.onTapPrev()
    check("Same-version previous page rendered", Agent._threadDisplayKey == "timers:1"
        and Agent._lastThreadWidget ~= first)
    UIManagerStub._window_stack = { { widget = Agent._lastThreadWidget } }
    _G.__fixture = detail(1)
    Agent:_findButton(Agent._lastThreadWidget, "Reload").callback()
    check("Reload fetches fresh page", requests("/timers?page=1&fresh=1") == 1)
    UIManagerStub._window_stack = nil

    local tail = detail(2)
    tail.items[2] = { kind = "user", text = "sent" }
    tail._optimisticText, tail._optimisticAt = "sent", os.time()
    Agent._threadDataCache["timers:last"] = { data = tail, at = os.time() }
    Agent:showThread("timers", nil, "last", nil, true, tail)
    _G.__fixture = detail(2)
    Agent:showThread("timers", nil, "last", nil, true)
    check("Lagging fetch preserves optimistic bubble", #_G.__fixture.items == 2
        and _G.__fixture._optimisticText == "sent")
    _G.__fixture = detail(2)
    _G.__fixture.items[2] = { kind = "user", text = "sent" }
    Agent:showThread("timers", nil, "last", nil, true)
    check("Server copy clears optimistic tag without duplicate", #_G.__fixture.items == 2
        and _G.__fixture._optimisticText == nil)
    _G.__fixture._optimisticText = "**sent**"
    _G.__fixture._optimisticAfter, _G.__fixture._optimisticDigest = 18, "same"
    _G.__fixture = detail(2)
    _G.__fixture.items[2] = { kind = "user", text = "sent", ordinal = 18, promptDigest = "same" }
    Agent:showThread("timers", nil, "last", nil, true)
    check("Older identical prompt cannot acknowledge a repeat", #_G.__fixture.items == 3
        and _G.__fixture._optimisticAfter == 18)
    _G.__fixture = detail(2)
    _G.__fixture.items[2] = { kind = "user", text = "sent", ordinal = 22, promptDigest = "same" }
    Agent:showThread("timers", nil, "last", nil, true)
    check("New formatted prompt reconciles by digest", #_G.__fixture.items == 2
        and _G.__fixture._optimisticText == nil)
    _G.__fixture._optimisticText, _G.__fixture._optimisticAt = "sent", os.time() - 31
    _G.__fixture = detail(2)
    Agent:showThread("timers", nil, "last", nil, true)
    check("Optimistic expiry uses send timestamp", #_G.__fixture.items == 1)

    -- T3 names the chat while its first response is still streaming.
    timers = {}
    local placeholder = detail(2)
    placeholder.thread.title, placeholder.thread.running = "New thread", true
    placeholder.thread.liveActivity, placeholder.thread.liveActivityKind = "Starting", "tool"
    Agent._sidebarData = {threads={{threadId="new", title="New thread"}}}
    _G.__fixture = placeholder
    assert(Agent:showThread("new", nil, "last", true))
    UIManagerStub._window_stack = {{widget=Agent._lastThreadWidget}}
    local named = detail(2)
    named.thread.title, named.thread.running = "Generated title", true
    named.thread.liveVersion, named.thread.liveActivity = "v2", "Reading"
    _G.__fixture_fn = function(url)
        if url:find("/new/live", 1, true) then
            return {version="v2", title="Generated title", running=true, activityKind="tool", activity="Reading"}
        end
        if url:find("/api/sync", 1, true) then return {version="v2"} end
        return named
    end
    tick(2)
    check("Streaming activity cannot swallow the generated title",
        row_test.has_text(Agent._lastThreadWidget, "Generated title"))
    check("Back uses the generated title immediately", Agent._sidebarData.threads[1].title=="Generated title")
    _G.__fixture_fn = nil
    UIManagerStub._window_stack = {{widget=Agent._lastThreadWidget}}
    Agent:_findButton(Agent._lastThreadWidget, "Back").callback()
    Agent._sidebarData.threads[1].title = "Renamed from desktop"
    assert(Agent:showThread("new"))
    check("Cached reopen respects a newer sidebar name",
        row_test.has_text(Agent._lastThreadWidget, "Renamed from desktop"))
    timers = {}
    _G.__fixture = detail(1)
    assert(Agent:showThread("new", 1, nil, true))
    UIManagerStub._window_stack = {{widget=Agent._lastThreadWidget}}
    _G.__fixture = {version="v3", title="Named while reading"}
    tick(2)
    check("A rename updates older history without jumping to the tail",
        Agent._threadDisplayKey=="new:1" and row_test.has_text(Agent._lastThreadWidget,"Named while reading")
        and Agent._threadDataCache["new:last"].data.thread.title=="Named while reading")
    UIManagerStub._window_stack = nil
    Agent._searchQuery = "Timers"
    _G.__fixture = { contentOk = false, threadIds = { "timers" } }
    Agent:showThreads(nil, true)
    tick(0.4)
    check("Partial search warns on initial submit",
        last_infomessage_text():find("Search limited", 1, true) ~= nil)
    Agent._searchQuery = nil
    Agent._lastSyncOkAt, Agent._sidebarData, Agent._sidebarWidget = nil, nil, nil
    _G.__http_ok = false
    _G.__fixture = nil
    Agent:showThreads()
    local loading = false
    for i, widget in ipairs(records.shown) do
        if widget.text == "Loading threads..." then loading = true end
    end
    check("Cold offline open closes spinner and hides base URL", not loading
        and last_infomessage_text():find("connection failed", 1, true)
        and not last_infomessage_text():find("http://", 1, true))
    _G.__http_ok = true
    UIManagerStub.scheduleIn = saved_schedule
    Agent._pfProbeDone = true
end

-- A full filesystem may accept open/write and fail on close. Keep the old
-- file intact and leave the composer available to recover unsaved text.
do
    local path = Agent.path .. "/../../settings/agentcompanion/" .. Agent._storagePrefix
        .. "draft-thread-savefailure.txt"
    local previous = assert(io.open(path, "w"))
    previous:write("previous")
    previous:close()
    Agent:compose("savefailure")
    local dialog = last_of_class("MultiInputDialog")
    dialog._fields = { "new text" }
    local open = io.open
    io.open = function(filename, mode)
        if filename == path .. ".tmp" and mode == "w" then
            return { write = function() return true end, close = function() return nil, "disk full" end }
        end
        return open(filename, mode)
    end
    dlg_button(dialog, "Cancel").callback()
    io.open = open
    local old = assert(open(path, "r"))
    check("Failed draft flush keeps previous file and composer", old:read("*a") == "previous"
        and last_infomessage_text():find("Draft save failed", 1, true)
        and records.shown[#records.shown - 1] == dialog)
    old:close()
    os.remove(path)
end

-- Last suite replaces the deliberately constant widget sizes above with
-- approximate scaled measurements. No font engine, device or server needed.
local function screen_matrix()
    local device = require("device")
    local settings = Agent.path .. "/../../settings"
    check("Legacy settings path", Agent._settingsDir == settings .. "/agentcompanion/")
    package.loaded.datastorage = { getSettingsDir = function() return settings .. "/." end }
    Agent:init()
    check("KOReader settings override", Agent._settingsDir == settings .. "/./agentcompanion/")
    UIManagerStub.scheduleIn = function() end
    local width, height, scale
    ScreenStub.getWidth = function() return width end
    ScreenStub.getHeight = function() return height end
    ScreenStub.getSize = function() return { x = 0, y = 0, w = width, h = height } end
    ScreenStub.scaleBySize = function(_, px) return math.ceil(px * scale) end
    local function size(w)
        if w.dimen then return w.dimen end
        return w:getSize()
    end
    function TextWidget:getSize()
        local em = ScreenStub:scaleBySize(self.face.size)
        return { w = math.min(self.max_width or math.huge, math.ceil(#self.text * em * 0.55)),
            h = math.ceil(em * 1.2) }
    end
    function TextBoxWidget:getSize()
        assert(self.width > 0)
        local em = ScreenStub:scaleBySize(self.face.size)
        local lines = 0
        for line in (self.text .. "\n"):gmatch("(.-)\n") do
            lines = lines + math.max(1, math.ceil(#line * em * 0.55 / self.width))
        end
        return { w = self.width, h = math.ceil(em * 1.25) * lines }
    end
    function VerticalGroup:getSize()
        local w, h = 0, 0
        for _, child in ipairs(self) do
            local s = size(child)
            w, h = math.max(w, s.w), h + s.h
        end
        return { w = w, h = h }
    end
    function HorizontalGroup:getSize()
        local w, h = 0, 0
        for _, child in ipairs(self) do
            local s = size(child)
            w, h = w + s.w, math.max(h, s.h)
        end
        return { w = w, h = h }
    end
    function FrameContainer:getSize()
        local s = size(self[1])
        local pad = (self.bordersize or 0) + (self.padding or 0)
        return { w = s.w + pad * 2, h = s.h + pad * 2 }
    end
    function ButtonTable:getSize() return { w = self.width, h = #self.buttons * ScreenStub:scaleBySize(42) } end
    function ImageWidget:getSize() return { w = self.width, h = self.height } end
    function VerticalSpan:getSize() return { w = 0, h = self.width } end
    function HorizontalSpan:getSize() return { w = self.width, h = 0 } end
    function LineWidget:getSize() return self.dimen end
    function InputContainer:getSize() return self.dimen end

    local list = { threads = {} }
    for i = 1, 24 do
        list.threads[i] = { threadId = "screen" .. i, title = "Screen " .. i,
            projectName = "Project", status = "completed", providerIcons = { "a", "b", "c", "d" } }
    end
    local detail = { thread = { title = "Screen", status = "completed", model = "m",
        liveVersion = "same", projectName = "Project" }, page = 1, pages = 1,
        items = { { kind = "user", text = "START" .. string.rep("abc", 260) .. "END" },
            { kind = "assistant", text = string.rep("response ", 100) .. "FINISH" } } }
    local function contains(w, needle)
        if w.text and w.text:find(needle, 1, true) then return true end
        for _, child in ipairs(w) do if contains(child, needle) then return true end end
    end
    local function fits(frame)
        local s = size(frame)
        return s.w <= width and s.h <= height, s.w .. "x" .. s.h
    end
    Agent._searchQuery, Agent._swipedTid = nil, nil
    for _, profile in ipairs({
        {600, 800, "five-way", true, true}, {800, 600, "landscape", true},
        {758, 1024, "touch"}, {1236, 1648, "PW5"}, {1648, 1236, "rotated PW5"},
        {1860, 2480, "large"}, {600, 800, "small"}, {600, 800, "DPI override", false, false, 1.4},
    }) do
        width, height, device.keys, device.dpad = profile[1], profile[2], profile[4], profile[5]
        scale = profile[6] or math.min(width, height) / 600
        local name = profile[3] .. " "
        Agent._sidebarPage, Agent._sidebarData = 1, list
        _G.__fixture = list
        Agent:showThreads(nil, true)
        local sidebar = assert(Agent._sidebarWidget, last_infomessage_text())
        local frame = device.keys and sidebar[1] or sidebar
        check(name .. "sidebar fits", fits(frame))
        if device.keys then
            check(name .. "page key group", sidebar.key_events.T3Next[1][1] == device.input.group.PgFwd)
            sidebar:onT3Next()
            check(name .. "sidebar next", Agent._sidebarPage == 2)
            Agent._sidebarWidget:onT3Previous()
            check(name .. "sidebar previous", Agent._sidebarPage == 1)
        end
        if device.dpad then
            Agent._sidebarWidget:onT3Choose()
            local menu = records.shown[#records.shown]
            check(name .. "selectable list", menu.item_table[1].text == "Screen 1")
            _G.__fixture = detail
            menu.item_table[1].callback()
            check(name .. "open via center", Agent._threadFpTid == "screen1")
            local message = assert(Agent:_findButton(Agent._lastThreadWidget, "Message"))
            message.callback()
            local dialog = records.shown[#records.shown]
            check(name .. "focusable composer", dialog._class_name == "MultiInputDialog")
            UIManagerStub:close(dialog)
            Agent._lastThreadWidget:onT3Back()
            check(name .. "hardware back", Agent._lastThreadWidget == nil)
            Agent._sidebarWidget:onT3Back()
            check(name .. "close list", Agent._sidebarWidget == nil)
        end
        local previous = Agent._lastThreadWidget
        Agent:showThread("matrix", nil, "first", nil, true, detail)
        local first = assert(Agent._lastThreadWidget, last_infomessage_text())
        check(name .. "geometry invalidates same-version widget", first ~= previous
            and first.dimen.w == width and first.dimen.h == height)
        check(name .. "first page", contains(first, "START"))
        local page = first
        local count = 0
        repeat
            count = count + 1
            check(name .. "thread fits " .. count, fits(page[1]))
            if contains(page, "FINISH") then break end
            if device.keys then page:onT3Next() else page:onTapNext() end
            if page == Agent._lastThreadWidget then break end
            page = Agent._lastThreadWidget
        until count >= 60
        check(name .. "last page reachable", contains(page, "FINISH") and count > 1, count)
        for i = 1, count - 1 do
            if device.keys then page:onT3Previous() else page:onSwipe(nil, { direction = "east" }) end
            page = Agent._lastThreadWidget
        end
        check(name .. "reverse navigation", contains(page, "START"))

        local long = string.rep("WWWWW ", 30) .. "\nsecond\r\nthird"
        local wide = {threadId="wide", title="Wide " .. long, projectName="Repo " .. long,
            projectInitials="WW", section="active", unread=true, status="completed",
            group={id="wide",name="Group " .. string.rep("W",70)}, providerIcons={"a","b","c","d"}}
        Agent._sidebarPage, Agent._swipedTid = 1, "wide"
        Agent._sidebarData = {threads={wide}}
        local start = #records.classes
        Agent:showThreads(nil,true)
        local row = row_test.find_row(rows_since(start), "Wide ")
        local heading = row_test.find_row(rows_since(start), "Group ")
        local function bounded(prefix)
            local w = textbox_with(prefix, start)
            return w and w._class_name=="TextWidget" and w.max_width and w.max_width > 0
                and not w.text:find("[\r\n]")
        end
        if device.dpad then
            Agent._sidebarWidget:onT3Choose()
            local choices = last_of_class("Menu")
            check(name .. "group actions and usage accessible without touch",
                find_item(choices,"Group actions") and find_item(choices,"Usage"))
            UIManagerStub:close(choices)
        end
        check(name .. "bounded group and thread labels", bounded("Wide ") and bounded("Repo ") and bounded("Group "))
        check(name .. "swiped group content fits the touch target", row and row[1]:getSize().w <= row.dimen.w
            and row[1]:getSize().h <= row.dimen.h)
        check(name .. "group content fits the touch target", heading and heading[1]:getSize().h <= heading.dimen.h)
        Agent._swipedTid = nil
        local slim = {threadId="slim", title="Slim " .. long, section="snoozed", snoozed=true,
            providerIcons={"a","b","c","d"}, snoozedUntil="9999-12-31T23:59:59Z"}
        Agent._sidebarData = {threads={slim}}
        start = #records.classes
        Agent:showThreads(nil,true)
        local slimRow = row_test.find_row(rows_since(start), "Slim ")
        check(name .. "long snoozed title fits", bounded("Slim ") and slimRow
            and slimRow[1]:getSize().w <= slimRow.dimen.w and slimRow[1]:getSize().h <= slimRow.dimen.h)
        local large = {thread={title="Chat " .. long,status="completed",projectName="Repo " .. long},
            items={{kind="assistant",text="Last response"}}}
        Agent:showThread("long",nil,"last",true,true,large)
        check(name .. "long chat title leaves room for the reply and controls",
            bounded("Chat ") and contains(Agent._lastThreadWidget,"Last response") and fits(Agent._lastThreadWidget[1]))
    end
    local tail = { thread = { title = string.rep("Wide title ", 30), running = true,
        liveActivity = string.rep("Working ", 40), status = "running", model = "test" },
        items = { { kind = "user", text = string.rep("\228\184\173", 350) .. "TAIL" } } }
    Agent:showThread("oversize", nil, "last", nil, true, tail)
    local last = Agent._lastThreadWidget
    check("Oversized UTF-8 prompt opens at tail", contains(last, "TAIL"))
    check("Running thread with two button rows fits", fits(last[1]))
    Agent._usageMetric, Agent._usageDataCache, Agent._usagePage = "tokens", {}, 0
    _G.__fixture = { totals = { totalTokens = 1200, threads = 3 },
        providers = { { provider = "test", label = "Test", threads = 3, totalTokens = 1200 } } }
    Agent:showUsage()
    check("Compact usage keeps periods and skips summary strip",
        Agent:_findButton(Agent._usageWidget, "7d") and not contains(Agent._usageWidget, "Cached input"))
    check("Narrow usage overview fits", fits(Agent._usageWidget))
    Agent._usageMetric, Agent._usageDataCache = "limits", {}
    _G.__fixture = { limits = { { label = "Test", provider = "codex",
        windows = { { label = "Weekly", usedPct = 42, resetLabel = "resets Dec 20" } } } } }
    Agent:showUsage()
    check("Narrow usage limits fit", fits(Agent._usageWidget))
end
-- Two fake companions. The HTTP stub records requests without touching T3.
local function machine_tests()
    local original = Agent
    local Agent = dofile(_G.__PLUGIN_PATH)
    Agent.path, Agent.ui = original.path, original.ui
    local cfg = Agent.path .. "/config.lua"
    local old = assert(io.open(cfg, "r"))
    local saved = old:read("*a")
    old:close()
    local f = assert(io.open(cfg, "w"))
    f:write([[return { machines = {
        { name = "Desk", base_url = "http://192.168.1.2:8765/desk-key" },
        { name = "Mac", base_url = "http://100.64.0.7:8765/mac-key", proxy = "http://127.0.0.1:1056" }
    } }]])
    f:close()
    Agent:init()

    local function fixture_all(url)
        local is_mac = url:find("100.64.0.7", 1, true) ~= nil
        local version = is_mac and "mac-v1" or "desk-v1"
        if url:find("/api/search?", 1, true) then
            return {threadIds=is_mac and {"shared"} or {}, contentOk=true}
        end
        if url:find("/api/sync", 1, true) then
            return { version = version }
        end
        if url:find("/api/threads", 1, true) then
            if is_mac then
                return { seq = "147", threads = {
                    { threadId = "thread-mac-1", title = "Mac work", projectName = "MacProj",
                      projectInitials = "MP", section = "active", status = "completed",
                      ageLabel = "now", providerIcons = { "codex" } },
                } }
            end
            return { seq = version, threads = {
                { threadId = "thread-desk-1", title = "Desk work", projectName = "DeskProj",
                  projectInitials = "DP", section = "active", status = "completed",
                  ageLabel = "now", providerIcons = { "codex" } },
            } }
        end
        if url:find("/api/file?", 1, true) then
            return { kind = "text", name = "report.md", text = "Report" }
        end
        if url:find("/api/t/", 1, true) then
            return { thread = { title = is_mac and "Mac work" or "Desk work",
                status = "completed", model = "m1" },
                items = { { kind = "assistant",
                    text = "See \238\132\1281\238\132\129",
                    links = { { label = "Report", path = "report.md" } } } },
                page = 1, pages = 1 }
        end
        return { threads = {} }
    end
    _G.__debug_fixture = true
    _G.__fixture_fn = fixture_all
    _G.__http_ok = true
    if not FrameContainer.getSize then
        function FrameContainer:getSize()
            local s = self[1] and self[1]:getSize() or { w = 0, h = 0 }
            local pad = (self.bordersize or 0) + (self.padding or 0)
            return { w = s.w + pad * 2, h = s.h + pad * 2 }
        end
    end
    -- The stub fires scheduled callbacks inline; keep the 0.3s open
    -- dispatch but don't let the background sync poll recurse forever.
    local saved_schedule = UIManagerStub.scheduleIn
    UIManagerStub.scheduleIn = function(_, delay, fn)
        if delay and delay <= 0.3 then fn() end
    end

    local function has_text(w, substr, depth, seen)
        if type(w) ~= "table" or depth > 14 then return false end
        seen = seen or {}
        if seen[w] then return false end
        seen[w] = true
        if type(w.text) == "string" and w.text:find(substr, 1, true) then return true end
        for _, v in pairs(w) do
            if type(v) == "table" and has_text(v, substr, depth + 1, seen) then return true end
        end
        return false
    end
    local function find_callback(root, label, depth, seen)
        depth = depth or 0
        if type(root) ~= "table" or depth > 16 then return nil end
        seen = seen or {}
        if seen[root] then return nil end
        seen[root] = true
        if root.text == label and type(root.callback) == "function" then return root.callback end
        for _, v in pairs(root) do
            if type(v) == "table" then
                local found = find_callback(v, label, depth + 1, seen)
                if found then return found end
            end
        end
        return nil
    end

    local before = #records.http_requests
    local classes_before = #records.classes
    Agent:onKindleAgentOpen()
    local top = UIManagerStub:getTopWidget()
    local req_urls = {}
    for i = before + 1, #records.http_requests do req_urls[#req_urls + 1] = tostring(records.http_requests[i].url) end
    check("Multi-machine opens merged thread list (no blocking picker)",
        top == Agent._sidebarWidget and Agent._sidebarWidget ~= nil,
        "top=" .. tostring(top and top._class_name) .. " info=" .. tostring(last_infomessage_text()):gsub("\n", " | ")
            .. " reqs=" .. table.concat(req_urls, ","))
    local by_id = {}
    for _, e in ipairs(Agent._sidebarEntries or {}) do
        if e.kind == "thread" and e.t then by_id[e.t.threadId] = e.t end
    end
    check("A numeric payload sequence cannot replace the machine sync digest",
        Agent._syncVersion == Agent:_syncFetch())
    check("Merged thread list includes both machines", by_id["thread-desk-1"] ~= nil
        and by_id["thread-mac-1"] ~= nil)
    check("Merged thread rows carry machine names",
        by_id["thread-desk-1"] and by_id["thread-desk-1"]._machineName == "Desk"
        and by_id["thread-mac-1"] and by_id["thread-mac-1"]._machineName == "Mac")
    check("Merged sidebar renders machine labels", has_text(Agent._sidebarWidget, "Desk", 0)
        and has_text(Agent._sidebarWidget, "Mac", 0))
    local merged_rows = rows_since(classes_before)
    local merged_mac_row = row_test.find_row(merged_rows, "Mac work")
    local merged_mac_lines = row_test.block_lines(merged_mac_row)
    check("Machine rows keep provider icons on the machine line",
        merged_mac_row ~= nil and merged_mac_row.dimen ~= nil and merged_mac_row.dimen.h == 188
        and merged_mac_lines ~= nil and #merged_mac_lines == 5
        and not row_test.has_image(merged_mac_lines[3])
        and merged_mac_lines[5] and row_test.has_text(merged_mac_lines[5], "Mac")
        and row_test.has_image(merged_mac_lines[5], "ui-machine.png")
        and row_test.has_image(merged_mac_lines[5], "codex.png"),
        merged_mac_row and ("h=" .. tostring(merged_mac_row.dimen and merged_mac_row.dimen.h)
            .. " lines=" .. tostring(merged_mac_lines and #merged_mac_lines)) or "row missing")
    local saw_desk, saw_mac = false, false
    for i = before + 1, #records.http_requests do
        local r = records.http_requests[i]
        if r.url:find("192.168.1.2", 1, true) then
            saw_desk = saw_desk or (r.auth == "Bearer desk-key" and not r.proxy)
        elseif r.url:find("100.64.0.7", 1, true) then
            saw_mac = saw_mac or (r.auth == "Bearer mac-key" and r.proxy == "http://127.0.0.1:1056")
        end
    end
    check("Each machine fetched with its own credentials/proxy", saw_desk and saw_mac)

    local desk = Agent._machineSessions[1]
    local mac = Agent._machineSessions[2]
    check("Machines isolate storage", desk and mac and desk._storagePrefix ~= mac._storagePrefix
        and desk._machineName == "Desk" and mac._machineName == "Mac")
    local mac_row = nil
    for i = classes_before + 1, #records.classes do
        local o = records.classes[i]
        if o._class_name == "InputContainer" and type(o.onTap) == "function"
            and has_text(o, "Mac work", 0) then
            mac_row = o
            break
        end
    end
    check("Mac thread row is tappable", mac_row ~= nil)
    if mac_row then mac_row:onTapSelect() end
    local last = records.http_requests[#records.http_requests]
    check("Opening a Mac thread routes to Mac session credentials",
        last and last.url:find("100.64.0.7", 1, true) and last.auth == "Bearer mac-key"
        and last.proxy == "http://127.0.0.1:1056")
    check("Opened thread is bound to Mac session",
        Agent._activeThreadSession == mac and mac._lastThreadWidget ~= nil,
        "active=" .. tostring(Agent._activeThreadSession == mac)
            .. " widget=" .. tostring(mac._lastThreadWidget ~= nil)
            .. " info=" .. tostring(last_infomessage_text()))

    local generation = mac._threadSyncGen
    Agent:onResume()
    check("Wake restarts the open machine's thread", mac._threadSyncGen == generation + 1)
    local machine_link = nil
    for i = classes_before + 1, #records.classes do
        local o = records.classes[i]
        if o.fileLink and o.fileLink.label == "Report" then
            machine_link = o
            break
        end
    end
    check("Machine thread shows file link", machine_link ~= nil)
    if machine_link then
        machine_link:onTapSelect()
        local preview_req = records.http_requests[#records.http_requests]
        check("Preview request uses Mac session credentials and proxy",
            preview_req and preview_req.url:find("/api/file?", 1, true)
            and preview_req.url:find("thread=thread-mac-1", 1, true)
            and preview_req.url:find("path=report.md", 1, true)
            and preview_req.auth == "Bearer mac-key"
            and preview_req.proxy == "http://127.0.0.1:1056")
        UIManagerStub:close(UIManagerStub:getTopWidget())
    end

    local cb = find_callback(mac._lastThreadWidget, "Mac")
    check("Thread view shows machine control", cb ~= nil)
    local okc, errc = pcall(cb)
    check("In-thread machine control opens picker without crashing", okc, tostring(errc))
    local picker = UIManagerStub:getTopWidget()
    check("Machine picker lists All machines, Desk, Mac, Cancel",
        picker and picker.title == "Choose machine"
        and menu_item_with(picker, "All machines") ~= nil
        and menu_item_with(picker, "Desk") ~= nil
        and menu_item_with(picker, "Mac") ~= nil
        and menu_item_with(picker, "Cancel") ~= nil)
    if picker and menu_item_with(picker, "Desk") then
        menu_item_with(picker, "Desk").callback()
    end
    check("Picking Desk filters the list to Desk and clears active thread",
        Agent._machineFilter == 1 and Agent._activeThreadSession == nil)
    local filtered_desk, filtered_mac = false, false
    for _, e in ipairs(Agent._sidebarEntries or {}) do
        if e.kind == "thread" and e.t then
            if e.t.threadId == "thread-desk-1" then filtered_desk = true end
            if e.t.threadId == "thread-mac-1" then filtered_mac = true end
        end
    end
    check("Filtered machine list shows only Desk threads", filtered_desk and not filtered_mac)

    Agent:openMachine()
    local all_desk, all_mac = false, false
    for _, e in ipairs(Agent._sidebarEntries or {}) do
        if e.kind == "thread" and e.t then
            if e.t.threadId == "thread-desk-1" then all_desk = true end
            if e.t.threadId == "thread-mac-1" then all_mac = true end
        end
    end
    check("Reopening T3 Kindle returns to all machines", Agent._machineFilter == nil
        and all_desk and all_mac)

    local same = {threads={
        {threadId="shared", title="Left", _machineIndex=1,_machineName="Desk"},
        {threadId="shared", title="Right", _machineIndex=2,_machineName="Mac"},
    }}
    Agent._sidebarData, Agent._searchQuery = same,"needle"
    Agent:showThreads(nil,true)
    check("Message search scopes duplicate IDs to the matching machine",
        #Agent._sidebarEntries==1 and Agent._sidebarEntries[1].t==same.threads[2])
    local calls = #records.http_requests
    Agent:showThreads(nil,true)
    check("Paging machine results uses the search snapshot", #records.http_requests==calls)
    Agent._machineFilter = 1
    Agent:showThreads(nil,true)
    check("Filtered search queries only the selected machine", #records.http_requests==calls+1
        and records.http_requests[calls+1].auth=="Bearer desk-key" and not Agent._sidebarEntries[1].t)
    Agent._machineFilter, Agent._searchQuery = nil,nil
    Agent._swipedTid = "2:shared"
    local start = #records.classes
    Agent:showThreads(nil,true)
    local rows = rows_since(start)
    check("Swipe actions remain on a single machine", row_test.has_text(row_test.find_row(rows,"Right"),"Settle")
        and not row_test.has_text(row_test.find_row(rows,"Left"),"Settle"))
    Agent._swipedTid = nil
    local old_fetch, old_sync = mac.fetchJson, mac._syncFetch
    mac.fetchJson = function() return nil, "offline" end
    mac._syncFetch = function() return nil, false, "offline" end
    Agent._machineFilter = 2
    Agent:showThreads()
    check("Offline machine has an explicit empty state", Agent._sidebarEntries[1].label=="Machine offline"
        and Agent._syncLabel=="Some machines offline")
    mac.fetchJson, mac._syncFetch = old_fetch, old_sync
    Agent._machineFilter = nil
    _G.__http_ok = false
    local version, reachable = Agent:_syncFetch()
    check("All machines offline cannot look synced", not version and not reachable)
    _G.__http_ok = true
    Agent._machines[2].proxy = "broken"
    before = #records.http_requests
    Agent:openMachine(true)
    check("Malformed machine config blocks switching", last_infomessage_text():find("Check machines", 1, true) ~= nil
        and #records.http_requests == before)
    f = assert(io.open(cfg, "w"))
    f:write(saved)
    f:close()
    UIManagerStub.scheduleIn = saved_schedule
    _G.__fixture_fn = nil
end
machine_tests()
screen_matrix()


;(function()
    _G.__http_ok = true
    _G.__fixture_fn = nil
    _G.__fixture = {thread={title="Links",status="completed"},page=1,pages=1,
        items={{kind="assistant",text="Try \238\132\1281\238\132\129 and \238\132\1282\238\132\129.",
            links={{label="First",path="a/same.md"},{label="Second",path="b/same.md"}}}}}
    local start = #records.classes
    Agent:showThread("previewtest")
    local targets = {}
    for _, row in ipairs(rows_since(start)) do
        if row.fileLink then targets[row.fileLink.label] = row end
    end
    check("Two inline file links have independent tap targets", targets.First and targets.Second)
    if not targets.Second then return end
    local original = UIManagerStub:getTopWidget()
    _G.__fixture = {kind="text", name="same.md", text=string.rep("line\n", 25)}
    targets.Second:onTapSelect()
    local req = records.http_requests[#records.http_requests]
    check("Preview uses authenticated session and correct directory", req.auth and req.redirect==false
        and req.url:find("thread=previewtest",1,true) and req.url:find("b%%2[Ff]same%.md"))
    last_of_class("ButtonTable").buttons[1][3].callback()
    last_of_class("ButtonTable").buttons[1][1].callback()
    check("Preview Back restores exact reply widget", original==UIManagerStub:getTopWidget())
    package.loaded["mime"] = {unb64=function(s) return s end}
    package.loaded["ui/renderimage"] = {renderImageData=function() return {} end}
    package.loaded["ui/widget/imageviewer"] = make_class("ImageViewer")
    _G.__fixture = {kind="image", name="portrait.heic", image="jpeg", pages=1}
    Agent:previewFile("previewtest", "portrait.heic", nil, 600)
    local photo = UIManagerStub:getTopWidget()
    check("Photo opens in the full-screen viewer with controls", photo._class_name=="ImageViewer"
        and photo.title_text=="portrait.heic" and photo.image and photo.fullscreen and photo.buttons_visible)
    UIManagerStub:close(photo)
    check("Closing photo restores the same reply", UIManagerStub:getTopWidget()==original)
    local html = make_class("ScrollHtmlWidget")
    function html:init() self.htmlbox_widget = {page_count=1} end
    package.loaded["ui/widget/scrollhtmlwidget"] = html
    local site = {kind="website",name="test.html",page=1,pages=2,image="jpeg",
        links={{x=0,y=0,w=0.5,h=0.5,path="notes.txt"}}}
    _G.__fixture = site
    Agent:previewFile("previewtest", "test.html", nil, 1100)
    local first = UIManagerStub:getTopWidget()
    local bar = last_of_class("ButtonTable").buttons[1]
    check("Website is default and first page disables Prev",
        records.http_requests[#records.http_requests].url:find("view=website",1,true)
        and not bar[4].enabled and bar[5].enabled)
    local canvas = last_of_class("CenterContainer")[1]
    _G.__fixture = {kind="text",name="notes.txt",text="Hello"}
    canvas:onSiteTap(nil,{pos={x=10,y=10}})
    check("Website link opens scoped path", records.http_requests[#records.http_requests].url:find("notes.txt",1,true))
    last_of_class("ButtonTable").buttons[1][1].callback()
    check("Nested Back keeps current website page", UIManagerStub:getTopWidget()==first)
    bar[3].callback()
    check("Zoom opens native viewer", UIManagerStub:getTopWidget()._class_name=="ImageViewer")
    UIManagerStub:close(UIManagerStub:getTopWidget())
    _G.__fixture = {kind="website",name="test.html",page=2,pages=2,image="jpeg"}
    bar[5].callback()
    bar = last_of_class("ButtonTable").buttons[1]
    check("Website Next fetches second page", records.http_requests[#records.http_requests].url:find("page=2",1,true)
        and bar[4].enabled and not bar[5].enabled)
    _G.__fixture = {kind="html",name="test.html",html="<p>Hello</p>",links={}}
    bar[2].callback()
    check("Reader requests static text", records.http_requests[#records.http_requests].url:find("view=reader",1,true))
    _G.__fixture = site
    last_of_class("ButtonTable").buttons[1][2].callback()
    last_of_class("ButtonTable").buttons[1][1].callback()
    check("Website and Reader replace each other without stacking", UIManagerStub:getTopWidget()==original)
    _G.__http_ok=false
    targets.First:onTapSelect()
    check("Offline preview gives a visible error", last_of_class("TextWidget").text:find("File unavailable", 1, true))
    last_of_class("ButtonTable").buttons[1][1].callback()
    _G.__http_ok=true
end)()

_G._RESULTS = table.concat(lines, "\n")
_G._FAILURES = failures
